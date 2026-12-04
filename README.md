# NVMe Endpoint on Artix-7

A bench PCIe Gen2 x4 NVMe endpoint in SystemVerilog. It enumerates as an NVMe
SSD, serves block I/O from on-chip memory, and implements enough of the
protocol to be probed, identified, and exercised by a standard driver.

This is a protocol and bring-up project. It is not a product, and it does not
implement host-memory access outside the NVMe PRP path.

## Why I built this

I wanted to see the part of NVMe that a driver hides: the configuration-space
handshake, the queue setup, the first PRP read, the completion phase bit,
the MSI-X message. Most of that disappears behind a working driver. This
endpoint makes it visible.

The same surface is useful for PCIe/NVMe protocol research, firmware
validation, and storage prototyping: device identity, capability layout, link
capability, queue semantics, and how much of a real controller a small FPGA
can reproduce.

## What it does

- PCIe Gen2 x4 endpoint on an Artix-7 (`xc7a35tcsg325-2`).
- NVMe 1.4 controller with one admin queue and one I/O queue pair.
- Configuration-space shadow built from a captured consumer NVMe SSD.
- BAR0 register engine: `CAP`, `VS`, `INTMS/INTMC`, `CC`, `CSTS`, `AQA`,
  `ASQ`, `ACQ`, doorbells, and an MSI-X table/PBA.
- Admin commands: Identify (CNS 0/1/2), Get Log Page (SMART, error, firmware
  slot, command effects, persistent event), Get/Set Features, Create/Delete
  I/O queues, Abort, and Async Event Request.
- NVM Read/Write with a real PRP-list walk, so transfers larger than one page
  work up to the advertised `mdts`.
- 128 KiB (256 x 512 B sectors) BRAM-backed namespace.

## Architecture

```
                 +-------------------------------------------------------+
  M.2 edge       |  nvme_top                                            |
                 |                                                       |
  refclk ------->| pcie_wrapper (PCIe 7-series core, Gen2 x4)            |
  lanes  <------>|   + pcie_7x_0 core (128-bit, 125 MHz user clock)     |
                 |                                                       |
                 |   m_axis_rx --> tlp_rx_framer --> demux               |
                 |                                   |     |               |
                 |                          cfg_responder |  nvme_io      |
                 |                                        |               |
                 |                                    nvme_bar0           |
                 |                                        |               |
                 |   s_axis_tx <-- tlp_tx_arb <-----------+               |
                 |                    ^      ^      ^                    |
                 |                    |      |      +-- nvme_msix         |
                 |            cfg_cpl-+      +- nvme_host_mem <-- nvme_admin
                 |                                                       |
                 |  nvme_regs  |  nvme_lba_ram (128 KiB)               |
                 +-------------------------------------------------------+
```

The block diagram is intentionally simple: one receive framer, one transmit
arbiter, and three request sources that share a single host-memory requester.

## Results

Measured on the original full bench build:

| Metric | Value |
|---|---|
| Self-checking benches | 6 passing |
| LUTs | ~6.8k |
| Registers | ~10.2k |
| Block RAMs | 37.5 |
| Bitstream | 1.28 MB |
| Link | PCIe Gen2 x4 (5 GT/s) |
| Namespace | 128 KiB |

The public build removes one optional bench module, so the resource numbers
are slightly lower than the full bench build. Rerun the flow for exact numbers
on your tool version.

## Build and test

Vivado 2024.2 is recommended. 2022.1 is kept as a fallback; the Tcl scripts
use `file dirname` and work from any checkout path.

```powershell
# 1. Generate the PCIe core once (build/pcie_ip)
vivado -mode batch -source tools\build_pcie_ip.tcl

# 2. Run the six self-checking benches
powershell -ExecutionPolicy Bypass -File tools\run_sims.ps1

# 3. Elaborate the whole design against the generated core
vivado -mode batch -source tools\elab_top.tcl

# 4. Build the bitstream (build/ipflow)
vivado -mode batch -source tools\build_bitstream.tcl
```

`tools/run_sims.ps1` uses `$env:XILINX_VIVADO` if set, then the default 2024.2
install, then 2022.1.

## Repository layout

```
rtl/        design sources and the reference constant package
rtl/rom/    config shadow, Identify and log images (.mem)
sim/        six self-checking testbenches
constrs/    M.2 edge pin constraints
tools/      IP build, elaboration, bitstream, simulation runner
docs/       design notes, verification checklist, config-space notes
```

## Limitations

- **Link:** Gen2 x4 is the Artix-7 GTP ceiling. A Gen4 donor cannot be
  reproduced honestly on this part.
- **Capacity:** 128 KiB BRAM backend. The namespace is sized to match it;
  it is not a 1 TB drive.
- **Queues:** one I/O queue pair. The admin set is a useful subset, not the
  full NVMe command surface.
- **Host-memory throughput:** one outstanding read, 64-byte TLP chunks.
- **Timing:** the 125 MHz user domain is constrained by
  `tools/user_clock.tcl`. Check `report_timing_summary` for that domain on
  your Vivado version; an untimed domain that reports "met" is worse than a
  failure.
- **Config space:** the 7-series hard IP fixes the standard capability
  offsets and link capability. See `docs/config_space_strategy.md` for the
  deltas.

## Reference identity

The configuration space and Identify images use a captured consumer NVMe SSD
as a reference. The serial number, NQN, EUI64, and NGUID are synthetic; the
model and firmware strings are the reference device's public values. The raw
capture is not included.

Do not use this to impersonate a device you do not own. It is a protocol
research artifact, not a cover identity.

## Scope

This project is for PCIe/NVMe protocol research and hardware bring-up on
hardware you own. It does not implement host-memory access outside the NVMe
PRP path, and it is not a storage product.

## License

MIT. See `LICENSE`.
