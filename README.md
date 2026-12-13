# Artix-7 Spectrometer — 900 spectra/s Firmware (Export Package)

**Digilent Cmod A7-35T (`XC7A35T-1CPG236C`) spectrometer firmware:**
1 Mbaud host→FPGA commands, **6 Mbaud FPGA→host spectra, 900 spectra/s**
with ping-pong spectrum buffering. 288 pixels per spectrum, 600-byte
protocol-version-2 frames, CRC-16/CCITT-FALSE error detection.

This package is self-contained: synthesizable VHDL sources, testbenches,
constraints, vendor IP configurations, host software, build/regression
scripts, build reports, prebuilt bitstreams, and this guide. A second user
should only need Vivado 2026.1 (the version this was built with), Python 3
with pyserial, and the Cmod A7 board.

> **Provenance note:** the VHDL in `src\` and `sim\` of this export carries
> documentation comments added for readability. They are comment-only
> changes from the built sources — verified by token-stream comparison
> (comments stripped) to be logic-identical, so the supplied `.bit`/`.bin`
> correspond exactly to this code.

---

## 1. System overview

```text
                    HOST (Python handler)
   commands 1 Mbaud  ───────────────────────────────┐
   spectra  6 Mbaud  ◄───────────────────────────────┘
                          │  USB-UART bridge (on board)
              ┌───────────┴────────────┐
              │      Cmod A7-35T       │
              │      XC7A35T-1CPG236C  │
              └────────────────────────┘
                          │
              detector + 12-bit ADC (spectrometer head)
```

The FPGA receives 8-byte commands over USB-UART, controls detector
integration/readout, stores 288 pixel values in one of two on-chip RAM
buffers, and streams each completed spectrum to the host as a fixed
600-byte binary frame. Capture of the next spectrum overlaps transmission
of the previous one (ping-pong), sustaining a 900 spectra/s cadence at
6 Mbaud — one frame occupies the transmitter for 1.000 ms of each 1.111 ms
period.

### Clocks and resets

| Clock | Source | Frequency | Used by |
|---|---|---|---|
| `GCLK` | Cmod A7 12 MHz oscillator (pin L17) | 12 MHz | Clocking Wizard input |
| `sys_clk` (`clk_out1`) | Clocking Wizard | 10 MHz | Command controller, scheduler/buffer manager, detector integration |
| `fast_clk` (`clk_out2`) | Clocking Wizard | 60 MHz | UART RX/TX, command decoder, frame transmitter, RAM read ports |
| `GPIO36` | Detector returned clock | 5 MHz | ADC capture, RAM Port-A writes |

Reset is generated per domain by `reset_sync` (async assert, sync release)
from `not pll_locked`, so nothing runs until the Clocking Wizard locks.

## 2. Component interaction graph

### 2.1 Block diagram (rendered)

```mermaid
flowchart TB
    HOST["Host PC (Python handler)"]
    BRIDGE["Cmod A7 USB-UART bridge<br/>FTDI, J17 = RX, J18 = TX"]
    HOST -- "commands 1 Mbaud" --> BRIDGE
    BRIDGE -- "spectra 6 Mbaud" --> HOST

    subgraph FPGA["FPGA: spectrometer_top"]
        PLL["pll — Clocking Wizard IP<br/>12 MHz in → 10 MHz sys + 60 MHz fast"]
        RST["reset_sync ×2<br/>sys_reset / fast_reset"]
        URX["uart_rx (fast)<br/>1 Mbaud, 60 clk/bit"]
        DEC["command_decoder (fast)"]
        CDC["command_cdc mailbox<br/>fast → sys, req/ack toggle"]
        CTRL["command_controller (sys)<br/>run ctrl, integration, test mode"]
        SCHED["Acquisition scheduler +<br/>ping-pong buffer manager (sys)"]
        DET["detector_capture<br/>sys control + GPIO36 data domain"]
        RAM0["blk_mem_gen_0 — buffer 0"]
        RAM1["blk_mem_gen_1 — buffer 1"]
        FT["frame_transmitter (fast)<br/>600-byte frame builder + CRC"]
        UTX["uart_tx (fast)<br/>6 Mbaud, 10 clk/bit"]
        PLL -- locked --> RST
        URX --> DEC --> CDC --> CTRL --> SCHED
        SCHED -- "capture_start" --> DET
        DET -- "pixels (GPIO36 writes)" --> RAM0
        DET -- "pixels (GPIO36 writes)" --> RAM1
        SCHED -- "frame request toggle + tx select" --> FT
        RAM0 -- "read mux" --> FT
        RAM1 -- "read mux" --> FT
        FT -- "bytes, gated ready" --> UTX
        FT -- "done toggle" --> SCHED
        DET -- "capture_done" --> SCHED
    end

    DETECTOR["Spectrometer detector + ADC"]
    DETECTOR -- "returned clock (GPIO36), ADC data D0..D11" --> DET
    DET -- "dev_clock / dev_start / adc_clock" --> DETECTOR
    BRIDGE -- "RX_USB" --> URX
    UTX -- "TX_USB" --> BRIDGE
    GCLK12["12 MHz GCLK"] --> PLL
```

### 2.2 Same graph in plain text (always readable)

```text
HOST (Python) ──commands 1 Mbaud──► USB-UART bridge ──RX_USB──► uart_rx [60 MHz, 60 clk/bit]
HOST (Python) ◄─spectra 6 Mbaud─── USB-UART bridge ◄─TX_USB─── uart_tx [60 MHz, 10 clk/bit]
                                                                      ▲ bytes
command_decoder [60 MHz] ──► command_cdc (mailbox) ──► command_controller [10 MHz]
        │                          │  run_enable / single / integration / test_mode
        │                          ▼
        │                   ┌────────────────────── scheduler + ping-pong manager [10 MHz]
        │                   │  • frame-period counter (11,111 cycles ≈ 1.111 ms)
        │                   │  • capture start: armed + period + detector idle + buffer free
        │                   │  • per-buffer ready/active flags + metadata snapshots
        │                   └───────┬───────────────────────┬──────────────────┐
        │              capture_start▼            frame req toggle        ▲ frame done toggle
        │                   ┌───────────────┐   ┌────────────────┐        │
        │                   │detector_capture│   │frame_transmitter│───────┘
        │                   │ sys 10 MHz +   │   │ [60 MHz]        │
        │                   │ GPIO36 5 MHz   │   │ build frame+CRC │
        │                   └──────┬────────┘   └───────▲────────┘
        │              dev clk/start│ADC clk      pixels│ (mux by tx buffer)
        │                          ▼                     │
        │                   detector + ADC ──ADC data──► RAM0 / RAM1 (ping-pong, Port A writes @GPIO36)
        │
        └─ PLL: GCLK 12 MHz ─► clk_out1 sys 10 MHz, clk_out2 fast 60 MHz ─► reset_sync ×2
```

### 2.3 Ping-pong overlap sequence

```mermaid
sequenceDiagram
    participant S as Scheduler/Manager (10 MHz)
    participant D as detector_capture
    participant R as RAM0/RAM1 (ping-pong)
    participant F as frame_transmitter (60 MHz)
    participant U as uart_tx (60 MHz)
    S->>D: capture_start (period elapsed, buffer free)
    D->>R: write 288 pixels (GPIO36 domain, target buffer)
    D-->>S: capture_done
    S->>S: mark buffer ready, snapshot metadata, advance capture buffer
    S->>F: frame request toggle (tx buffer select synchronized)
    F->>R: read pixels from tx buffer
    F->>U: 600 frame bytes (gated ready handshake)
    Note over S,D: meanwhile next capture fills the other buffer
    F-->>S: done toggle (fast → sys)
    S->>S: release buffer, start TX of pending buffer if ready
```

Timing at the default 200 µs integration: capture ≈0.276 ms
(200 µs integrate + 76 µs readout of 92 dummy + 288 pixel clocks at 5 MHz)
runs underneath the previous frame's ≈1.0 ms transmission, so frames complete
every 1.111 ms. Full 900/s requires integration ≲1.0 ms; longer integrations
reduce the rate gracefully (capture-bound), by design.

---

## 3. Firmware component reference

| File | Role | Clock domain |
|---|---|---|
| `00_hardware_config.vhd` | All hardware constants: clocks, bauds/divisors, pixel count, integration limits, scheduler target. **Single source of truth — change rates here.** | — (package) |
| `01_protocol_config.vhd` | Frame sync bytes, protocol version (2), FEC mode (`FEC_NONE`) | — |
| `02_protocol_types.vhd` | `command_type` record, integration clamp (10 µs…20,000,000 µs) and µs→counts (×5) | — |
| `03_crc16_pkg.vhd` | CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF, no reflection/XORout) | combinational |
| `04_reset_sync.vhd` | Async-assert / sync-release reset per domain | sys, fast |
| `05_uart_rx.vhd` | UART receiver, 8-N-1, 2-FF input synchronizer, mid-bit sampling, framing-error pulse | fast (60 MHz) |
| `06_uart_tx.vhd` | UART transmitter, 8-N-1, `valid/ready` handshake; byte accepted only in IDLE | fast |
| `07_command_decoder.vhd` | 8-byte packet reassembly (`EF 00 CMD_H CMD_L DATA3..0`), 10 ms inter-byte timeout | fast |
| `08a_command_cdc.vhd` | Command mailbox: source holds stable ID/data, toggles request; destination copies on synchronized toggle edge and toggles acknowledge | fast → sys |
| `08_command_controller.vhd` | Applies commands: integration (clamped, does **not** start), run control, single-frame pulse, test mode, accepted-command counter | sys (10 MHz) |
| `09_detector_capture.vhd` | 5 MHz detector clock (÷2 of sys), integration timing, returned-clock ADC capture (falling-edge latch, rising-edge RAM write), test patterns, toggle CDCs both ways | sys + GPIO36 |
| `10_frame_transmitter.vhd` | Builds the 600-byte frame: sync + metadata + 288 big-endian pixels + CRC; sequence counter; snapshots metadata at start | fast |
| `11_spectrometer_top.vhd` | Integration: PLL, resets, UARTs, command path, scheduler + ping-pong manager, two RAMs, LEDs | all |

### Command protocol (host → FPGA, 8 bytes, 1 Mbaud)

`EF 00 CMD_H CMD_L DATA_3 DATA_2 DATA_1 DATA_0`

| Command | Data | Behaviour |
|---|---|---|
| `0x1000` | integration µs | Clamp to 10…20,000,000 µs, convert ×5 counts, store. **Does not start acquisition.** |
| `0x4000` | bit 0 | 0 = stop continuous, 1 = start continuous |
| `0x4001` | — | Request exactly one spectrum (latched by scheduler until serviced) |
| `0x5000` | bits 1:0 | Test mode: `00` real ADC, `01` ramp (pixel *i* = *i*), `10` frame-varying ramp (alternates bit 15 per frame), `11` zeros |

Default integration at power-up: 200 µs (1,000 counts), test mode real ADC.

### Spectrum frame protocol (FPGA → host, 6 Mbaud, exactly 600 bytes)

| Bytes | Content |
|---|---|
| 0–3 | Sync `A5 5A C3 3C` (outside CRC) |
| 4 | Protocol version `0x02` |
| 5 | Status / FEC mode (0 = none) |
| 6–7 | Remaining length 596, big-endian |
| 8–11 | Frame sequence (increments once per frame) |
| 12–15 | Integration count (detector-clock counts, effective value for that frame) |
| 16–19 | Accepted-command count |
| 20–21 | Pixel count 288 |
| 22–597 | 288 big-endian 16-bit pixels |
| 598–599 | CRC-16/CCITT-FALSE over bytes 4–597, big-endian (CRC bytes themselves excluded) |

### Scheduler rules (in `11_spectrometer_top.vhd`)

- Frame period counter counts to `TARGET_FRAME_PERIOD_CYCLES` (11,111 @ 900/s).
- Counter is held at zero while nothing is armed; reset on continuous-enable
  rising edge and on each single-frame request (these assignments override the
  ordinary increment in the same process, and a same-cycle start is guarded out).
- Capture starts only when armed, detector idle, a full period elapsed, and the
  capture buffer is free. `single_pending` clears **only** when a capture begins.
- The first frame after arming starts one period later — the window in which the
  host switches the serial port from 1 Mbaud to 6 Mbaud.

### Pins (from `constrs/Cmod-A7-Master.xdc`)

| Signal | Package pin | Notes |
|---|---|---|
| `GCLK` | L17 | 12 MHz board clock |
| `RX_USB` / `TX_USB` | J17 / J18 | USB-UART; TX `DRIVE 12, SLEW FAST`; RX pull-up |
| `GPIO22` / `GPIO21` | N2 / N1 | Detector clock (5 MHz out) / detector start (out) |
| `GPIO1` | M3 | ADC clock (forwarded returned clock) |
| `GPIO36` | W5 | Returned detector clock in (`SP_TRG_CLK`, 5 MHz, async clock group) |
| `GPIO3…GPIO14` | A16,K3,C15,H1,A15,B15,A14,J3,J1,K2,L1,L2 | ADC D0…D11 (GPIO3 = LSB) |
| `LD0_R/G/B, LD1, LD2` | C17,B16,B17,A17,C16 | Status LEDs (TX seen, run seen, capture done, command seen) |

---

## 4. Host software

Use **`host/Spectrometer_handler_3.py`** (robust threaded design: reader
thread never touches disk; writer thread batches CSV without flushing during
acquisition; bad frames are counted and resynchronized, not fatal).
`Spectrometer_handler_1.py` and `spectrometer_host.py` are earlier/simpler
handlers kept for reference.

The host opens the port at **1 Mbaud**, sends commands, flushes, then switches
baud **on the same open handle** to **6 Mbaud** (never close/reopen between
command and reception; reopen only as a fallback if the driver rejects the
in-place change), receives frames, switches back, and sends stop.

```bash
# select ramp test mode, then one frame
python3 Spectrometer_handler_3.py /dev/cu.usbserial-XXXXXXXX test --mode 1

# ramp acquisition (expect ~900 spectra/s, zero CRC/sequence errors)
python3 Spectrometer_handler_3.py /dev/cu.usbserial-XXXXXXXX acquire \
  --integration-us 200 --frames 5000 \
  --command-baud 1000000 --spectrum-baud 6000000 --expect-ramp --timeout 5

# integration sweep (metadata must read 125/250/360/625/850/1250/1875/2500 counts)
python3 Spectrometer_handler_3.py /dev/cu.usbserial-XXXXXXXX sweep \
  --integration-times 25 50 72 125 170 250 375 500 --frames 100 \
  --command-baud 1000000 --spectrum-baud 6000000 --timeout 5 \
  --csv integration_sweep.csv
```

Requires: `pip install pyserial` (Python 3).

---

## 5. Building and simulating

Requirements: Vivado **2026.1** (this export was built with it; part package
`xc7a35tcpg236-1`). IP products (PLL Clocking Wizard, two `blk_mem_gen`
RAMs) are regenerated from the supplied `.xci` files by the build script —
no pre-generated IP outputs need to be carried over.

```powershell
# from this folder:
& '<vivado>\bin\vivado.bat' -mode batch -source build_1m6m.tcl
# -> synth + impl + write_bitstream, reports in output\reports\,
#    bitstreams output\Spectrometer_1Mcmd_6Mtx_900sps.bit/.bin

& '<vivado>\bin\vivado.bat' -mode batch -source regression_sim_1m6m.tcl `
  -tclargs '<this-folder>\Spectrometer_1Mcmd_6Mtx_900sps.xpr'
# -> 7 testbenches, expect "7 / 7 testbenches PASSED"
```

Testbenches (`sim\`): UART loopback at 6 M + 1 M baud, command decoder,
command controller incl. integration sweep, full command path incl. CDC at
1 Mbaud, detector capture, frame transmitter (2 frames, CRC/sequence),
and a full asymmetric co-simulation (1 Mbaud in, 6 Mbaud out; 25 frames
validated incl. ping-pong cadence at 1.111 ms). Captured logs used for the
shipped build are in `test_results\`.

### Programming the board

```bash
openFPGALoader -b cmoda7_35t Spectrometer_1Mcmd_6Mtx_900sps.bin
# (.bit in output\ works the same for SRAM/JTAG programming;
#  .bin targets the Quad-SPI config flash per the XDC CONFIG_MODE SPIx4)
```

Prebuilt bitstreams in `output\` with hashes in `MANIFEST_SHA256.txt`.

---

## 6. Package contents

```text
src\            13 synthesizable VHDL files (00..11 incl. 08a)
sim\            7 testbenches
constrs\        Cmod-A7-Master.xdc (pins, clocks, electricals)
ip\             pll\pll.xci, blk_mem_gen_0\, blk_mem_gen_1\ (.xci configurations)
host\           Spectrometer_handler_3.py (recommended), _1.py, spectrometer_host.py
build_1m6m.tcl  create + synthesize + implement + bitstreams + reports
regression_sim_1m6m.tcl   7-testbench regression
BUILD_REPORT.md detailed build/test report (timing, CDC, DRC, hashes)
output\         .bit/.bin, build_info.txt, reports\{timing_summary,cdc,methodology,drc}.rpt
test_results\   regression_tb_*.log from the shipped build
README.md       this file
MANIFEST_SHA256.txt  SHA-256 + size of every file (regenerate after any edit)
```

## 7. Known limitations

- **Hardware at 900 spectra/s was not yet exercised** when this package was
  built — simulation shows 900.0 spectra/s; sustained 540 kB/s through the
  board’s USB-UART bridge must be confirmed on hardware (scope J18:
  bit width 166.7 ns; handler_3 reports gaps/drops if the bridge saturates).
- Full-rate 900/s requires integration ≲1 ms (capture must fit the period);
  longer integrations run slower, gracefully.
- Pre-existing design characteristics preserved from the original project:
  `test_mode` is consumed in the detector clock domain without a synchronizer
  (CDC-15 warning; set the mode before starting acquisition, as the handlers do),
  and ADC inputs carry no I/O delay constraints (TIMING-18 methodology warnings).
- The XCI files were copied from the original project; Vivado 2026.1 migrates/
  regenerates their products in place — if your Vivado version differs, let IP
  upgrade run and re-verify timing before trusting a rebuild.

---

## Repository layout

This repository root is the **900 spectra/s** export (6 Mbaud, ping-pong).
Additional version folders:

- `Spectrometer_1Mcmd_6Mtx_150sps/` — stable 150 spectra/s baseline (sequential, single RAM)
- `Spectrometer_1Mcmd_8Mtx_1100sps/` — **8 Mbaud @ 1100 spectra/s** ping-pong version (fractional TX divider; replaces the earlier 7.5 Mbaud attempt — see note below)
- `Spectrometer_1Mcmd_12Mtx_1600sps/` — **12 Mbaud @ 1600 spectra/s** ping-pong version (top rung; FT2232H divisor-0 rate)
- `Spectrometer_1Mcmd_12Mtx_1800sps/` — **12 Mbaud @ 1800 spectra/s** ping-pong version (scheduler pushed; ~93% line occupancy, most fragile rung)

> **Why not 7.5 Mbaud (or 10 Mbaud)?** The Cmod A7-35T’s USB-UART bridge is an FTDI **FT2232HQ**. In UART mode it is rated to 12 Mbaud, but the FT2232H datasheet states it **does not support 7, 9, 10 or 11 Mbaud**: above 3 Mbaud its baud divider works from a 12 MHz reference with no sub-integer divisors below n=2, leaving only the special cases divisor 1 = **8 Mbaud** and divisor 0 = **12 Mbaud** (plus 6 Mbaud at divisor 2). Drivers only accept a requested rate when an achievable divisor is within ±3%, so 7.5 Mbaud (nearest achievable 8 M at +6.7%) and 10 Mbaud (divisor 1.2, invalid) cannot be realised by the bridge even though the FPGA can generate them exactly. The supported ladder on this board is therefore **6 → 8 → 12 Mbaud**; the 8 Mbaud version uses a fractional (7/8-clock) transmitter divider to hit 8.000 Mbaud exactly from the 60 MHz fast clock.

Each folder is self-contained (sources, testbenches, constraints, IP, host scripts,
build/regression scripts, reports, test logs, prebuilt bitstreams and its own BUILD_REPORT.md).

---

## Versions and status (updated 2026-12-13)

| Folder | Spectrum baud | Scheduler | Buffering | Status |
|---|---|---|---|---|
| *(repository root)* | 6 Mbaud | 900 spectra/s | ping-pong | **Hardware-confirmed by the user**; sim 7/7, build clean |
| `Spectrometer_1Mcmd_6Mtx_150sps/` | 6 Mbaud | 150 spectra/s | sequential, single RAM | Stable baseline; sim 7/7, build clean |
| `Spectrometer_1Mcmd_8Mtx_1100sps/` | 8 Mbaud (fractional divider) | 1100 spectra/s | ping-pong | Sim 7/7 (1100.0/s), build clean; **hardware test pending** |
| `Spectrometer_1Mcmd_12Mtx_1600sps/` | 12 Mbaud | 1600 spectra/s | ping-pong | Sim 7/7 (~1600/s), build clean; **hardware test pending** |
| `Spectrometer_1Mcmd_12Mtx_1800sps/` | 12 Mbaud | 1800 spectra/s | ping-pong | Sim 7/7 (~1800/s), build clean; **hardware test pending** (most fragile rung, ~93% line occupancy) |

The earlier **7.5 Mbaud** experiment was removed: the board’s FT2232HQ
bridge cannot realise 7.5 Mbaud (see “Why not 7.5 Mbaud?” above), and the
8 Mbaud fractional version replaces it at the same 1100 spectra/s rate.

All VHDL sources and testbenches in this repository carry file headers and
inline comments describing purpose, interfaces, clock domains and
non-obvious logic. Comment-only enhancements were propagated across
versions after the recorded builds and verified logic-identical by
token-stream comparison (comments stripped), so the prebuilt bitstreams
correspond functionally to the sources as committed; a rebuild from these
sources reproduces the same logic (bitstream bytes may differ with tool run
metadata). Each version folder’s `BUILD_REPORT.md` records its build
results and the SHA-256 of its bitstreams as built.

Recommended host handler for every version:
`host/Spectrometer_handler_3.py` in each folder (defaults already match
that folder’s baud; threaded reader/writer design so disk activity does
not stall serial ingestion).
