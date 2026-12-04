# Design: NVMe endpoint on the Artix-7 M.2 carrier

Status: RTL complete for the described feature set. Simulation and elaboration
are verified. Hardware bring-up is documented in
`docs/verification_checklist.md`, not claimed here.

## 1. What this is

An endpoint that enumerates as an NVMe SSD (class `010802`) and implements
enough of the NVMe protocol to be probed, identified, and used for block I/O
against an on-chip LBA backend. The configuration space and Identify images
are based on a captured consumer NVMe SSD; the serial, NQN, EUI64, and NGUID
are synthetic.

The project is a protocol study: it shows the config-space handshake, queue
setup, PRP-list walk, completion phase bit, and MSI-X message on a small FPGA.

## 2. Block diagram

```
                 +-------------------------------------------------------+
  M.2 edge       |  nvme_top                                            |
                 |                                                       |
  refclk ------->| pcie_wrapper (i_pcie_endpoint)                        |
  lanes  <------>|   + pcie_7x_0 core (Gen2 x4, 128-bit, 125 MHz)        |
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

One receive framer, one transmit arbiter, and a single host-memory requester
shared by the admin and NVM engines.

## 3. Files

| file | role |
|------|------|
| `rtl/nvme_top.sv` | integration, RX demux, host-memory arbitration |
| `rtl/pcie_wrapper.sv` | core instantiation; preserves the XDC hierarchy path |
| `rtl/tlp_rx_framer.sv` | normalises core RX beats into one packet-aligned beat per segment |
| `rtl/tlp_tx_arb.sv` | 3-way packet-atomic TX arbiter |
| `rtl/nvme_cfg_responder.sv` | config-space windows, served from the shadow image |
| `rtl/nvme_bar0.sv` | MemRd/MemWr engine for BAR0 |
| `rtl/nvme_regs.sv` | NVMe registers, doorbells, MSI-X table |
| `rtl/nvme_host_mem.sv` | host-memory TLP requester (MemRd/MemWr) |
| `rtl/nvme_admin.sv` | admin queue: Identify, logs, features, queue management |
| `rtl/nvme_io.sv` | NVM queue: read/write against the LBA backend |
| `rtl/nvme_lba_ram.sv` | 128 KiB data backend, 64-byte blocks |
| `rtl/nvme_msix.sv` | MSI-X message generation |
| `rtl/donor_fp_pkg.sv` | reference-device constants |
| `rtl/rom/*.mem` | shadow config and Identify/log images |

## 4. BAR0 map (16 KiB)

| offset | register |
|--------|----------|
| `0x0000` | CAP (64-bit) |
| `0x0008` | VS |
| `0x000C` | INTMS |
| `0x0010` | INTMC |
| `0x0014` | CC |
| `0x0018` | CSTS |
| `0x001C` | NSSR |
| `0x0020` | AQA |
| `0x0024` | ASQ (64-bit) |
| `0x002C` | ACQ (64-bit) |
| `0x1000` | doorbells, 4 bytes per queue (DSTRD = 0) |
| `0x2000` | MSI-X table, 16 vectors x 16 bytes |
| `0x2100` | MSI-X PBA |

The 0x0800 region is reserved and returns zero; no vendor registers live
there.

## 5. NVMe flow

### 5.1 Admin queue

The admin engine watches the SQ0 tail doorbell, fetches the 64-byte command
from host memory at `ASQ + head*64`, executes it, streams data through PRP1,
and posts a 16-byte completion at `ACQ + tail*16` with the correct phase tag.

Implemented commands:

- Identify, CNS 0 (namespace), 1 (controller), 2 (active namespace list)
- Get Log Page, LIDs 1, 2, 3, 5, 6
- Create/Delete I/O SQ/CQ
- Get/Set Features (a useful subset, including Number of Queues)
- Abort (completes successfully; there is nothing outstanding)
- Async Event Request (consumed and deliberately left outstanding)

The admin data buffer is one page. The PRP list is not walked on the admin
path; normal drivers allocate one page for Identify and logs.

### 5.2 I/O queue

The NVM engine watches the I/O SQ tail doorbell, fetches the command, and
executes Read/Write against the LBA backend. Data moves in 64-byte blocks, one
TLP per block.

PRP handling follows NVMe 1.4 section 4.2:

- page 0 comes from PRP1;
- a two-page transfer takes page 1 from PRP2;
- a larger transfer treats PRP2 as a PRP list and fetches entry `k-1` for
  page `k`.

A list entry is fetched with a two-dword host read and cached for the blocks
that live on that page. PRP1 must be 64-byte aligned; a misaligned PRP1
completes with Invalid Field rather than moving the wrong bytes.

Status codes: success 0x00, Invalid Opcode 0x01, Invalid Field 0x02,
LBA Out of Range 0x80.

### 5.3 Interrupts

MSI-X vectors 0 (admin) and 1 (I/O) are signalled. The table and PBA live in
BAR0 at 0x2000/0x2100; the message address and data come from the table.

## 6. Build flow and traps

The PCIe core is built once by `tools/build_pcie_ip.tcl` into
`build/pcie_ip`; the bitstream is built by `tools/build_bitstream.tcl`.

Three traps are baked into the sources:

- **The user clock needs a BUFG at the top level.** The core's `user_clk_out`
  is clock-capable but unbuffered. Without `u_user_clk_buf`, the net drove
  ~7000 flip-flops directly, Vivado did not treat it as a clock, and the user
  domain was unclocked. The BUFG must live in `nvme_top`, not inside the
  preserved IP boundary.
- **`opt_design` can prune the datapath.** On this design it removes almost
  the whole user and AXI datapath (18 LUTs, 43 registers) while place and
  route keep thousands of LUTs from the same netlist. The build script
  disables `opt_design`; place and route do their own optimisation.
- **`$readmemh` resolves relative to the synthesis run directory.** The ROM
  files are staged by `tools/copy_roms.tcl` as a pre-synthesis hook. Without
  it, synthesis emits "could not open $readmem data file" and the ROMs come up
  as X.

The 125 MHz user clock is constrained by `tools/user_clock.tcl` as a
pre-place hook. A `create_clock` in the XDC is evaluated before the IP pins
resolve and is silently dropped. Check `report_timing_summary` for the user
domain on your Vivado version.

## 7. Verified behaviour

Each of these is a passing self-checking bench (`sim/tb_*.sv`):

- **RX framing:** packets split across beats, two packets in one beat, EOFSOP.
- **Config responder:** window bounds, MSI-X RW bits, AER RW1C, partial write
  masks, type-1 and out-of-window UR, backpressure.
- **BAR0 engine:** 32/64-bit reads, posted writes, multi-dword completion,
  doorbell decode, malformed and oversized requests.
- **Host-memory requester:** exact TLP bytes, posted write, completion
  reassembly, UR and wrong-tag detection.
- **Admin:** Identify Controller/Namespace (4 KiB each, compared against the
  captured images), Get Log Page, unsupported opcode, Get Features; completion
  SQHD/CID/phase/status all checked.
- **NVM:** single-page write/read round trip, 12 KiB three-page transfer
  through a real PRP list, LBA out of range, and a misaligned PRP1 rejected
  with Invalid Field.

## 8. Honest limitations

1. **Link speed.** Gen2 x4 (5 GT/s). The Artix-7 GTP cannot advertise Gen3 or
   Gen4; the reference device is faster. This is a board limit.
2. **Standard capability offsets.** The 7-series hard IP owns the legacy
   capability layout below `0xA8`, so the host sees the core's MSI/PCIe/MSI-X
   offsets, not the reference device's.
3. **DSN capability.** The core exposes a Device Serial Number capability; the
   reference device does not. It is required to unlock the extended
   forwarding window.
4. **Capacity.** 128 KiB of BRAM. The namespace is sized to 256 sectors so the
   advertised capacity matches the backend.
5. **PRP lists.** Supported, including a multi-page walk. PRP1 must be 64-byte
   aligned.
6. **Queues.** One I/O queue pair. Additional queue creation is accepted but
   not served; the device advertises the number it implements.
7. **Read throughput.** One outstanding host-memory read. Writes are posted
   and are not limited this way.
8. **MSI-X table size.** 16 vectors, matching the reference; only vectors 0 and
   1 are signalled.
