// nvme_host_mem.sv
// Host-memory requester: issues MemRd/MemWr TLPs and reassembles the
// completions, which is what the admin and NVM engines sit on.
//
// WHY ONE BLOCK SERVES BOTH
// -------------------------
// Reading the submission queue, writing a completion entry, moving Identify
// data and completing a queue entry are the same primitive: a
// 64-bit addressed transfer of 4..64 bytes. Keeping them on one requester means
// one tag space, one completion matcher and one place where posted-write versus
// read semantics are decided.
//
// ARBITRATION AND ORDERING
// ------------------------
// One read is outstanding at a time. Reads are matched by the fixed tag and any
// completion carrying a different tag is dropped; with a single outstanding
// request there is nothing else it could legitimately belong to. Writes are
// posted, so they need no tag match and no completion, and they can be issued
// back to back.
//
// A read costs one round trip, so the achievable read bandwidth is
// payload / RTT rather than payload / beat. That is acceptable here because the
// NVMe control path is latency-insensitive; writes are posted and reads cost a
// round trip.
//
// TLP FORMAT (PCIe Base 4.0, 2.2.5)
//   MemRd64  Fmt=001 Type=00000, 4 DW header, no data
//   MemWr64  Fmt=011 Type=00000, 4 DW header + data
//   DW1 = Requester ID, Tag, Last DW BE, First DW BE
//   DW2 = Address[63:32], DW3 = Address[31:2]
// All transfers here are dword aligned and a whole number of dwords, so every
// data dword is fully enabled: First BE = 0xF, Last BE = 0xF (0x0 when a single
// dword is transferred, because then only First BE applies).

`timescale 1ns/1ps

module nvme_host_mem #(
  parameter logic [7:0] TAG = 8'h80,
  parameter int         MAX_LEN = 16        // dwords per TLP
)(
  input  logic          clk,
  input  logic          rst,            // active HIGH: user_reset_out

  // ---- request interface (one outstanding read) ----
  input  logic          req_valid,
  output logic          req_ready,
  input  logic          req_is_wr,
  input  logic [63:0]   req_addr,
  input  logic [9:0]    req_len,        // dwords, 1..MAX_LEN
  input  logic [511:0]  req_wdata,      // MAX_LEN dwords for writes

  // ---- read response ----
  output logic          rsp_valid,
  output logic [511:0]  rsp_data,
  output logic [9:0]    rsp_len,
  output logic          rsp_err,        // completion status not SC or tag mismatch
  input  logic          rsp_ready,

  // ---- framed receive stream: completions addressed to us ----
  input  logic          cpl_valid,
  input  logic [127:0]  cpl_tdata,
  input  logic [15:0]   cpl_tkeep,
  input  logic          cpl_last,
  output logic          cpl_ready,

  // ---- transmit stream ----
  output logic          tx_valid,
  output logic [127:0]  tx_data,
  output logic [15:0]   tx_keep,
  output logic          tx_last,
  input  logic          tx_ready,

  // ---- identity ----
  input  logic [15:0]   req_id
);

  localparam int MAX_DW = 4 + MAX_LEN;   // header + payload

  typedef enum logic [1:0] { S_IDLE, S_TX, S_WAIT, S_RSP } state_t;
  state_t state;

  logic [31:0] pkt  [0:MAX_DW-1];
  logic [31:0] cpkt [0:31];

  logic [6:0]  npkt;        // dwords to transmit
  logic [5:0]  cnb;         // completion beats captured
  logic [3:0]  tb;          // transmit beat index
  logic        is_wr_q;
  logic [9:0]  len_q;
  logic        err_q;
  logic [2:0]  st_q;
  logic [7:0]  tagc_q;
  logic [11:0] bc_q;

  // Status, tag and byte count are taken from the first completion beat. On a
  // single-beat completion that beat is also the last, so the final check reads
  // the incoming beat rather than the register that is being written this edge.
  wire [2:0]  st_now  = (cnb == 6'd0) ? cpl_tdata[47:45] : st_q;
  wire [7:0]  tag_now = (cnb == 6'd0) ? cpl_tdata[79:72] : tagc_q;
  wire [11:0] bc_now  = (cnb == 6'd0) ? cpl_tdata[43:32] : bc_q;

  wire [9:0]  len_ok  = (req_len != 10'd0) && (req_len <= MAX_LEN[9:0]);
  wire [2:0]  nbeats  = (npkt[5:0] + 6'd3) >> 2;

  // =========================================================================
  // Accept
  // =========================================================================
  assign req_ready = (state == S_IDLE) && len_ok;

  always_ff @(posedge clk) begin
    if (rst) begin
      state   <= S_IDLE;
      npkt    <= '0;
      cnb     <= '0;
      tb      <= '0;
      is_wr_q <= 1'b0;
      len_q   <= '0;
      err_q   <= 1'b0;
    end else begin
      case (state)
        S_IDLE: if (req_valid && len_ok) begin
          is_wr_q <= req_is_wr;
          len_q   <= req_len;
          cnb     <= '0;
          tb      <= '0;
          err_q   <= 1'b0;

          // Header
          pkt[0] <= {req_is_wr ? 3'b011 : 3'b001, 5'b00000, 14'd0, req_len};
          pkt[1] <= {req_id, TAG,
                     (req_len == 10'd1) ? 4'h0 : 4'hF, 4'hF};
          pkt[2] <= req_addr[63:32];
          pkt[3] <= {req_addr[31:2], 2'b00};

          if (req_is_wr) begin
            for (int i = 0; i < MAX_LEN; i++)
              pkt[4+i] <= req_wdata[32*i +: 32];
            npkt <= 7'd4 + req_len[6:0];
          end else begin
            npkt <= 7'd4;
          end

          state <= S_TX;
        end

        // ---- emit the request ----
        S_TX: if (tx_ready) begin
          if (tb == nbeats - 3'd1)
            state <= is_wr_q ? S_IDLE : S_WAIT;
          else
            tb <= tb + 4'd1;
        end

        // ---- collect the read completion ----
        S_WAIT: if (cpl_valid) begin
          if (cnb == 6'd0) begin
            st_q   <= cpl_tdata[47:45];
            tagc_q <= cpl_tdata[79:72];
            bc_q   <= cpl_tdata[43:32];
          end
          for (int k = 0; k < 4; k++)
            cpkt[cnb*4 + k] <= cpl_tdata[32*k +: 32];
          cnb <= cnb + 6'd1;
          if (cpl_last) begin
            err_q <= (st_now != 3'b000) || (tag_now != TAG) ||
                     (bc_now != {len_q, 2'b00});   // byte count = 4 * dwords
            state <= S_RSP;
          end
        end

        // ---- hand the data back ----
        S_RSP: if (rsp_ready) state <= S_IDLE;

        default: state <= S_IDLE;
      endcase
    end
  end

  // =========================================================================
  // Transmit beat mux
  // =========================================================================
  always_comb begin
    tx_valid = (state == S_TX);
    tx_data  = 128'h0;
    tx_keep  = 16'h0;
    tx_last  = 1'b0;

    if (state == S_TX) begin
      for (int lane = 0; lane < 4; lane++) begin
        if ((tb*4 + lane) < npkt) begin
          tx_data[32*lane +: 32] = pkt[tb*4 + lane];
          tx_keep[4*lane +: 4]   = 4'hF;      // tkeep is one bit per BYTE
        end
      end
      tx_last = (tb == nbeats - 3'd1);
    end
  end

  // A completion beat is only ever accepted while a read is outstanding.
  assign cpl_ready = (state == S_WAIT);

  // =========================================================================
  // Response payload
  // =========================================================================
  always_comb begin
    rsp_data = 512'h0;
    for (int i = 0; i < MAX_LEN; i++)
      rsp_data[32*i +: 32] = cpkt[3+i];
  end

  assign rsp_valid = (state == S_RSP);
  assign rsp_len   = len_q;
  assign rsp_err   = err_q;

endmodule
