// nvme_cfg_responder.sv
// Serves configuration-space requests that the 7-series hard core routes to
// user logic, using the donor-derived shadow image in rtl/rom/config_shadow.mem
// as the backing store.
//
// WHY THIS EXISTS
// ---------------
// The IP parameterises two windows in which configuration TLPs are handed to
// user logic instead of being answered by the core. PG054 p.230 gives both
// pointers in DWORD units and calls the extended window "addresses outside the
// built-in ... range", i.e. the core keeps answering its own registers:
//   PCI_CFG_Space      dwords Addr..0x3F  -> here Addr = 0x2A = bytes 0xA8..0xFF
//   EXT_PCI_CFG_Space  dwords >= Addr     -> here Addr = 0x43 = bytes 0x10C..0xFFF
//                                              (needs DSN_Enabled)
// So the legacy window starts at byte 0xA8, NOT at the donor's Subsystem ID at
// 0x2C. Everything in 0x00..0xA7 stays core-owned: Command/Status, BAR0, the
// cap pointer, PMCSR, MSI, the PCIe capability and the core's own MSI-X at
// 0x9C. That is a limitation, not a mistake: the GUI will not accept a legacy
// pointer below 0x2A, so the donor's capability offsets (MSI at 0x50, PCIe at
// 0x70, MSI-X at 0xB0) cannot be reproduced. PM at 0x40 happens to coincide.
//
// The extended window is the interesting one. With every other optional
// extended capability disabled, the core's built-in extended space is a single
// DSN entry at 0x100..0x10B whose Next Cap field the tool sets to
// EXT_PCI_CFG_Space_Addr*4 = 0x10C (pcie_7x_v3_3.tcl, updateModel_c_dsn_next_ptr).
// The host therefore walks DSN -> 0x10C, and everything from there is ours.
// The served image relocates the donor's AER block from 0x100 to 0x10C so the
// host sees the donor's AER registers at the offsets it expects, with the
// donor's own Next Cap (0x158) continuing the chain unchanged.
//
// PACKET CONTRACT
// ---------------
// Input is the framed stream from tlp_rx_framer, so:
//   * every beat starts on a packet boundary (s_tuser_sop),
//   * DW0 is always s_tdata[31:0],
//   * s_tlast marks end of packet.
// A configuration request is 3 DW, or 4 DW for a write, so it always fits in
// ONE 128-bit beat. That is what makes routing safe: this block only ever
// accepts the SOP beat, so the RX demux can select on cfg_hit without latching
// a per-packet route.
//
// TLP fields used (PCIe Base 4.0, 2.2.6.2 Configuration Request Header):
//   DW0[31:29] Fmt   DW0[28:24] Type   DW0[9:0] Length
//   DW1[31:16] Requester ID   DW1[15:8] Tag
//   DW1[7:4] Last DW BE       DW1[3:0] First DW BE
//   DW2[31:24] Bus Number     DW2[23:19] Device Number
//   DW2[18:16] Function Number
//   DW2[11:8] Extended Register Number   DW2[7:2] Register Number
//   -> 10-bit dword address = DW2[11:2] = s_tdata[75:66]
//   DW3 = write data (s_tdata[127:96])
//
// Type 0 (Type=00100) is a request to this device. Type 1 (Type=00110) is a
// request to a bridge behind us; an endpoint has no such thing, so it must be
// answered with Completion Status = Unsupported Request, not ignored.
//
// COMPLETION FORMAT (PCIe Base 4.0, 2.2.9)
//   DW0 Fmt=010 Type=01010 Length=1   (CplD, one dword)
//   DW1 Completer ID[31:16], Status[15:13] (000 SC / 001 UR), BCM[12],
//       Byte Count[11:0]
//   DW2 Requester ID[31:16], Tag[15:8], 8'h00
//   DW3 data
// The completer ID must be our own bus/device/function or the root complex will
// discard the completion, so it comes from the core's cfg_*_number outputs.
//
// WRITE POLICY
// ------------
// Writes are committed to the shadow RAM before the completion is generated, so
// a read that follows a write observes it. Writes are shaped by a per-dword mask
// (wr_mask) so read-only fields keep their donor value instead of silently
// becoming writable, and the two AER status registers behave as RW1C.
//
// The mask sets are taken from the donor's own registers rather than invented:
// 0x114 uncorrectable mask, 0x118 uncorrectable severity, 0x120 correctable
// mask and 0x124 correctable severity report exactly which error bits this
// controller implements. Bits outside that union are Reserved-for-Preserved
// (PCIe 4.0 7.8.4.4/7.8.4.6) and read back the donor value.
//
// The 0xA8..0xFF window only carries the donor's MSI-X block at 0xB0, because
// the core's MSI-X lives at 0x9C and is the one the host actually walks. It is
// still served so that a raw config dump reads like the donor instead of like
// the IP's zero-filled reserved space.
//
// NOT MODELLED, ON PURPOSE
//   1. The core's DSN capability at 0x100 is visible because DSN_Enabled is the
//      only way to unlock the extended window, and the donor has no DSN. It is
//      indistinguishable from any other DSN-bearing device and does not appear
//      in the donor dump, so it is a known delta.
//   2. Standard-space capability offsets below 0xA8 are core-owned and fixed,
//      so the host sees MSI at 0x48 and PCIe at 0x64 instead of the donor's
//      0x50 and 0x70. The chain still terminates correctly at the core's
//      MSI-X (0x9C), which is what enables interrupts.
//   3. Link speed/width capability values come from the hard IP and read Gen2
//      x4 at most; they cannot be shadowed. That is the documented link gap.

`timescale 1ns/1ps

module nvme_cfg_responder #(
  // config_shadow.mem is read by $readmemh at time 0, relative to the simulator
  // or synthesis run directory, so the build script copies it there.
  parameter string INIT_FILE = "config_shadow.mem"
)(
  input  logic         clk,
  input  logic         rst,            // active HIGH: user_reset_out

  // ---- framed request stream (tlp_rx_framer output) ----
  input  logic         s_tvalid,
  input  logic [127:0] s_tdata,
  input  logic [15:0]  s_tkeep,
  input  logic         s_tlast,
  input  logic         s_tuser_sop,
  output logic         s_tready,

  // ---- framed completion stream ----
  output logic         m_tvalid,
  output logic [127:0] m_tdata,
  output logic [15:0]  m_tkeep,
  output logic         m_tlast,
  input  logic         m_tready,

  // ---- identity from the hard core ----
  input  logic [7:0]   bus_num,
  input  logic [4:0]   dev_num,
  input  logic [2:0]   fn_num,

  // ---- RX routing: this beat is a configuration request ----
  output logic         cfg_hit
);

  // =========================================================================
  // State (declared first: accept/cfg_hit depend on it)
  // =========================================================================
  typedef enum logic [1:0] {
    S_IDLE,
    S_ACCESS,   // rd_q valid; commit a write and build the completion
    S_CPL       // hold the completion until the TX side takes it
  } state_t;

  state_t state;

  logic [9:0]  req_addr;
  logic [31:0] req_wdata;
  logic [7:0]  req_tag;
  logic [15:0] req_id;
  logic [3:0]  req_be;
  logic        req_is_wr;
  logic        req_ur;          // answer with Unsupported Request

  logic [31:0] rd_q;            // registered shadow-RAM read data

  // =========================================================================
  // Request decode
  // =========================================================================
  wire [2:0] dw0_fmt  = s_tdata[31:29];
  wire [4:0] dw0_type = s_tdata[28:24];
  wire [9:0] dw0_len  = s_tdata[9:0];

  wire is_cfg0 = (dw0_type == 5'b00100);   // to this device
  wire is_cfg1 = (dw0_type == 5'b00110);   // to a bridge behind this device
  wire is_wr   = (dw0_fmt  == 3'b010);

  wire [9:0] in_addr = s_tdata[75:66];     // DW2[11:2]

  // Selected only on the SOP beat; a config request never spans beats.
  assign cfg_hit = s_tuser_sop && (is_cfg0 || is_cfg1);

  wire accept = s_tvalid && cfg_hit && (state == S_IDLE);

  assign s_tready = (state == S_IDLE);

  // =========================================================================
  // Shadow RAM (1024 x 32 = the full 4 KiB configuration space)
  // =========================================================================
  logic [31:0] cfg_ram [0:1023];

  initial $readmemh(INIT_FILE, cfg_ram);

  // The address must be presented in the accept cycle so rd_q is valid one
  // cycle later, in S_ACCESS.
  wire [9:0] ram_addr = (state == S_IDLE) ? in_addr : req_addr;

  // =========================================================================
  // Write shaping
  // =========================================================================
  // Byte enables choose which bytes of the dword are written. First DW BE is the
  // only BE that can matter for a single-dword configuration write.
  wire [31:0] wdata_be = {
    req_be[3] ? req_wdata[31:24] : 8'h00,
    req_be[2] ? req_wdata[23:16] : 8'h00,
    req_be[1] ? req_wdata[15:8]  : 8'h00,
    req_be[0] ? req_wdata[7:0]   : 8'h00
  };

  // Which bits of each dword accept a write. Anything not listed keeps its
  // donor value, and a write to it completes normally with the data discarded
  // (PCIe 4.0 7.9.4: writes to read-only fields are not errors).
  //
  // Addresses are dword indices into the served image, so the relocated AER
  // block appears at 0x10C and its registers at 0x110 onward.
  function automatic logic [31:0] wr_mask(input logic [9:0] a);
    case (a)
      // MSI-X block in the legacy window (unreachable from the core's chain,
      // modelled anyway so a direct poke behaves like hardware). Byte 0xB0 is
      // dword 0x2C in this indexed-by-dword RAM.
      10'h02C: wr_mask = 32'hC000_0000;  // 0xB0 Message Control: Enable + Fn Mask
      10'h02D: wr_mask = 32'hFFFF_FFFF;  // 0xB4 Table Offset / BIR
      10'h02E: wr_mask = 32'hFFFF_FFFF;  // 0xB8 PBA Offset / BIR
      // Relocated AER at 0x10C.
      10'h044: wr_mask = 32'h0046_2030;  // 0x110 uncorrectable status (W1C)
      10'h045: wr_mask = 32'h0046_2030;  // 0x114 uncorrectable mask
      10'h046: wr_mask = 32'h0046_2030;  // 0x118 uncorrectable severity
      10'h047: wr_mask = 32'h0000_E0A0;  // 0x11C correctable status (W1C)
      10'h048: wr_mask = 32'h0000_E0A0;  // 0x120 correctable mask
      10'h049: wr_mask = 32'h0000_E0A0;  // 0x124 correctable severity
      10'h04A: wr_mask = 32'h0000_1005;  // 0x128 Adv Err Cap/Ctl: ECRC, multi-hdr
      default: wr_mask = 32'h0000_0000;  // everything else is read-only here
    endcase
  endfunction

  function automatic logic is_w1c(input logic [9:0] a);
    is_w1c = (a == 10'h044) || (a == 10'h047);
  endfunction

  wire [31:0] wmask  = wr_mask(req_addr);
  wire [31:0] wr_new = is_w1c(req_addr)
                     ? (rd_q & ~(wdata_be & wmask))
                     : ((rd_q & ~wmask) | (wdata_be & wmask));

  // Write commits in S_ACCESS, after rd_q holds the current value.
  wire ram_we = (state == S_ACCESS) && req_is_wr && !req_ur;

  always_ff @(posedge clk) begin
    if (ram_we) cfg_ram[req_addr] <= wr_new;
    rd_q <= cfg_ram[ram_addr];
  end

  // =========================================================================
  // Request validation
  // =========================================================================
  // A configuration request must carry exactly one dword (Length = 1) and at
  // least a 3 DW header. Anything else is malformed.
  wire req_malformed = (dw0_len != 10'd1) || (s_tkeep[11:0] != 12'hFFF) ||
                       (dw0_fmt != 3'b000 && dw0_fmt != 3'b010);

  // The core only forwards the two configured windows; re-check anyway so a
  // mis-set IP parameter surfaces as UR rather than as a bogus register read.
  // Both are DWORD addresses (PG054 p.230): legacy 0x2A..0x3F and extended
  // >= 0x43, the latter because the core's DSN at 0x100..0x10B is built in.
  wire addr_in_window = ((in_addr >= 10'h02A) && (in_addr <= 10'h03F)) ||
                        (in_addr >= 10'h043);

  // =========================================================================
  // FSM
  // =========================================================================
  always_ff @(posedge clk) begin
    if (rst) begin
      state     <= S_IDLE;
      req_addr  <= '0;
      req_wdata <= '0;
      req_tag   <= '0;
      req_id    <= '0;
      req_be    <= '0;
      req_is_wr <= 1'b0;
      req_ur    <= 1'b0;
    end else begin
      case (state)
        S_IDLE: if (accept) begin
          req_addr  <= in_addr;
          req_wdata <= s_tdata[127:96];
          req_tag   <= s_tdata[47:40];
          req_id    <= s_tdata[63:48];
          req_be    <= s_tdata[35:32];
          req_is_wr <= is_wr && is_cfg0;      // a type-1 write is never ours
          req_ur    <= is_cfg1 || req_malformed || !addr_in_window;
          state     <= S_ACCESS;
        end
        S_ACCESS: state <= S_CPL;
        S_CPL:    if (m_tready) state <= S_IDLE;
        default:  state <= S_IDLE;
      endcase
    end
  end

  // =========================================================================
  // Completion
  // =========================================================================
  logic [127:0] cpl_q;
  logic [15:0]  cpl_keep_q;
  logic         cpl_valid_q;

  wire [15:0] cpl_id = {bus_num, dev_num, fn_num};

  // Byte count: number of bytes actually moved. A configuration read moves one
  // dword (the root complex always issues First DW BE = 4'hF for config reads);
  // a write moves the enabled bytes. Three bits because four bytes does not fit
  // in two.
  wire [2:0]  wr_bytes   = {2'b00, req_be[0]} + {2'b00, req_be[1]} +
                           {2'b00, req_be[2]} + {2'b00, req_be[3]};
  wire [11:0] byte_count = req_ur     ? 12'd0
                         : req_is_wr  ? {9'd0, wr_bytes}
                         :              12'd4;

  // Status[15:13]: 000 = Successful Completion, 001 = Unsupported Request.
  wire [2:0] cpl_status = req_ur ? 3'b001 : 3'b000;

  // Fmt=010 Type=01010 Length=1 -> 0x4A000001 ; Fmt=000 Type=01010 -> 0x0A000000
  wire [31:0] cpl_dw0 = (req_is_wr || req_ur) ? 32'h0A00_0000 : 32'h4A00_0001;
  wire [31:0] cpl_dw1 = {cpl_id, cpl_status, 1'b0, byte_count};
  wire [31:0] cpl_dw2 = {req_id, req_tag, 8'h00};
  wire [31:0] cpl_dw3 = (req_is_wr || req_ur) ? 32'h0000_0000 : rd_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      cpl_q       <= '0;
      cpl_keep_q  <= 16'h0FFF;
      cpl_valid_q <= 1'b0;
    end else begin
      case (state)
        S_ACCESS: begin
          cpl_q       <= {cpl_dw3, cpl_dw2, cpl_dw1, cpl_dw0};
          cpl_keep_q  <= (req_is_wr || req_ur) ? 16'h0FFF : 16'hFFFF;
          cpl_valid_q <= 1'b1;
        end
        S_CPL: if (m_tready) cpl_valid_q <= 1'b0;
        default: ;
      endcase
    end
  end

  assign m_tvalid = cpl_valid_q;
  assign m_tdata  = cpl_q;
  assign m_tkeep  = cpl_keep_q;
  assign m_tlast  = 1'b1;         // a configuration completion is one beat

endmodule
