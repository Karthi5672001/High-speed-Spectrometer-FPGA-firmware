# -------------------------------------------------------------------------------
# build_1m6m.tcl
#
# Create (if needed) and build the Spectrometer_1Mcmd_8Mtx_1100sps project:
#   1 Mbaud host->FPGA commands / 6 Mbaud FPGA->host spectra / 1100 spectra/s (ping-pong RAM)
#   Digilent Cmod A7-35T (XC7A35T-1CPG236C)
#
# Usage (batch):
#   vivado -mode batch -source build_1m6m.tcl -log build_console.log
#
# This script must live in the project root directory
# (Spectrometer_1Mcmd_8Mtx_1100sps). It creates/sources the Vivado project
# there, runs synthesis and implementation, writes timing/CDC/methodology/
# DRC reports and both bitstream formats:
#   output/Spectrometer_1Mcmd_8Mtx_1100sps.bit
#   output/Spectrometer_1Mcmd_8Mtx_1100sps.bin
# and a build_info.txt record. It errors out if synthesis, implementation,
# or timing checks fail; it never reports success for a failed build.
# -------------------------------------------------------------------------------

set proj_name "Spectrometer_1Mcmd_8Mtx_1100sps"
set part_name "xc7a35tcpg236-1"

set script_path [info script]
set script_dir  [file dirname [file normalize $script_path]]
set xpr_path    [file join $script_dir "${proj_name}.xpr"]
set out_dir     [file join $script_dir "output"]
set rpt_dir     [file join $out_dir "reports"]
file mkdir $rpt_dir

puts "BUILD: project root = $script_dir"
puts "BUILD: Vivado version = [version -short] ([version])"
puts "BUILD: part = $part_name"

if {[file exists $xpr_path]} {
    puts "BUILD: opening existing project $xpr_path"
    open_project $xpr_path
} else {
    # create_project <name> <path> creates <path>/<name>.xpr with its
    # project directories (<name>.srcs, <name>.runs, ...) under <path>.
    # Pass the script directory itself so the project is self-contained.
    create_project $proj_name $script_dir -part $part_name -force
    puts "BUILD: created project $xpr_path"
}

# ---------------------------------------------------------------------------
# Sources (explicit compile order; same file names as the supplied project)
# ---------------------------------------------------------------------------
if {[llength [get_files -quiet -of_objects [get_filesets sources_1] *.vhd]] == 0} {
    set src_order {
        00_hardware_config.vhd
        01_protocol_config.vhd
        02_protocol_types.vhd
        03_crc16_pkg.vhd
        04_reset_sync.vhd
        05_uart_rx.vhd
        06_uart_tx.vhd
        07_command_decoder.vhd
        08_command_controller.vhd
        08a_command_cdc.vhd
        09_detector_capture.vhd
        10_frame_transmitter.vhd
        11_spectrometer_top.vhd
    }
    foreach f $src_order {
        add_files -norecurse -fileset sources_1 [list [file join $script_dir "src" $f]]
    }
    add_files -norecurse -fileset sources_1 [list [file join $script_dir "ip" "pll" "pll.xci"]]
    add_files -norecurse -fileset sources_1 [list [file join $script_dir "ip" "blk_mem_gen_0" "blk_mem_gen_0.xci"]]
    add_files -norecurse -fileset sources_1 [list [file join $script_dir "ip" "blk_mem_gen_1" "blk_mem_gen_1.xci"]]
    add_files -norecurse -fileset constrs_1 [list [file join $script_dir "constrs" "Cmod-A7-Master.xdc"]]
}

set_property top spectrometer_top [get_filesets sources_1]
set_property top_lib xil_defaultlib [get_filesets sources_1]
set_property target_language VHDL [current_project]

# Simulation sources
if {[llength [get_files -quiet -of_objects [get_filesets sim_1] *.vhd]] == 0} {
    set sim_files {
        tb_uart_loopback.vhd
        tb_command_decoder.vhd
        tb_command_controller.vhd
        tb_command_path_asym.vhd
        tb_detector_capture.vhd
        tb_frame_transmitter.vhd
        tb_python_cosim.vhd
    }
    foreach f $sim_files {
        add_files -norecurse -fileset sim_1 [list [file join $script_dir "sim" $f]]
    }
}
foreach f [get_files -of_objects [get_filesets sim_1] *.vhd] {
    catch { set_property file_type {VHDL 2008} $f }
}
set_property top tb_python_cosim [get_filesets sim_1]

# Generate IP products (PLL Clocking Wizard + spectrum block RAM), unchanged XCI.
foreach ip_name {pll blk_mem_gen_0 blk_mem_gen_1} {
    generate_target all [get_ips $ip_name]
    puts "BUILD: generated IP products for $ip_name"
}

update_compile_order -fileset sources_1
update_compile_order -fileset sim_1

# ---------------------------------------------------------------------------
# Synthesis
# ---------------------------------------------------------------------------
reset_run synth_1
launch_runs synth_1 -jobs 4
wait_on_run synth_1

set synth_status [get_property STATUS [get_runs synth_1]]
set synth_prog   [get_property PROGRESS [get_runs synth_1]]
puts "BUILD: synth_1 STATUS=$synth_status PROGRESS=$synth_prog"
if {!([string match "*Complete*" $synth_status] && [string match "100%*" $synth_prog])} {
    error "BUILD FAILED: synthesis did not complete (STATUS=$synth_status PROGRESS=$synth_prog)"
}

# ---------------------------------------------------------------------------
# Implementation to write_bitstream
# ---------------------------------------------------------------------------
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1

set impl_status [get_property STATUS [get_runs impl_1]]
set impl_prog   [get_property PROGRESS [get_runs impl_1]]
puts "BUILD: impl_1 STATUS=$impl_status PROGRESS=$impl_prog"
if {!([string match "*Complete*" $impl_status] && [string match "100%*" $impl_prog])} {
    error "BUILD FAILED: implementation did not complete (STATUS=$impl_status PROGRESS=$impl_prog)"
}

# ---------------------------------------------------------------------------
# Reports + named bitstreams
# ---------------------------------------------------------------------------
open_run impl_1

report_timing_summary -delay_type min_max -report_unconstrained \
    -file [file join $rpt_dir "timing_summary.rpt"]
report_cdc -details -file [file join $rpt_dir "cdc.rpt"]
report_methodology -file [file join $rpt_dir "methodology.rpt"]
report_drc -file [file join $rpt_dir "drc.rpt"]

set timing_text [report_timing_summary -delay_type min_max -report_unconstrained -return_string]
if {![string match "*All user specified timing constraints are met*" $timing_text]} {
    error "BUILD FAILED: timing constraints are not met (see output/reports/timing_summary.rpt)"
}
puts "BUILD: timing constraints met"

write_bitstream -force -file [file join $out_dir "${proj_name}.bit"]
# NOTE: Vivado requires the -file argument to keep its .bit extension even
# when -bin_file is set; the .bin is written next to it with the same base name.
write_bitstream -force -bin_file -file [file join $out_dir "${proj_name}.bit"]

# ---------------------------------------------------------------------------
# Build record
# ---------------------------------------------------------------------------
set info_path [file join $out_dir "build_info.txt"]
set fh [open $info_path w]
puts $fh "Spectrometer_1Mcmd_8Mtx_1100sps build record"
puts $fh "Date (local)          : [clock format [clock seconds] -format {%Y-%m-%d %H:%M:%S}]"
puts $fh "Vivado version        : [version]"
puts $fh "FPGA part             : $part_name (Digilent Cmod A7-35T, XC7A35T-1CPG236C)"
puts $fh "Source revision       : none (supplied project is not a git repository; see BUILD_REPORT.md)"
puts $fh "Command baud (RX)     : 1000000 (COMMAND_CLKS_PER_BIT=60 @ 60 MHz)"
puts $fh "Spectrum baud (TX)    : 8000000 (7.5 avg clocks/bit fractional @ 60 MHz)"
puts $fh "Scheduler rate        : 1100 spectra/s (TARGET_FRAME_PERIOD_CYCLES=9090 @ 10 MHz)"
puts $fh "Minimum integration   : 10 us (MIN_INTEGRATION_US); default 200 us; max 20000000 us"
puts $fh "Pixels                : 288; frame 600 bytes; protocol v2; FEC none; CRC-16/CCITT-FALSE"
puts $fh "Synthesis status      : $synth_status ($synth_prog)"
puts $fh "Implementation status : $impl_status ($impl_prog)"
puts $fh "Timing                : all user specified timing constraints are met"
puts $fh "Bitstream (.bit)      : [file join $out_dir "${proj_name}.bit"]"
puts $fh "Bitstream (.bin)      : [file join $out_dir "${proj_name}.bin"]"
puts $fh "Reports               : [file join $rpt_dir "timing_summary.rpt"]"
puts $fh "                        [file join $rpt_dir "cdc.rpt"]"
puts $fh "                        [file join $rpt_dir "methodology.rpt"]"
puts $fh "                        [file join $rpt_dir "drc.rpt"]"
close $fh

puts "BUILD SUCCEEDED: [file join $out_dir "${proj_name}.bit"]"
puts "BUILD SUCCEEDED: [file join $out_dir "${proj_name}.bin"]"
