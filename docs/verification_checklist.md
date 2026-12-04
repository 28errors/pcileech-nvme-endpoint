# Verification checklist

Every item is stated so it can be marked pass or fail without interpretation.
Section 0 is simulation and can be run now; sections 1+ need hardware.

## 0. Simulation (no board)

Fastest path: `powershell -ExecutionPolicy Bypass -File tools\run_sims.ps1`.
It builds and runs every bench in its own `build/sim_*` directory, copies the
`.mem` files each one needs, and prints one line per bench. Expect:

```
PASS  framer
PASS  cfg
PASS  bar0
PASS  hm
PASS  admin
PASS  io
ALL BENCHES PASSED
```

Individually, with `xvlog -sv` / `xelab` / `xsim` run from a directory that
contains the required `.mem` files:

| # | bench | sources | required mem | expected |
|---|-------|---------|--------------|----------|
| 0.1 | framer | `rtl/tlp_rx_framer.sv sim/tb_tlp_rx_framer.sv` | none | `PASS: tlp_rx_framer, 7 packets` |
| 0.2 | config responder | `rtl/nvme_cfg_responder.sv sim/tb_nvme_cfg_responder.sv` | `config_shadow.mem` | `PASS: nvme_cfg_responder, 23 completions` |
| 0.3 | BAR0 | `rtl/donor_fp_pkg.sv rtl/nvme_regs.sv rtl/nvme_bar0.sv sim/tb_nvme_bar0.sv` | none | `PASS: nvme_bar0, 13 completions` |
| 0.4 | host memory | `rtl/nvme_host_mem.sv sim/tb_nvme_host_mem.sv` | none | `PASS: nvme_host_mem` |
| 0.5 | admin | `rtl/nvme_admin.sv sim/tb_nvme_admin.sv` | `id_ctrl/id_ns/log_01,02,03,05,06` | `PASS: nvme_admin, 5 completions` |
| 0.6 | NVM | `rtl/nvme_io.sv rtl/nvme_lba_ram.sv sim/tb_nvme_io.sv` | none | `PASS: nvme_io, 6 completions, 6 irq` |

Elaboration of the whole design against the generated core:

```
vivado -mode batch -source tools/elab_top.tcl
```

Require `ELABORATE OK` and `ELAB: pcie_7x_0 instances = 1`.

## 1. Build

- [ ] 1.0 `vivado -mode batch -source tools/build_bitstream.tcl` completes with
      `SYNTHESIS OK`, `IMPLEMENTATION OK` and `BITSTREAM:`.
- [ ] 1.0a The route report shows roughly 6.3k LUTs and 37 RAMB36. If it shows
      tens of LUTs and 8 RAMB36, the design was pruned: either the PCIe core
      was synthesised as plain RTL instead of as an IP, or `opt_design` was
      left enabled. See `docs/design.md` section 6.
- [ ] 1.0b **Open item, do not assume this passes.** The build reports
      "constraints met" but only covers a small number of endpoints. The
      125 MHz user domain has no reported endpoints in some tool versions
      even though `user_clk_125` is defined. Before trusting the build, get
      the user domain analysed and confirm WNS for it.
- [ ] 1.1 All four lanes' `pcie_tx_p/n` and `pcie_rx_p/n` are constrained to
      the pins in `constrs/screamer_m2_pins.xdc`; no lane is left
      unconstrained.
- [ ] 1.2 `refclk` reaches `IBUFDS_GTE2` on the correct bank; the core's
      `sys_clk` is a 100 MHz differential pair on `pcie_clk_p/n`.
- [ ] 1.3 `perst_n` is on the M.2 reset pin, not a board button.
- [ ] 1.4 The board is in a slot that supplies 3.3 V and the M.2 Key M pinout
      is not reversed. Never insert or remove the card with the machine
      powered.
- [ ] 1.5 A spare machine is used. The endpoint reads and writes the host
      memory that the NVMe driver maps for it; do not install it in a machine
      you care about.

## 2. Link and enumeration

- [ ] 2.1 `lspci -nnvv` lists the device at class `010802` with vendor/device
      `2646:5017` and subsystem `2646:5017`.
- [ ] 2.2 `lspci -vv -s <bdf>` shows `LnkSta: Speed 5GT/s, Width x4`.
      If it trained at x2 or x1, check `initial_link_width` and the lane XDC.
- [ ] 2.3 `sudo lspci -xxxx -s <bdf>` and compare with `config_shadow.mem`:
      - bytes `0x00..0x2B` must match (IDs, class, revision, BAR geometry)
      - bytes `0xA8..0xFF` must match the shadow image
      - extended space from `0x10C` must match the reference AER and the
        chain at `0x158`, `0x178`, `0x19C`
      - the only permitted differences are: DSN at `0x100`, standard
        capability offsets `0x48/0x64/0x9C`, LNKCap/LNKSta/DEVCap, and
        runtime bits (CMD, STS, BAR base, PM state, MSI/MSI-X enable).
- [ ] 2.4 No PCIe AER errors appear in `dmesg` during enumeration.
- [ ] 2.5 `sudo setpci -s <bdf> 4.w` reports memory space and bus master set.

## 3. NVMe driver

- [ ] 3.1 `sudo nvme list` shows the namespace.
- [ ] 3.2 `sudo nvme id-ctrl /dev/nvmeXn1` matches `id_ctrl.mem` field by
      field: `mn`, `sn`, `fr`, `subnqn`, `mdts`, `oncs`, `cqes`, `sqes`, `nn`.
- [ ] 3.3 `sudo nvme id-ns /dev/nvmeXn1` matches `id_ns.mem`: `nsze`, `ncap`,
      `nuse`, `lbaf`, `flbas`, `mc`, `dpc`, `dps`.
- [ ] 3.4 `sudo nvme smart-log /dev/nvmeXn1` returns without timing out.
- [ ] 3.5 `sudo nvme error-log /dev/nvmeXn1` returns the captured error log.
- [ ] 3.6 `dmesg` shows no `I/O timeout`, `Abort status` or queue reset during
      probe.

## 4. Block I/O

- [ ] 4.1 `sudo dd if=/dev/urandom of=/dev/nvmeXn1 bs=512 count=1 conv=fsync`
      completes, and the same sector read back with `dd` matches.
- [ ] 4.2 `sudo fio --name=r --rw=read --bs=4k --size=64k --filename=/dev/nvmeXn1`
      completes with no errors. **This exercises the PRP-list walk**: a 64 KiB
      read spans 16 pages and therefore uses PRP2 as a list pointer.
- [ ] 4.2a A 4 KiB write at a page-aligned buffer completes and reads back
      identically (single page, no list).
- [ ] 4.2b A 12 KiB (or larger, up to `mdts`) transfer completes and reads
      back identically (multi-page list).
- [ ] 4.3 Writes beyond LBA 255 (the backend is 128 KiB = 256 sectors) return
      an I/O error, never silently alias onto existing sectors.
- [ ] 4.4 Interrupts are actually taken: `grep nvme /proc/interrupts` grows
      while I/O runs. If it does not, MSI-X is not being signalled.
- [ ] 4.5 `sudo nvme get-feature /dev/nvmeXn1 -f 7` reports 4 queues.

## 5. Negative and robustness

- [ ] 5.1 A config read of a dword below `0xA8` is answered by the core (not
      UR).
- [ ] 5.2 A config read at `0x10C` onward returns shadow data, not UR.
- [ ] 5.3 A type-1 config request is answered with UR, not silently dropped.
- [ ] 5.4 Writing the AER status registers with all ones clears them (RW1C).
- [ ] 5.5 `sudo nvme reset /dev/nvmeXn1` returns the controller to a working
      state.
- [ ] 5.6 Link retrain (`echo 1 > /sys/bus/pci/rescan` or a warm reboot) still
      enumerates.

## 6. Comparison against the reference device

Record the outcome of each; these are the known deltas, not defects:

- [ ] 6.1 LNKCap advertises 5 GT/s, not the reference device's higher rate.
- [ ] 6.2 LNKSta shows 5 GT/s.
- [ ] 6.3 MSI capability at `0x48` instead of the reference offset.
- [ ] 6.4 PCIe capability at `0x64` instead of the reference offset.
- [ ] 6.5 MSI-X capability at `0x9C` instead of the reference offset.
- [ ] 6.6 A DSN capability at `0x100` that the reference device lacks.
- [ ] 6.7 Namespace size 256 sectors (128 KiB), versus the reference device's
      full capacity.
- [ ] 6.8 Firmware-version-specific behaviour (SMART attributes, log contents)
      matches the captured blocks but cannot evolve like real firmware.

No item in section 0 or 1-5 claims a product-level compliance result. Section
6 is the list of differences a careful checker can still find.
