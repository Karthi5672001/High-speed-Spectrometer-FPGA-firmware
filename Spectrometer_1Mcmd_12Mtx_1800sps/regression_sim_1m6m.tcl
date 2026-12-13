# -------------------------------------------------------------------------------
# regression_sim_1m6m.tcl
#
# PURPOSE:
#   Run the full simulation regression for Spectrometer_1Mcmd_12Mtx_1800sps
#   (1 Mbaud commands / 6 Mbaud spectra / 1800 spectra/s, ping-pong).
#
# HOW TO RUN (batch):
#   vivado -mode batch -source regression_sim_1m6m.tcl -tclargs <path-to>.xpr
#
#   Each testbench is elaborated, run for a bounded time, and classified
#   PASS/FAIL from its log. Logs are written to regression_<tb>.log in the
#   directory Vivado was started from; spectra.bin from tb_python_cosim is
#   written to the xsim working directory.
# -------------------------------------------------------------------------------

if {$argc > 0} {
    open_project [lindex $argv 0]
}

set project_dir [get_property directory [current_project]]
puts "Regression starting in project: $project_dir"

foreach ip_name {pll blk_mem_gen_0 blk_mem_gen_1} {
    catch { generate_target all [get_ips $ip_name] }
    puts "IP simulation targets ensured for: $ip_name"
}

proc run_tb {tb_name sim_time} {
    puts "\n=============================================================="
    puts "RUNNING $tb_name (bounded run: $sim_time)"
    puts "=============================================================="

    set file_obj [get_files -quiet *${tb_name}.vhd]

    if {[llength $file_obj] == 0} {
        puts "ERROR: cannot find ${tb_name}.vhd in the project"
        return 0
    }

    catch { set_property is_enabled true $file_obj }
    catch { set_property used_in_simulation true $file_obj }
    catch { set_property file_type {VHDL 2008} $file_obj }

    set_property top $tb_name [get_filesets sim_1]
    set_property -name {xsim.simulate.runtime} -value {0ns} -objects [get_filesets sim_1]

    catch { close_sim -force }
    launch_simulation
    run $sim_time

    set sim_dir "[get_property directory [current_project]]/[get_property name [current_project]].sim/sim_1/behav/xsim"
    set xsim_log "$sim_dir/simulate.log"
    set dest_log "regression_${tb_name}.log"

    if {[file exists $xsim_log]} {
        file copy -force $xsim_log $dest_log
    } else {
        puts "ERROR: Could not find $xsim_log"
        catch { close_sim -force }
        return 0
    }

    catch { close_sim -force }

    set fh [open $dest_log r]
    set log_text [read $fh]
    close $fh

    set passed [expr {[string first "PASSED" $log_text] >= 0}]
    set failed [expr {[string first "FAILURE" $log_text] >= 0 || \
                      [string first "FATAL"  $log_text] >= 0}]

    if {$passed && !$failed} {
        puts "RESULT: $tb_name  ->  PASS"
        return 1
    } else {
        puts "RESULT: $tb_name  ->  FAIL (see $dest_log)"
        return 0
    }
}

update_compile_order -fileset sim_1
update_compile_order -fileset sources_1

set results ""

# 1. UART loopback at 6 Mbaud (spectrum) and 1 Mbaud (command)
lappend results [run_tb tb_uart_loopback      2ms]
# 2. Command decoder (byte level; serial timing covered by #3/#7)
lappend results [run_tb tb_command_decoder    1ms]
# 3. Command controller semantics + integration-time sweep metadata
lappend results [run_tb tb_command_controller 1ms]
# 4. UART RX -> decoder -> CDC -> controller at 1 Mbaud (covers CDC test)
lappend results [run_tb tb_command_path_asym  2ms]
# 5. Detector capture + RAM writes (288 pixels)
lappend results [run_tb tb_detector_capture   2ms]
# 6. Frame transmitter: two frames, sequence + CRC per frame
lappend results [run_tb tb_frame_transmitter  5ms]
# 7. Full asymmetric co-simulation of spectrometer_top:
#    commands at 1 Mbaud, spectra decoded at 6 Mbaud, ping-pong overlap,
#    24 frames validated (20 deterministic ramp + 4 frame-varying ramp).
lappend results [run_tb tb_python_cosim      80ms]

set n_pass 0
foreach r $results { if {$r} { incr n_pass } }

puts "\n=============================================================="
puts "REGRESSION SUMMARY: $n_pass / [llength $results] testbenches PASSED"
puts "=============================================================="

if {$n_pass != [llength $results]} {
    error "Regression FAILED: see regression_<tb>.log files for details"
}
