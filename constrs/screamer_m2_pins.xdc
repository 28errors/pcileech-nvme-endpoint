# screamer_m2_pins.xdc
# LambdaConcept Screamer M.2 — physical pin constraints for the PCIe edge.
#
# Pinout for the LambdaConcept Screamer M.2 carrier (part xc7a35tcsg325-2).
# Verify against your board schematic before use.
#
# This file carries ONLY the pins this NVMe endpoint needs.
# The vendor file additionally constrains the onboard FT601 USB3 FIFO
# (ft601_data[0..31], ft601_be, ft601_*_n, ft601_clk) — not used here.
#
# PART: xc7a35tcsg325-2  (set in the build tcl, not here)

# ---------------------------------------------------------------------------
# Board oscillator (100 MHz) — system clock for the register/logic domain
# ---------------------------------------------------------------------------
set_property PACKAGE_PIN R2 [get_ports clk]
set_property IOSTANDARD LVCMOS33 [get_ports clk]
create_clock -period 10.000 -name net_clk -waveform {0.000 5.000} [get_ports clk]

# ---------------------------------------------------------------------------
# PCIe reference clock from the M.2 edge: 100 MHz differential, bank 216
# ---------------------------------------------------------------------------
set_property PACKAGE_PIN D6 [get_ports pcie_clk_p]
set_property PACKAGE_PIN D5 [get_ports pcie_clk_n]
create_clock -name pcie_sys_clk_p -period 10.0 [get_nets pcie_clk_p]

# ---------------------------------------------------------------------------
# User clock domain, 125 MHz (Gen2 x4, 128-bit interface).
#
# NOT constrained here: a create_clock in an XDC is evaluated before the IP's
# pins resolve, so it would be dropped silently and the domain would go untimed.
# The build applies it from tools/user_clock.tcl as a pre-place hook instead.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# PCIe sideband
#   pcie_perst_n : PERST# from the slot (async reset for the whole core)
#   pcie_present : board strap — VERIFY on hardware, see note at bottom
#   pcie_wake_n  : WAKE# (unused by NVMe; constrained so it is not left floating)
# ---------------------------------------------------------------------------
set_property PACKAGE_PIN M1 [get_ports pcie_perst_n]
set_property PACKAGE_PIN K1 [get_ports pcie_present]
set_property PACKAGE_PIN L2 [get_ports pcie_wake_n]
set_property IOSTANDARD LVCMOS33 [get_ports {pcie_present pcie_perst_n pcie_wake_n}]

# ---------------------------------------------------------------------------
# PCIe hard block and transceiver placement are owned by the IP.
#
# The IP's synthesised netlist already places the four channels (pipe_lane[0..3]
# at GTPE2_CHANNEL_X0Y3..X0Y0) and the PCIE_2 block at PCIE_X0Y0. Re-stating a
# placement here conflicts: the vendor XDC's "lane 0 -> X0Y2" collides with
# pipe_lane[1], because the IP numbers lanes in the opposite order.
#
# Read this as a bring-up check, not a build constraint: if the link trains at
# x1 or not at all, compare the vendor lane order with the IP's. Do not add a
# LOC for a single lane - it cannot be satisfied while the other three are
# already placed.
# ---------------------------------------------------------------------------

set_property PACKAGE_PIN E4 [get_ports pcie_rx_p[0]]
set_property PACKAGE_PIN E3 [get_ports pcie_rx_n[0]]
set_property PACKAGE_PIN H2 [get_ports pcie_tx_p[0]]
set_property PACKAGE_PIN H1 [get_ports pcie_tx_n[0]]

# ---------------------------------------------------------------------------
# Lanes 1..3 — ENABLED. Board is wired x4 and the part can drive it.
#
# Verified 2026-12-02 on xc7a35tcsg325-2 by synthesizing a probe design and
# enumerating sites:
#     GTPE2_CHANNEL_X0Y0 .. X0Y3   -> 4 channels, one quad
#     GTPE2_COMMON_X0Y0            -> 1 quad, single refclk domain
# So all four lanes live in quad X0 with lane 0 at X0Y2. x4 is reachable.
# Vivado derives the channel LOCs for lanes 1..3 from the lane-0 LOC once the
# PCIe IP is built for 4 lanes — do not hand-place them.
#
# Link speed: Artix-7 GTP is Gen2 (5 GT/s) maximum. Negotiated link will be
# Gen2 x4. Width matches the donor; speed does not. See note 3.
# ---------------------------------------------------------------------------
set_property PACKAGE_PIN A4 [get_ports pcie_rx_p[1]]
set_property PACKAGE_PIN A3 [get_ports pcie_rx_n[1]]
set_property PACKAGE_PIN F2 [get_ports pcie_tx_p[1]]
set_property PACKAGE_PIN F1 [get_ports pcie_tx_n[1]]

set_property PACKAGE_PIN C4 [get_ports pcie_rx_p[2]]
set_property PACKAGE_PIN C3 [get_ports pcie_rx_n[2]]
set_property PACKAGE_PIN D2 [get_ports pcie_tx_p[2]]
set_property PACKAGE_PIN D1 [get_ports pcie_tx_n[2]]

set_property PACKAGE_PIN G4 [get_ports pcie_rx_p[3]]
set_property PACKAGE_PIN G3 [get_ports pcie_rx_n[3]]
set_property PACKAGE_PIN B2 [get_ports pcie_tx_p[3]]
set_property PACKAGE_PIN B1 [get_ports pcie_tx_n[3]]

# ---------------------------------------------------------------------------
# Status LEDs (bring-up only; not present in the final NVMe-facing design)
# ---------------------------------------------------------------------------
set_property PACKAGE_PIN V17 [get_ports user_ld1]
set_property PACKAGE_PIN U17 [get_ports user_ld2]
set_property IOSTANDARD LVCMOS33 [get_ports {user_ld1 user_ld2}]

# ---------------------------------------------------------------------------
# Bitstream / bank configuration — vendor values, do not change
# ---------------------------------------------------------------------------
set_property CFGBVS Vcco [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.SPI_FALL_EDGE YES [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 66 [current_design]

# ---------------------------------------------------------------------------
# NOTES
#
# 1) pcie_present (K1): in the M.2 form factor there is no PRSNT# pin like
#    desktop PCIe. The design treats this signal as a board strap.
#    If the link refuses to train on
#    hardware, check this signal's level FIRST — before touching RTL.
#
# 2) x4 feasibility: RESOLVED. Probe on 2026-12-02 returned
#        GTPE2_CHANNEL : 4   (X0Y0, X0Y1, X0Y2, X0Y3)
#        GTPE2_COMMON  : 1   (X0Y0)
#    Four channels in a single quad, with the vendor's lane-0 channel X0Y2
#    inside it. x4 is usable. Note get_sites REQUIRES an elaborated/synthesized
#    design (or at least a loaded part) — in an empty in-memory project it
#    returns nothing and errors with "No open design". That false empty result
#    is what the first probe produced; it did not mean the channels were absent.
#
# 3) Link speed (structural, not fixable in RTL):
#    The donor Kingston NV2 reports LNKCAP = 16 GT/s x4 (0x0045F044 at 0x7C)
#    and LNKCAP2 / LNKSTA = 8 GT/s x4 negotiated. Artix-7 GTP cannot exceed
#    5 GT/s, so LNKCAP from this board will read 5 GT/s x4 and LNKSTA will
#    match. Unlike VID/DID/SSID, the Link Capabilities register is produced by
#    the PCIe hard IP from the IP configuration — it cannot be shadowed from a
#    config-space ROM the way the ID fields can. The speed gap is therefore
#    visible in hardware and is a deliberate, documented limitation.
# ---------------------------------------------------------------------------
