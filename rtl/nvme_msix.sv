// nvme_msix.sv
// MSI-X interrupt generator.
//
// WHY THE USER LOGIC HAS TO DO THIS
// ---------------------------------
// The 7-series core's cfg_interrupt interface produces legacy INTx and MSI
// messages. It does not implement MSI-X: the MSI-X table lives in user BAR
// memory, and only the user logic knows what the host programmed into it. The
// host will almost always enable MSI-X on an NVMe device (the donor advertises
// 16 vectors), so without this block no completion interrupt is ever seen.
//
// HOW IT WORKS
// ------------
// On an interrupt request, read the four dwords of the vector's table entry
// straight out of the BAR0 table storage, then emit a one-dword posted write of
// the message data to the message address. That is exactly the transaction the
// PCIe specification defines for MSI-X (PCIe Base 4.0, 6.1.4): the device writes
// the message data to the address the host programmed.
//
// Vector control bit 0 masks the vector; a masked vector produces no write. The
// function mask is applied by the caller through msix_fmask, and the global
// enable through msix_en, both of which come from the core's MSI-X control
// register, so the user-visible enable state is the hardware state.
//
// TABLE ENTRY LAYOUT (PCIe Base 4.0, 6.1.4)
//   dword 0  Message Address (lower 32 bits)
//   dword 1  Message Address (upper 32 bits)
//   dword 2  Message Data
//   dword 3  Vector Control: bit 0 mask

`timescale 1ns/1ps

module nvme_msix (
  input  logic        clk,
  input  logic        rst,

  // ---- interrupt request ----
  input  logic        irq,
  input  logic [9:0]  irq_vec,

  // ---- global enable state from the core's MSI-X capability ----
  input  logic        msix_en,
  input  logic        msix_fmask,

  // ---- BAR0 table read port ----
  output logic [5:0]  tbl_raddr,
  input  logic [31:0] tbl_rdata,

  // ---- host-memory write ----
  output logic        hm_valid,
  input  logic        hm_ready,
  output logic        hm_is_wr,
  output logic [63:0] hm_addr,
  output logic [9:0]  hm_len,
  output logic [511:0] hm_wdata
);

  typedef enum logic [2:0] { S_IDLE, S_RD, S_WR, S_DONE } state_t;
  state_t state;

  logic [3:0]  vec_q;
  logic [1:0]  idx_q;
  logic [31:0] ent [0:3];

  assign tbl_raddr = {vec_q[3:0], 2'b00} + {4'd0, idx_q};

  wire addr_masked = ent[3][0];              // vector control bit 0

  always_comb begin
    hm_valid = (state == S_WR) && !addr_masked;
    hm_is_wr = 1'b1;
    hm_addr  = {ent[1], ent[0][31:2], 2'b00};
    hm_len   = 10'd1;
    hm_wdata = {480'h0, ent[2]};
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      state <= S_IDLE;
      vec_q <= 4'd0;
      idx_q <= 2'd0;
      for (int i = 0; i < 4; i++) ent[i] <= 32'h0;
    end else begin
      case (state)
        S_IDLE: if (irq && msix_en && !msix_fmask) begin
          vec_q <= irq_vec[3:0];
          idx_q <= 2'd0;
          state <= S_RD;
        end

        // Four cycles: one table dword per cycle.
        S_RD: begin
          ent[idx_q] <= tbl_rdata;
          if (idx_q == 2'd3) state <= S_WR;
          else               idx_q <= idx_q + 2'd1;
        end

        S_WR: if (addr_masked || hm_ready) state <= S_DONE;

        S_DONE: if (!irq) state <= S_IDLE;

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
