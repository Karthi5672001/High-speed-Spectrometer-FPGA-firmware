# Spectrometer_1Mcmd_12Mtx_1800sps — Build Report

**12 Mbaud / 1800 spectra/s ping-pong version** — scheduler pushed to
1800/s on the 12 Mbaud bridge-maximum rung (double the 900/s @ 6 Mbaud
baseline), derived from `Spectrometer_1Mcmd_12Mtx_1600sps`.

Project root:

```text
C:\Users\Karthi\Vivado FPGA Projects\Spectrometer_1Mcmd_12Mtx_1800sps\
```

## Summary

| Item | Value |
|---|---|
| Command link (RX_USB J17) | 1,000,000 baud, 60 clk/bit @ 60 MHz |
| Spectrum link (TX_USB J18) | **12,000,000 baud**, 5 clocks/bit exact @ 60 MHz (83.3 ns/bit) |
| Scheduler | **1800 spectra/s**, 5,555 cycles @ 10 MHz (0.556 ms) |
| TX occupancy | ~0.518 ms/frame incl. overhead → ~93% of period |
| Host data rate | 1080 kB/s |
| Full-rate integration ceiling | ≲480 µs (period − 76 µs readout); default 200 µs fits |

Measured in simulation: steady-state inter-frame interval
**0.5554–0.5557 ms ≈ 1800 spectra/s** (mean 1799.9/s), sequence 0–24 continuous.

## Changes vs. the 1600 spectra/s project

Parameter-only (`TARGET_SPECTRA_PER_SECOND` 1600 → 1800; period
6,250 → 5,555 cycles) plus matching testbench asserts, build-script
strings and host-copy rate references. Baud, fractional-divider
settings (zeroed), ping-pong logic, protocol, XDC and IP are unchanged.

## Simulation — 7/7 PASSED

Vivado 2026.1 / XSim: UART loopback at 12 M + 1 M baud; decoder;
controller incl. integration sweep; command path incl. CDC; detector
capture; frame transmitter (2 frames); full co-simulation — 25 frames
at 12 Mbaud validated (20 ramp + mode-1 drain + frame-varying),
cadence mean 0.5556 ms, every frame checked for
sync/version/length 596/288 px/integration 1000/sequence +1/CRC/pixels.

## Build — clean

- Synthesis/implementation `Complete! (100%)`, script exit 0.
- **Timing:** all constraints met — WNS **9.963 ns**, TNS 0.000 (0/2138),
  WHS 0.061 ns; clocks 12/10/60 MHz + 5 MHz defined; 0 unconstrained
  internal endpoints.
- **DRC:** 0 checks, **0 errors**.
- **CDC:** CDC-3 Info ×3; CDC-15 Warning ×13 (pre-existing `test_mode`).
  No Criticals.
- **Methodology:** TIMING-18 ×12, XDCC-1/7 (both pre-existing).

## Bitstreams

| File | Size | SHA-256 |
|---|---:|---|
| `output\Spectrometer_1Mcmd_12Mtx_1800sps.bit` | 2,192,219 | `eaa22feb5175c6d55d513b80a8af786a159680fc8531197a714b34e246b93ef0` |
| `output\Spectrometer_1Mcmd_12Mtx_1800sps.bin` | 2,192,012 | `7b6c7a347f9464305f507ad1319a1783b3bdb23f1f9891402d208cb7d10a2bf3` |

Copies also exported at this folder’s root (hash-identical, verified).

## Hardware test commands (user to run)

```bash
openFPGALoader -b cmoda7_35t Spectrometer_1Mcmd_12Mtx_1800sps.bin
# scope sanity first: TX bit width should be 83.3 ns

python3 Spectrometer_handler_3.py /dev/cu.usbserial-210328BB24E91 acquire \
  --integration-us 200 --frames 5000 \
  --command-baud 1000000 --spectrum-baud 12000000 --expect-ramp --timeout 5
# then repeat under disk-write stress; success = ~1800/s, zero seq gaps / bad CRCs
```

## Limitations — read before relying on 1800/s

- **Hardware at 1800/s not yet tested**, and this is the most fragile
  rung: 93% line occupancy and 1.08 MB/s sustained host ingestion leave
  little slack for bridge/driver/host jitter. The 1600/s build (~83%)
  is the recommended fallback if gaps appear under stress.
- Integration > ~480 µs cannot sustain the full 1800/s (capture-bound);
  the 500 µs sweep point will run marginally below rate.
- Pre-existing characteristics preserved: `test_mode` CDC-15 crossing,
  no ADC input-delay constraints (TIMING-18).
