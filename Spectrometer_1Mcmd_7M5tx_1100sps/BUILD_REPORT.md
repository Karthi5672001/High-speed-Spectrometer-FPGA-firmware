# Spectrometer_1Mcmd_7M5tx_1100sps — Build Report

**7.5 Mbaud / 1100 spectra/s ping-pong version** (Version A of the higher-baud ladder).
Derived from the hardware-confirmed 900 spectra/s project
(`Spectrometer_1Mcmd_6Mtx_900sps`) by parameter changes only.

Project root:

```text
C:\Users\Karthi\Vivado FPGA Projects\Spectrometer_1Mcmd_7M5tx_1100sps\
```

## Summary

| Item | Value |
|---|---|
| Command link (RX_USB J17) | 1,000,000 baud, `COMMAND_CLKS_PER_BIT = 60` @ 60 MHz |
| Spectrum link (TX_USB J18) | **7,500,000 baud**, `FAST_CLKS_PER_BIT = 8` @ 60 MHz (133.3 ns/bit) |
| Scheduler | **1100 spectra/s**, `TARGET_FRAME_PERIOD_CYCLES = 9090` @ 10 MHz (≈0.909 ms) |
| TX occupancy | ~0.818 ms/frame incl. overhead → ~90% of period |
| Capture (200 µs integration) | ~0.276 ms, overlapped via ping-pong RAMs |
| Full-rate integration ceiling | ≲830 µs (period − 76 µs readout); longer integrations run slower, gracefully |
| Host data rate | 660 kB/s |

Measured in simulation: steady-state inter-frame interval
**0.9090–0.9092 ms = 1100.0 spectra/s**, sequence 0–24 continuous.

## Changes vs. the 900 spectra/s project

Parameter/comment changes only — ping-pong logic, detector, frame
transmitter, protocol, XDC and IP are unchanged:

- `src/00_hardware_config.vhd`: `SPECTRUM_BAUD = 7500000`,
  `TARGET_SPECTRA_PER_SECOND = 1100`.
- `src/11_spectrometer_top.vhd`: assert `FAST_CLKS_PER_BIT = 8`; header
  rate comments updated.
- `src/06_uart_tx.vhd`: default generic 10 → 8 and baud comments updated
  (top level always passes the generic explicitly).
- Testbenches: loopback HI divider 8 clk/bit; co-simulation bit period
  133333 ps and asserts (7.5 Mbaud / 8 clk / 9090 cycles); command-path
  configuration asserts updated.
- Host copies in `host\`: spectrum-baud defaults set to 7,500,000
  (`Spectrometer_handler_3.py` is the recommended handler).
- Scripts: project name `Spectrometer_1Mcmd_7M5tx_1100sps`, build-info
  strings corrected to 7.5 Mbaud / 8 clocks / 9090 cycles.

All other sources are hash-identical to the 900/s project.

## Simulation — 7/7 PASSED

Vivado 2026.1 / XSim (`regression_sim_1m6m.tcl`, exit 0): UART loopback at
7.5 M + 1 M baud; decoder; controller incl. integration sweep
(25–500 µs exact counts); command path incl. CDC; detector capture;
frame transmitter (2 frames); full co-simulation — 25 complete frames at
7.5 Mbaud validated (20 ramp + mode-1 drain + frame-varying), every frame
checked for sync/version/length 596/288 px/integration 1000/sequence +1/CRC/pixels.

## Build — clean

```powershell
& 'K:\2026.1\Vivado\bin\vivado.bat' -mode batch -source build_1m6m.tcl
```

- Synthesis and implementation `Complete! (100%)`, script exit 0.
- **Timing:** all constraints met — WNS **10.055 ns**, TNS 0.000 (0/2141),
  WHS 0.116 ns. Clocks 12 / 10 / 60 MHz + 5 MHz GPIO36 defined; 0 unconstrained
  internal endpoints.
- **DRC:** 0 checks, **0 errors**.
- **CDC:** CDC-3 Info ×3 (ASYNC_REG synchronizers incl. capture-select);
  CDC-15 Warning ×13 (pre-existing quasi-static `test_mode` crossing).
  No CDC-13, no unsafe command-record CDC.
- **Methodology:** TIMING-18 ×12 (no ADC input-delay constraints in supplied
  XDC — preserved), XDCC-1/7 (pre-existing identical GCLK override).
- Reports in `output\reports\`; record in `output\build_info.txt`.

## Bitstreams

| File | Size | SHA-256 |
|---|---:|---|
| `output\Spectrometer_1Mcmd_7M5tx_1100sps.bit` | 2,192,219 | `b3c53ff0dfe25acdb814907b57df14fb213c73b89eb2ae86717587fa576e37bb` |
| `output\Spectrometer_1Mcmd_7M5tx_1100sps.bin` | 2,192,012 | `5c3b631f4728fa3942ad32b7d930b0539a5a9091902344d1d074496e6f99c258` |

Copies also exported to this folder’s root (hash-identical, verified).

## Hardware test commands (user to run)

```bash
openFPGALoader -b cmoda7_35t Spectrometer_1Mcmd_7M5tx_1100sps.bin
# scope sanity first: TX bit width should be 133.3 ns

python3 Spectrometer_handler_3.py /dev/cu.usbserial-210328BB24E91 acquire \
  --integration-us 200 --frames 5000 \
  --command-baud 1000000 --spectrum-baud 7500000 --expect-ramp --timeout 5
# then repeat under disk-write stress; success = ~1100/s, zero seq gaps / bad CRCs
```

## Limitations

- **Hardware at 7.5 Mbaud not yet tested** — the bridge must sustain a
  (possibly out-of-spec) 7.5 Mbaud divisor; simulation cannot prove that.
  If raw sync fails despite a correct 133.3 ns scope waveform, the ceiling
  is the bridge/host, and the 900/s build remains the fallback.
- At 1100/s the line is ~90% occupied — host ingestion (handler_3 threaded
  design) and disk behaviour matter more than at 900/s. Watch the handler’s
  `queue_dropped` / gap counters under stress.
- Integration > ~830 µs cannot sustain the full 1100/s (capture-bound);
  the sweep values ≤500 µs fit.
