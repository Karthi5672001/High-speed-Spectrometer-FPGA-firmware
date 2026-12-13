# Spectrometer_1Mcmd_8Mtx_1100sps — Build Report

**8 Mbaud / 1100 spectra/s ping-pong version.** Replaces the earlier
7.5 Mbaud Version A, which was found to be unfeasible on the board’s
USB-UART bridge (see “Why not 7.5 Mbaud?” below). Derived from the
hardware-confirmed 900 spectra/s project
(`Spectrometer_1Mcmd_6Mtx_900sps`).

Project root:

```text
C:\Users\Karthi\Vivado FPGA Projects\Spectrometer_1Mcmd_8Mtx_1100sps\
```

## Summary

| Item | Value |
|---|---|
| Command link (RX_USB J17) | 1,000,000 baud, `COMMAND_CLKS_PER_BIT = 60` @ 60 MHz |
| Spectrum link (TX_USB J18) | **8,000,000 baud**, fractional divider: 7.5 clocks/bit average (7-clock bits alternate with 8-clock bits) @ 60 MHz, 125 ns/bit |
| Scheduler | **1100 spectra/s**, `TARGET_FRAME_PERIOD_CYCLES = 9090` @ 10 MHz (≈0.909 ms) |
| TX occupancy | ~0.765 ms/frame incl. overhead → ~84% of period |
| Host data rate | 660 kB/s |
| Full-rate integration ceiling | ≲830 µs (period − 76 µs readout) |

Measured in simulation: steady-state inter-frame interval
**0.9090–0.9092 ms = 1100.0 spectra/s**, sequence 0–24 continuous.

## Why not 7.5 Mbaud? (bridge divisor gap)

The Cmod A7-35T USB-UART bridge is an **FTDI FT2232HQ** (Digilent Cmod A7
Reference Manual, §6). Its UART mode is rated to 12 Mbaud, but the FTDI
FT2232H datasheet states it **does not support 7, 9, 10 or 11 Mbaud**:
above 3 Mbaud the baud generator divides a 12 MHz reference, sub-integer
divisors are not allowed for main divisor values 0/1, and the special
cases are divisor 0 → 12 Mbaud and divisor 1 → **8 Mbaud** (FTDI AN_120).
Drivers only accept a requested rate when an achievable divisor lands
within ±3%, so 7.5 Mbaud (required divisor 1.6, nearest achievable 8 M at
+6.7% or 6 M at −20%) **cannot be realised by the bridge** — a 7.5 Mbaud
FPGA stream would not sync on hardware despite passing simulation. The
same applies to 10 Mbaud (divisor 1.2). The supported ladder on this
board is therefore **6 M → 8 M → 12 Mbaud**, which is why this version
uses a fractional FPGA divider to hit 8.000 Mbaud exactly (the bridge’s
divisor-1 special case), and why any future faster version should target
12 Mbaud (5 clocks/bit, exact) rather than 10 Mbaud.

## Changes vs. the 900 spectra/s project

- `src/00_hardware_config.vhd`: `SPECTRUM_BAUD = 8000000`; fractional
  constants `SPECTRUM_BIT_FRAC_NUM/DEN = 1/2` (`FAST_CLKS_PER_BIT = 7` is
  now the *minimum* clocks/bit); `TARGET_SPECTRA_PER_SECOND = 1100`.
- `src/06_uart_tx.vhd`: **fractional bit-period divider** — new generics
  `BIT_FRAC_NUM/BIT_FRAC_DEN`; a Bresenham accumulator alternates
  7- and 8-clock bits for an exact 7.5-clock average. Integer rates
  (`BIT_FRAC_NUM = 0`) behave exactly as before.
- `src/11_spectrometer_top.vhd`: exactness assertion for the fractional
  divider replaces the integer-divisibility assertion; TX generics wired
  from the package constants.
- Testbenches: loopback HI group decodes the fractional waveform by
  centre-sampling at 125 ns/bit (an integer-divider RX cannot loopback a
  fractional TX); co-simulation bit period 125000 ps; configuration
  asserts updated (8 Mbaud / 7 min clocks / 9090 cycles).
- Host copies (`host\`): spectrum-baud defaults and examples set to
  8,000,000 (`Spectrometer_handler_3.py` recommended).
- Scripts: project `Spectrometer_1Mcmd_8Mtx_1100sps`; build-info strings corrected.

Ping-pong logic, detector, frame transmitter, protocol, XDC and IP are
unchanged from the 900/s project.

## Simulation — 7/7 PASSED

Vivado 2026.1 / XSim: UART loopback at 8 M (fractional, waveform-decoded)
+ 1 M baud; decoder; controller incl. integration sweep; command path
incl. CDC; detector capture; frame transmitter (2 frames); full
co-simulation — 25 frames at 8 Mbaud validated (20 ramp + mode-1 drain +
frame-varying), cadence 0.9091 ms mean.

## Build — clean

- Synthesis/implementation `Complete! (100%)`, script exit 0.
- **Timing:** all constraints met — WNS **10.440 ns**, TNS 0.000,
  WHS 0.105 ns; clocks 12/10/60 MHz + 5 MHz defined; 0 unconstrained
  internal endpoints.
- **DRC:** 0 checks, **0 errors**.
- **CDC:** CDC-3 Info ×3; CDC-15 Warning ×13 (pre-existing `test_mode`).
  No Criticals.
- **Methodology:** TIMING-18 ×12, XDCC-1/7 (both pre-existing, as before).

## Bitstreams

| File | Size | SHA-256 |
|---|---:|---|
| `output\Spectrometer_1Mcmd_8Mtx_1100sps.bit` | 2,192,219 | `d3858b4acb997f9b6ec94eb85a4a8cacd64e5d7f102ea0a8e4b4fcecafc6fdf6` |
| `output\Spectrometer_1Mcmd_8Mtx_1100sps.bin` | 2,192,012 | `cba7eed941ef0c448e273efdc02ea40cace2b8bf27ff0d7ad4a2fd6f4becded2` |

Copies also exported at this folder’s root (hash-identical, verified).

## Hardware test commands (user to run)

```bash
openFPGALoader -b cmoda7_35t Spectrometer_1Mcmd_8Mtx_1100sps.bin
# scope sanity first: TX bit width should average 125 ns (alternating 116.7/133.3 ns)

python3 Spectrometer_handler_3.py /dev/cu.usbserial-210328BB24E91 acquire \
  --integration-us 200 --frames 5000 \
  --command-baud 1000000 --spectrum-baud 8000000 --expect-ramp --timeout 5
# then repeat under disk-write stress; success = ~1100/s, zero seq gaps / bad CRCs
```

## Limitations

- **Hardware at 8 Mbaud not yet tested** — the bridge divisor-1 special
  case (8 Mbaud exact) is datasheet-supported, but sustained 660 kB/s
  through VCP/driver buffering must be confirmed on the board.
- Fractional TX edges dither by ±0.5 fast clock (±8.3 ns) around nominal
  bit boundaries; average baud is exact and UART centre-sampling has
  ~54 ns margin — validated in simulation, to be confirmed by scope.
- Integration > ~830 µs cannot sustain the full 1100/s (capture-bound).
