# elab_top.tcl — elaborate the full NVMe endpoint against the real generated core.
#
# Same recipe as tools/elab_check.tcl, extended to the whole design:
#   * every rtl/*.sv is added (order is resolved by update_compile_order; the
#     SystemVerilog package must precede its importers)
#   * top is nvme_top, not pcie_wrapper
#   * the working directory is moved to rtl/rom for the duration of
#     synth_design so nvme_cfg_responder's $readmemh("config_shadow.mem")
#     resolves. The real build copies the same file into its run directory.
#
# Reminder: the generated `sim/pcie_7x_0.v` declares a second module pcie_7x_0
# and MUST NOT be added, or elaboration fails with a duplicate module.

set root  [file normalize [file join [file dirname [info script]] ..]]
set proj  [file join $root build pcie_ip screamer_nvme.xpr]
set rtl   [file join $root rtl]
set ipdir [file join $root build pcie_ip ip pcie_7x_0]

open_project $proj

if {[llength [get_files -quiet "$rtl/donor_fp_pkg.sv"]] == 0} {
  add_files -norecurse -fileset sources_1 [list "$rtl/donor_fp_pkg.sv"]
}
set pkgobj [get_files -quiet "$rtl/donor_fp_pkg.sv"]
if {[llength $pkgobj] > 0} {
  set_property file_type SystemVerilog [lindex $pkgobj 0]
}

foreach f [lsort [glob -nocomplain -directory $rtl -types f *.sv]] {
  if {[llength [get_files -quiet $f]] == 0} {
    add_files -norecurse -fileset sources_1 [list $f]
  }
  set fobj [get_files -quiet $f]
  if {[llength $fobj] > 0} {
    set_property file_type SystemVerilog [lindex $fobj 0]
  }
}

set_property top nvme_top [get_filesets sources_1]

# --- generated core RTL as plain sources ------------------------------------
set ip_srcs [concat \
  [list "$ipdir/synth/pcie_7x_0.v"] \
  [lsort [glob -nocomplain -directory "$ipdir/source" -types f *.v]]]

puts "ELAB: adding [llength $ip_srcs] core source files"
foreach f $ip_srcs {
  if {[llength [get_files -quiet $f]] == 0} {
    add_files -norecurse -fileset sources_1 [list $f]
  }
  set fobj [get_files -quiet $f]
  if {[llength $fobj] > 0} {
    set_property file_type Verilog [lindex $fobj 0]
  }
}

update_compile_order -fileset sources_1

set here [pwd]
cd "$rtl/rom"

puts "\n================ ELABORATE ================"
if {[catch {synth_design -rtl -name rtl_1} err]} {
  cd $here
  puts "ELABORATE FAILED:\n$err"
  exit 1
}
cd $here
puts "ELABORATE OK"

set cells [get_cells -hier -quiet -filter {REF_NAME == pcie_7x_0}]
puts "ELAB: pcie_7x_0 instances = [llength $cells]"
foreach c $cells {
  puts "ELAB:   $c has [llength [get_pins -quiet -of_objects $c]] pins"
}
exit
