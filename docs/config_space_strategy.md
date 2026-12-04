# Configuration space: what a 7-series endpoint can reproduce

Status: measured against a captured consumer NVMe SSD. The reference device's
identifiers are public values; the Identify serial, NQN, EUI64, and NGUID in
this repository are synthetic.

This note is about PCIe identity work, not about a specific product. It records
which parts of a reference device's configuration space a 7-series hard IP can
reproduce and which parts are fixed by the silicon.

## 1. Reference surface

The reference device's standard capability chain starts at `0x40`:

| offset | ID | capability | first dword |
|--------|----|-----------|-------------|
| 0x40 | 01 | Power Management | `0x00035001` |
| 0x50 | 05 | MSI | `0x01867005` |
| 0x70 | 10 | PCI Express | `0x0002B010` |
| 0xB0 | 11 | MSI-X | `0x800F0011` |

Relevant fields:

- `0x04` CMD `0x0406` (Memory Space, Bus Master, INTx Disable), STS `0x0010`
- `0x10` BAR0 `0xD1800004` - 64-bit memory, non-prefetchable, 16 KiB,
  upper half in `0x14` = 0
- `0x3C` Interrupt Line
- `0x44` PMCSR `0x08` - D0, No_Soft_Reset set
- `0x7C` LNKCap `0x0045F044` - 16 GT/s, x4
- `0x80` LNKSta `0x1043_4001` equivalent - 8 GT/s (Gen3), x4, trained
- MSI: 8 vectors, 64-bit addresses, per-vector masking, disabled
- MSI-X: 16 vectors, table at BAR0 `0x2000`, PBA at BAR0 `0x2100`, enabled
- `0xD0` = `0x00000003` - unreachable residue past the cap chain

The extended capability chain walks from `0x100`:

| offset | ID | next | note |
|--------|----|------|------|
| 0x100 | 0x0001 | 0x158 | Advanced Error Reporting, version 2 |
| 0x158 | 0x0019 | 0x178 | Secondary PCI Express |
| 0x178 | 0x0026 | 0x19C | 16 GT/s PHY |
| 0x19C | 0x0027 | 0x1B4 | Lane margining |
| 0x1B4 | 0x0018 | 0x1BC | LTR |
| 0x1BC | 0x001E | 0x000 | L1 substates |

There is **no Device Serial Number capability** anywhere in the reachable
chain. The 7-series IP has a DSN feature that is enabled by default; it is
explicitly disabled in the generated core, otherwise the endpoint grows a
capability the reference device does not have.

## 2. IP configuration in force

```
Link_Speed         5.0_GT/s      (Gen2; Artix-7 GTP ceiling)
Maximum_Link_Width X4
Interface_Width    128_bit       (user clock 125 MHz)
Ref_Clk_Freq       100_MHz
Vendor_ID          2646          (reference device)
Device_ID          5017
Subsystem          2646:5017
Revision           03
Class              01:08:02      (010802)
BAR0               16 KiB, 64-bit, non-prefetchable
MSI-X              16 vectors, table 8192 (0x2000), PBA 8448 (0x2100)
MSI                8 vectors, 64-bit
PM                 D1 + D2 supported, No_Soft_Reset
AER                enabled       DSN disabled
```

### Parameter ordering is load-bearing

Measured in `tools/ip_settest.log` on the original bench:

1. Setting `CONFIG.Maximum_Link_Width` resets `CONFIG.Link_Speed` to
   `2.5_GT/s`. Setting the speed first and the width second silently produces
   a Gen1 core. Order must be width, then speed.
2. `CONFIG.Interface_Width` is only allowed as `128_bit` once the speed is
   `5.0_GT/s` on a non-Zynq part. Order must be width, speed, interface.
3. `CONFIG.User_Clk_Freq` is derived, not settable; it reads back 125 for
   Gen2 x4 at 128-bit.
4. `CONFIG.MSIx_Table_BIR` / `MSIx_PBA_BIR` are disabled parameters; writes
   are ignored. With a 64-bit BAR0 the core auto-selects `BAR_1:0`, which is
   the correct encoding.

## 3. What the hard IP will not reproduce

These are produced by the PCIe hard block from IP settings and cannot be
shadowed:

- **LNKCap / LNKSta.** The reference device advertises 16 GT/s and trained at
  8 GT/s. This core advertises 5 GT/s and trains at 5 GT/s. Visible, and
  unavoidable on Artix-7.
- **DEVCap / DEVCap2.** Derived from the core's own feature set.
- **The standard capability offsets below 0xA8.** PG054 p.230 restricts the
  legacy forwarding window to dwords `2Ah..3Fh`, i.e. bytes `0xA8..0xFF`, so
  the core owns `0x00..0xA7` and its own layout is what the host walks:
  PM `0x40`, MSI `0x48`, PCIe `0x64`, MSI-X `0x9C`. The reference device's
  MSI is at `0x50`, its PCIe capability at `0x70`, and its MSI-X at `0xB0`.
  PM at `0x40` coincides by luck. This is a structural difference no ROM can
  fix.

## 4. The forwarding windows

Both pointers are **DWORD** addresses, and the extended window only forwards
addresses *outside* the core's built-in extended space:

```
PCI_CFG_Space_Addr     = 0x2A  ->  dwords 0x2A..0x3F  = bytes 0xA8..0xFF
EXT_PCI_CFG_Space_Addr = 0x43  ->  dwords >= 0x43     = bytes >= 0x10C
```

The legacy window shadows nothing functional (PG054 Table 2-23 calls
`0xA8..0xFF` "Reserved Legacy Configuration Space"), but it is served from the
shadow image so a raw config dump reads like the reference device instead of
zero-fill.

The extended window carries identity. With every optional extended capability
disabled, the core's built-in extended space is a single DSN capability at
`0x100..0x10B`, and `pcie_7x_v3_3.tcl` sets that capability's Next Cap field to
`EXT_PCI_CFG_Space_Addr * 4 = 0x10C`. The host therefore walks

```
DSN @ 0x100  --next-->  0x10C (user logic)  -->  reference AER --> 0x158 --> ...
```

`rtl/rom/config_shadow.mem` is the reference `config.bin` with the reference
AER block moved from `0x100` to `0x10C` (its Next Cap is absolute, so the rest
of the chain is untouched), the region the core answers cleared, and the MSI-X
Message Control reset to its cold-boot value. `tools/gen_shadow_rom.py`
documents the transform; the raw capture is not included.

AER is disabled in the core on purpose: with AER enabled the core places its
own AER at `0x10C` and owns the chain continuation, which cannot be steered.
The reference device's AER is served from the shadow image instead.

## 5. Known deltas

1. A DSN capability at `0x100` that the reference device does not have. It is
   unavoidable: `DSN_Enabled` is the only way to unlock the extended window,
   and its Next Cap is what makes the shadow reachable.
2. Standard capability offsets `0x48/0x64/0x9C` instead of the reference
   device's offsets.
3. Link speed 5 GT/s instead of 16 GT/s, and DEVCap/DEVCap2 from the core.
4. Variable fields (power state, MSI/MSI-X enable, command register, BAR base)
   hold hardware state rather than the captured runtime state, which is
   correct: the capture was taken from a running system.
5. Namespace size 256 sectors (128 KiB) in this build, so the advertised
   capacity matches the BRAM backend. The reference device is larger.

Everything else in the 4 KiB image is byte-exact: vendor/device/subsystem IDs,
class `010802`, revision, BAR geometry, the reference MSI/MSI-X geometry, the
reference extended capability chain from `0x10C`, and the AER register values.

## 6. Why this is useful

PCIe identity is not just an ID register. It is the capability chain, the
forwarding windows, the link capability, the BAR geometry, and the runtime
state that a driver reads during probe. Understanding which parts are
programmable and which are fixed by the hard IP is useful for firmware
validation, driver development, storage prototyping, and hardware security
research.

The 7-series endpoint is a useful negative result: it can reproduce most of a
reference device's configuration-space surface, but the link capability and
the legacy capability offsets are silicon-fixed. No amount of user logic
changes that.
