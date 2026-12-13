#!/usr/bin/env python3
"""Spectrometer_handler_3.py -- robust host handler for the Artix-7
spectrometer, for the Spectrometer_1Mcmd_12Mtx_1800sps firmware
(1 Mbaud commands / 12 Mbaud spectra / 1800 spectra/s, ping-pong).

Why this handler exists (vs. Spectrometer_handler_2.py):

  At 1800 spectra/s the spectrum stream is 1080 kB/s -- 90% of the
  12 Mbaud line capacity -- and the UART link has no flow control or
  retransmission. Any pause in the receiving process lets the
  USB-UART bridge FIFO and driver buffers fill and bytes are lost.
  handler_2 pauses the *only* receiving loop to:
    * read the serial port one byte at a time while hunting sync
      (up to ~540k port.read(1) calls per second),
    * run a bit-by-bit Python CRC for every frame,
    * print one line per frame,
    * format a 288-pixel CSV row per frame and flush() the file
      every 25 frames (every ~28 ms at 900/s).
  Any disk stall (writeback, antivirus scan, flush) therefore stops
  ingestion and drops bytes mid-frame.

This handler removes those stalls from the receive path:

  * A dedicated **reader thread** does nothing but read large chunks
    from the serial port, frame-sync/parse them (incremental parser
    using bytes.find, table-driven CRC), and enqueue validated raw
    frames. It never prints and never touches disk.
  * A dedicated **writer thread** dequeues frames, optionally checks
    the ramp pattern, formats CSV rows in batches and writes them
    through a large I/O buffer with **no flush during acquisition**.
    Disk stalls back up the (bounded) queue, not the serial port.
    If the queue ever fills, the reader drops the *oldest* queued
    frame and counts it, instead of blocking serial ingestion.
  * The main thread only sends commands / switches baud and polls
    counters. Progress is printed at most every 500 frames.
  * Bad CRC / bad header frames are counted and resynchronized
    (drop one byte, search for the next sync) instead of aborting
    the acquisition. Sequence gaps and integration mismatches are
    counted and reported, not fatal.
  * On Windows it best-effort enlarges the COM receive buffer via
    SetupComm (--buffer-size, default 4 MiB) and raises the reader
    thread priority. These are no-ops if unavailable.

IMPORTANT baud note: --spectrum-baud must match the programmed
firmware. For Spectrometer_1Mcmd_12Mtx_1600sps use
12000000. (handler_2's example command used 10000000, which cannot
decode a 12 Mbaud stream.)

Examples:
  python Spectrometer_handler_3.py /dev/cu.usbserial-210328BB24E91 test --mode 1
  python Spectrometer_handler_3.py /dev/cu.usbserial-210328BB24E91 acquire \
      --integration-us 200 --frames 5000 --command-baud 1000000 \
      --spectrum-baud 12000000 --expect-ramp --timeout 5
  python Spectrometer_handler_3.py /dev/cu.usbserial-210328BB24E91 sweep \
      --integration-times 25 50 72 125 170 250 375 500 --frames 100 \
      --command-baud 1000000 --spectrum-baud 12000000 --timeout 5 \
      --csv integration_sweep.csv

Requires: pip install pyserial
"""

import argparse
import os
import queue
import struct
import sys
import threading
import time
from array import array
from datetime import datetime

try:
    import serial
except ImportError:  # pragma: no cover
    serial = None

# ---------------------------------------------------------------------------
# Protocol constants (protocol version 2, unchanged)
# ---------------------------------------------------------------------------

SYNC = b"\xA5\x5A\xC3\x3C"
FRAME_LEN = 600

COMMAND_SET_INTEGRATION_US = 0x1000
COMMAND_RUN_CONTROL = 0x4000
COMMAND_SINGLE_FRAME = 0x4001
COMMAND_TEST_MODE = 0x5000

PROTOCOL_VERSION = 0x02
EXPECTED_PIXEL_COUNT = 288
EXPECTED_REMAINING_BYTES = 596
DETECTOR_CLOCK_COUNTS_PER_US = 5

FEC_NONE = 0
FEC_HAMMING_SECDED = 1

DEFAULT_COMMAND_BAUD = 1_000_000
DEFAULT_SPECTRUM_BAUD = 12_000_000

DEFAULT_INTEGRATION_TIMES = [25, 50, 72, 125, 170, 250, 375, 500]

RAMP_ARRAY = array("H", range(EXPECTED_PIXEL_COUNT))
if sys.byteorder == "little":
    _tmp = array("H", [1])
    _IS_LITTLE = (_tmp[0] == 1 and struct.pack("H", 1)[:1] == b"\x01")
else:  # pragma: no cover
    _IS_LITTLE = False

# ---------------------------------------------------------------------------
# CRC-16/CCITT-FALSE (table-driven; poly 0x1021, init 0xFFFF)
# ---------------------------------------------------------------------------


def _build_crc_table():
    table = []
    for byte in range(256):
        crc = byte << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
        table.append(crc)
    return tuple(table)


CRC_TABLE = _build_crc_table()


def crc16(data, crc=0xFFFF):
    for byte in data:
        crc = ((crc << 8) ^ CRC_TABLE[((crc >> 8) ^ byte) & 0xFF]) & 0xFFFF
    return crc


# ---------------------------------------------------------------------------
# Stats (shared between reader/writer/main threads)
# ---------------------------------------------------------------------------


class Stats:
    def __init__(self):
        self._lock = threading.Lock()
        self._d = {
            "bytes_read": 0,
            "valid_frames": 0,
            "bad_header": 0,
            "bad_crc": 0,
            "garbage_bytes": 0,
            "seq_gaps": 0,
            "seq_missing_frames": 0,
            "written_frames": 0,
            "queue_dropped": 0,
            "ramp_errors": 0,
            "integration_mismatches": 0,
            "writer_errors": 0,
            "fatal": "",
            "reached_at": None,
        }

    def inc(self, key, n=1):
        with self._lock:
            self._d[key] += n

    def set(self, key, value):
        with self._lock:
            self._d[key] = value

    def get(self, key):
        with self._lock:
            return self._d[key]

    def snapshot(self):
        with self._lock:
            return dict(self._d)


# ---------------------------------------------------------------------------
# Incremental frame parser (used by the reader thread; unit-testable)
# ---------------------------------------------------------------------------


class FrameParser:
    """Bytes-in / validated-frames-out, with resynchronization.

    Feed arbitrary chunks; returns a list of complete validated
    600-byte frames (bytes 0..599 as transmitted). Bytes before a sync
    marker, bad headers and bad CRCs are counted and skipped by
    dropping a single byte and searching again, so one corrupted frame
    never wedges the parser.
    """

    def __init__(self, stats):
        self.stats = stats
        self.buf = bytearray()
        self.prev_seq = None

    def reset_sequence(self):
        self.prev_seq = None

    def feed(self, data):
        self.buf.extend(data)
        out = []
        buf = self.buf
        while True:
            idx = buf.find(SYNC)
            if idx < 0:
                if len(buf) > 3:
                    self.stats.inc("garbage_bytes", len(buf) - 3)
                    del buf[:-3]
                break
            if idx > 0:
                self.stats.inc("garbage_bytes", idx)
                del buf[:idx]
                continue
            if len(buf) < FRAME_LEN:
                break

            cand = bytes(buf[:FRAME_LEN])
            version = cand[4]
            remaining = (cand[6] << 8) | cand[7]
            pixel_count = (cand[20] << 8) | cand[21]
            if (version != PROTOCOL_VERSION
                    or remaining != EXPECTED_REMAINING_BYTES
                    or pixel_count != EXPECTED_PIXEL_COUNT):
                self.stats.inc("bad_header")
                del buf[0:1]
                continue

            received_crc = (cand[598] << 8) | cand[599]
            if crc16(cand[4:598]) != received_crc:
                self.stats.inc("bad_crc")
                del buf[0:1]
                continue

            del buf[:FRAME_LEN]
            seq = int.from_bytes(cand[8:12], "big")
            if self.prev_seq is not None:
                expected = (self.prev_seq + 1) & 0xFFFFFFFF
                if seq != expected:
                    self.stats.inc("seq_gaps")
                    missing = (seq - expected) & 0xFFFFFFFF
                    if missing < 0x80000000:
                        self.stats.inc("seq_missing_frames", missing)
            self.prev_seq = seq
            self.stats.inc("valid_frames")
            out.append(cand)
        return out


def unpack_pixels(frame):
    pixels = array("H")
    pixels.frombytes(frame[22:598])
    if _IS_LITTLE:
        pixels.byteswap()
    return pixels


# ---------------------------------------------------------------------------
# Reader thread: serial -> parser -> queue. Never blocks on disk/print.
# ---------------------------------------------------------------------------


def _try_raise_priority():
    try:
        if sys.platform == "win32":
            import ctypes
            kernel32 = ctypes.windll.kernel32
            kernel32.SetThreadPriority(kernel32.GetCurrentThread(), 2)
        else:
            os.nice(-5)
    except Exception:
        pass


class SerialReader(threading.Thread):
    def __init__(self, port, parser, out_queue, stats, stop_event,
                 chunk_size=65536):
        super().__init__(daemon=True)
        self.port = port
        self.parser = parser
        self.out_queue = out_queue
        self.stats = stats
        self.stop_event = stop_event
        self.chunk_size = chunk_size

    def run(self):
        _try_raise_priority()
        while not self.stop_event.is_set():
            try:
                data = self.port.read(self.chunk_size)
            except serial.SerialException as exc:
                self.stats.set("fatal", "serial read: %s" % exc)
                return
            except Exception as exc:  # defensive: never die silently
                self.stats.set("fatal", "reader: %r" % (exc,))
                return
            if not data:
                continue
            self.stats.inc("bytes_read", len(data))
            wall = time.time()
            for frame in self.parser.feed(data):
                item = (wall, frame)
                try:
                    self.out_queue.put_nowait(item)
                except queue.Full:
                    # Keep ingestion moving: drop the oldest queued
                    # frame (counted) rather than blocking the reader.
                    try:
                        self.out_queue.get_nowait()
                        self.out_queue.task_done()
                        self.stats.inc("queue_dropped")
                    except queue.Empty:
                        pass
                    try:
                        self.out_queue.put_nowait(item)
                    except queue.Full:
                        self.stats.inc("queue_dropped")


# ---------------------------------------------------------------------------
# Writer thread: queue -> optional ramp check -> batched CSV. Disk stalls
# here only fill the queue; they cannot stop the reader thread.
# ---------------------------------------------------------------------------


class FrameWriter(threading.Thread):
    def __init__(self, in_queue, stats, csv_file, expected_counts,
                 expect_ramp, target_frames, flush_frames=500,
                 verbose=False):
        super().__init__(daemon=True)
        self.in_queue = in_queue
        self.stats = stats
        self.csv_file = csv_file
        self.expected_counts = expected_counts
        self.expect_ramp = expect_ramp
        self.target_frames = target_frames
        self.flush_frames = flush_frames
        self.verbose = verbose
        self._batch = []

    def _write_batch(self):
        if self._batch and self.csv_file is not None:
            self.csv_file.write("".join(self._batch))
        self._batch = []

    def run(self):
        _try_raise_priority()
        written = 0
        disk_failed = False
        while True:
            item = self.in_queue.get()
            try:
                if item is None:
                    break
                wall, frame = item
                if written >= self.target_frames:
                    continue  # extras parsed after target: discard

                seq = int.from_bytes(frame[8:12], "big")
                integration = int.from_bytes(frame[12:16], "big")
                command_count = int.from_bytes(frame[16:20], "big")
                if integration != self.expected_counts:
                    self.stats.inc("integration_mismatches")

                pixels = unpack_pixels(frame)
                if self.expect_ramp and pixels != RAMP_ARRAY:
                    self.stats.inc("ramp_errors")

                if self.csv_file is not None and not disk_failed:
                    timestamp = datetime.fromtimestamp(wall).astimezone().isoformat(
                        timespec="microseconds")
                    row = [timestamp, str(self.expected_counts // 5), str(seq),
                           str(integration), str(integration / 5),
                           str(command_count), str(frame[4]), str(frame[5]),
                           str(frame[5] & 0x03),
                           "0x%04X" % ((frame[598] << 8) | frame[599])]
                    row.extend(map(str, pixels))
                    self._batch.append(",".join(row) + "\n")
                    if len(self._batch) >= self.flush_frames:
                        try:
                            self._write_batch()
                        except OSError as exc:
                            disk_failed = True
                            self.stats.inc("writer_errors")
                            self.stats.set("fatal", "csv write: %s" % exc)

                written += 1
                self.stats.inc("written_frames")
                if written == self.target_frames:
                    self.stats.set("reached_at", time.perf_counter())
                if self.verbose:
                    print("seq=%d integration=%d written=%d"
                          % (seq, integration, written), flush=True)
            except Exception as exc:  # keep draining; report at end
                self.stats.inc("writer_errors")
                if not self.stats.get("fatal"):
                    self.stats.set("fatal", "writer: %r" % (exc,))
            finally:
                self.in_queue.task_done()
        try:
            self._write_batch()
            if self.csv_file is not None:
                self.csv_file.flush()
        except OSError as exc:
            self.stats.inc("writer_errors")
            self.stats.set("fatal", "csv flush/close: %s" % exc)


# ---------------------------------------------------------------------------
# Commands / baud handling (main thread only, reader stopped)
# ---------------------------------------------------------------------------


def command_packet(command_id, data):
    return b"\xEF\x00" + struct.pack(">HI", command_id, data)


class Spectrometer:
    def __init__(self, port_name, command_baud, spectrum_baud,
                 switch_delay, buffer_size, verbose=False):
        self.command_baud = int(command_baud)
        self.spectrum_baud = int(spectrum_baud)
        self.switch_delay = float(switch_delay)
        self.verbose = verbose
        self.port = serial.Serial(
            port=port_name,
            baudrate=self.command_baud,
            bytesize=serial.EIGHTBITS,
            parity=serial.PARITY_NONE,
            stopbits=serial.STOPBITS_ONE,
            timeout=5.0,
            write_timeout=5.0,
        )
        self._try_windows_buffer_size(buffer_size)
        time.sleep(0.05)
        self.port.reset_input_buffer()
        self.port.reset_output_buffer()

    # -- low level ------------------------------------------------------
    def _log(self, msg):
        if self.verbose:
            print(msg, flush=True)

    def _try_windows_buffer_size(self, size):
        """Best-effort: enlarge the Windows COM receive buffer."""
        if sys.platform != "win32" or not size:
            return False
        handle = getattr(self.port, "handle", None) or getattr(
            self.port, "_handle", None)
        if not handle:
            return False
        try:
            import ctypes
            kernel32 = ctypes.windll.kernel32
            return bool(kernel32.SetupComm(
                ctypes.c_void_p(handle), ctypes.c_ulong(size),
                ctypes.c_ulong(size)))
        except Exception:
            return False

    def send_command(self, command_id, data):
        packet = command_packet(command_id, data)
        written = self.port.write(packet)
        self.port.flush()
        if written != len(packet):
            raise TimeoutError("Only %d of %d command bytes written"
                               % (written, len(packet)))
        self._log("TX @%d: %s" % (self.port.baudrate,
                                  packet.hex(" ").upper()))

    def _set_baud(self, baud):
        self.port.flush()
        if self.port.baudrate == baud:
            return
        self.port.baudrate = baud
        time.sleep(self.switch_delay)

    def switch_to_command(self, discard_input=True):
        self._set_baud(self.command_baud)
        if discard_input:
            self.port.reset_input_buffer()

    def stop_and_close(self):
        try:
            self.switch_to_command()
            self.send_command(COMMAND_RUN_CONTROL, 0)
            time.sleep(0.01)
        finally:
            self.port.close()

    # -- acquisition ----------------------------------------------------
    def acquire_group(self, integration_us, frame_count, csv_file,
                      expect_ramp, timeout, queue_frames,
                      csv_flush_frames):
        """Acquire frame_count *valid, written* frames for one
        integration time. Returns (ok, stats_dict)."""
        stats = Stats()
        out_queue = queue.Queue(maxsize=max(1, queue_frames))

        # Commands at command baud (reader is stopped here).
        self.switch_to_command(discard_input=True)
        self.send_command(COMMAND_SET_INTEGRATION_US, integration_us)
        self.send_command(COMMAND_RUN_CONTROL, 1)

        # Switch baud on the same handle; do NOT discard input after
        # switching -- the first frame may already be arriving.
        self._set_baud(self.spectrum_baud)
        self.port.timeout = 0.05

        parser = FrameParser(stats)
        reader = SerialReader(self.port, parser, out_queue, stats,
                              threading.Event())
        writer = FrameWriter(
            out_queue, stats, csv_file,
            expected_counts=integration_us * DETECTOR_CLOCK_COUNTS_PER_US,
            expect_ramp=expect_ramp,
            target_frames=frame_count,
            flush_frames=csv_flush_frames,
            verbose=self.verbose,
        )
        start = time.perf_counter()
        reader.start()
        writer.start()

        ok = False
        try:
            deadline = start + timeout
            last_written = 0
            while True:
                written = stats.get("written_frames")
                if written != last_written:
                    last_written = written
                    deadline = time.perf_counter() + timeout
                if written >= frame_count:
                    ok = True
                    break
                if stats.get("fatal"):
                    break
                now = time.perf_counter()
                if now >= deadline:
                    break
                if written and written % 500 == 0:
                    self._log("... %d frames" % written)
                time.sleep(0.005)
        finally:
            # Stop ingestion first, then drain the writer (disk work
            # happens after the port is quiet), then restore timeout.
            reader_stop = reader.stop_event
            reader_stop.set()
            reader.join(timeout=2.0)
            self.port.timeout = 5.0

            # Drain queued frames to the writer (bounded wait).
            drain_deadline = time.perf_counter() + 30.0
            while out_queue.unfinished_tasks and \
                    time.perf_counter() < drain_deadline:
                time.sleep(0.01)
            try:
                out_queue.put_nowait(None)
            except queue.Full:
                pass
            writer.join(timeout=10.0)

            # Stop the FPGA (back at command baud).
            try:
                self.switch_to_command()
                self.send_command(COMMAND_RUN_CONTROL, 0)
                time.sleep(0.01)
                self.port.reset_input_buffer()
            except Exception as exc:
                if not stats.get("fatal"):
                    stats.set("fatal", "stop command: %s" % exc)

        snap = stats.snapshot()
        reached_at = snap["reached_at"]
        elapsed = (reached_at - start) if reached_at else (
            time.perf_counter() - start)
        snap["elapsed_s"] = elapsed
        snap["rate"] = (snap["written_frames"] / elapsed) if elapsed > 0 else 0.0
        snap["ok"] = bool(ok and snap["written_frames"] >= frame_count
                          and not snap["fatal"]
                          and snap["ramp_errors"] == 0)
        return snap["ok"], snap


# ---------------------------------------------------------------------------
# CSV file handling (opened once; written by writer threads in batches,
# flushed only on close -- never during acquisition)
# ---------------------------------------------------------------------------

CSV_HEADER = (["timestamp", "requested_integration_us", "sequence",
               "integration_counts", "integration_us", "command_count",
               "protocol_version", "status", "fec_mode", "crc"]
              + ["pixel_%d" % i for i in range(EXPECTED_PIXEL_COUNT)])


def open_csv(path):
    exists = os.path.exists(path)
    needs_header = (not exists) or os.path.getsize(path) == 0
    fh = open(path, "a", newline="", encoding="utf-8", buffering=1024 * 1024)
    if needs_header:
        fh.write(",".join(CSV_HEADER) + "\n")
    return fh


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def build_parser():
    p = argparse.ArgumentParser(
        description="Robust handler for the Artix-7 spectrometer "
                    "(1100 spectra/s ping-pong firmware; spectrum "
                    "baud must match the bitstream, default 12 Mbaud)")
    p.add_argument("port", help="Serial device (COM5, /dev/ttyUSB0, "
                                "/dev/cu.usbserial-...)")
    p.add_argument("action", choices=["start", "stop", "single",
                                      "acquire", "sweep", "test"])
    p.add_argument("--integration-us", type=int, default=200)
    p.add_argument("--integration-times", type=int, nargs="+", default=None)
    p.add_argument("--frames", type=int, default=1)
    p.add_argument("--mode", type=int, choices=[0, 1, 2], default=1,
                   help="0=real ADC, 1=pixel ramp, 2=frame-varying ramp "
                        "(used by the test action)")
    p.add_argument("--command-baud", type=int, default=DEFAULT_COMMAND_BAUD)
    p.add_argument("--spectrum-baud", type=int, default=DEFAULT_SPECTRUM_BAUD)
    p.add_argument("--switch-delay", type=float, default=0.002)
    p.add_argument("--timeout", type=float, default=5.0,
                   help="No-progress timeout in seconds")
    p.add_argument("--csv", default=None)
    p.add_argument("--expect-ramp", action="store_true")
    p.add_argument("--leave-running", action="store_true",
                   help="Accepted for compatibility (start action)")
    p.add_argument("--queue-frames", type=int, default=2000,
                   help="Max validated frames buffered between reader "
                        "and writer threads")
    p.add_argument("--buffer-size", type=int, default=4 * 1024 * 1024,
                   help="Requested Windows COM buffer size in bytes "
                        "(best effort)")
    p.add_argument("--csv-flush-frames", type=int, default=500,
                   help="CSV rows per write() batch (no flush)")
    p.add_argument("--verbose", action="store_true",
                   help="Per-frame/per-command logging (slower; for debug)")
    return p


def _print_group_stats(label, integration_us, stats):
    print("%s %d us: written=%d valid=%d rate=%.1f spectra/s "
          "seq_gaps=%d missing=%d bad_crc=%d bad_header=%d garbage=%dB "
          "queue_dropped=%d ramp_errors=%d integration_mismatches=%d%s"
          % (label, integration_us, stats["written_frames"],
             stats["valid_frames"], stats["rate"], stats["seq_gaps"],
             stats["seq_missing_frames"], stats["bad_crc"],
             stats["bad_header"], stats["garbage_bytes"],
             stats["queue_dropped"], stats["ramp_errors"],
             stats["integration_mismatches"],
             (" FATAL: " + stats["fatal"]) if stats["fatal"] else ""))


def main(argv=None):
    args = build_parser().parse_args(argv)
    if serial is None:
        raise SystemExit("PySerial is not installed. Run: "
                         "python3 -m pip install pyserial")
    if args.frames < 1:
        raise SystemExit("--frames must be at least 1")
    if args.timeout <= 0:
        raise SystemExit("--timeout must be greater than zero")

    spec = None
    csv_file = None
    all_ok = True
    try:
        spec = Spectrometer(args.port, args.command_baud,
                            args.spectrum_baud, args.switch_delay,
                            args.buffer_size, verbose=args.verbose)

        if args.action == "stop":
            spec.send_command(COMMAND_RUN_CONTROL, 0)
            print("Stop command sent")
            return 0

        if args.action == "test":
            spec.send_command(COMMAND_TEST_MODE, args.mode)
            print("Test-mode command sent: mode %d" % args.mode)
            return 0

        if args.action == "start":
            spec.send_command(COMMAND_SET_INTEGRATION_US,
                              args.integration_us)
            spec.send_command(COMMAND_RUN_CONTROL, 1)
            print("Continuous acquisition started at %d us"
                  % args.integration_us)
            return 0

        if args.csv:
            csv_file = open_csv(args.csv)

        if args.action == "single":
            groups = [(args.integration_us, 1)]
        elif args.action == "acquire":
            groups = [(args.integration_us, args.frames)]
        else:  # sweep
            times = args.integration_times or DEFAULT_INTEGRATION_TIMES
            groups = [(us, args.frames) for us in times]

        for integration_us, count in groups:
            ok, stats = spec.acquire_group(
                integration_us, count, csv_file,
                expect_ramp=args.expect_ramp,
                timeout=args.timeout,
                queue_frames=args.queue_frames,
                csv_flush_frames=args.csv_flush_frames,
            )
            _print_group_stats("acquire", integration_us, stats)
            all_ok = all_ok and ok
            if not ok:
                all_ok = False

        if args.csv:
            print("CSV appended to: %s" % os.path.abspath(args.csv))
        print("RESULT: %s" % ("PASSED" if all_ok else "FAILED"))
        return 0 if all_ok else 1

    except serial.SerialException as exc:
        print("Serial-port error: %s" % exc, file=sys.stderr)
        return 1
    except (TimeoutError, ValueError, OSError) as exc:
        print("Error: %s" % exc, file=sys.stderr)
        return 1
    finally:
        if csv_file is not None:
            try:
                csv_file.flush()
                csv_file.close()
            except OSError:
                pass
        if spec is not None:
            try:
                spec.port.close()
            except Exception:
                pass


if __name__ == "__main__":
    sys.exit(main())
