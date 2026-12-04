// nvme_regs.sv
// NVMe BAR0 controller register block (16 KiB window).
// Target: LambdaConcept Screamer M.2 (Artix-7), Vivado 2022.1.
// Constants: donor_fp_pkg (Kingston NV2 SNV2S1000G fingerprint).
//
// Owns: CAP, VS, INTMS, INTMC, CC, CSTS, NSSR, AQA, ASQ, ACQ, and the
// doorbell region (0x1000+). Does NOT own the MSI-X table/PBA (BAR0 0x2000+,
// handled in the interrupt block) or the queue memory itself.
//
// Bus: single-cycle register slave. reg_rdata is valid the cycle reg_re is
// high; writes commit on reg_we. reg_ready is a one-cycle ack.

`timescale 1ns/1ps

module nvme_regs
  import donor_fp_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,

  // ---- BAR0 register bus (byte address within 16 KiB) ----
  input  logic [13:0] reg_addr,
  input  logic [31:0] reg_wdata,
  input  logic [3:0]  reg_be,        // byte enables, bit 0 = byte 0 (LSB)
  output logic [31:0] reg_rdata,
  input  logic        reg_we,
  input  logic        reg_re,
  output logic        reg_ready,

  // ---- controller status into CSTS ----
  input  logic        csts_rdy,
  input  logic        csts_cfs,
  input  logic [1:0]  csts_shst,
  input  logic        csts_pp,

  // ---- decoded control to the rest of the controller ----
  output logic [31:0] o_cc,
  output logic [31:0] o_aqa,
  output logic [63:0] o_asq,
  output logic [63:0] o_acq,
  output logic [31:0] o_intms,
  output logic [31:0] o_intmc,
  output logic        o_nssr_pulse,

  // ---- doorbell write events ----
  output logic        db_we,
  output logic [15:0] db_qid,
  output logic        db_is_cq,
  output logic [15:0] db_val,

  // ---- MSI-X table read port (BAR0 0x2000..0x20FF) ----
  input  logic [5:0]  msix_raddr,
  output logic [31:0] msix_rdata
);

  // ---------------------------------------------------------------------
  logic [31:0] cc_q, aqa_q, intms_q, intmc_q;
  logic [31:0] asq_lo_q, asq_hi_q, acq_lo_q, acq_hi_q;
  logic [31:0] msix_tbl [0:63];        // 16 vectors x 4 dwords
  logic [31:0] pba_q;
  logic [31:0] csts_val;

  logic [11:0] word;
  logic [11:0] db_index;
  logic        db_region;

  assign word      = reg_addr[13:2];
  assign db_region = (reg_addr[13:12] == 2'b01);      // 0x1000..0x1FFF
  assign db_index  = reg_addr[11:2];

  // CSTS composite: bit0 RDY, bit1 CFS, 3:2 SHST, 4 PP, 5 NSSRO
  assign csts_val = {26'b0, 1'b0, csts_pp, csts_shst, csts_cfs, csts_rdy};

  // ---------------------------------------------------------------------
  // Read mux (combinational; doorbell region reads as 0)
  // ---------------------------------------------------------------------
  always_comb begin
    reg_rdata = 32'h0000_0000;
    // MSI-X table and PBA live in BAR0 at 0x2000..0x2103 and are ordinary
    // memory as far as the host is concerned.
    if ((word >= 12'h800) && (word <= 12'h83F))
      reg_rdata = msix_tbl[word[5:0]];
    else if (word == 12'h840)
      reg_rdata = pba_q;
    else unique case (word)
      12'h000: reg_rdata = NVME_CAP[31:0];
      12'h001: reg_rdata = NVME_CAP[63:32];
      12'h002: reg_rdata = NVME_VS;
      12'h003: reg_rdata = intms_q;
      12'h004: reg_rdata = intmc_q;
      12'h005: reg_rdata = cc_q;
      12'h006: reg_rdata = csts_val;
      12'h007: reg_rdata = 32'h0;           // NSSR reads 0
      12'h008: reg_rdata = aqa_q;
      12'h009: reg_rdata = asq_lo_q;
      12'h00A: reg_rdata = asq_hi_q;
      12'h00B: reg_rdata = acq_lo_q;
      12'h00C: reg_rdata = acq_hi_q;
      default: reg_rdata = 32'h0000_0000;
    endcase
  end

  // ---------------------------------------------------------------------
  // Byte-enable merge. A configuration or memory write may enable only some
  // bytes of the dword; the unselected bytes keep their current value.
  // ---------------------------------------------------------------------
  function automatic logic [31:0] merge(input logic [31:0] old_v,
                                        input logic [31:0] new_v,
                                        input logic [3:0]  be);
    logic [31:0] m;
    m[7:0]   = be[0] ? new_v[7:0]   : old_v[7:0];
    m[15:8]  = be[1] ? new_v[15:8]  : old_v[15:8];
    m[23:16] = be[2] ? new_v[23:16] : old_v[23:16];
    m[31:24] = be[3] ? new_v[31:24] : old_v[31:24];
    merge = m;
  endfunction

  // ---------------------------------------------------------------------
  // Writes
  // ---------------------------------------------------------------------
  // Doorbell payload: bytes 0/1 of the dword, honouring byte enables.
  wire [31:0] db_wdata = merge(32'h0, reg_wdata, {2'b00, reg_be[1:0]});

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cc_q      <= 32'h0;
      aqa_q     <= 32'h0;
      intms_q   <= 32'h0;
      intmc_q   <= 32'h0;
      asq_lo_q  <= 32'h0;
      asq_hi_q  <= 32'h0;
      acq_lo_q  <= 32'h0;
      acq_hi_q  <= 32'h0;
      pba_q        <= 32'h0;
      db_we     <= 1'b0;
      db_qid    <= 16'h0;
      db_is_cq  <= 1'b0;
      db_val    <= 16'h0;
      o_nssr_pulse <= 1'b0;
      reg_ready <= 1'b0;
    end else begin
      db_we        <= 1'b0;
      o_nssr_pulse <= 1'b0;
      reg_ready    <= reg_we | reg_re;

      if (reg_we && !db_region) begin
        if ((word >= 12'h800) && (word <= 12'h83F))
          msix_tbl[word[5:0]] <= merge(msix_tbl[word[5:0]], reg_wdata, reg_be);
        else unique case (word)
          12'h003: intms_q  <= merge(intms_q,  reg_wdata, reg_be);
          12'h004: intmc_q  <= merge(intmc_q,  reg_wdata, reg_be);
          12'h005: cc_q     <= merge(cc_q,     reg_wdata, reg_be);
          12'h007: o_nssr_pulse <= (reg_be == 4'hF) && (reg_wdata == 32'h4E56_4D65);
          12'h008: aqa_q    <= merge(aqa_q,    reg_wdata, reg_be);
          12'h009: asq_lo_q <= merge(asq_lo_q, reg_wdata, reg_be);  // ASQ base, low
          12'h00A: asq_hi_q <= merge(asq_hi_q, reg_wdata, reg_be);  // ASQ base, high
          12'h00B: acq_lo_q <= merge(acq_lo_q, reg_wdata, reg_be);  // ACQ base, low
          12'h00C: acq_hi_q <= merge(acq_hi_q, reg_wdata, reg_be);  // ACQ base, high
          default: ;                                  // RO or unused
        endcase
      end

      if (reg_we && db_region) begin
        db_we    <= 1'b1;
        db_is_cq <= db_index[0];                      // 0 = SQ tail, 1 = CQ head
        db_qid   <= {4'b0, db_index[11:1]};           // DSTRD=0 -> 8B per queue pair
        db_val   <= db_wdata[15:0];
      end
    end
  end

  // ---------------------------------------------------------------------
  assign o_cc     = cc_q;
  assign o_aqa    = aqa_q;
  assign o_asq    = {asq_hi_q, asq_lo_q};
  assign o_acq    = {acq_hi_q, acq_lo_q};
  assign o_intms  = intms_q;
  assign o_intmc  = intmc_q;

  assign msix_rdata = msix_tbl[msix_raddr];

endmodule
