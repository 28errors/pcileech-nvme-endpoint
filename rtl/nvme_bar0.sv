// nvme_bar0.sv
// Memory-request engine for BAR0: turns MemRd/MemWr TLPs into accesses on the
// NVMe controller register block.
//
// WHY IT EXISTS
// -------------
// The 7-series core delivers every incoming memory TLP on m_axis_rx. BAR0 is
// the controller register window (CAP, VS, CC, AQA, ASQ, ACQ, doorbells), so a
// driver probing the device issues 32-bit MemRd/MemWr to it. This block parses
// those, drives the register bus, and answers reads with a Completion with Data.
//
// ADDRESS DECODE
// --------------
// The root complex only sends a TLP to this link if the address falls in one of
// our BARs, and BAR0 is the only memory BAR, so the low 14 bits select the
// register. The full 64-bit address is still parsed and the low two bits are
// required to be zero, because an unaligned memory request is malformed and must
// not silently alias a register.
//
// POSTED WRITES
// -------------
// Memory writes are posted: there is no completion TLP, not even on an error
// that a posted request cannot report. So a MemWr is committed and dropped
// quietly. Only reads produce a Completion, and an unreadable one produces
// Completion Status = Unsupported Request with zero length.
//
// COMPLETION FORMAT (PCIe Base 4.0, 2.2.9)
//   DW0  Fmt=010 Type=01010 Length = number of data dwords
//   DW1  Completer ID, Status[15:13], BCM[12], Byte Count[11:0]
//   DW2  Requester ID[31:16], Tag[15:8], 8'h00
//   DW3.. data
// The first beat therefore carries three header dwords and one data dword, and
// later beats carry four data dwords each.
//
// Bus timing: reg_rdata is combinational in reg_addr, so a read is captured on
// the same edge that presents the address. reg_we is asserted for exactly one
// cycle per dword.

`timescale 1ns/1ps

module nvme_bar0 #(
  // Largest TLP buffered. 16 beats = 64 dwords = 256 bytes, far beyond any
  // register or MSI-X table access a driver issues to BAR0.
  parameter int MAX_BEATS = 16
)(
  input  logic         clk,
  input  logic         rst,            // active HIGH: user_reset_out

  // ---- framed receive stream (tlp_rx_framer output) ----
  input  logic         s_tvalid,
  input  logic [127:0] s_tdata,
  input  logic [15:0]  s_tkeep,
  input  logic         s_tlast,
  input  logic         s_tuser_sop,
  output logic         s_tready,

  // ---- completion stream ----
  output logic         m_tvalid,
  output logic [127:0] m_tdata,
  output logic [15:0]  m_tkeep,
  output logic         m_tlast,
  input  logic         m_tready,

  // ---- controller register bus ----
  output logic [13:0]  reg_addr,
  output logic [31:0]  reg_wdata,
  output logic [3:0]   reg_be,
  output logic         reg_we,
  output logic         reg_re,
  input  logic [31:0]  reg_rdata,

  // ---- identity ----
  input  logic [15:0]  cpl_id,

  // ---- observability: a TLP was dropped (posted write error or not ours) ----
  output logic         drop_pulse
);

  localparam int MAX_DW = MAX_BEATS * 4;

  // =========================================================================
  // State
  // =========================================================================
  typedef enum logic [2:0] {
    S_IDLE, S_BUF, S_PARSE, S_WR, S_RD, S_CPL
  } state_t;

  state_t state;

  logic [31:0] pkt [0:MAX_DW-1];
  logic [4:0]  nb;              // beats captured
  logic [6:0]  ndw;             // dwords captured
  logic        ovf_q;

  // parsed / latched fields
  logic [9:0]  len_q;
  logic [3:0]  hdr_q;
  logic [13:0] off_q;
  logic [15:0] req_q;
  logic [7:0]  tag_q;
  logic [3:0]  fbe_q, lbe_q;
  logic        ur_q;

  logic [3:0]  wr_i, rd_i;
  logic [31:0] rdat [0:7];      // read data dwords
  logic [3:0]  nd;              // data dwords in the completion
  logic [2:0]  beat_i;

  // =========================================================================
  // Request parse (combinational over the captured packet)
  // =========================================================================
  wire [31:0] dw0 = pkt[0];
  wire [31:0] dw1 = pkt[1];
  wire [31:0] dw2 = pkt[2];
  wire [31:0] dw3 = pkt[3];

  wire [2:0]  fmt  = dw0[31:29];
  wire [4:0]  typ  = dw0[28:24];
  wire [9:0]  tlen = dw0[9:0];

  wire is_mem = (typ == 5'b00000);
  wire is_rd  = (fmt == 3'b000) || (fmt == 3'b001);
  wire is_wr  = (fmt == 3'b010) || (fmt == 3'b011);
  wire is_64  = (fmt == 3'b001) || (fmt == 3'b011);

  wire [3:0]  hdr_dw = is_64 ? 4'd4 : 4'd3;

  // 64-bit header: DW2 = Address[63:32], DW3 = Address[31:2].
  // 32-bit header: DW2 = Address[31:2].
  wire [63:0] full_addr = is_64 ? {dw2, dw3[31:2], 2'b00}
                                : {32'h0, dw2[31:2], 2'b00};
  wire [13:0] off       = full_addr[13:0];

  // The TLP encodes Address[31:2] only, so alignment is not expressible; the
  // low two bits of the address dword are reserved and must be zero, and a
  // request that sets them is malformed (PCIe Base 4.0, 2.2.5.1).
  wire addr_ok = is_64 ? (dw3[1:0] == 2'b00) : (dw2[1:0] == 2'b00);
  wire len_ok  = (tlen != 10'd0) && (tlen <= 10'd8);

  // Payload completeness: header + data dwords must all have been captured.
  wire [10:0] wr_need = {7'd0, hdr_dw} + {1'b0, tlen};
  wire        wr_fits = (wr_need <= {4'd0, ndw});

  wire parse_ok = is_mem && !ovf_q && addr_ok &&
                  ((is_wr && wr_fits) || (is_rd && len_ok));
  wire parse_ur = is_mem && !ovf_q && addr_ok && is_rd && !len_ok;

  // =========================================================================
  // Capture
  // =========================================================================
  assign s_tready = (state == S_IDLE) || (state == S_BUF);

  always_ff @(posedge clk) begin
    if (rst) begin
      state   <= S_IDLE;
      nb      <= '0;
      ndw     <= '0;
      ovf_q   <= 1'b0;
      drop_pulse <= 1'b0;
      len_q   <= '0;
      hdr_q   <= '0;
      off_q   <= '0;
      req_q   <= '0;
      tag_q   <= '0;
      fbe_q   <= '0;
      lbe_q   <= '0;
      ur_q    <= 1'b0;
      wr_i    <= '0;
      rd_i    <= '0;
      nd      <= '0;
      beat_i  <= '0;
    end else begin
      drop_pulse <= 1'b0;

      case (state)
        // ---- first beat of a packet ----
        S_IDLE: if (s_tvalid) begin
          pkt[0] <= s_tdata[31:0];
          pkt[1] <= s_tdata[63:32];
          pkt[2] <= s_tdata[95:64];
          pkt[3] <= s_tdata[127:96];
          nb     <= 5'd1;
          ndw    <= 7'd4;
          ovf_q  <= 1'b0;
          state  <= s_tlast ? S_PARSE : S_BUF;
        end

        // ---- remaining beats ----
        S_BUF: if (s_tvalid) begin
          if (nb < MAX_BEATS) begin
            for (int k = 0; k < 4; k++)
              pkt[nb*4 + k] <= s_tdata[32*k +: 32];
            nb  <= nb + 5'd1;
            ndw <= ndw + 7'd4;
          end else begin
            ovf_q <= 1'b1;
          end
          if (s_tlast) state <= S_PARSE;
        end

        // ---- one cycle to latch decoded fields ----
        S_PARSE: begin
          if (!parse_ok && !parse_ur) begin
            // A completion must echo *this* request's requester ID and tag, so
            // they are latched even when the request is rejected.
            req_q <= dw1[31:16];
            tag_q <= dw1[15:8];
            fbe_q <= dw1[3:0];
            lbe_q <= dw1[7:4];
            // Not a memory request, malformed, oversized, or truncated: a
            // posted write is dropped silently, and a read still gets an UR
            // completion so the host does not hang.
            drop_pulse <= is_wr || !is_mem;
            if (is_rd) begin
              len_q <= 10'd0;
              nd    <= 4'd0;
              ur_q  <= 1'b1;
              beat_i <= 3'd0;
              state <= S_CPL;
            end else begin
              state <= S_IDLE;
            end
          end else begin
            len_q <= tlen;
            hdr_q <= hdr_dw;
            off_q <= off;
            req_q <= dw1[31:16];
            tag_q <= dw1[15:8];
            fbe_q <= dw1[3:0];
            lbe_q <= dw1[7:4];
            ur_q  <= parse_ur;
            nd    <= parse_ur ? 4'd0 : tlen[3:0];
            beat_i <= 3'd0;
            if (parse_ur) begin
              state <= S_CPL;
            end else if (is_wr) begin
              wr_i  <= 4'd0;
              state <= S_WR;
            end else begin
              rd_i  <= 4'd0;
              state <= S_RD;
            end
          end
        end

        // ---- write each payload dword ----
        S_WR: if (wr_i == len_q[3:0] - 4'd1) state <= S_IDLE;
              else wr_i <= wr_i + 4'd1;

        // ---- read each dword, then answer ----
        S_RD: begin
          rdat[rd_i] <= reg_rdata;
          if (rd_i == len_q[3:0] - 4'd1) state <= S_CPL;
          else rd_i <= rd_i + 4'd1;
        end

        // ---- emit the completion ----
        S_CPL: if (m_tready && m_tlast) state <= S_IDLE;
               else if (m_tready) beat_i <= beat_i + 3'd1;

        default: state <= S_IDLE;
      endcase
    end
  end

  // =========================================================================
  // Register bus (combinational, one access per cycle)
  // =========================================================================
  logic [31:0] wr_data_mux;

  always_comb begin
    reg_addr  = off_q;
    reg_wdata = 32'h0;
    reg_be    = 4'h0;
    reg_we    = 1'b0;
    reg_re    = 1'b0;

    case (state)
      S_WR: begin
        reg_addr  = off_q + (wr_i << 2);
        reg_wdata = pkt[hdr_q + wr_i];
        reg_be    = (len_q == 10'd1) ? fbe_q
                  : (wr_i == 4'd0)   ? fbe_q
                  : (wr_i == len_q[3:0] - 4'd1) ? lbe_q
                  :                    4'hF;
        reg_we    = 1'b1;
      end
      S_RD: begin
        reg_addr  = off_q + (rd_i << 2);
        reg_re    = 1'b1;
      end
      default: ;
    endcase
  end

  // =========================================================================
  // Completion assembly
  // =========================================================================
  wire [3:0] nd_c   = ur_q ? 4'd0 : nd;
  wire [3:0] ndw4   = 4'd6 + nd_c;               // 3 header + data dwords
  wire [2:0] nbeats = ndw4[3:2];                 // ceil((3 + nd) / 4)

  // Sum of the first-dword byte enables, widened before the addition: inside a
  // concatenation each operand is self-determined, so a 1-bit sum would wrap.
  wire [3:0] fbe_cnt = {3'd0, fbe_q[0]} + {3'd0, fbe_q[1]} +
                       {3'd0, fbe_q[2]} + {3'd0, fbe_q[3]};

  wire [11:0] byte_count = ur_q ? 12'd0
                         : (nd_c == 4'd1)
                           ? {8'd0, fbe_cnt}
                           : {6'd0, nd_c, 2'b00};

  logic [31:0] cpl [0:10];

  always_comb begin
    cpl[0] = ur_q ? 32'h0A00_0000
                  : (32'h4A00_0000 | {22'd0, nd_c});
    cpl[1] = {cpl_id, (ur_q ? 3'b001 : 3'b000), 1'b0, byte_count};
    cpl[2] = {req_q, tag_q, 8'h00};
    for (int i = 0; i < 8; i++)
      cpl[3+i] = ur_q ? 32'h0 : rdat[i];
  end

  logic [127:0] beat_data;
  logic [15:0]  beat_keep;

  always_comb begin
    beat_data = 128'h0;
    beat_keep = 16'h0;
    for (int lane = 0; lane < 4; lane++) begin
      if ((beat_i*4 + lane) < (3 + nd_c)) begin
        beat_data[32*lane +: 32] = cpl[beat_i*4 + lane];
        beat_keep[4*lane +: 4]   = 4'hF;      // tkeep is one bit per BYTE
      end
    end
  end

  assign m_tvalid = (state == S_CPL);
  assign m_tdata  = beat_data;
  assign m_tkeep  = beat_keep;
  assign m_tlast  = (beat_i == nbeats - 3'd1);

endmodule
