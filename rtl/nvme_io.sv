// nvme_io.sv
// NVM (I/O) queue engine for one I/O queue pair.
//
// WHAT IT DOES
// ------------
// Watches the I/O submission queue tail doorbell, fetches the 64-byte command,
// and executes NVM Read (0x02) and NVM Write (0x01) against the LBA backend.
// Data moves in 64-byte blocks, one per TLP.
//
// PRP HANDLING (NVMe 1.4, 4.2)
// ----------------------------
// The transfer is walked page by page, not assumed contiguous:
//   * page 0 comes from PRP1,
//   * if the transfer needs exactly two pages, page 1 is PRP2,
//   * if it needs more, PRP2 points to a PRP list and entry k-1 is page k.
// A list entry is fetched with a 2-dword host read, cached, and reused for the
// ~64 blocks that live on that page. This is what lets the engine honour the
// donor's mdts (256 KiB) instead of failing every transfer larger than 4 KiB.
//
// CONSTRAINT: PRP1 must be 64-byte aligned. A 64-byte block would otherwise be
// able to straddle a page boundary, which would require splitting a backend
// block between two host addresses. 512-byte and 4 KiB I/O from a normal driver
// satisfy this; a misaligned PRP1 completes with Invalid Field rather than
// silently moving the wrong bytes.
//
// STATUS CODES
//   0x00  success
//   0x01  Invalid Opcode
//   0x02  Invalid Field in Command (PRP1 misalignment, bad length)
//   0x80  LBA Out of Range
//
// QUEUE NUMBERING
// ---------------
// One I/O queue pair, qid 1. Create I/O SQ/CQ for higher qids is accepted by the
// admin engine but not served, which is honest: the device advertises the number
// of queues it implements in Identify Controller and the host will not use the
// others.

`timescale 1ns/1ps

module nvme_io #(
  // Backend capacity in 512-byte sectors. 256 sectors = 128 KiB, which is what
  // fits in block RAM on this part.
  parameter int SECTORS = 256
)(
  input  logic          clk,
  input  logic          rst,

  input  logic [31:0]   cc,
  input  logic [63:0]   sq_base,
  input  logic [63:0]   cq_base,
  input  logic [15:0]   sq_size,
  input  logic [15:0]   cq_size,

  input  logic          db_we,
  input  logic [15:0]   db_qid,
  input  logic          db_is_cq,
  input  logic [15:0]   db_val,

  // ---- host-memory requester ----
  output logic          hm_valid,
  input  logic          hm_ready,
  output logic          hm_is_wr,
  output logic [63:0]   hm_addr,
  output logic [9:0]    hm_len,
  output logic [511:0]  hm_wdata,

  input  logic          rsp_valid,
  input  logic [511:0]  rsp_data,
  input  logic [9:0]    rsp_len,
  input  logic          rsp_err,
  output logic          rsp_ready,

  // ---- LBA backend ----
  output logic [10:0]   ram_addr,
  output logic          ram_we,
  output logic [511:0]  ram_wdata,
  input  logic [511:0]  ram_rdata,

  // ---- interrupt ----
  output logic          irq,
  output logic [9:0]    irq_vec,

  output logic [15:0]   sq_head_o
);

  typedef enum logic [3:0] {
    S_IDLE, S_FETCH, S_FWAIT, S_DECODE,
    S_ADDR, S_LST, S_LST_WAIT,
    S_RD_BLK, S_RD_WAIT, S_RD_SEND,
    S_WR_BLK, S_WR_WAIT, S_WR_COMMIT,
    S_CPL, S_IRQ
  } state_t;

  state_t state;

  logic [15:0] sh_q, st_q, ct_q;
  logic        phase_q;

  logic [31:0] cmd [0:15];
  logic [7:0]  opc_q;
  logic [15:0] cid_q;
  logic [63:0] prp1_q, prp2_q, slba_q;
  logic [15:0] nlb_q;
  logic [7:0]  sc_q;

  logic [15:0] blk_q;        // 64-byte block index within the transfer
  logic [15:0] nblk_q;       // total blocks
  logic [511:0] blk_data_q;
  logic        irq_q;
  logic        is_wr_q;

  // PRP page walking
  logic [63:0] page_base_q;  // host base address of the current page
  logic [63:0] page_idx_q;   // index of the page currently cached
  logic [63:0] in_page_q;    // byte offset within that page for this block
  logic [63:0] lst_idx_q;    // list entry index being fetched
  logic [15:0] pages_q;      // number of 4 KiB pages the transfer spans

  assign irq      = irq_q;
  assign irq_vec  = 10'd1;
  assign sq_head_o = sh_q;

  wire [15:0] next_sh = (sh_q + 16'd1 == sq_size) ? 16'd0 : sh_q + 16'd1;
  wire [15:0] next_ct = (ct_q + 16'd1 == cq_size) ? 16'd0 : ct_q + 16'd1;

  wire [63:0] sq_addr = sq_base + {42'd0, sh_q, 6'd0};
  wire [63:0] cq_addr = cq_base + {48'd0, ct_q, 4'd0};

  // 64-bit view of the sector count for the range comparison.
  localparam logic [63:0] SECTORS64 = SECTORS;

  // ram_addr uses the 64-byte block index: sector*8 + block within sector.
  wire [31:0] slba_plus = slba_q[31:0] + {16'd0, blk_q[15:3]};
  assign ram_addr = {slba_plus[7:0], blk_q[2:0]};

  // ---- address of the current block's host location ----
  // abs = PRP1 offset within its page + block*64, so page crossing is explicit.
  wire [63:0] abs_off  = {52'd0, prp1_q[11:0]} + {50'd0, blk_q, 6'd0};
  wire [63:0] want_pg  = abs_off >> 12;
  wire [63:0] in_page  = abs_off & 64'hFFF;
  wire [63:0] prp1_pg  = {prp1_q[63:12], 12'd0};
  wire [63:0] data_addr = page_base_q + in_page_q;

  // list entry address: PRP2 + (page-1)*8
  wire [63:0] lst_addr = prp2_q + {55'd0, lst_idx_q, 3'd0};

  // =========================================================================
  // Completion entry
  // =========================================================================
  wire [31:0] cpl_dw0 = 32'h0;
  wire [31:0] cpl_dw2 = {16'd1, next_sh};                        // SQID 1
  wire [31:0] cpl_dw3 = {1'b0, 1'b0, 2'b00, 3'b000, sc_q, phase_q, cid_q};
  wire [511:0] cpl_entry = {384'h0, cpl_dw3, cpl_dw2, 32'h0, cpl_dw0};

  // =========================================================================
  // Host-memory / backend request mux
  // =========================================================================
  always_comb begin
    hm_valid = 1'b0;
    hm_is_wr = 1'b0;
    hm_addr  = 64'h0;
    hm_len   = 10'd0;
    hm_wdata = 512'h0;

    ram_we    = 1'b0;
    ram_wdata = 512'h0;

    case (state)
      S_FETCH: begin
        hm_valid = 1'b1;
        hm_addr  = sq_addr;
        hm_len   = 10'd16;
      end
      S_LST: begin
        hm_valid = 1'b1;
        hm_addr  = lst_addr;
        hm_len   = 10'd2;              // 64-bit list entry
      end
      S_RD_SEND: begin
        hm_valid = 1'b1;
        hm_is_wr = 1'b1;
        hm_addr  = data_addr;
        hm_len   = 10'd16;
        hm_wdata = blk_data_q;
      end
      S_WR_BLK: begin
        hm_valid = 1'b1;
        hm_addr  = data_addr;
        hm_len   = 10'd16;
      end
      S_WR_COMMIT: begin
        ram_we    = 1'b1;
        ram_wdata = blk_data_q;
      end
      S_CPL: begin
        hm_valid = 1'b1;
        hm_is_wr = 1'b1;
        hm_addr  = cq_addr;
        hm_len   = 10'd4;
        hm_wdata = cpl_entry;
      end
      default: ;
    endcase
  end

  assign rsp_ready = (state == S_FWAIT) || (state == S_LST_WAIT) || (state == S_WR_WAIT);

  // =========================================================================
  // Control
  // =========================================================================
  always_ff @(posedge clk) begin
    if (rst) begin
      state      <= S_IDLE;
      sh_q       <= '0;
      st_q       <= '0;
      ct_q       <= '0;
      phase_q    <= 1'b1;
      cid_q      <= '0;
      opc_q      <= '0;
      prp1_q     <= '0;
      prp2_q     <= '0;
      slba_q     <= '0;
      nlb_q      <= '0;
      sc_q       <= 8'h0;
      blk_q      <= '0;
      nblk_q     <= '0;
      irq_q      <= 1'b0;
      blk_data_q <= '0;
      is_wr_q    <= 1'b0;
      page_base_q<= '0;
      page_idx_q <= '0;
      in_page_q  <= '0;
      lst_idx_q  <= '0;
      pages_q    <= 16'd1;
    end else begin
      irq_q <= 1'b0;

      // Only I/O queue pair 1, submission side.
      if (db_we && (db_qid == 16'd1) && !db_is_cq)
        st_q <= db_val;

      case (state)
        S_IDLE: if (cc[0] && (sh_q != st_q)) state <= S_FETCH;

        S_FETCH: if (hm_ready) state <= S_FWAIT;

        S_FWAIT: if (rsp_valid) begin
          if (rsp_err) begin
            cid_q <= rsp_data[31:16];
            sc_q  <= 8'h06;               // Internal Error
            state <= S_CPL;
          end else begin
            for (int i = 0; i < 16; i++)
              cmd[i] <= rsp_data[32*i +: 32];
            cid_q  <= rsp_data[31:16];
            opc_q  <= rsp_data[7:0];
            prp1_q <= {rsp_data[255:224], rsp_data[223:192]};   // DW6-7
            prp2_q <= {rsp_data[319:288], rsp_data[287:256]};   // DW8-9
            state  <= S_DECODE;
          end
        end

        S_DECODE: begin
          sc_q   <= 8'h00;
          blk_q  <= 16'd0;
          slba_q <= {cmd[11], cmd[10]};                       // DW11:DW10
          nlb_q  <= cmd[12][15:0];                            // 0-based
          is_wr_q <= (opc_q == 8'h01);
          page_idx_q <= 64'hFFFF_FFFF_FFFF_FFFF;              // nothing cached

          if ((opc_q != 8'h01) && (opc_q != 8'h02)) begin
            sc_q  <= 8'h01;                                   // Invalid Opcode
            state <= S_CPL;
          end else if ({cmd[11], cmd[10]} +
                       {48'd0, cmd[12][15:0]} + 64'd1 > SECTORS64) begin
            sc_q  <= 8'h80;                                   // LBA Out of Range
            state <= S_CPL;
          end else if (prp1_q[5:0] != 6'd0) begin
            sc_q  <= 8'h02;                                   // PRP1 misaligned
            state <= S_CPL;
          end else begin
            nblk_q  <= ({48'd0, cmd[12][15:0]} + 64'd1) * 16'd8;   // 8 blocks/LBA
            // pages spanned = ((prp1 offset + bytes - 1) >> 12) + 1
            pages_q <= ((({52'd0, prp1_q[11:0]} +
                          (({48'd0, cmd[12][15:0]} + 64'd1) << 9)) - 64'd1) >> 12) + 16'd1;
            state   <= S_ADDR;
          end
        end

        // ---- resolve the host page for this block ----
        S_ADDR: begin
          if (want_pg == page_idx_q) begin
            in_page_q <= in_page;
            state     <= is_wr_q ? S_WR_BLK : S_RD_BLK;
          end else if (want_pg == 64'd0) begin
            page_base_q <= prp1_pg;
            page_idx_q  <= 64'd0;
            in_page_q   <= in_page;
            state       <= is_wr_q ? S_WR_BLK : S_RD_BLK;
          end else if (pages_q == 16'd2) begin
            // exactly two pages: PRP2 is the second page itself
            page_base_q <= {prp2_q[63:12], 12'd0};
            page_idx_q  <= 64'd1;
            in_page_q   <= in_page;
            state       <= is_wr_q ? S_WR_BLK : S_RD_BLK;
          end else begin
            // more than two pages: PRP2 is a list, entry (page-1)
            lst_idx_q <= want_pg - 64'd1;
            state     <= S_LST;
          end
        end

        S_LST: if (hm_ready) state <= S_LST_WAIT;

        S_LST_WAIT: if (rsp_valid) begin
          page_base_q <= {rsp_data[63:12], 12'd0};
          page_idx_q  <= lst_idx_q + 64'd1;
          in_page_q   <= in_page;
          state       <= is_wr_q ? S_WR_BLK : S_RD_BLK;
        end

        // ---- device -> host ----
        S_RD_BLK:  state <= S_RD_WAIT;                 // ram_addr presented
        S_RD_WAIT: begin
          blk_data_q <= ram_rdata;
          state      <= S_RD_SEND;
        end
        S_RD_SEND: if (hm_ready) begin
          if (blk_q + 16'd1 == nblk_q) state <= S_CPL;
          else begin blk_q <= blk_q + 16'd1; state <= S_ADDR; end
        end

        // ---- host -> device ----
        S_WR_BLK: if (hm_ready) state <= S_WR_WAIT;
        S_WR_WAIT: if (rsp_valid) begin
          blk_data_q <= rsp_data;
          state      <= S_WR_COMMIT;
        end
        S_WR_COMMIT: begin
          if (blk_q + 16'd1 == nblk_q) state <= S_CPL;
          else begin blk_q <= blk_q + 16'd1; state <= S_ADDR; end
        end

        S_CPL: if (hm_ready) begin
          ct_q  <= next_ct;
          if (next_ct == 16'd0) phase_q <= ~phase_q;
          sh_q  <= next_sh;
          state <= S_IRQ;
        end

        S_IRQ: begin
          irq_q <= 1'b1;
          state <= S_IDLE;
        end

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
