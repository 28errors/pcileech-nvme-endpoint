# build_bitstream.tcl — build using the PCIe core as a synthesised IP.
#
# WHY THE IP FLOW AND NOT "GENERATED RTL AS SOURCES"
# --------------------------------------------------
# Adding the generated core RTL (synth/pcie_7x_0.v + source/*.v) as ordinary
# sources elaborates and simulates, but it does NOT survive synthesis correctly:
# the core's soft AXI datapath is optimised away, which leaves the user logic
# with no path to a primary output, so the user logic is removed too and the
# bitstream contains only the hard blocks and the LED counter.
#
# Measured, first build in that flow: 18 LUTs / 43 FFs / 8 RAMB36 (all core BRAM),
# with s_axis_tx_tdata tied to GND and no user_clk net at all.
#
# With the .xci synthesised out of context by the normal run flow, the same top
# level gives 6388 LUTs / 9994 FFs / 37 RAMB36, and every instance survives,
# including the 28-RAMB LBA backend.

set root  [file normalize [file join [file dirname [info script]] ..]]
set build "$root/build/ipflow"
set xci   "$root/build/pcie_ip/ip/pcie_7x_0/pcie_7x_0.xci"

file delete -force $build
file mkdir $build
foreach f [glob "$root/rtl/rom/*.mem"] { file copy -force $f $build }
cd $build

create_project -force ipflow $build -part xc7a35tcsg325-2

set rtl_sv [glob -directory "$root/rtl" -types f *.sv]
add_files -norecurse $rtl_sv
set_property file_type SystemVerilog [get_files -quiet $rtl_sv]

# import_files copies the IP into the project so its products are generated here.
import_files -norecurse [list $xci]

add_files -fileset constrs_1 -norecurse [list "$root/constrs/screamer_m2_pins.xdc"]

set_property top nvme_top [get_filesets sources_1]
update_compile_order -fileset sources_1

# Synthesis must fully flatten the user hierarchy. With the default "rebuilt"
# setting, Vivado gives every module its own copy of the user clock net
# (i_admin/user_clk_out, i_bar0/user_clk_out, ...) with hundreds of loads and NO
# driver, while the real clock drives only 14 loads. The whole user domain is
# then unclocked: opt_design removes it and timing analysis reports no endpoints.
set_property STEPS.SYNTH_DESIGN.ARGS.FLATTEN_HIERARCHY full [get_runs synth_1]

# Stage the $readmemh files where the synthesis run actually executes.
add_files -fileset utils_1 -norecurse [list "$root/tools/copy_roms.tcl"]
set_property STEPS.SYNTH_DESIGN.TCL.PRE "$root/tools/copy_roms.tcl" [get_runs synth_1]

puts "\n================ SYNTHESIS (IP FLOW) ================"
launch_runs synth_1 -jobs 8
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
  puts "SYNTHESIS FAILED: [get_property STATUS [get_runs synth_1]]"
  exit 1
}
open_run synth_1
puts "SYNTHESIS OK"
report_utilization -hierarchical -file "$build/hier.rpt"
write_checkpoint -force "$build/post_synth.dcp"

puts "\n================ IMPLEMENTATION ================"
# opt_design is disabled deliberately. On this design it propagates the whole
# user + AXI datapath to constants and removes ~16k cells, leaving 18 LUTs and
# 43 registers, while place_design keeps 6367 LUTs / 9994 registers from the same
# post-synthesis netlist. The netlist is connected (IS_CONNECTED=1 on the core's
# s_axis_tx pins, the IP is not a black box and pcie_top_i carries 692 registers),
# so the pruning is an opt_design pathology, not dead logic. Place and route do
# their own optimisation.
set_property STEPS.OPT_DESIGN.IS_ENABLED false [get_runs impl_1]
add_files -fileset utils_1 -norecurse [list "$root/tools/user_clock.tcl"]
set_property STEPS.PLACE_DESIGN.TCL.PRE "$root/tools/user_clock.tcl" [get_runs impl_1]

launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
  puts "IMPLEMENTATION FAILED: [get_property STATUS [get_runs impl_1]]"
  exit 1
}
puts "IMPLEMENTATION OK"

open_run impl_1
report_utilization   -file "$build/utilization.rpt"
report_timing_summary -file "$build/timing.rpt" -delay_type max
report_drc           -file "$build/drc.rpt"
puts "BITSTREAM: [get_property DIRECTORY [get_runs impl_1]]/nvme_top.bit"
exit
