#!/usr/bin/env python3
"""spectrometer_host.py -- host controller for the Artix-7 spectrometer.

Commands (host->FPGA, 1 Mbaud, 8-N-1), 8-byte packets:
    EF 00 CMD_H CMD_L DATA_3 DATA_2 DATA_1 DATA_0
    0x1000  set integration time (data = microseconds). Does NOT start.
    0x4000  data bit0=1 start continuous acquisition; bit0=0 stop.
    0x4001  request exactly one spectrum.
    0x5000  test mode: data bits 1:0 -> 00 real ADC, 01 ramp, 10 frame-varying.

Frames (FPGA->host, 12 Mbaud, 8-N-1), 600 bytes:
    0-3    sync A5 5A C3 3C
    4      protocol version (0x02)
    5      status / FEC mode
    6-7    remaining length (596), big-endian
    8-11   frame sequence number, big-endian
    12-15  integration count, big-endian
    16-19  accepted-command count, big-endian
    20-21  pixel count (288), big-endian
    22-597 288 big-endian 16-bit pixels
    598-599 CRC-16/CCITT-FALSE over bytes 4..597, big-endian

Baud-switch order (required by firmware):
    open @1M -> commands -> flush output -> change baud on the SAME handle
    -> search sync -> validate frames.
Do NOT close/reopen the port and do NOT clear the input buffer after the
switch: either can lose the first frame. `single` uses continuous mode so a
frame missed during the switch is recovered on the next period.

Usage (Linux):
    python spectrometer_host.py diag          --port /dev/ttyUSB0
    python spectrometer_host.py single --ramp  --port /dev/ttyUSB0
    python spectrometer_host.py single        --port /dev/ttyUSB0
    python spectrometer_host.py soak 1000     --port /dev/ttyUSB0 [--csv out.csv]
    python spectrometer_host.py soak 10000    --port /dev/ttyUSB0 [--csv out.csv]

Usage (macOS):
    python spectrometer_host.py diag          --port /dev/cu.usbserial-XXXXXXXX
    python spectrometer_host.py single --ramp  --port /dev/cu.usbserial-XXXXXXXX
    python spectrometer_host.py single        --port /dev/cu.usbserial-XXXXXXXX
    python spectrometer_host.py soak 1000     --port /dev/cu.usbserial-XXXXXXXX [--csv out.csv]
    python spectrometer_host.py soak 10000    --port /dev/cu.usbserial-XXXXXXXX [--csv out.csv]

Usage (Windows):
    python spectrometer_host.py diag          --port COM3
    python spectrometer_host.py single --ramp  --port COM3
    python spectrometer_host.py single        --port COM3
    python spectrometer_host.py soak 1000     --port COM3 [--csv out.csv]
    python spectrometer_host.py soak 10000    --port COM3 [--csv out.csv]

Other-rate example (3 Mbaud debug image; not this firmware):
    python spectrometer_host.py diag --spectrum-baud 3000000 --save-raw raw.bin

Run `diag` first. It captures the raw spectrum stream for two seconds and
reports whether the sync marker decodes, which distinguishes a serial-link
problem from an acquisition problem. Pass `--spectrum-baud <rate>` whenever
the programmed image was built for this firmware version (6,000,000 unless --spectrum-baud overrides).

Finding the serial port on macOS:
    ls /dev/cu.usb*
    # Typical results:
    #   /dev/cu.usbserial-XXXXXXXX  (FTDI FT232R/FT2232H)
    #   /dev/cu.usbmodemXXXXX       (CDC-ACM device)

Finding the serial port on Linux:
    ls /dev/ttyUSB* /dev/ttyACM*

macOS driver note
-----------------
The FPGA baud must match `--spectrum-baud` exactly. pyserial applies a
custom rate on macOS with the IOSSIOSPEED ioctl, but that only means the
request was accepted; it does not prove the adapter's divisor is exact.
If `diag` receives bytes but finds no sync marker, first confirm that the
bitstream was built for the same `SPECTRUM_BAUD` you passed here, then
identify the active driver and verify the rate (see SERIAL_LINK_AUDIT.md).
A scope on J18 is definitive.
"""
import argparse
import sys
import time

try:
    import serial
except ImportError:
    print("ERROR: pyserial is required:  pip install pyserial", file=sys.stderr)
    sys.exit(2)

SYNC = b"\xa5\x5a\xc3\x3c"
FRAME_LEN = 600
CMD_BAUD = 1_000_000
SPEC_BAUD = 12_000_000
SYNC_TIMEOUT_S = 0.25          # first frame expected ~7.7 ms after command
FRAME_TIMEOUT_S = 0.05         # next frame within ~1.11 ms at 900/s; 50 ms margin


# ---------------------------------------------------------------- CRC-16
def crc16_ccitt_false(data: bytes, crc: int = 0xFFFF) -> int:
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


# ---------------------------------------------------------------- port discovery
import glob as _glob


def find_port() -> str:
    """Auto-detect the spectrometer's USB-serial port.

    macOS:   /dev/cu.usbserial-* / /dev/cu.usbmodem*  (avoid /dev/cu.debug-console)
    Linux:   /dev/ttyUSB* / /dev/ttyACM*
    Windows: COM1..COM40
    """
    patterns = []
    system = sys.platform
    if system == "darwin":
        patterns = ["/dev/cu.usbserial-*", "/dev/cu.usbmodem*"]
    elif system.startswith("linux"):
        patterns = ["/dev/ttyUSB*", "/dev/ttyACM*"]
    elif system == "win32":
        patterns = ["COM%d" % i for i in range(1, 41)]

    candidates = []
    for pat in patterns:
        if system == "win32":
            # On Windows, probe each COM port by opening it.
            for name in _glob.glob(pat):
                candidates.append(name)
        else:
            candidates.extend(sorted(_glob.glob(pat)))

    # Filter out Bluetooth / debug console devices on macOS.
    candidates = [c for c in candidates
                  if "debug-console" not in c and "BT" not in c.split("/")[-1]]

    if len(candidates) == 1:
        return candidates[0]
    if not candidates:
        raise SystemExit(
            "ERROR: no USB-serial device found.\n"
            "Connect the board and list ports with:\n"
            "  macOS:  ls /dev/cu.usb*\n"
            "  Linux:  ls /dev/ttyUSB* /dev/ttyACM*\n"
            "Then pass the port explicitly:  --port <device>")
    raise SystemExit(
        "ERROR: multiple USB-serial devices found: %s\n"
        "Specify one explicitly with --port" % ", ".join(candidates))


# ---------------------------------------------------------------- commands
def cmd_packet(cmd_id: int, data: int = 0) -> bytes:
    return bytes([0xEF, 0x00, (cmd_id >> 8) & 0xFF, cmd_id & 0xFF,
                  (data >> 24) & 0xFF, (data >> 16) & 0xFF,
                  (data >> 8) & 0xFF, data & 0xFF])


# ---------------------------------------------------------------- framing
class FrameStream:
    """Searches a byte stream for A5 5A C3 3C and validates 600-byte frames."""

    def __init__(self, ser, baud):
        self.ser = ser
        self.baud = baud
        self.buf = bytearray()

    def next_frame(self, timeout_s):
        """Return validated 600-byte frame, or raise TimeoutError."""
        deadline = time.monotonic() + timeout_s
        while True:
            # 1) find sync in buffer
            idx = self.buf.find(SYNC)
            if idx < 0:
                # discard everything except the last 3 bytes (partial sync)
                if len(self.buf) > 3:
                    del self.buf[:-3]
            elif len(self.buf) - idx >= FRAME_LEN:
                frame = bytes(self.buf[idx:idx + FRAME_LEN])
                del self.buf[:idx + FRAME_LEN]
                if self._validate(frame):
                    return frame
                # invalid frame: resync and keep reading
                print("WARN: frame failed validation; resyncing", file=sys.stderr)
            else:
                break
            # 2) read more data
            remain = deadline - time.monotonic()
            if remain <= 0:
                raise TimeoutError("no valid frame within %.3f s" % timeout_s)
            chunk = self.ser.read(min(4096, max(1, int(self.baud / 8 * remain))))
            if chunk:
                self.buf.extend(chunk)
            elif self.ser.in_waiting:
                continue
            # read() may return b'' on timeout; loop re-checks deadline

    @staticmethod
    def _validate(frame: bytes) -> bool:
        if frame[4] != 0x02:
            print("WARN: protocol version %02X != 02" % frame[4], file=sys.stderr)
            return False
        if int.from_bytes(frame[6:8], "big") != FRAME_LEN - 4:
            return False
        if int.from_bytes(frame[20:22], "big") != 288:
            return False
        payload = frame[4:598]
        if crc16_ccitt_false(payload) != int.from_bytes(frame[598:600], "big"):
            return False
        return True


# ---------------------------------------------------------------- session
class Spectrometer:
    def __init__(self, port: str, cmd_baud=CMD_BAUD, spec_baud=SPEC_BAUD,
                 log=print):
        self.log = log
        self.cmd_baud = int(cmd_baud)
        self.spec_baud = int(spec_baud)
        self.ser = serial.Serial(port=port, baudrate=self.cmd_baud,
                                 timeout=0.05)
        time.sleep(0.05)
        self.ser.reset_input_buffer()
        self.ser.reset_output_buffer()

    # -- low level ---------------------------------------------------------
    def send_command(self, cmd_id: int, data: int = 0):
        self.ser.write(cmd_packet(cmd_id, data))

    def drain_and_close(self):
        """Let queued command bytes physically leave before closing.

        Closing a USB-serial port right after write() can truncate the
        adapter's FIFO. 8 bytes at 1 Mbaud take 80 us; 2 ms also covers
        adapter latency.
        """
        try:
            self.ser.flush()
            time.sleep(0.002)
        finally:
            self.ser.close()

    def _set_baud_in_place(self, baud) -> bool:
        """Change the baud rate on the open handle.

        Closing a USB-serial port can make the operating system purge the
        adapter's transmit FIFO. That would truncate the last command packet
        (the 0x4001 single-frame trigger or the 0x4000 start), so a close is
        only used as a fallback. pyserial applies custom rates on macOS with
        the IOSSIOSPEED ioctl; if the driver rejects it, this returns False.
        """
        try:
            self.ser.baudrate = baud
            return True
        except (OSError, serial.SerialException, ValueError) as exc:
            print("WARN: in-place baud change to %d failed (%s); reopening"
                  % (baud, exc), file=sys.stderr)
            return False

    def switch_to_spectrum(self):
        """Move to the spectrum baud without losing the trigger command.

        Order matters:
          1. flush() waits until the OS has handed every command byte to the
             adapter (tcdrain).
          2. A 2 ms pause lets the last command packet physically shift out
             before the adapter's divisor changes (24 bytes = 240 us at
             1 Mbaud, plus USB scheduling margin).
          3. The baud rate is changed on the SAME handle when possible, so
             the FIFO and the command bytes are untouched.
          4. The input buffer is NOT cleared. The first frame may already be
             in flight; the parser searches for the next sync marker.
        """
        self.ser.flush()
        time.sleep(0.002)

        if not self._set_baud_in_place(self.spec_baud):
            port = self.ser.port
            self.ser.close()
            self.ser = serial.Serial(port=port, baudrate=self.spec_baud,
                                     timeout=0.05)

        self.stream = FrameStream(self.ser, self.spec_baud)

    def switch_to_command(self):
        """Return to the command baud for the stop command."""
        if not self._set_baud_in_place(self.cmd_baud):
            port = self.ser.port
            self.ser.close()
            self.ser = serial.Serial(port=port, baudrate=self.cmd_baud,
                                     timeout=0.05)
        self.ser.reset_input_buffer()

    # -- high level --------------------------------------------------------
    def single_spectrum(self, test_mode: int):
        """Continuous mode, capture exactly one frame, then stop.

        0x4001 (single frame) is intentionally not used here. If the only
        frame is missed while the host changes baud, the run times out with
        no way to recover. Continuous mode keeps producing frames until one
        is captured, then the stop command is sent.
        """
        self.send_command(0x5000, test_mode)
        self.send_command(0x1000, 200)          # integration time only
        self.send_command(0x4000, 1)            # start continuous
        self.switch_to_spectrum()
        t0 = time.monotonic()
        try:
            frame = self.stream.next_frame(SYNC_TIMEOUT_S)
        finally:
            self.switch_to_command()
            self.send_command(0x4000, 0)
            self.drain_and_close()
        dt = time.monotonic() - t0
        seq = int.from_bytes(frame[8:12], "big")
        self.log("frame seq=%d received %.1f ms after baud switch"
                 % (seq, dt * 1000))
        return frame

    def run_continuous(self, count: int, csv_path=None):
        """0x5000 ramp -> 0x1000 -> 0x4000 start; collect `count` frames; stop."""
        self.send_command(0x5000, 1)            # ramp pattern (deterministic)
        self.send_command(0x1000, 200)
        self.send_command(0x4000, 1)            # start continuous acquisition
        self.switch_to_spectrum()

        rows = []
        seqs = []
        t_start = time.monotonic()
        try:
            for i in range(count):
                frame = self.stream.next_frame(SYNC_TIMEOUT_S if i == 0 else FRAME_TIMEOUT_S)
                seq = int.from_bytes(frame[8:12], "big")
                pix = [int.from_bytes(frame[22 + 2 * p:24 + 2 * p], "big")
                       for p in range(288)]
                seqs.append(seq)
                rows.append([i, seq] + pix)
                if (i + 1) % 100 == 0:
                    rate = (i + 1) / (time.monotonic() - t_start)
                    self.log("  %d/%d frames (%.1f spectra/s)" % (i + 1, count, rate))
        finally:
            # Always stop, even on timeout: back to 1 Mbaud and send stop.
            self.switch_to_command()
            self.send_command(0x4000, 0)
            self.drain_and_close()

        elapsed = time.monotonic() - t_start
        gaps = [b - a for a, b in zip(seqs, seqs[1:]) if a != 0]
        bad_gaps = [g for g in gaps if g != 1]
        self.log("collected %d frames in %.2f s (%.1f spectra/s)" %
                 (len(rows), elapsed, len(rows) / elapsed))
        self.log("sequence range: %d..%d, gaps != 1: %d" %
                 (min(seqs), max(seqs), len(bad_gaps)))

        if csv_path and rows:
            import csv
            with open(csv_path, "w", newline="") as f:
                w = csv.writer(f)
                w.writerow(["frame_index", "seq"] + ["pixel%d" % p for p in range(288)])
                w.writerows(rows)
            self.log("wrote %s" % csv_path)

        ok = (len(rows) == count) and not bad_gaps
        self.log("soak %s" % ("PASSED" if ok else "FAILED"))
        return ok, rows

    # -- link diagnostics --------------------------------------------------
    def diagnose(self, seconds=2.0, save_raw=None):
        """Capture the raw spectrum stream and report link quality.

        Runs continuous ramp mode so frames keep arriving even if the first
        one is missed during the baud switch. Does NOT close/reopen the port
        and does NOT clear the input buffer after switching to the spectrum
        baud. Reports raw bytes, sync markers, chunk timing and byte
        statistics so a baud mismatch can be distinguished from a frame or
        acquisition problem.
        """
        self.send_command(0x5000, 1)            # ramp pattern
        self.send_command(0x1000, 200)
        self.send_command(0x4000, 1)            # continuous, self-healing
        self.switch_to_spectrum()

        print("configured spectrum baud: %d (pyserial readback: %d)"
              % (self.spec_baud, self.ser.baudrate))
        print("capture window          : %.2f s" % seconds)

        data = bytearray()
        chunks = []
        t_start = time.monotonic()
        t_end = t_start + seconds
        try:
            while time.monotonic() < t_end:
                chunk = self.ser.read(4096)
                now = time.monotonic()
                if chunk:
                    chunks.append((now - t_start, len(chunk)))
                    data.extend(chunk)
        finally:
            # Stop acquisition and close the link.
            self.switch_to_command()
            self.send_command(0x4000, 0)
            self.drain_and_close()

        if save_raw:
            with open(save_raw, "wb") as fh:
                fh.write(data)
            print("raw bytes written to    : %s" % save_raw)

        total = len(data)
        capacity = self.spec_baud / 10.0        # 8-N-1: 10 bits per byte
        expected_rate = 1800 * FRAME_LEN         # 1800 spectra/s x 600 bytes
        expected_total = expected_rate * seconds

        print("\n--- SERIAL LINK DIAGNOSTIC ---")
        print("bytes received          : %d" % total)
        print("line capacity           : %.0f B/s" % capacity)
        print("expected at 1800 spectra/s: %d B/s (%d bytes in %.1f s)"
              % (expected_rate, int(expected_total), seconds))
        print("data chunks             : %d" % len(chunks))
        if chunks:
            first = ", ".join("%.1fms/%dB" % (t * 1000, n)
                              for t, n in chunks[:10])
            print("first chunks            : %s" % first)
            gaps = [b[0] - a[0] for a, b in zip(chunks, chunks[1:])]
            if gaps:
                over = sum(1 for g in gaps if g > 0.050)
                print("largest chunk gap       : %.1f ms; gaps > 50 ms: %d"
                      % (max(gaps) * 1000, over))
            sizes = [n for _, n in chunks]
            print("chunk size min/mean/max : %d / %.0f / %d bytes"
                  % (min(sizes), sum(sizes) / len(sizes), max(sizes)))

        if total == 0:
            print("RESULT: nothing received.")
            print("  * Is the FPGA programmed with the current bitstream?")
            print("  * Does its SPECTRUM_BAUD match %d?" % self.spec_baud)
            print("  * Is the correct serial port selected?")
            print("  * Scope J18 (FPGA TX): idle high, 3.3 V logic.")
            return False

        sync_count = 0
        pos = 0
        while True:
            i = data.find(SYNC, pos)
            if i < 0:
                break
            sync_count += 1
            pos = i + 1

        valid = 0
        pos = 0
        while True:
            i = data.find(SYNC, pos)
            if i < 0:
                break
            if i + FRAME_LEN <= total and \
                    FrameStream._validate(bytes(data[i:i + FRAME_LEN])):
                valid += 1
            pos = i + 1

        print("sync markers found      : %d" % sync_count)
        print("fully valid frames      : %d" % valid)

        preview = " ".join("%02X" % b for b in data[:128])
        print("first 128 bytes         : %s" % preview)

        counts = {}
        for b in data:
            counts[b] = counts.get(b, 0) + 1
        common = sorted(counts.items(), key=lambda kv: -kv[1])[:10]
        print("distinct byte values    : %d" % len(counts))
        print("most common bytes       : %s" %
              ", ".join("%02X x%d" % (b, n) for b, n in common))

        longest = 1
        run = 1
        for i in range(1, total):
            if data[i] == data[i - 1]:
                run += 1
                if run > longest:
                    longest = run
            else:
                run = 1
        print("longest repeated run    : %d bytes" % longest)

        rate = total / seconds
        ok = valid > 0
        if ok:
            print("RESULT: link carries valid frames (%.1f frames/s seen)."
                  % (valid / seconds))
            if rate < expected_rate * 0.5:
                print("WARNING: byte rate is far below the 1800 spectra/s target.")
                print("  The UART is decoding, so investigate acquisition")
                print("  continuity (detector clock/capture), USB buffering,")
                print("  or the host read loop - not the sync generator.")
        elif sync_count > 0:
            print("RESULT: sync bytes seen but frames fail validation.")
            print("  The sync byte decodes, so the baud rate is close.")
            print("  Check pixel/RAM data and CRC coverage, not the UART.")
        else:
            print("RESULT: data flows but no A5 5A C3 3C marker decodes.")
            print("  Match --spectrum-baud to the SPECTRUM_BAUD used to")
            print("  build the programmed image. A debug build at another")
            print("  rate produces exactly this signature.")
            print("  Also verify with a scope on J18: bit width = 10/baud.")
        return ok


# ---------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser(description="Artix-7 spectrometer host")
    sub = ap.add_subparsers(dest="mode", required=True)

    p_single = sub.add_parser("single", help="capture one spectrum")
    p_single.add_argument("--ramp", action="store_true", help="ramp test pattern")

    p_soak = sub.add_parser("soak", help="continuous acquisition run")
    p_soak.add_argument("frames", type=int, choices=[1000, 10000])

    p_diag = sub.add_parser("diag", help="capture the raw spectrum stream")
    p_diag.add_argument("--seconds", type=float, default=2.0)
    p_diag.add_argument("--save-raw", default=None,
                        help="write the captured bytes to this file")

    for p in (p_single, p_soak, p_diag):
        p.add_argument("--port", default=None,
                       help="serial port (default: auto-detect)")
        p.add_argument("--csv", default=None)
        p.add_argument("--command-baud", type=int, default=CMD_BAUD,
                       help="command baud (default: %d)" % CMD_BAUD)
        p.add_argument("--spectrum-baud", type=int, default=SPEC_BAUD,
                       help="FPGA spectrum baud; must match the bitstream "
                            "(default: %d)" % SPEC_BAUD)

    args = ap.parse_args()

    port = args.port if args.port else find_port()
    print("Using serial port: %s" % port)

    try:
        spec = Spectrometer(port, cmd_baud=args.command_baud,
                            spec_baud=args.spectrum_baud)
    except serial.SerialException as e:
        print("ERROR: cannot open %s: %s" % (port, e), file=sys.stderr)
        sys.exit(1)

    try:
        if args.mode == "single":
            frame = spec.single_spectrum(1 if args.ramp else 0)
            seq = int.from_bytes(frame[8:12], "big")
            integ = int.from_bytes(frame[12:16], "big")
            print("SINGLE PASSED: seq=%d integration=%d counts "
                  "(200 us = 1000 counts)" % (seq, integ))
            print("first pixels:",
                  [int.from_bytes(frame[22 + 2 * p:24 + 2 * p], "big")
                   for p in range(4)])
        elif args.mode == "diag":
            ok = spec.diagnose(args.seconds, args.save_raw)
            sys.exit(0 if ok else 1)
        else:
            ok, _ = spec.run_continuous(args.frames, args.csv)
            sys.exit(0 if ok else 1)
    except (TimeoutError, serial.SerialException, OSError) as e:
        print("ERROR: %s" % e, file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()