# Spectrometer_1Mcmd_6Mtx_900sps — Build Report

Asymmetric-serial Artix-7 spectrometer firmware, **900 spectra/s ping-pong version**:
**1 Mbaud host→FPGA commands / 6 Mbaud FPGA→host spectra**, Digilent Cmod A7-35T
(`XC7A35T-1CPG236C`), 288 pixels, 600-byte Version-2 frames.

Derived from the verified stable baseline in `Spectrometer_1Mcmd_6Mtx_150sps`
(byte-identical sources except where listed below). The original supplied
project (`Spectrometer 10Mbaud Fix 061226`) was not modified.

Project root:

```text
C:\Users\Karthi\Vivado FPGA Projects\Spectrometer_1Mcmd_6Mtx_900sps\
```

## 1. Summary

| Item | Value |
|---|---|
| Board clock in | 12 MHz (`GCLK`, L17) |
| System clock | 10 MHz (Clocking Wizard `clk_out1`) |
| Fast clock | 60 MHz (Clocking Wizard `clk_out2`) |
| Detector clock | 5 MHz (returned clock on `GPIO36`) |
| Command link (RX_USB, J17) | **1,000,000 baud**, `COMMAND_CLKS_PER_BIT = 60` @ 60 MHz |
| Spectrum link (TX_USB, J18) | **6,000,000 baud**, `FAST_CLKS_PER_BIT = 10` @ 60 MHz |
| Scheduler | **900 spectra/s**, `TARGET_FRAME_PERIOD_CYCLES = 11,111` @ 10 MHz (≈1.111 ms) |
| Buffering | **Ping-pong**: two spectrum RAMs; capture fills one while the other transmits |
| Pixels / frame | 288 pixels, 600 bytes, protocol v2, FEC none, CRC-16/CCITT-FALSE |
| Integration | min 10 µs, default 200 µs, max 20,000,000 µs; 5 counts/µs |

Why ping-pong is required for 900/s at 6 Mbaud: a frame occupies the
transmitter for 1.000 ms (600 bytes × 10 bits) and a capture takes
≈0.276 ms at 200 µs integration (200 µs integrate + 76 µs readout).
Sequential capture-then-transmit ceilings at ≈780 spectra/s; overlapping
capture with transmission makes the 1.111 ms period sustainable at normal
integration times (capture must still fit the period: integration ≲1.0 ms
sustains the full 900/s; longer integrations gracefully reduce the rate).

Measured in simulation (co-simulation log timestamps): steady-state
inter-frame interval **1.1111 ms = 900.0 spectra/s**, frames alternating
between the two RAMs, sequence 0→24 continuous.

## 2. Changes versus the 150 spectra/s baseline

Complete final files are in this project tree (`src\`, `sim\`, `host\`,
`constrs\`, `ip\`).

| File | Change |
|---|---|
| `src\00_hardware_config.vhd` | `TARGET_SPECTRA_PER_SECOND` 150 → **900** (`TARGET_FRAME_PERIOD_CYCLES = 11111`). |
| `src\11_spectrometer_top.vhd` | Ping-pong implementation (below). |
| `ip\blk_mem_gen_1\blk_mem_gen_1.xci` | **New.** Second spectrum RAM, identical configuration to `blk_mem_gen_0` (copy with instance renamed `blk_mem_gen_1`). |
| `sim\tb_python_cosim.vhd` | Period assert 11,111; phase-2 handles the one mode-1 drain frame that legitimately completes after “stop” at 900/s (next capture already in flight into the other buffer); `FRAMES_VARYING=5` receptions = 1 drain + 4 true varying frames. |
| `host\spectrometer_host.py` | Diag expectations updated 150 → 900 spectra/s. |
| `host\Spectrometer_handler_1.py` | Version name in docstring updated. |
| `build_1m6m.tcl` | Project name `Spectrometer_1Mcmd_6Mtx_900sps`; adds/generates `blk_mem_gen_1`; build record updated (900/s, 11,111 cycles). |
| `regression_sim_1m6m.tcl` | Project name/rates; IP list includes `blk_mem_gen_1`; co-simulation bounded run 80 ms. |

All other sources are byte-identical to the 150 spectra/s baseline
(including `09_detector_capture.vhd` and `10_frame_transmitter.vhd` —
ping-pong is implemented entirely in the top level).

### Ping-pong design (`11_spectrometer_top.vhd`)

- `U_SPECTRUM_RAM_0/1`: two `blk_mem_gen` (512×16, true dual port).
  Write enables demuxed by the capture-buffer select; read data muxed by
  the transmit-buffer select synchronized into the 60 MHz domain.
- Buffer manager in the acquisition scheduler (10 MHz), using next-state
  variables: per-buffer `buf_ready` / `buf_tx_active` flags.
  - `capture_done` → publish buffer, snapshot its metadata
    (`buf_integration_counts[sel]`, `buf_command_counts[sel]`), advance
    `capture_sel`.
  - Frame-transmitter `done_pulse` → fast-domain toggle → sys-domain
    synchronized event → release buffer.
  - TX start when no buffer is active, `frame_busy_sys = 0`, and a buffer
    is ready: sets active flag and toggles the existing frame-request CDC.
  - Capture start requires `capture_busy = 0`, the capture buffer free
    (not ready, not transmitting), period expired, and the existing
    single-request / rising-edge period-reset guards.
- `capture_sel` is synchronized into the detector (GPIO36) clock domain
  (2-FF, `ASYNC_REG`) before demuxing BRAM write enables. It is
  quasi-static — changes only after a capture completes, ≥1 integration
  time (≥50 detector clocks) before the next write — so the first build’s
  CDC-13 Critical findings on that crossing are structurally eliminated
  (verified in the rerun CDC report: no CDC-13).
- Metadata path is unchanged in spirit: per-buffer sys-domain snapshots,
  muxed by the synchronized TX select (stable during each frame), then
  snapshotted by `frame_transmitter` at frame start as before.
- Unchanged: UARTs and the `frame_tx_ready <= tx_ready and not tx_valid`
  correction, command CDC mailbox, detector capture, frame format/CRC,
  pins/XDC, scheduler latch/reset semantics from the baseline.

## 3. Simulation results — 7 / 7 PASSED

Vivado 2026.1 / XSim via `regression_sim_1m6m.tcl` (exit 0):

| Testbench | Result |
|---|---|
| `tb_uart_loopback` | ✅ PASS at 6 Mbaud and 1 Mbaud |
| `tb_command_decoder` | ✅ PASS |
| `tb_command_controller` | ✅ PASS incl. 8-point integration sweep (exact counts) |
| `tb_command_path_asym` | ✅ PASS (RX → decoder → CDC → controller @ 1 Mbaud) |
| `tb_detector_capture` | ✅ PASS (288 writes) |
| `tb_frame_transmitter` | ✅ PASS (2 frames, CRC each) |
| `tb_python_cosim` | ✅ PASS — **25 complete frames validated at 6 Mbaud**: 20 deterministic-ramp (seq 0–19) at a steady **1.1111 ms** inter-frame interval (**900.0 spectra/s**), 1 mode-1 drain frame (seq 20, capture already in flight at stop), then frame-varying frames alternating pattern bit without mixing (seq 21–24). Every frame: 600 B, sync, version 2, remaining length 596, 288 pixels, integration 1000 counts, sequence +1, CRC valid, pixels ordered. |

`spectra.bin` (first frame) independently re-checked with the Python
handler logic: CRC valid, seq 0, integration 1000, pixel 287 = 287.
XSim blk_mem_gen behavioral collision notes appear (both ports enabled,
read address held between frames) as in the baseline; all frames validate.
Note the first true frame-varying frame may uniformly carry pattern bit 0,
making it pixel-identical to a mode-1 frame; the monitor accounts for this.

## 4. Synthesis and implementation

```powershell
& 'K:\2026.1\Vivado\bin\vivado.bat' -mode batch -source build_1m6m.tcl
```

- Synthesis: `synth_design Complete! (100%)`
- Implementation: `write_bitstream Complete! (100%)`, exit 0
  (final rerun after the CDC-13 structural fix)
- Record: `output\build_info.txt`

## 5. Timing, CDC, DRC

From `output\reports\` (final rerun):

- **Timing:** all constraints met. **WNS 9.549 ns**, TNS 0.000 (0/2147),
  WHS 0.059 ns. Clocks 12 MHz / 10 MHz / 60 MHz / 5 MHz (GPIO36) all
  defined; 0 unconstrained internal endpoints.
- **DRC:** 0 checks found, **0 errors**.
- **CDC:** CDC-3 Info ×3 (ASYNC_REG synchronizers, incl. the new
  capture-select synchronizer); CDC-15 Warning ×13 (pre-existing
  quasi-static `test_mode` crossing, unchanged from baseline).
  **No CDC-13 Critical** after the structural fix. No unsafe
  command-record CDC.
- **Methodology:** TIMING-18 ×12 (no ADC input delays in supplied XDC —
  preserved), XDCC-1/7 (pre-existing identical GCLK override). Nothing new.

Note: the copied XCI files carry the original generation path, so Vivado
reports IP products are generated under the original project’s `.gen`
folder (identical configurations); builds are nevertheless reproducible
from this folder via `build_1m6m.tcl`.

## 6. Bitstreams

| File | Size | SHA-256 |
|---|---:|---|
| `output\Spectrometer_1Mcmd_6Mtx_900sps.bit` | 2,192,219 | `e1a877d4824719ce3a65b06139e3246f2d7c5471d66ab73f9e0017f897c2a9e4` |
| `output\Spectrometer_1Mcmd_6Mtx_900sps.bin` | 2,192,012 | `650ea33a077cacbe5f22361041b759f7d9304ed02c81186dcc3e8acc721e43bc` |

## 7. Hardware test commands (user to run)

```bash
openFPGALoader -b cmoda7_35t Spectrometer_1Mcmd_6Mtx_900sps.bin
python3 Spectrometer_handler_1.py /dev/cu.usbserial-210328BB24E91 test --mode 1 --command-baud 1000000
python3 Spectrometer_handler_1.py /dev/cu.usbserial-210328BB24E91 acquire \
  --integration-us 200 --frames 5000 --command-baud 1000000 \
  --spectrum-baud 6000000 --expect-ramp --timeout 5
python3 Spectrometer_handler_1.py /dev/cu.usbserial-210328BB24E91 sweep \
  --integration-times 25 50 72 125 170 250 375 500 --frames 100 \
  --command-baud 1000000 --spectrum-baud 6000000 --timeout 5 --csv integration_sweep.csv
```

Expected on hardware if the bridge sustains it: ≈900 spectra/s at
integration ≤ ~1 ms (540 kB/s — 90% of the 6 Mbaud line capacity, so host
read throughput and adapter buffering matter; the handler checks sequence
continuity between received frames). At integration ≳1.03 ms the rate
falls below 900/s by design (capture-bound). The first frame(s) during the
host baud switch may be missed (1.111 ms period vs. switch latency);
continuous-mode sync search recovers, with a possible initial sequence
offset — not a gap between received frames.

## 8. Limitations / unverified

1. **Hardware not tested with this build.** 900 spectra/s is demonstrated in
   simulation (timestamps above); sustained 540 kB/s through the USB-UART
   bridge and host driver must be confirmed on the board (scope J18 +
   handler output). If the bridge drops bytes at 90% line utilization,
   expect CRC/sequence errors in the handler report — the FPGA side has
   ~11% margin (1.000 ms TX in a 1.111 ms period).
2. Detector behaviour at the resulting cadence (integration + readout every
   1.111 ms) is the detector’s existing operating mode; no detector timing
   was changed.
3. `test_mode` CDC-15 and missing ADC input delays: preserved from baseline.
4. No git revision (supplied project not a git repo); provenance by hashes below.

## 9. Key hashes (SHA-256)

```text
src\00_hardware_config.vhd        1e4603d6c4c9d6da931bbd758d833d1ffa66392dc9284f5caf8019eef05639da
src\11_spectrometer_top.vhd       e06ffa146d68fa26b1185cbdf1f53c5f6b22d64c35689e8cd8c7f2ef3d2c6fda
(all other src\*.vhd identical to the 150 spectra/s baseline — see its BUILD_REPORT.md)
output\Spectrometer_1Mcmd_6Mtx_900sps.bit   e1a877d4824719ce3a65b06139e3246f2d7c5471d66ab73f9e0017f897c2a9e4
output\Spectrometer_1Mcmd_6Mtx_900sps.bin   650ea33a077cacbe5f22361041b759f7d9304ed02c81186dcc3e8acc721e43bc
```
