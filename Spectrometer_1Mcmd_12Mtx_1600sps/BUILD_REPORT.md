# Spectrometer_1Mcmd_12Mtx_1600sps — Build Report

**12 Mbaud / 1600 spectra/s ping-pong version** — the top rung of the
supported baud ladder on this board (FT2232HQ: 6 → 8 → 12 Mbaud; see the
repository README for why 7.5/10 Mbaud are infeasible). Derived from the
8 Mbaud project (`Spectrometer_1Mcmd_8Mtx_1100sps`).

Project root:

```text
C:\Users\Karthi\Vivado FPGA Projects\Spectrometer_1Mcmd_12Mtx_1600sps\
```

## Summary

| Item | Value |
|---|---|
| Command link (RX_USB J17) | 1,000,000 baud, 60 clk/bit @ 60 MHz |
| Spectrum link (TX_USB J18) | **12,000,000 baud**, 5 clocks/bit exact @ 60 MHz (83.3 ns/bit) |
| Scheduler | **1600 spectra/s**, 6,250 cycles @ 10 MHz (0.625 ms) |
| TX occupancy | ~0.518 ms/frame incl. overhead → ~83% of period |
| Host data rate | 960 kB/s |
| Full-rate integration ceiling | ≲550 µs (period − 76 µs readout) |

Measured in simulation: steady-state inter-frame interval
**0.6249–0.6252 ms ≈ 1600 spectra/s**, sequence 0–24 continuous.
This is the fastest configuration the board’s bridge is rated for
(FT2232H divisor 0 = 12 Mbaud exactly); 2000+/s would require a baud the
bridge cannot generate (≥15 Mbaud) and is not pursued.

## Changes vs. the 8 Mbaud project

Parameter changes only — ping-pong logic, fractional-capable `uart_tx`
entity, detector, frame transmitter, protocol, XDC and IP unchanged:

- `src/00_hardware_config.vhd`: `SPECTRUM_BAUD = 12000000`
  (`FAST_CLKS_PER_BIT = 5`); fractional constants zeroed
  (`SPECTRUM_BIT_FRAC_NUM/DEN = 0/1`); `TARGET_SPECTRA_PER_SECOND = 1600`.
- `src/11_spectrometer_top.vhd`: divisor assert updated to 5; fractional
  exactness assert retained (now verifies 5×12 MHz = 60 MHz).
- Testbenches: loopback restored to true TX/RX at 5 clocks/bit (12 Mbaud);
  co-simulation bit period 83333 ps; configuration asserts updated
  (12 Mbaud / 5 clk / 6,250 cycles).
- Host copies: spectrum-baud defaults/examples set to 12,000,000
  (`Spectrometer_handler_3.py` recommended).
- Scripts: project `Spectrometer_1Mcmd_12Mtx_1600sps`; build-info strings corrected.

## Simulation — 7/7 PASSED

Vivado 2026.1 / XSim: UART loopback at 12 M + 1 M baud; decoder;
controller incl. integration sweep; command path incl. CDC; detector
capture; frame transmitter (2 frames); full co-simulation — 25 frames
at 12 Mbaud validated (20 ramp + mode-1 drain + frame-varying),
cadence mean 0.6251 ms (1599.8/s), every frame checked for
sync/version/length 596/288 px/integration 1000/sequence +1/CRC/pixels.

## Build — clean

- Synthesis/implementation `Complete! (100%)`, script exit 0.
- **Timing:** all constraints met — WNS **10.476 ns**, TNS 0.000 (0/2138),
  WHS 0.042 ns; clocks 12/10/60 MHz + 5 MHz defined; 0 unconstrained
  internal endpoints.
- **DRC:** 0 checks, **0 errors**.
- **CDC:** CDC-3 Info ×3; CDC-15 Warning ×13 (pre-existing `test_mode`).
  No Criticals.
- **Methodology:** TIMING-18 ×12, XDCC-1/7 (both pre-existing).

## Bitstreams

| File | Size | SHA-256 |
|---|---:|---|
| `output\Spectrometer_1Mcmd_12Mtx_1600sps.bit` | 2,192,219 | `9fd5914ad24df4dbfe0f0fd828514f93a5aeb0e9625e097db544535e41f3dbb3` |
| `output\Spectrometer_1Mcmd_12Mtx_1600sps.bin` | 2,192,012 | `1fe1fd52835a4d67f89cb9c110e9b736192a1f8c3108a6dc6fef289d6e981db8` |

Copies also exported at this folder’s root (hash-identical, verified).

## Hardware test commands (user to run)

```bash
openFPGALoader -b cmoda7_35t Spectrometer_1Mcmd_12Mtx_1600sps.bin
# scope sanity first: TX bit width should be 83.3 ns

python3 Spectrometer_handler_3.py /dev/cu.usbserial-210328BB24E91 acquire \
  --integration-us 200 --frames 5000 \
  --command-baud 1000000 --spectrum-baud 12000000 --expect-ramp --timeout 5
# then repeat under disk-write stress; success = ~1600/s, zero seq gaps / bad CRCs
```

## Limitations

- **Hardware at 12 Mbaud not yet tested.** 12 Mbaud is the FT2232H’s
  rated UART maximum (divisor 0), but sustained 960 kB/s through the VCP
  driver at 83% line occupancy must be confirmed on the board. If the
  bridge/driver cannot sustain it, the 8 Mbaud @ 1100/s build is the
  fallback (and 6 Mbaud @ 900/s is hardware-confirmed).
- Integration > ~550 µs cannot sustain the full 1600/s (capture-bound);
  the 500 µs sweep point fits only just — verify metadata/rate there.
- Pre-existing characteristics preserved: `test_mode` CDC-15 crossing,
  no ADC input-delay constraints (TIMING-18).
