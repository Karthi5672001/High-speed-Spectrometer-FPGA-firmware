# Spectrometer_1Mcmd_6Mtx_150sps — Build Report

Asymmetric-serial Artix-7 spectrometer firmware:
**1 Mbaud host→FPGA commands / 6 Mbaud FPGA→host spectra / 150 spectra/s**
Digilent Cmod A7-35T (`XC7A35T-1CPG236C`), 288 pixels, 600-byte Version-2 frames.

This is a new, self-contained project created from the supplied
`Spectrometer 10Mbaud Fix 061226` sources. The original project was not modified.

Project root:

```text
C:\Users\Karthi\Vivado FPGA Projects\Spectrometer_1Mcmd_6Mtx_150sps\
```

## 1. Summary of the implemented 6 Mbaud version

| Item | Value |
|---|---|
| Board clock in | 12 MHz (`GCLK`, package pin L17) |
| System clock | 10 MHz (Clocking Wizard `clk_out1`) |
| Fast clock | 60 MHz (Clocking Wizard `clk_out2`) |
| Detector clock | 5 MHz (generated from 10 MHz; returned clock on `GPIO36`) |
| Command link (RX_USB, J17) | **1,000,000 baud**, 8-N-1, `COMMAND_CLKS_PER_BIT = 60` @ 60 MHz |
| Spectrum link (TX_USB, J18) | **6,000,000 baud**, 8-N-1, `FAST_CLKS_PER_BIT = 10` @ 60 MHz |
| Scheduler | 150 spectra/s, `TARGET_FRAME_PERIOD_CYCLES = 66,666` @ 10 MHz (≈6.667 ms) |
| Pixels / frame | 288 pixels, 600 bytes, protocol version 2, FEC none |
| Integration | min 10 µs, default 200 µs, max 20,000,000 µs; 5 counts/µs |

The only functional firmware changes versus the supplied project are:

1. `SPECTRUM_BAUD` 3,000,000 → **6,000,000** (the supplied `00_hardware_config.vhd`
   actually configured 3 Mbaud/`FAST_CLKS_PER_BIT=20` despite its “10 Mbaud”
   comments — the new project is a true 6 Mbaud build).
2. Acquisition-scheduler period resets on continuous-enable rising edge and on
   single-frame requests (per specification), with `run_enable_previous`.
3. Static divisor assertions in the top level.

Everything else — frame protocol, CRC, detector capture, RAM, command
semantics, CDC mailbox, `frame_tx_ready <= tx_ready and not tx_valid` handshake
correction, pins — is preserved from the supplied working sources
(`01`, `03`, `04`, `08a`, `09`, `10` are byte-identical to the originals).

## 2. Files changed (complete final files are in this project tree)

Sources (`src\`) — complete files:

| File | Reason for change |
|---|---|
| `00_hardware_config.vhd` | `SPECTRUM_BAUD := 6000000` (was 3000000); comment corrected. Result: `COMMAND_CLKS_PER_BIT=60`, `FAST_CLKS_PER_BIT=10`, `TARGET_FRAME_PERIOD_CYCLES=66666`. |
| `02_protocol_types.vhd` | Documentation only: 0x1000 no longer described as “enable running”; clamp examples corrected to `MIN_INTEGRATION_US=10` (10 µs → 50 counts). No logic change. |
| `05_uart_rx.vhd` | Documentation only: header now states 60 MHz fast clock / 1 Mbaud / 60 clocks-per-bit (was stale 10 MHz/10). Receiver logic and default generic (60) unchanged. |
| `06_uart_tx.vhd` | Header/generic comments corrected to 6 Mbaud/10 clocks; default generic `CLKS_PER_BIT` 6 → 10 to match this version (top level always passes `FAST_CLKS_PER_BIT` explicitly). Logic unchanged. |
| `07_command_decoder.vhd` | Documentation only: command path now shows `command_cdc`; timeout note corrected to 600,000 cycles @ 60 MHz = 10 ms. Logic unchanged. |
| `08_command_controller.vhd` | Documentation only: header corrected — 0x1000 configures integration and clears `run_enable` (does **not** start acquisition). Logic unchanged (it already behaved this way). |
| `11_spectrometer_top.vhd` | Added `run_enable_previous` signal + reset; scheduler resets `frame_period` on continuous-enable rising edge and on `single_request` (assignments after the ordinary increment, so they override it); start condition guarded against same-cycle resets; `single_pending` cleared only when an acquisition begins. Added static assertions `COMMAND_CLKS_PER_BIT=60` and `FAST_CLKS_PER_BIT=10` (modulo asserts reworded to specification). Header clock/baud comments corrected. UART instantiations, `frame_tx_ready` gating, CDC, detector/RAM wiring unchanged. |

Unchanged (byte-identical to supplied originals): `01_protocol_config.vhd`,
`03_crc16_pkg.vhd`, `04_reset_sync.vhd`, `08a_command_cdc.vhd`,
`09_detector_capture.vhd`, `10_frame_transmitter.vhd`.

Constraints (`constrs\`):

| File | Reason |
|---|---|
| `Cmod-A7-Master.xdc` | Comment only (10 Mbaud/100 ns → 6 Mbaud/166.7 ns). Pins, `TX_USB` DRIVE 12/SLEW FAST, `RX_USB` `PULLTYPE PULLUP` (the Artix-7 property form of the requested pull-up), clocks and `set_clock_groups` unchanged from the validated supplied XDC. |

Testbenches (`sim\`) — complete files:

| File | Reason |
|---|---|
| `tb_uart_loopback.vhd` | Spectrum group 6 clocks/bit (10 Mbaud) → **10 clocks/bit (6 Mbaud, 166.667 ns/bit)**; command group stays 60 clocks/bit (1 Mbaud). Messages updated. |
| `tb_command_decoder.vhd` | Header added noting it is byte-level; serial 1 Mbaud timing is covered by `tb_command_path_asym`. |
| `tb_command_controller.vhd` | Added integration sweep: 25/50/72/125/170/250/375/500 µs must produce exactly 125/250/360/625/850/1250/1875/2500 counts and must not start acquisition. |
| `tb_command_path_asym.vhd` | Renamed from `tb_command_path_10mbaud` (entity + file). `COMMAND_BIT_PERIOD := 1 us`; receiver generic now `COMMAND_CLKS_PER_BIT`; top-level configuration asserts (1 M/60, 6 M/10). Covers RX → decoder → CDC → controller at 1 Mbaud. |
| `tb_detector_capture.vhd` | Unchanged (byte-identical). |
| `tb_frame_transmitter.vhd` | Extended to a second frame: sequence must increment to 1 and CRC verified for every frame. |
| `tb_python_cosim.vhd` | Rewritten monitor/stimulus: commands at 1 Mbaud (`COMMAND_BIT_PERIOD = 1 us`), spectra decoded at 6 Mbaud (`SPECTRUM_BIT_PERIOD = 166667 ps`). Validates **24 complete frames** (20 deterministic ramp + 4 frame-varying ramp): 600 bytes, sync, version 2, remaining length 596, pixel count 288, integration 1000 counts, sequence +1/frame, CRC-16/CCITT-FALSE, ordered pixels; varying frames must alternate pattern bit without mixing. Writes the first frame to `spectra.bin`. |

Excluded from the new project (superseded in the supplied tree):
the downloaded `tb_10mbaud_uart_command` (asserts 10 Mbaud and the obsolete
“0x1000 enables run” behaviour; already disabled by the supplied regression
script) and the comment-only duplicate-entity stub `python_bin_reader.vhd`.
Unused supplied IP (`ila_fast`, `ila_sys`, `serialTxFifo`) was not carried
over; `pll` and `blk_mem_gen_0` XCI files are copied unchanged.

Host (`host\`):

| File | Reason |
|---|---|
| `Spectrometer_handler_1.py` | **New.** Implements the specified `test` / `acquire` / `sweep` CLI: opens at 1 Mbaud, sends commands, flushes, switches baud **on the same handle** to 6 Mbaud (reopen only as fallback), validates frames (sync/version/length/pixels/CRC), checks ramp pixels, sequence continuity and integration metadata (µs×5), switches back and stops. |
| `spectrometer_host.py` | Copy of the supplied host with defaults changed to this version: `SPEC_BAUD = 6_000_000` and docstring rates updated. Baud-switch behaviour unchanged. |

Scripts (project root):

| File | Purpose |
|---|---|
| `build_1m6m.tcl` | Creates (if needed) and builds the project: compile order, IP generation, synth, impl to `write_bitstream`, timing/CDC/methodology/DRC reports, `.bit` + `.bin`, `build_info.txt`. Fails loudly if synth/impl/timing checks fail. |
| `regression_sim_1m6m.tcl` | Runs all 7 testbenches time-bounded, classifying PASS/FAIL per log. |

## 3. Simulation results — 7 / 7 PASSED

Run with Vivado 2026.1 / XSim (`regression_sim_1m6m.tcl`, final run exit 0):

| Testbench | Result | Coverage |
|---|---|---|
| `tb_uart_loopback` | ✅ PASS | UART TX/RX loopback at 6 Mbaud (10 clk/bit) and 1 Mbaud (60 clk/bit), incl. sync/command bytes |
| `tb_command_decoder` | ✅ PASS | 8-byte packet → command record |
| `tb_command_controller` | ✅ PASS | Command semantics (0x1000 no-start, 0x4000 start/stop, 0x4001 pulse, 0x5000 mode) + 8-point integration sweep with exact counts |
| `tb_command_path_asym` | ✅ PASS | Serial 1 Mbaud RX → decoder → CDC mailbox → controller |
| `tb_detector_capture` | ✅ PASS | 288 RAM writes, ramp values, done/busy |
| `tb_frame_transmitter` | ✅ PASS | Two 600-byte frames: sync/version/length/sequence/metadata/pixels/CRC per frame |
| `tb_python_cosim` | ✅ PASS | Full `spectrometer_top`: 1 Mbaud commands in, 6 Mbaud spectra out; **24 complete frames validated** (20 ramp `pixel[p]=p`, sequence 0→19, then 4 frame-varying frames seq 20→23 alternating bit15 without mixing); every frame CRC-checked |

Notes:

- The preferred 100-frame co-simulation was **not** run; 24 frames exceeds the
  required minimum of 20 (each fully validated). The co-simulation’s bounded
  run is 220 ms of simulated time (≈8 min wall clock in XSim).
- XSim reports blk_mem_gen behavioral “collision detected” notes when port B
  reads address `0x11F` while the last pixel is written; frames nevertheless
  validated, and this is a known property of the preserved design
  (`enb='1'` with the read address held between frames) and of the original
  co-simulation log.
- The first frame captured to `spectra.bin` was independently re-checked with
  `Spectrometer_handler_1.py` parsing logic: sync `a55ac33c`, version 2,
  sequence 0, integration 1000, pixel count 288, pixels 0,1,2,3…,287, CRC valid.

## 4. Synthesis and implementation results

Build command (from project root):

```powershell
& 'K:\2026.1\Vivado\bin\vivado.bat' -mode batch -source build_1m6m.tcl -log build_vivado2.log
```

`build_1m6m.tcl` performs exactly:

```tcl
update_compile_order -fileset sources_1
update_compile_order -fileset sim_1
reset_run synth_1
launch_runs synth_1 -jobs 4
wait_on_run synth_1
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
open_run impl_1
report_timing_summary -delay_type min_max -report_unconstrained
report_cdc -details
report_methodology
report_drc
```

Final status (recorded in `output\build_info.txt`):

- Synthesis: `synth_design Complete! (100%)`
- Implementation: `write_bitstream Complete! (100%)`
- Script exit code 0. (An earlier run exposed two script bugs — a `.bin`
  filename-extension issue and Tcl path splitting on spaces — both fixed in
  `build_1m6m.tcl`; the shipped script was rerun end-to-end successfully.)

## 5. Timing, CDC and DRC findings

From `output\reports\` (regenerated by the successful rerun):

- **Timing:** *All user specified timing constraints are met.*
  WNS **9.444 ns**, TNS 0.000 (0/1919 failing), WHS 0.107 ns, THS 0.000,
  WPWS 7.833 ns. Clocks: `GCLK` 12.000 MHz, `clk_out1_pll` 10.000 MHz,
  `clk_out2_pll` 60.000 MHz, `SP_TRG_CLK` 5.000 MHz (GPIO36) — all defined;
  `unconstrained_internal_endpoints (0)`, `no_clock (0)`.
- **DRC:** 0 checks found, **0 errors** (also 0 errors in the
  `write_bitstream` precondition DRC).
- **CDC (`report_cdc -details`):**
  - CDC-3 Info ×2 — detector-capture toggle synchronizers with `ASYNC_REG`.
  - CDC-15 Warning ×13 — the quasi-static 2-bit `test_mode` from the 10 MHz
    command controller is consumed in the 5 MHz detector clock domain
    (pre-existing behaviour of the preserved `detector_capture`). It is not
    part of the command-record path, which uses the request/acknowledge
    mailbox in `08a_command_cdc.vhd` and produced no unsafe-CDC findings.
    Operationally `test_mode` is set by host command before acquisition
    starts. Recorded here as a known limitation, not changed (see §7).
  - No other CDC findings. The 10 MHz/60 MHz crossings are between
    phase-aligned MMCM outputs; the 5 MHz domain is in its own async group
    per the XDC `set_clock_groups`.
- **Methodology:** TIMING-18 ×12 (ADC inputs GPIO3–GPIO14 have no input-delay
  constraints in the supplied XDC — preserved as supplied; no delays invented)
  and XDCC-1/XDCC-7 (the XDC `create_clock` for `GCLK` overrides the PLL IP’s
  identical scoped clock — pre-existing in the supplied XDC/IP). No other
  methodology violations.

## 6. Generated bitstreams

| File | Size | SHA-256 |
|---|---:|---|
| `output\Spectrometer_1Mcmd_6Mtx_150sps.bit` | 2,192,219 | `d9fdbcdd4492f35beef15b719e4024ea4d41f17b0bdb20db86d9bd545f6326e9` |
| `output\Spectrometer_1Mcmd_6Mtx_150sps.bin` | 2,192,012 | `8b40e40c90d0b020c7298735c0c4f5163584ae45b8797fff263e6911a82e3180` |

The `.bit` is for JTAG/SRAM programming (Vivado Hardware Manager,
openFPGALoader). The `.bin` is for the board’s Quad-SPI configuration flash
(the XDC sets `CONFIG_MODE SPIx4`).

Build record: `output\build_info.txt` · Reports: `output\reports\{timing_summary,cdc,methodology,drc}.rpt` ·
Build console log: `build_console2.log` · Regression logs: `regression_tb_*.log`.

## 7. Exact hardware test commands (to be run by the user on hardware)

Program the FPGA (either file works for SRAM programming):

```bash
openFPGALoader -b cmoda7_35t Spectrometer_1Mcmd_6Mtx_150sps.bin
# or: openFPGALoader -b cmoda7_35t Spectrometer_1Mcmd_6Mtx_150sps.bit
```

Select ramp mode and capture one frame:

```bash
python3 Spectrometer_handler_1.py \
  /dev/cu.usbserial-210328BB24E91 \
  test \
  --mode 1 \
  --command-baud 1000000
```

Acquire 1,000 ramp frames (expect ≈150 spectra/s, 0 CRC/sequence/ramp errors):

```bash
python3 Spectrometer_handler_1.py \
  /dev/cu.usbserial-210328BB24E91 \
  acquire \
  --integration-us 200 \
  --frames 1000 \
  --command-baud 1000000 \
  --spectrum-baud 6000000 \
  --expect-ramp \
  --timeout 5
```

Integration sweep (8 × 100 = 800 spectra; metadata must read
125/250/360/625/850/1250/1875/2500 counts):

```bash
python3 Spectrometer_handler_1.py \
  /dev/cu.usbserial-210328BB24E91 \
  sweep \
  --integration-times 25 50 72 125 170 250 375 500 \
  --frames 100 \
  --command-baud 1000000 \
  --spectrum-baud 6000000 \
  --timeout 5 \
  --csv integration_sweep.csv
```

## 8. Remaining limitations / unverified assumptions

1. **Hardware has not been tested with this build.** No claim is made about
   the measured ≈150 spectra/s on the physical board from this work; the
   ≈149.81 spectra/s figure is the user’s prior physical result for a 6 Mbaud
   configuration. Run §7 on the board to confirm.
2. **USB-UART adapter at 6 Mbaud:** whether the specific FTDI/bridge on the
   Cmod A7 sustains an exact 6 Mbaud divisor in-place on macOS/Linux/Windows
   must be confirmed on hardware (the handler reports the pyserial readback;
   a scope on J18 is definitive). Per the supplied audit history, 10 Mbaud
   was adapter-limited, which is why this version targets 6 Mbaud.
3. **CDC-15 `test_mode` crossing** (above): quasi-static configuration is
   sampled in the detector domain without a synchronizer. Preserved from the
   working supplied design; mode changes take effect as intended when sent
   before starting acquisition (host sequence does this).
4. **No IO timing constraints** on ADC/detector interfaces (TIMING-18):
   preserved from the supplied XDC. Internal timing closes with large margin
   (WNS 9.444 ns), but board-level input timing is not formally constrained.
5. **Scheduler rate is fixed at 150 spectra/s** by design in this version
   (no 900 spectra/s mode, no ping-pong RAM), per the version requirements.
6. **Co-simulation validates 24 frames**, not the preferred 100 (minimum 20
   met). `Spectrometer_handler_1.py` was validated against synthetic frames
   and the simulated `spectra.bin`, not against a live serial port.
7. No git revision exists for the supplied project (not a git repository);
   provenance is recorded by the SHA-256 hashes in this report and in
   `output\build_info.txt`.

## 9. Key file hashes (SHA-256)

```text
src\00_hardware_config.vhd        4c4c75cb1cd2fa3539ff0ffbc05e87c62ad78d0c140f46f228aaee56f39bc0b0
src\01_protocol_config.vhd        fdeca97c58314144bf1fd06d98feead22a67e04ba231c5a45305a36495f15bf3
src\02_protocol_types.vhd         4b90cec7bdf406c97db4c00decead7c562e59dbc8b437165e2cb0f85b9157064
src\03_crc16_pkg.vhd              d49f9b482746255acb47a2108fadb8b8e1342e284b2dd065e0a674d9172ff0ec
src\04_reset_sync.vhd             0263e0d70046b932047d43b757d9acc67c4f4ab7a88999339861d03afb3c3c78
src\05_uart_rx.vhd                ba217c035b81696ad1b5a26889b41caa3f06ad105678da83ca3f7d7134e26603
src\06_uart_tx.vhd                89074ab9e4fd9f0b856b4303a6f11c08dbf56112a8009de9c3f2b89ad8e879e4
src\07_command_decoder.vhd        a2843175d281f94059ecab355736641bb432042cd2c0722ce15a52b2ce0a2f5d
src\08_command_controller.vhd     bf471e5f1da5620788883330bfdcedb3933c979c4314391d87f17c095553228e
src\08a_command_cdc.vhd           3d65814af1254c97bb80d303bf81b95296368fb7e05208cdeacd869e2389a890
src\09_detector_capture.vhd       a64612db88abbb6212f4a98a80c5ef0bc26d5e4f86b06f0b4e57027b50d26eaa
src\10_frame_transmitter.vhd      1657783c69bd4cd302106d93379cc70e7eaa7049d771b091918bf8bc6edbfddc
src\11_spectrometer_top.vhd       dbebe0433ba42fc8b127919376f9990e66620d87a30d1581e39a814a9a0ae466
constrs\Cmod-A7-Master.xdc        a6d3b5b016cfed3c28841d8502ff71ce5137506245f827d2453d99aae0e8d8bf
build_1m6m.tcl                    623471d2265cabdaa2fd9db08e555126c19a74b44bd0e2d5eeb3135d1e6c215b
regression_sim_1m6m.tcl           e8bb2beda0b4956f989ce57c19800c60259304a2e446f4cd6eb3cdd46635f829
host\Spectrometer_handler_1.py    f85f36da09c60a3ee82cb0277a43fc65d2841a23fd171486228870fb4b73f48d
host\spectrometer_host.py         d0a41ef728d4a5502f9583f42bf9031e1d25f06c80c4d9f26442cfb1c13f7737
```

Rebuild at any time from the project root (Vivado 2026.1):

```powershell
& 'K:\2026.1\Vivado\bin\vivado.bat' -mode batch -source build_1m6m.tcl
& 'K:\2026.1\Vivado\bin\vivado.bat' -mode batch -source regression_sim_1m6m.tcl `
  -tclargs 'C:\Users\Karthi\Vivado FPGA Projects\Spectrometer_1Mcmd_6Mtx_150sps\Spectrometer_1Mcmd_6Mtx_150sps.xpr'
```
