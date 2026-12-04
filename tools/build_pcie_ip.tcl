# build_pcie_ip.tcl — generate the 7-series PCIe core for the endpoint.
#
# ORDERING IS LOAD-BEARING (measured, tools/ip_settest.log):
#   set Maximum_Link_Width X4  -> core RESETS Link_Speed to 2.5_GT/s
#   so Link_Speed must be written AFTER the width, never before.
#   Interface_Width is only legal as 128_bit once Link_Speed == 5.0_GT/s,
#   so it must be written AFTER the speed.  Sequence: width -> speed -> iface.
#
# Other measured facts:
#   - User_Clk_Freq is derived by the core (62.5 / 125 / 250) and must not be
#     forced; it is read back instead.
#   - MSIx_Table_BIR / MSIx_PBA_BIR are DISABLED parameters (writes ignored).
#     The core derives them from the BAR geometry: with a 64-bit BAR0 it
#     auto-selects "BAR_1:0", which is the correct encoding for BAR0.
#   - MSI_Vec_Mask is reported disabled; dropped rather than silently ignored.

set part_name "xc7a35tcsg325-2"
set root      [file normalize [file join [file dirname [info script]] .. build pcie_ip]]
set modname   "pcie_7x_0"

file delete -force $root
create_project -force screamer_nvme $root -part $part_name
file mkdir $root/ip
update_ip_catalog -rebuild

create_ip -vlnv xilinx.com:ip:pcie_7x:3.3 -module_name $modname -dir $root/ip
set ip [get_ips $modname]

proc apply {ip name value} {
  if {[catch {set_property $name $value $ip} err]} {
    puts "  ! $name = $value  ($err)"
  } else {
    puts "  + $name = $value"
  }
}

puts "\n================ APPLY (ordered) ================"
# -- structural ------------------------------------------------------------
apply $ip CONFIG.mode_selection       {Advanced}
apply $ip CONFIG.pl_interface         {true}
apply $ip CONFIG.shared_logic_in_core {false}
apply $ip CONFIG.Device_Port_Type     {PCI_Express_Endpoint_device}
apply $ip CONFIG.Ref_Clk_Freq         {100_MHz}

# -- link: width FIRST, then speed, then interface width -------------------
apply $ip CONFIG.Maximum_Link_Width   {X4}
apply $ip CONFIG.Link_Speed           {5.0_GT/s}
apply $ip CONFIG.Interface_Width      {128_bit}

# -- identity: the reference device ----------------------------------------
apply $ip CONFIG.Vendor_ID            {2646}
apply $ip CONFIG.Device_ID            {5017}
apply $ip CONFIG.Subsystem_Vendor_ID  {2646}
apply $ip CONFIG.Subsystem_ID         {5017}
apply $ip CONFIG.Revision_ID          {03}
apply $ip CONFIG.Class_Code_Base      {01}
apply $ip CONFIG.Class_Code_Sub       {08}
apply $ip CONFIG.Class_Code_Interface {02}

# -- BAR0: 16 KiB, 64-bit, non-prefetchable --------------------------------
apply $ip CONFIG.Bar0_Enabled         {true}
apply $ip CONFIG.Bar0_Type            {Memory}
apply $ip CONFIG.Bar0_Scale           {Kilobytes}
apply $ip CONFIG.Bar0_Size            {16}
apply $ip CONFIG.Bar0_64bit           {true}
apply $ip CONFIG.Bar0_Prefetchable    {false}

# -- MSI-X: 16 vectors, table 0x2000, PBA 0x2100 --------------------------
apply $ip CONFIG.MSIx_Enabled         {true}
apply $ip CONFIG.MSIx_Table_Size      {16}
apply $ip CONFIG.MSIx_Table_Offset    {8192}
apply $ip CONFIG.MSIx_PBA_Offset      {8448}

# -- MSI legacy: 8 vectors ---------------------------------------------------
apply $ip CONFIG.MSI_Enabled          {true}
apply $ip CONFIG.MSI_64b              {true}

# -- power management: donor supports D1/D2, No_Soft_Reset ------------------
apply $ip CONFIG.D1_Support           {true}
apply $ip CONFIG.D2_Support           {true}
apply $ip CONFIG.No_Soft_Reset        {true}

# -- extended capabilities -------------------------------------------------
# Donor chain, read directly from config.bin (byte addresses; the Next Cap
# field of each header is authoritative):
#   0x100 AER(0x0001, v2, next 0x158) -> 0x158 0x0019 (next 0x178)
#        -> 0x178 0x0026 (next 0x19C) -> ...
#   There is NO Device Serial Number capability (0x0003) in the donor chain.
#
# CONFIG WINDOWS — PG054 p.230 decides both parameters, and the units are
# DWORD addresses, not bytes:
#   "PCI Configuration Space Pointer: Sets the starting Dword aligned address
#    of the user-definable PCI Compatible Configuration Space. The available
#    DWORD address range is 2Ah - 3Fh."
#   "PCI Express Extended Configuration Space ... enables the routing of
#    Configuration Requests to addresses OUTSIDE the built-in ... range ...
#    with DWORD addresses greater than or equal to the value set."
# The second sentence is the load-bearing one: the core keeps answering its
# own registers. The window only ever covers free space after them.
#
#   PCI_CFG_Space_Addr     = 2A -> dwords 2A..3F = bytes 0xA8..0xFF. PG054
#     Table 2-23 calls that range "Reserved Legacy Configuration Space
#     (Returns 0x00000000)". The core's own last standard capability is MSI-X
#     at 0x9C (ending 0xA7), so this window shadows nothing functional and
#     MSI-X stays under core control — which it must, because the core's
#     interrupt logic reads its own MSI-X Enable bit.
#   EXT_PCI_CFG_Space_Addr = 43 -> byte 0x10C. With every other optional
#     extended capability disabled, the core's built-in extended space is the
#     DSN capability alone at 0x100..0x10B, and updateModel_c_dsn_next_ptr
#     sets its Next Cap field to EXT_PCI_CFG_Space_Addr*4 = 0x10C. That is
#     the bridge: the host walks 0x100 (DSN) -> 0x10C (user logic). The
#     shadow image relocates the donor's AER block from 0x100 to 0x10C, so
#     the chain then continues with the donor's own caps from 0x158 onward.
#
#   AER is left OFF in the core on purpose. With AER enabled the core places
#   it at 0x10C (updateModel_c_last_cfg_dw -> 0x144) and owns the chain's
#   continuation, which we cannot steer. AER is served from the shadow image
#   instead, so the host still sees an AER capability carrying the donor's
#   register values.
#
#   Known, documented limitation: the DSN capability at 0x100 is unavoidable
#   because the IP requires DSN_Enabled to unlock this window, and the donor
#   has no DSN. Its Next Cap field is what makes the shadow reachable at all.
apply $ip CONFIG.DSN_Enabled          {true}
apply $ip CONFIG.AER_Enabled          {false}
apply $ip CONFIG.PCI_CFG_Space        {true}
apply $ip CONFIG.PCI_CFG_Space_Addr   {2A}
apply $ip CONFIG.EXT_PCI_CFG_Space    {true}
apply $ip CONFIG.EXT_PCI_CFG_Space_Addr {43}

puts "\n================ READ BACK ================"
foreach k {CONFIG.Maximum_Link_Width CONFIG.Link_Speed CONFIG.Interface_Width
           CONFIG.User_Clk_Freq CONFIG.Ref_Clk_Freq
           CONFIG.Vendor_ID CONFIG.Device_ID CONFIG.Subsystem_Vendor_ID
           CONFIG.Subsystem_ID CONFIG.Revision_ID
           CONFIG.Class_Code_Base CONFIG.Class_Code_Sub CONFIG.Class_Code_Interface
           CONFIG.Bar0_Size CONFIG.Bar0_Scale CONFIG.Bar0_64bit CONFIG.Bar0_Type
           CONFIG.MSIx_Enabled CONFIG.MSIx_Table_Size
           CONFIG.MSIx_Table_Offset CONFIG.MSIx_PBA_Offset CONFIG.MSIx_Table_BIR
           CONFIG.MSI_Enabled CONFIG.MSI_64b
           CONFIG.DSN_Enabled CONFIG.AER_Enabled
           CONFIG.PCI_CFG_Space CONFIG.PCI_CFG_Space_Addr
           CONFIG.EXT_PCI_CFG_Space CONFIG.EXT_PCI_CFG_Space_Addr
           CONFIG.D1_Support CONFIG.D2_Support CONFIG.No_Soft_Reset} {
  if {[catch {get_property $k $ip} v] == 0} { puts [format "  %-34s = %s" $k $v] }
}

puts "\n================ GENERATE ================"
if {[catch {generate_target {instantiation_template synthesis simulation} $ip} err]} {
  puts "GENERATE FAILED: $err"
  exit 1
}
puts "generate_target OK"

foreach pat {*.veo *.vho} {
  foreach f [glob -nocomplain -directory $root/ip -types f $pat] {
    puts "  $f"
  }
}
puts "\nDONE"
exit
