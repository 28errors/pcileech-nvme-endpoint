# user_clock.tcl — constrain the 125 MHz user clock domain.
#
# WHY THIS IS A HOOK AND NOT PART OF THE XDC
# ------------------------------------------
# The user clock is generated inside the PCIe IP from the transceiver. The IP is
# an out-of-context core, so its generated-clock relationship never reaches the
# top level, and a `create_clock` in the XDC is evaluated while the design is
# still being linked: `get_pins` on the IP instance does not resolve yet, the
# constraint is silently dropped, and the whole ~10k-register domain goes untimed
# (the timing report then says "met" while covering only 31 endpoints).
#
# This script runs as STEPS.PLACE_DESIGN.TCL.PRE, after the netlist is loaded, so
# the pin resolves and the clock is real. It errors out rather than silently
# skipping, because an untimed domain that reports "met" is worse than a failure.

set net [get_nets -quiet user_clk]
if {![llength $net]} {
  error "user_clock.tcl: net user_clk not found; the 125 MHz domain would be untimed"
}
create_clock -name user_clk_125 -period 8.000 [get_nets user_clk]
puts "USER_CLOCK: user_clk_125 constrained on the BUFG output net"
