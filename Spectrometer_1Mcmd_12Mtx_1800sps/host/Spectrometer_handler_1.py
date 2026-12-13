#!/usr/bin/env python3
"""Spectrometer_handler_1.py -- host handler for the
Spectrometer_1Mcmd_12Mtx_1800sps firmware (Digilent Cmod A7-35T).

Asymmetric serial link (same open handle, baud switched in place):
    host -> FPGA commands : 1,000,000 baud, 8-N-1
    FPGA -> host spectra  : 6,000,000 baud, 8-N-1, 600-byte frames

Frame format (protocol version 2):
    0-3 sync A5 5A C3 3C | 4 version=2 | 5 status/FEC (0=none)
    6-7 remaining length 596 | 8-11 sequence | 12-15 integration count
    16-19 accepted-command count | 20-21 pixel count 288
    22-597 288 big-endian 16-bit pixels | 598-599 CRC-16/CCITT-FALSE

Sequence per acquisition:
    open at 1 Mbaud -> send 0x5000/0x1000/0x4000 -> flush -> switch the
    SAME handle to 12 Mbaud -> receive frames -> switch back to 1 Mbaud
    -> send 0x4000 stop.  The port is not closed/reopened between command
    transmission and frame reception (reopen only as an explicit fallback
    if the in-place baud change is rejected by the driver).

Usage:
    python Spectrometer_handler_1.py <port> test \
        --mode 1 --command-baud 1000000

    python Spectrometer_handler_1.py <port> acquire \
        --integration-us 200 --frames 1000 \
        --command-baud 1000000 --spectrum-baud 12000000 \
        --expect-ramp --timeout 5

    python Spectrometer_handler_1.py <port> sweep \
        --integration-times 25 50 72 125 170 250 375 500 \
        --frames 100 --command-baud 1000000 --spectrum-baud 12000000 \
        --timeout 5 --csv integration_sweep.csv

Requires: pip install pyserial
"""
import argparse
import csv
import sys
import time

try:
    import serial
except ImportError:
    print("ERROR: pyserial is required:  pip install pyserial", file=sys.stderr)
    sys.exit(2)

SYNC = b"\xa5\x5a\xc3\x3c"
FRAME_LEN = 600
PIXELS = 288
COUNTS_PER_US = 5  # 5 MHz detector clock

DEFAULT_COMMAND_BAUD = 1_000_000
DEFAULT_SPECTRUM_BAUD = 12_000_000


def crc16_ccitt_false(data: bytes, crc: int = 0xFFFF) -> int:
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


def cmd_packet(cmd_id: int, data: int = 0) -> bytes:
    return bytes([0xEF, 0x00, (cmd_id >> 8) & 0xFF, cmd_id & 0xFF,
                  (data >> 24) & 0xFF, (data >> 16) & 0xFF,
                  (data >> 8) & 0xFF, data & 0xFF])


class FrameStream:
    """Searches a byte stream for A5 5A C3 3C and validates 600-byte frames."""

    def __init__(self, ser, baud):
        self.ser = ser
        self.baud = baud
        self.buf = bytearray()

    def next_frame(self, timeout_s):
        deadline = time.monotonic() + timeout_s
        while True:
            idx = self.buf.find(SYNC)
            if idx < 0:
                if len(self.buf) > 3:
                    del self.buf[:-3]
            elif len(self.buf) - idx >= FRAME_LEN:
                frame = bytes(self.buf[idx:idx + FRAME_LEN])
                del self.buf[:idx + FRAME_LEN]
                if self._validate(frame):
                    return frame
                print("WARN: frame failed validation; resyncing", file=sys.stderr)
                continue
            remain = deadline - time.monotonic()
            if remain <= 0:
                raise TimeoutError("no valid frame within %.3f s" % timeout_s)
            chunk = self.ser.read(min(65536, max(1, int(self.baud / 8 * remain))))
            if chunk:
                self.buf.extend(chunk)
            elif self.ser.in_waiting:
                continue

    @staticmethod
    def _validate(frame: bytes) -> bool:
        if frame[4] != 0x02:
            print("WARN: protocol version %02X != 02" % frame[4], file=sys.stderr)
            return False
        if int.from_bytes(frame[6:8], "big") != FRAME_LEN - 4:
            return False
        if int.from_bytes(frame[20:22], "big") != PIXELS:
            return False
        if crc16_ccitt_false(frame[4:598]) != int.from_bytes(frame[598:600], "big"):
            return False
        return True


def parse_frame(frame: bytes):
    return {
        "seq": int.from_bytes(frame[8:12], "big"),
        "integration_counts": int.from_bytes(frame[12:16], "big"),
        "command_count": int.from_bytes(frame[16:20], "big"),
        "pixels": [int.from_bytes(frame[22 + 2 * p:24 + 2 * p], "big")
                   for p in range(PIXELS)],
    }


class Spectrometer:
    def __init__(self, port, cmd_baud=DEFAULT_COMMAND_BAUD,
                 spec_baud=DEFAULT_SPECTRUM_BAUD):
        self.port = port
        self.cmd_baud = int(cmd_baud)
        self.spec_baud = int(spec_baud)
        self.ser = serial.Serial(port=port, baudrate=self.cmd_baud, timeout=0.05)
        self.stream = None
        time.sleep(0.05)
        self.ser.reset_input_buffer()
        self.ser.reset_output_buffer()

    def send_command(self, cmd_id, data=0):
        self.ser.write(cmd_packet(cmd_id, data))

    def _set_baud_in_place(self, baud) -> bool:
        try:
            self.ser.baudrate = baud
            return True
        except (OSError, serial.SerialException, ValueError) as exc:
            print("WARN: in-place baud change to %d failed (%s); reopening "
                  "(explicit fallback)" % (baud, exc), file=sys.stderr)
            return False

    def switch_to_spectrum(self):
        self.ser.flush()
        time.sleep(0.002)  # let the last command packet shift out at 1 Mbaud
        if not self._set_baud_in_place(self.spec_baud):
            port = self.ser.port
            self.ser.close()
            self.ser = serial.Serial(port=port, baudrate=self.spec_baud, timeout=0.05)
        self.stream = FrameStream(self.ser, self.spec_baud)

    def switch_to_command(self):
        if not self._set_baud_in_place(self.cmd_baud):
            port = self.ser.port
            self.ser.close()
            self.ser = serial.Serial(port=port, baudrate=self.cmd_baud, timeout=0.05)
        self.ser.reset_input_buffer()

    def stop_acquisition(self):
        """Return to 1 Mbaud and send stop; keep the port open (sweep reuse)."""
        self.switch_to_command()
        self.send_command(0x4000, 0)
        self.ser.flush()
        time.sleep(0.002)

    def close_port(self):
        try:
            self.ser.flush()
        finally:
            self.ser.close()

    def stop_and_close(self):
        try:
            self.stop_acquisition()
        finally:
            self.close_port()

    def collect(self, n_frames, timeout_s, expect_ramp=False,
                expected_counts=None, label=""):
        """Collect n validated frames; check sequence, ramp, integration."""
        seqs = []
        rows = []
        ramp_errors = 0
        integ_errors = 0
        t0 = time.monotonic()
        try:
            for i in range(n_frames):
                frame = self.stream.next_frame(timeout_s)
                info = parse_frame(frame)
                seqs.append(info["seq"])
                if expected_counts is not None and \
                        info["integration_counts"] != expected_counts:
                    integ_errors += 1
                if expect_ramp:
                    ramp_errors += sum(
                        1 for p, v in enumerate(info["pixels"]) if v != p)
                rows.append(info)
                if (i + 1) % 100 == 0:
                    rate = (i + 1) / (time.monotonic() - t0)
                    print("  %s%d/%d frames (%.1f spectra/s)"
                          % (label, i + 1, n_frames, rate))
        finally:
            elapsed = time.monotonic() - t0
            # Stop acquisition but keep the handle open: sweep reuses it
            # for the next integration-time group on the same connection.
            self.stop_acquisition()

        gaps = [b - a for a, b in zip(seqs, seqs[1:])]
        bad_gaps = [g for g in gaps if g != 1]
        rate = len(rows) / elapsed if elapsed > 0 else 0.0
        print("%scollected %d frames in %.2f s (%.1f spectra/s)"
              % (label, len(rows), elapsed, rate))
        print("%ssequence range %d..%d, gaps != 1: %d, ramp errors: %d, "
              "integration mismatches: %d"
              % (label, min(seqs) if seqs else -1, max(seqs) if seqs else -1,
                 len(bad_gaps), ramp_errors, integ_errors))
        ok = (len(rows) == n_frames and not bad_gaps and ramp_errors == 0
              and integ_errors == 0)
        return ok, rows


def cmd_test(spec: Spectrometer, mode: int, integration_us: int, timeout_s: float):
    spec.send_command(0x5000, mode)
    spec.send_command(0x1000, integration_us)
    spec.send_command(0x4000, 1)
    spec.switch_to_spectrum()
    ok, rows = spec.collect(1, timeout_s, expect_ramp=(mode == 1),
                            expected_counts=integration_us * COUNTS_PER_US,
                            label="test: ")
    if rows:
        info = rows[0]
        print("test frame: seq=%d integration=%d counts first pixels=%s"
              % (info["seq"], info["integration_counts"], info["pixels"][:4]))
    print("test %s" % ("PASSED" if ok else "FAILED"))
    return ok


def cmd_acquire(spec, integration_us, frames, expect_ramp, timeout_s):
    spec.send_command(0x5000, 1 if expect_ramp else 0)
    spec.send_command(0x1000, integration_us)
    spec.send_command(0x4000, 1)
    spec.switch_to_spectrum()
    ok, _ = spec.collect(frames, timeout_s, expect_ramp=expect_ramp,
                         expected_counts=integration_us * COUNTS_PER_US,
                         label="acquire: ")
    print("acquire %s" % ("PASSED" if ok else "FAILED"))
    return ok


def cmd_sweep(spec, integration_times, frames, timeout_s, csv_path):
    all_ok = True
    rows_out = []
    for us in integration_times:
        expected = us * COUNTS_PER_US
        print("sweep: integration %d us (expect %d counts), %d frames"
              % (us, expected, frames))
        spec.send_command(0x5000, 1)
        spec.send_command(0x1000, us)
        spec.send_command(0x4000, 1)
        spec.switch_to_spectrum()
        ok, rows = spec.collect(frames, timeout_s, expect_ramp=True,
                                expected_counts=expected,
                                label="  [%dus] " % us)
        all_ok = all_ok and ok
        for info in rows:
            rows_out.append([us, info["integration_counts"], info["seq"]]
                            + info["pixels"])
    if csv_path and rows_out:
        with open(csv_path, "w", newline="") as f:
            w = csv.writer(f)
            w.writerow(["integration_us", "integration_counts", "seq"]
                       + ["pixel%d" % p for p in range(PIXELS)])
            w.writerows(rows_out)
        print("sweep: wrote %s (%d frames)" % (csv_path, len(rows_out)))
    print("sweep %s: %d integration times x %d frames = %d spectra"
          % ("PASSED" if all_ok else "FAILED",
             len(integration_times), frames, len(rows_out)))
    return all_ok


def main():
    ap = argparse.ArgumentParser(
        description="Spectrometer handler (1 Mbaud commands / 12 Mbaud spectra)")
    ap.add_argument("port", help="serial port (e.g. /dev/cu.usbserial-XXXX or COM3)")
    sub = ap.add_subparsers(dest="action", required=True)

    p_test = sub.add_parser("test", help="select mode, capture one frame")
    p_test.add_argument("--mode", type=int, default=1,
                        help="test mode: 0 real ADC, 1 ramp, 2 frame-varying")
    p_test.add_argument("--integration-us", type=int, default=200)
    p_test.add_argument("--command-baud", type=int, default=DEFAULT_COMMAND_BAUD)
    p_test.add_argument("--spectrum-baud", type=int, default=DEFAULT_SPECTRUM_BAUD)
    p_test.add_argument("--timeout", type=float, default=5.0)

    p_acq = sub.add_parser("acquire", help="continuous acquisition")
    p_acq.add_argument("--integration-us", type=int, default=200)
    p_acq.add_argument("--frames", type=int, default=1000)
    p_acq.add_argument("--command-baud", type=int, default=DEFAULT_COMMAND_BAUD)
    p_acq.add_argument("--spectrum-baud", type=int, default=DEFAULT_SPECTRUM_BAUD)
    p_acq.add_argument("--expect-ramp", action="store_true")
    p_acq.add_argument("--timeout", type=float, default=5.0)
    p_acq.add_argument("--csv", default=None)

    p_sweep = sub.add_parser("sweep", help="integration-time sweep")
    p_sweep.add_argument("--integration-times", type=int, nargs="+",
                         required=True)
    p_sweep.add_argument("--frames", type=int, default=100)
    p_sweep.add_argument("--command-baud", type=int, default=DEFAULT_COMMAND_BAUD)
    p_sweep.add_argument("--spectrum-baud", type=int, default=DEFAULT_SPECTRUM_BAUD)
    p_sweep.add_argument("--timeout", type=float, default=5.0)
    p_sweep.add_argument("--csv", default=None)

    args = ap.parse_args()

    try:
        spec = Spectrometer(args.port, cmd_baud=args.command_baud,
                            spec_baud=args.spectrum_baud)
    except serial.SerialException as e:
        print("ERROR: cannot open %s: %s" % (args.port, e), file=sys.stderr)
        sys.exit(1)

    try:
        if args.action == "test":
            ok = cmd_test(spec, args.mode, args.integration_us, args.timeout)
        elif args.action == "acquire":
            ok = cmd_acquire(spec, args.integration_us, args.frames,
                             args.expect_ramp, args.timeout)
            if getattr(args, "csv", None):
                print("note: --csv is accepted for compatibility; "
                      "use the sweep command for per-configuration CSV output")
        else:
            ok = cmd_sweep(spec, args.integration_times, args.frames,
                           args.timeout, args.csv)
        spec.close_port()
    except (TimeoutError, serial.SerialException, OSError) as e:
        print("ERROR: %s" % e, file=sys.stderr)
        try:
            spec.stop_and_close()
        except Exception:
            pass
        sys.exit(1)

    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
