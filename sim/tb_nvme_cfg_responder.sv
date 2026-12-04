// tb_nvme_cfg_responder.sv
// Self-checking testbench for nvme_cfg_responder.
//
// Requires config_shadow.mem in the simulation run directory (from rtl/rom).
//
// The two forwarded windows are DWORD ranges (PG054 p.230):
//   legacy    0x2A..0x3F  -> bytes 0xA8..0xFF
//   extended  >= 0x43     -> bytes 0x10C..0xFFF (core owns DSN 0x100..0x10B)
//
// Cases:
//   C1  read 0x2A  -> 0, first dword of the legacy window (lower bound inclusive)
//   C2  read 0xB0  -> 0x000F0011, MSI-X in cold-boot state (Enable clear)
//   C3  write 0xB0 = 0xC0000011 -> Cpl, byte count 4
//   C4  read 0xB0  -> 0xC00F0011, Enable and Function Mask set, Table Size kept
//   C5  write 0xB0 = 0, clears both writable bits
//   C6  read 0xB0  -> 0x000F0011, Table Size (RO) survived both writes
//   C7  write 0xB4 = 0x12345000 -> Cpl (Table Offset/BIR is fully RW)
//   C8  read 0xB4  -> 0x12345000
//   C9  write 0xA8 = 0xDEADBEEF -> Cpl, data discarded (read-only dword)
//   C10 read 0xA8  -> 0
//   C11 read 0x00  -> UR, below the legacy window
//   C12 read 0x40  -> UR, byte 0x100 is the core's DSN, never forwarded
//   C13 read 0x40 as type 1 -> UR
//   C14 read 0x10C -> 0x15820001, donor AER header relocated by the image
//   C15 read 0x110 -> 0, uncorrectable error status
//   C16 write 0x110 = 0xFFFFFFFF -> Cpl
//   C17 read 0x110 -> 0, proving RW1C rather than plain RW
//   C18 read 0x114 -> 0x00400000, donor uncorrectable error mask
//   C19 write 0x114 = 0xFFFFFFFF -> only donor-implemented bits are stored
//   C20 read 0x114 -> 0x00462030
//   C21 read 0x124 -> 0x000000A0, donor correctable severity
//   C22 read 0x158 -> 0x17810019, donor next cap: chain survives relocation
//   C23 read 0xB0 with m_tready held low -> exactly one completion, on release
//
// Every completion is also checked for: completer ID, status, requester ID echo,
// tag echo, byte count, Fmt/Type/Length, and tkeep.

`timescale 1ns/1ps

module tb_nvme_cfg_responder;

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

  logic         cfg_hit;

  always #4 clk = ~clk;

  nvme_cfg_responder #(.INIT_FILE("config_shadow.mem")) dut (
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
    .bus_num    (BUS),
    .dev_num    (DEV),
    .fn_num     (FN),
    .cfg_hit    (cfg_hit)
  );

  // =========================================================================
  // Completion collector
  // =========================================================================
  int           rsp_n = 0;
  logic [127:0] rsp_q [0:31];
  logic [15:0]  rsp_keep [0:31];

  always @(posedge clk) begin
    if (m_tvalid && m_tready) begin
      rsp_q[rsp_n]    = m_tdata;
      rsp_keep[rsp_n] = m_tkeep;
      rsp_n++;
    end
  end

  int errs = 0;

  // =========================================================================
  // Request builder
  // =========================================================================
  function automatic logic [127:0] mk_req(
    input logic [2:0]  fmt,
    input logic [4:0]  typ,
    input logic [9:0]  len,
    input logic [15:0] req_id,
    input logic [7:0]  tag,
    input logic [3:0]  be,
    input logic [9:0]  addr,
    input logic [31:0] wdata
  );
    logic [31:0] dw0, dw1, dw2, dw3;
    // DW0: Fmt[31:29] Type[28:24], everything between Type and Length is 0.
    dw0 = {fmt, typ, 14'd0, len};
    // DW1: Requester ID[31:16] Tag[15:8] LastDWBE[7:4] FirstDWBE[3:0]
    dw1 = {req_id, tag, 4'b0000, be};
    // DW2: Bus[31:24] Dev[23:19] Fn[18:16] Rsvd[15:12]
    //      ExtReg[11:8] Reg[7:2] Rsvd[1:0]; 10-bit dword addr = {ExtReg, Reg}
    dw2 = {BUS, DEV, FN, 4'b0000, addr[9:6], addr[5:0], 2'b00};
    dw3 = wdata;
    mk_req = {dw3, dw2, dw1, dw0};
  endfunction

  // Drive one request beat and wait for it to be accepted.
  task automatic send(input logic [127:0] pkt);
    begin
      @(negedge clk);
      s_tdata      = pkt;
      s_tkeep      = 16'hFFFF;
      s_tlast      = 1'b1;
      s_tuser_sop  = 1'b1;
      s_tvalid     = 1'b1;
      do @(posedge clk); while (!s_tready);
      @(negedge clk);
      s_tvalid    = 1'b0;
      s_tuser_sop = 1'b0;
      s_tlast     = 1'b0;
    end
  endtask

  // Wait until rsp_n reaches len, then check the completion at index i.
  task automatic expect_cpl(
    input int          idx,
    input logic [2:0]  exp_status,     // 0 = SC, 1 = UR
    input logic [15:0] exp_reqid,
    input logic [7:0]  exp_tag,
    input logic [11:0] exp_bc,
    input logic        has_data,
    input logic [31:0] exp_data
  );
    begin
      int guard;
      guard = 0;
      // Wait for the completion rather than assuming a latency. Sample on the
      // negedge so the collector's update is stable.
      while ((rsp_n <= idx) && (guard < 100)) begin
        @(negedge clk);
        guard++;
      end
      if (idx >= rsp_n) begin
        $display("FAIL: completion %0d never arrived (rsp_n=%0d)", idx, rsp_n);
        errs++;
      end else begin
        logic [31:0] dw0, dw1, dw2, dw3;
        dw0 = rsp_q[idx][31:0];
        dw1 = rsp_q[idx][63:32];
        dw2 = rsp_q[idx][95:64];
        dw3 = rsp_q[idx][127:96];

        if (dw0[31:29] !== (has_data ? 3'b010 : 3'b000)) begin
          $display("FAIL: cpl %0d Fmt=%b", idx, dw0[31:29]); errs++;
        end
        if (dw0[28:24] !== 5'b01010) begin
          $display("FAIL: cpl %0d Type=%b", idx, dw0[28:24]); errs++;
        end
        if (dw0[9:0] !== (has_data ? 10'd1 : 10'd0)) begin
          $display("FAIL: cpl %0d Length=%0d", idx, dw0[9:0]); errs++;
        end
        if (dw1[31:16] !== {BUS, DEV, FN}) begin
          $display("FAIL: cpl %0d completer id=%04h", idx, dw1[31:16]); errs++;
        end
        if (dw1[15:13] !== exp_status) begin
          $display("FAIL: cpl %0d status=%b exp=%b", idx, dw1[15:13], exp_status);
          errs++;
        end
        if (dw1[11:0] !== exp_bc) begin
          $display("FAIL: cpl %0d byte count=%0d exp=%0d", idx, dw1[11:0], exp_bc);
          errs++;
        end
        if (dw2[31:16] !== exp_reqid) begin
          $display("FAIL: cpl %0d requester id=%04h exp=%04h",
                   idx, dw2[31:16], exp_reqid); errs++;
        end
        if (dw2[15:8] !== exp_tag) begin
          $display("FAIL: cpl %0d tag=%02h exp=%02h", idx, dw2[15:8], exp_tag);
          errs++;
        end
        if (has_data && (dw3 !== exp_data)) begin
          $display("FAIL: cpl %0d data=%08h exp=%08h", idx, dw3, exp_data); errs++;
        end
        if (rsp_keep[idx] !== (has_data ? 16'hFFFF : 16'h0FFF)) begin
          $display("FAIL: cpl %0d keep=%04h", idx, rsp_keep[idx]); errs++;
        end
        if (!m_tlast) begin
          $display("FAIL: cpl %0d m_tlast low at handshake", idx); errs++;
        end
      end
    end
  endtask

  // =========================================================================
  // Watchdog
  // =========================================================================
  initial begin
    #100000;
    $display("FAILED: watchdog timeout at %0t", $time);
    $finish;
  end

  // =========================================================================
  // Stimulus
  // =========================================================================
  logic [15:0] RID;
  logic [7:0]  TAG;
  int          ci = 0;          // index of the completion under test

  // ---- typed helpers: each drives one request and checks its completion ----
  task automatic rd(input logic [9:0] a, input logic [7:0] t, input logic [31:0] exp);
    begin
      send(mk_req(3'b000, 5'b00100, 10'd1, RID, t, 4'hF, a, 32'h0));
      expect_cpl(ci, 3'b000, RID, t, 12'd4, 1'b1, exp);
      ci++;
    end
  endtask

  task automatic wr(input logic [9:0] a, input logic [7:0] t, input logic [31:0] d);
    begin
      send(mk_req(3'b010, 5'b00100, 10'd1, RID, t, 4'hF, a, d));
      expect_cpl(ci, 3'b000, RID, t, 12'd4, 1'b0, 32'h0);
      ci++;
    end
  endtask

  task automatic rd_ur(input logic [9:0] a, input logic [7:0] t);
    begin
      send(mk_req(3'b000, 5'b00100, 10'd1, RID, t, 4'hF, a, 32'h0));
      expect_cpl(ci, 3'b001, RID, t, 12'd0, 1'b0, 32'h0);
      ci++;
    end
  endtask

  initial begin
    RID = 16'h0200;
    TAG = 8'h00;

    repeat (4) @(posedge clk);
    rst = 0;
    repeat (2) @(posedge clk);

    // ---- legacy window: 0x2A..0x3F (bytes 0xA8..0xFF) --------------------
    rd (10'h02A, 8'h01, 32'h0000_0000);   // first dword of the window
    rd (10'h02C, 8'h02, 32'h000F_0011);   // 0xB0 MSI-X, cold boot
    wr (10'h02C, 8'h03, 32'hC000_0011);   // Enable + Function Mask
    rd (10'h02C, 8'h04, 32'hC00F_0011);   // Table Size (RO) is retained
    wr (10'h02C, 8'h05, 32'h0000_0000);
    rd (10'h02C, 8'h06, 32'h000F_0011);   // Table Size survives: RO
    wr (10'h02D, 8'h07, 32'h1234_5000);   // 0xB4 Table Offset / BIR
    rd (10'h02D, 8'h08, 32'h1234_5000);
    wr (10'h02A, 8'h09, 32'hDEAD_BEEF);   // read-only dword, data discarded
    rd (10'h02A, 8'h0A, 32'h0000_0000);

    // ---- rejects ----------------------------------------------------------
    rd_ur(10'h000, 8'h0B);                // below the legacy window
    rd_ur(10'h040, 8'h0C);                // 0x100: core's DSN, never forwarded
    send(mk_req(3'b000, 5'b00110, 10'd1, RID, 8'h0D, 4'hF, 10'h02C, 32'h0));
    expect_cpl(ci, 3'b001, RID, 8'h0D, 12'd0, 1'b0, 32'h0); ci++;  // type 1

    // ---- extended window: >= 0x43 (bytes >= 0x10C) -----------------------
    rd (10'h043, 8'h0E, 32'h1582_0001);   // relocated donor AER header
    rd (10'h044, 8'h0F, 32'h0000_0000);   // uncorrectable status
    wr (10'h044, 8'h10, 32'hFFFF_FFFF);   // RW1C
    rd (10'h044, 8'h11, 32'h0000_0000);   // still clear: not a plain RW register
    rd (10'h045, 8'h12, 32'h0040_0000);   // donor uncorrectable mask
    wr (10'h045, 8'h13, 32'hFFFF_FFFF);   // only donor-implemented bits store
    rd (10'h045, 8'h14, 32'h0046_2030);
    rd (10'h049, 8'h15, 32'h0000_00A0);   // donor correctable severity
    rd (10'h056, 8'h16, 32'h1781_0019);   // donor next cap, unchanged

    // ---- backpressure -----------------------------------------------------
    TAG = 8'h17;
    @(negedge clk);
    m_tready = 0;
    send(mk_req(3'b000, 5'b00100, 10'd1, RID, TAG, 4'hF, 10'h02C, 32'h0));
    repeat (10) @(posedge clk);
    if (rsp_n != ci) begin
      $display("FAIL: completion issued while m_tready low (rsp_n=%0d ci=%0d)", rsp_n, ci);
      errs++;
    end
    @(negedge clk);
    m_tready = 1;
    expect_cpl(ci, 3'b000, RID, TAG, 12'd4, 1'b1, 32'h000F_0011); ci++;

    // exactly one completion, no duplicate after release
    repeat (10) @(posedge clk);
    if (rsp_n != ci) begin
      $display("FAIL: unexpected completion count %0d (expected %0d)", rsp_n, ci);
      errs++;
    end

    if (errs == 0) $display("PASS: nvme_cfg_responder, %0d completions", rsp_n);
    else           $display("FAILED with %0d errors", errs);

    $finish;
  end

endmodule
