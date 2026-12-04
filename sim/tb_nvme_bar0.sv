// tb_nvme_bar0.sv
// Self-checking testbench for nvme_bar0 + nvme_regs.
//
// Drives Memory Read/Write TLPs into the framed receive stream and checks the
// completions the engine produces, plus the decoded register state.
//
// Cases:
//   C1  MemRd32 0x0000 -> CAP low  (0xF00100FF)
//   C2  MemRd32 0x0004 -> CAP high (0x00100030)
//   C3  MemRd32 0x0008 -> VS       (0x00010400)
//   C4  MemWr32 0x0014 = CC, posted: NO completion
//   C5  MemRd32 0x0014 -> the value just written
//   C6  MemWr32 0x0024/0x0028 = ASQ, MemRd both back
//   C7  MemWr32 0x002C/0x0030 = ACQ, MemRd both back
//   C8  MemWr32 0x1000 = 7  -> SQ0 tail doorbell, db_qid=0, db_is_cq=0
//   C9  MemWr32 0x1004 = 2  -> CQ0 head doorbell, db_is_cq=1
//   C10 MemWr32 0x1008 = 5  -> SQ1 tail doorbell, db_qid=1
//   C11 MemRd64 0x0000 (4DW header) -> CAP low
//   C12 MemRd32 len=4 at 0x0000 -> 2-beat CplD (CAP lo, CAP hi, VS, INTMS)
//   C13 MemRd32 len=9 -> Cpl UR
//   C14 MemRd32 with the reserved address bits set -> malformed, Cpl UR
//   C15 MemWr32 to a read-only register dword 0x0008 (VS): posted, ignored, and
//       a following read still returns 0x00010400

`timescale 1ns/1ps

module tb_nvme_bar0;

  localparam logic [7:0] BUS = 8'h02;
  localparam logic [4:0] DEV = 5'd0;
  localparam logic [2:0] FN  = 3'd0;

  logic         clk = 0;
  logic         rst = 1;

  logic         s_tvalid = 0;
  logic [127:0] s_tdata  = '0;
  logic [15:0]  s_tkeep  = '0;
  logic         s_tlast  = 0;
  logic         s_tuser_sop = 0;
  logic         s_tready;

  logic         m_tvalid;
  logic [127:0] m_tdata;
  logic [15:0]  m_tkeep;
  logic         m_tlast;
  logic         m_tready = 1;

  logic [13:0]  reg_addr;
  logic [31:0]  reg_wdata;
  logic [3:0]   reg_be;
  logic         reg_we;
  logic         reg_re;
  logic [31:0]  reg_rdata;
  logic         reg_ready;

  logic [31:0]  cc, aqa, intms, intmc;
  logic [63:0]  asq, acq;
  logic         nssr_pulse, db_we, db_is_cq;
  logic [15:0]  db_qid, db_val;
  logic         drop_pulse;

  always #4 clk = ~clk;

  // ---- register block ----
  nvme_regs i_regs (
    .clk        (clk),
    .rst_n      (~rst),
    .reg_addr   (reg_addr),
    .reg_wdata  (reg_wdata),
    .reg_be     (reg_be),
    .reg_rdata  (reg_rdata),
    .reg_we     (reg_we),
    .reg_re     (reg_re),
    .reg_ready  (reg_ready),
    .csts_rdy   (1'b1),
    .csts_cfs   (1'b0),
    .csts_shst  (2'b00),
    .csts_pp    (1'b0),
    .o_cc       (cc),
    .o_aqa      (aqa),
    .o_asq      (asq),
    .o_acq      (acq),
    .o_intms    (intms),
    .o_intmc    (intmc),
    .o_nssr_pulse(nssr_pulse),
    .db_we      (db_we),
    .db_qid     (db_qid),
    .db_is_cq   (db_is_cq),
    .db_val     (db_val)
  );

  // ---- TLP engine ----
  nvme_bar0 i_bar0 (
    .clk        (clk),
    .rst        (rst),
    .s_tvalid   (s_tvalid),
    .s_tdata    (s_tdata),
    .s_tkeep    (s_tkeep),
    .s_tlast    (s_tlast),
    .s_tuser_sop(s_tuser_sop),
    .s_tready   (s_tready),
    .m_tvalid   (m_tvalid),
    .m_tdata    (m_tdata),
    .m_tkeep    (m_tkeep),
    .m_tlast    (m_tlast),
    .m_tready   (m_tready),
    .reg_addr   (reg_addr),
    .reg_wdata  (reg_wdata),
    .reg_be     (reg_be),
    .reg_we     (reg_we),
    .reg_re     (reg_re),
    .reg_rdata  (reg_rdata),
    .cpl_id     ({BUS, DEV, FN}),
    .drop_pulse (drop_pulse)
  );

  // =========================================================================
  // Completion collector: reassembles beats into whole completions
  // =========================================================================
  int           nbeat = 0;
  logic [31:0]  cdw [0:31][0:11];
  int           cndw [0:31];

  always @(posedge clk) begin
    if (m_tvalid && m_tready) begin
      for (int lane = 0; lane < 4; lane++) begin
        if (&m_tkeep[4*lane +: 4]) begin
          cdw[nbeat][cndw[nbeat]] = m_tdata[32*lane +: 32];
          cndw[nbeat] = cndw[nbeat] + 1;
        end
      end
      if (m_tlast) begin
        nbeat = nbeat + 1;
      end
    end
  end

  int errs = 0;

  // =========================================================================
  // Doorbell event collector
  // =========================================================================
  int          dbn = 0;
  logic [15:0] dbq [0:15];
  logic        dbc [0:15];
  logic [15:0] dbv [0:15];

  always @(posedge clk) begin
    if (db_we) begin
      dbq[dbn] = db_qid;
      dbc[dbn] = db_is_cq;
      dbv[dbn] = db_val;
      dbn = dbn + 1;
    end
  end

  task automatic expect_db(input int idx, input logic [15:0] q,
                           input logic cq, input logic [15:0] v);
    begin
      int guard = 0;
      while ((dbn <= idx) && (guard < 100)) begin
        @(negedge clk);
        guard++;
      end
      if (idx >= dbn) begin
        $display("FAIL: doorbell %0d never arrived (dbn=%0d)", idx, dbn);
        errs++;
      end else if (dbq[idx] !== q || dbc[idx] !== cq || dbv[idx] !== v) begin
        $display("FAIL: doorbell %0d qid=%0d cq=%b val=%0d exp qid=%0d cq=%b val=%0d",
                 idx, dbq[idx], dbc[idx], dbv[idx], q, cq, v);
        errs++;
      end
    end
  endtask

  // =========================================================================
  // Packet construction and transmission
  // =========================================================================
  logic [31:0] pkt [0:15];
  int          npkt;

  // 32-bit memory read header
  task automatic mk_rd32(input logic [7:0] tag, input logic [31:0] addr, input logic [9:0] len);
    begin
      pkt[0] = {3'b000, 5'b00000, 14'd0, len};
      pkt[1] = {16'h0200, tag, 4'h0, 4'hF};
      pkt[2] = {addr[31:2], 2'b00};
      npkt   = 3;
    end
  endtask

  // 64-bit memory read header
  task automatic mk_rd64(input logic [7:0] tag, input logic [63:0] addr, input logic [9:0] len);
    begin
      pkt[0] = {3'b001, 5'b00000, 14'd0, len};
      pkt[1] = {16'h0200, tag, 4'h0, 4'hF};
      pkt[2] = addr[63:32];
      pkt[3] = {addr[31:2], 2'b00};
      npkt   = 4;
    end
  endtask

  // 32-bit memory write, one data dword
  task automatic mk_wr32(input logic [7:0] tag, input logic [31:0] addr, input logic [31:0] data);
    begin
      pkt[0] = {3'b010, 5'b00000, 14'd0, 10'd1};
      pkt[1] = {16'h0200, tag, 4'h0, 4'hF};
      pkt[2] = {addr[31:2], 2'b00};
      pkt[3] = data;
      npkt   = 4;
    end
  endtask

  // Pack pkt[0..npkt-1] into 128-bit beats and drive them.
  task automatic send_pkt;
    int beats, dw;
    logic [127:0] b;
    logic [15:0]  k;
    begin
      beats = (npkt + 3) / 4;
      for (int bi = 0; bi < beats; bi++) begin
        b = 128'h0;
        k = 16'h0;
        for (int lane = 0; lane < 4; lane++) begin
          dw = bi*4 + lane;
          if (dw < npkt) begin
            b[32*lane +: 32] = pkt[dw];
            k[lane]          = 1'b1;
          end
        end

        @(negedge clk);
        s_tdata     = b;
        s_tkeep     = k;
        s_tlast     = (bi == beats-1);
        s_tuser_sop = (bi == 0);
        s_tvalid    = 1'b1;
        do @(posedge clk); while (!s_tready);
        @(negedge clk);
        s_tvalid    = 1'b0;
        s_tuser_sop = 1'b0;
        s_tlast     = 1'b0;
      end
    end
  endtask

  // Wait for completion idx, then check its header.
  task automatic expect_cpl(
    input int          idx,
    input logic [2:0]  exp_status,
    input logic [7:0]  exp_tag,
    input logic [11:0] exp_bc,
    input int          exp_ndata,
    input logic [31:0] exp_d0,
    input logic [31:0] exp_d1,
    input logic [31:0] exp_d2
  );
    begin
      int guard = 0;
      while ((nbeat <= idx) && (guard < 200)) begin
        @(negedge clk);
        guard++;
      end
      if (idx >= nbeat) begin
        $display("FAIL: completion %0d never arrived (nbeat=%0d)", idx, nbeat);
        errs++;
      end else begin
        if (cdw[idx][0][31:29] !== (exp_ndata > 0 ? 3'b010 : 3'b000)) begin
          $display("FAIL: cpl %0d Fmt=%b ndata=%0d", idx, cdw[idx][0][31:29], exp_ndata);
          errs++;
        end
        if (cdw[idx][0][28:24] !== 5'b01010) begin
          $display("FAIL: cpl %0d Type=%b", idx, cdw[idx][0][28:24]); errs++;
        end
        if (cdw[idx][0][9:0] !== exp_ndata[9:0]) begin
          $display("FAIL: cpl %0d Length=%0d exp=%0d", idx, cdw[idx][0][9:0], exp_ndata);
          errs++;
        end
        if (cdw[idx][1][31:16] !== {BUS, DEV, FN}) begin
          $display("FAIL: cpl %0d completer=%04h", idx, cdw[idx][1][31:16]); errs++;
        end
        if (cdw[idx][1][15:13] !== exp_status) begin
          $display("FAIL: cpl %0d status=%b exp=%b", idx, cdw[idx][1][15:13], exp_status);
          errs++;
        end
        if (cdw[idx][1][11:0] !== exp_bc) begin
          $display("FAIL: cpl %0d byte count=%0d exp=%0d", idx, cdw[idx][1][11:0], exp_bc);
          errs++;
        end
        if (cdw[idx][2][15:8] !== exp_tag) begin
          $display("FAIL: cpl %0d tag=%02h exp=%02h", idx, cdw[idx][2][15:8], exp_tag);
          errs++;
        end
        if (cndw[idx] !== 3 + exp_ndata) begin
          $display("FAIL: cpl %0d dwords=%0d exp=%0d", idx, cndw[idx], 3 + exp_ndata);
          errs++;
        end
        if (exp_ndata >= 1 && cdw[idx][3] !== exp_d0) begin
          $display("FAIL: cpl %0d data0=%08h exp=%08h", idx, cdw[idx][3], exp_d0); errs++;
        end
        if (exp_ndata >= 2 && cdw[idx][4] !== exp_d1) begin
          $display("FAIL: cpl %0d data1=%08h exp=%08h", idx, cdw[idx][4], exp_d1); errs++;
        end
        if (exp_ndata >= 3 && cdw[idx][5] !== exp_d2) begin
          $display("FAIL: cpl %0d data2=%08h exp=%08h", idx, cdw[idx][5], exp_d2); errs++;
        end
      end
    end
  endtask

  // Posted-write settle: give the engine time to consume, expect no completion.
  task automatic expect_no_cpl(input int keep_count, input string what);
    begin
      repeat (20) @(posedge clk);
      if (nbeat != keep_count) begin
        $display("FAIL: %s produced a completion (nbeat=%0d exp=%0d)", what, nbeat, keep_count);
        errs++;
      end
    end
  endtask

  // =========================================================================
  // Watchdog
  // =========================================================================
  initial begin
    #500000;
    $display("FAILED: watchdog timeout at %0t", $time);
    $finish;
  end

  // =========================================================================
  // Stimulus
  // =========================================================================
  initial begin
    repeat (4) @(posedge clk);
    rst = 0;
    repeat (2) @(posedge clk);

    // C1..C3: identity registers
    mk_rd32(8'h01, 32'h0000_0000, 10'd1); send_pkt();
    expect_cpl(0, 3'b000, 8'h01, 12'd4, 1, 32'hF001_00FF, 0, 0);

    mk_rd32(8'h02, 32'h0000_0004, 10'd1); send_pkt();
    expect_cpl(1, 3'b000, 8'h02, 12'd4, 1, 32'h0010_0030, 0, 0);

    mk_rd32(8'h03, 32'h0000_0008, 10'd1); send_pkt();
    expect_cpl(2, 3'b000, 8'h03, 12'd4, 1, 32'h0001_0400, 0, 0);

    // C4: CC write is posted
    mk_wr32(8'h04, 32'h0000_0014, 32'h0046_0001); send_pkt();
    expect_no_cpl(3, "CC write");

    // C5: read CC back
    mk_rd32(8'h05, 32'h0000_0014, 10'd1); send_pkt();
    expect_cpl(3, 3'b000, 8'h05, 12'd4, 1, 32'h0046_0001, 0, 0);

    // C6: ASQ low/high
    mk_wr32(8'h06, 32'h0000_0024, 32'h1234_5000); send_pkt(); expect_no_cpl(4, "ASQlo write");
    mk_wr32(8'h07, 32'h0000_0028, 32'h0000_0001); send_pkt(); expect_no_cpl(4, "ASQhi write");
    mk_rd32(8'h08, 32'h0000_0024, 10'd1); send_pkt();
    expect_cpl(4, 3'b000, 8'h08, 12'd4, 1, 32'h1234_5000, 0, 0);
    mk_rd32(8'h09, 32'h0000_0028, 10'd1); send_pkt();
    expect_cpl(5, 3'b000, 8'h09, 12'd4, 1, 32'h0000_0001, 0, 0);
    if (asq !== 64'h0000_0001_1234_5000) begin
      $display("FAIL: ASQ=%016h", asq); errs++;
    end

    // C7: ACQ low/high
    mk_wr32(8'h0A, 32'h0000_002C, 32'hABCD_0000); send_pkt(); expect_no_cpl(6, "ACQlo write");
    mk_wr32(8'h0B, 32'h0000_0030, 32'h0000_0002); send_pkt(); expect_no_cpl(6, "ACQhi write");
    mk_rd32(8'h0C, 32'h0000_002C, 10'd1); send_pkt();
    expect_cpl(6, 3'b000, 8'h0C, 12'd4, 1, 32'hABCD_0000, 0, 0);
    mk_rd32(8'h0D, 32'h0000_0030, 10'd1); send_pkt();
    expect_cpl(7, 3'b000, 8'h0D, 12'd4, 1, 32'h0000_0002, 0, 0);
    if (acq !== 64'h0000_0002_ABCD_0000) begin
      $display("FAIL: ACQ=%016h", acq); errs++;
    end

    // C8..C10: doorbells
    mk_wr32(8'h0E, 32'h0000_1000, 32'h0000_0007); send_pkt();
    expect_db(0, 16'd0, 1'b0, 16'd7);
    expect_no_cpl(8, "SQ0 doorbell");

    mk_wr32(8'h0F, 32'h0000_1004, 32'h0000_0002); send_pkt();
    expect_db(1, 16'd0, 1'b1, 16'd2);
    expect_no_cpl(8, "CQ0 doorbell");

    mk_wr32(8'h10, 32'h0000_1008, 32'h0000_0005); send_pkt();
    expect_db(2, 16'd1, 1'b0, 16'd5);
    expect_no_cpl(8, "SQ1 doorbell");

    // C11: 64-bit read of CAP low
    mk_rd64(8'h11, 64'h0000_0000_0000_0000, 10'd1); send_pkt();
    expect_cpl(8, 3'b000, 8'h11, 12'd4, 1, 32'hF001_00FF, 0, 0);

    // C12: 4-dword read -> 2-beat completion
    mk_rd32(8'h12, 32'h0000_0000, 10'd4); send_pkt();
    expect_cpl(9, 3'b000, 8'h12, 12'd16, 4,
               32'hF001_00FF, 32'h0010_0030, 32'h0001_0400);
    if (cdw[9][6] !== 32'h0000_0000) begin
      $display("FAIL: cpl 9 data3=%08h (INTMS)", cdw[9][6]); errs++;
    end

    // C13: oversized read -> UR
    mk_rd32(8'h13, 32'h0000_0000, 10'd9); send_pkt();
    expect_cpl(10, 3'b001, 8'h13, 12'd0, 0, 0, 0, 0);

    // C14: reserved address bits set -> malformed, UR
    mk_rd32(8'h14, 32'h0000_0000, 10'd1);
    pkt[2][1:0] = 2'b10;
    send_pkt();
    expect_cpl(11, 3'b001, 8'h14, 12'd0, 0, 0, 0, 0);

    // C15: posted write to VS, ignored, read still donor value
    mk_wr32(8'h15, 32'h0000_0008, 32'hFFFF_FFFF); send_pkt();
    expect_no_cpl(12, "VS write");
    mk_rd32(8'h16, 32'h0000_0008, 10'd1); send_pkt();
    expect_cpl(12, 3'b000, 8'h16, 12'd4, 1, 32'h0001_0400, 0, 0);

    if (errs == 0) $display("PASS: nvme_bar0, %0d completions", nbeat);
    else           $display("FAILED with %0d errors", errs);

    $finish;
  end

endmodule
