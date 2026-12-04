// tb_nvme_host_mem.sv
// Self-checking testbench for nvme_host_mem.
//
// Cases:
//   C1 MemWr64, len 4, non-zero address: header fields and payload byte-exact
//   C2 posted write produces no response and releases req_ready afterwards
//   C3 MemRd64, len 4: request header byte-exact
//   C4 a 4-dword completion is reassembled into rsp_data, rsp_len = 4, no error
//   C5 MemRd64, len 1: Last DW BE must be 0 (only First BE applies)
//   C6 a completion with status UR sets rsp_err
//   C7 a completion with the wrong tag sets rsp_err
//   C8 req_ready is low while a read is outstanding

`timescale 1ns/1ps

module tb_nvme_host_mem;

  localparam logic [15:0] RID = 16'h0200;
  localparam logic [7:0]  TAG = 8'h80;

  logic         clk = 0;
  logic         rst = 1;

  logic         req_valid = 0;
  logic         req_ready;
  logic         req_is_wr = 0;
  logic [63:0]  req_addr = 0;
  logic [9:0]   req_len = 0;
  logic [511:0] req_wdata = 0;

  logic         rsp_valid;
  logic [511:0] rsp_data;
  logic [9:0]   rsp_len;
  logic         rsp_err;
  logic         rsp_ready = 1;

  logic         cpl_valid = 0;
  logic [127:0] cpl_tdata = 0;
  logic [15:0]  cpl_tkeep = 0;
  logic         cpl_last = 0;
  logic         cpl_ready;

  logic         tx_valid;
  logic [127:0] tx_data;
  logic [15:0]  tx_keep;
  logic         tx_last;
  logic         tx_ready = 1;

  always #4 clk = ~clk;

  nvme_host_mem #(.TAG(TAG)) dut (
    .clk      (clk),
    .rst      (rst),
    .req_valid(req_valid),
    .req_ready(req_ready),
    .req_is_wr(req_is_wr),
    .req_addr (req_addr),
    .req_len  (req_len),
    .req_wdata(req_wdata),
    .rsp_valid(rsp_valid),
    .rsp_data (rsp_data),
    .rsp_len  (rsp_len),
    .rsp_err  (rsp_err),
    .rsp_ready(rsp_ready),
    .cpl_valid(cpl_valid),
    .cpl_tdata(cpl_tdata),
    .cpl_tkeep(cpl_tkeep),
    .cpl_last (cpl_last),
    .cpl_ready(cpl_ready),
    .tx_valid (tx_valid),
    .tx_data  (tx_data),
    .tx_keep  (tx_keep),
    .tx_last  (tx_last),
    .tx_ready (tx_ready),
    .req_id   (RID)
  );

  int errs = 0;

  // ---- collect transmitted beats ----
  int           txn = 0;
  logic [127:0] txb [0:15];
  logic [15:0]  txk [0:15];
  logic         txl [0:15];
  int           tx_start = 0;

  always @(posedge clk) begin
    if (tx_valid && tx_ready) begin
      txb[txn] = tx_data;
      txk[txn] = tx_keep;
      txl[txn] = tx_last;
      txn = txn + 1;
    end
  end

  task automatic send_req(input logic wr, input logic [63:0] addr,
                          input logic [9:0] len, input logic [511:0] wdata);
    begin
      @(negedge clk);
      req_is_wr = wr;
      req_addr  = addr;
      req_len   = len;
      req_wdata = wdata;
      req_valid = 1'b1;
      do @(posedge clk); while (!req_ready);
      @(negedge clk);
      req_valid = 1'b0;
    end
  endtask

  // inject a completion: status, tag, data dwords
  task automatic send_cpl(input logic [2:0] status, input logic [7:0] tag,
                          input int ndata, input logic [31:0] d0,
                          input logic [31:0] d1, input logic [31:0] d2,
                          input logic [31:0] d3);
    logic [31:0] dw [0:15];
    int n, beats, dwi;
    logic [127:0] b;
    logic [15:0]  k;
    begin
      dw[0] = {3'b010, 5'b01010, 14'd0, ndata[9:0]};
      dw[1] = {16'h0201, status, 1'b0, ndata[11:0] * 4};
      dw[2] = {RID, tag, 8'h00};
      dw[3] = d0; dw[4] = d1; dw[5] = d2; dw[6] = d3;
      n = 3 + ndata;
      beats = (n + 3) / 4;
      for (int bi = 0; bi < beats; bi++) begin
        b = '0; k = '0;
        for (int lane = 0; lane < 4; lane++) begin
          dwi = bi*4 + lane;
          if (dwi < n) begin b[32*lane +: 32] = dw[dwi]; k[4*lane +: 4] = 4'hF; end
        end
        @(negedge clk);
        cpl_tdata = b;
        cpl_tkeep = k;
        cpl_last  = (bi == beats-1);
        cpl_valid = 1'b1;
        do @(posedge clk); while (!cpl_ready);
        @(negedge clk);
        cpl_valid = 1'b0;
        cpl_last  = 1'b0;
      end
    end
  endtask

  // =========================================================================
  logic [63:0] ADDR = 64'h0000_0001_2345_6000;

  initial begin
    #500000; $display("FAILED: watchdog timeout"); $finish;
  end

  initial begin
    logic [511:0] wd;
    repeat (4) @(posedge clk);
    rst = 0;
    repeat (2) @(posedge clk);

    // ---- C1/C2: posted write, 4 dwords ----
    wd = 512'h0;
    wd[31:0]   = 32'hAAAA_0001;
    wd[63:32]  = 32'hBBBB_0002;
    wd[95:64]  = 32'hCCCC_0003;
    wd[127:96] = 32'hDDDD_0004;
    send_req(1'b1, ADDR, 10'd4, wd);

    wait (txn >= 2);
    @(negedge clk);
    if (txb[0][31:0] !== 32'h6000_0004) begin
      $display("FAIL: wr DW0=%08h exp=60000004", txb[0][31:0]); errs++;
    end
    if (txb[0][63:32] !== {RID, TAG, 4'hF, 4'hF}) begin
      $display("FAIL: wr DW1=%08h exp=%08h", txb[0][63:32], {RID, TAG, 4'hF, 4'hF}); errs++;
    end
    if (txb[0][95:64] !== 32'h0000_0001) begin
      $display("FAIL: wr DW2=%08h", txb[0][95:64]); errs++;
    end
    if (txb[0][127:96] !== 32'h2345_6000) begin
      $display("FAIL: wr DW3=%08h", txb[0][127:96]); errs++;
    end
    if (txb[1][31:0] !== 32'hAAAA_0001 || txb[1][63:32] !== 32'hBBBB_0002 ||
        txb[1][95:64] !== 32'hCCCC_0003 || txb[1][127:96] !== 32'hDDDD_0004) begin
      $display("FAIL: wr payload"); errs++;
    end
    if (txl[0] || !txl[1]) begin
      $display("FAIL: wr tlast %b %b (txn=%0d npkt=%0d nbeats=%0d)",
               txl[0], txl[1], txn, dut.npkt, dut.nbeats);
      errs++;
    end
    if (txk[0] !== 16'hFFFF || txk[1] !== 16'hFFFF) begin
      $display("FAIL: wr keep %04h %04h", txk[0], txk[1]); errs++;
    end
    repeat (10) @(posedge clk);
    if (rsp_valid) begin $display("FAIL: posted write produced a response"); errs++; end

    // ---- C3/C4: read 4 dwords, then complete it ----
    txn = 0;
    send_req(1'b0, ADDR, 10'd4, 512'h0);
    wait (txn >= 1);
    @(negedge clk);
    if (txb[0][31:0] !== 32'h2000_0004) begin
      $display("FAIL: rd DW0=%08h exp=20000004", txb[0][31:0]); errs++;
    end
    if (txb[0][63:32] !== {RID, TAG, 4'hF, 4'hF}) begin
      $display("FAIL: rd DW1=%08h", txb[0][63:32]); errs++;
    end

    // C8: request must not be accepted while the read is outstanding
    if (req_ready) begin $display("FAIL: req_ready high during read"); errs++; end

    send_cpl(3'b000, TAG, 4, 32'h1111_0001, 32'h2222_0002,
             32'h3333_0003, 32'h4444_0004);
    wait (rsp_valid);
    @(negedge clk);
    if (rsp_len !== 10'd4) begin $display("FAIL: rsp_len=%0d", rsp_len); errs++; end
    if (rsp_err) begin $display("FAIL: rsp_err set on good completion"); errs++; end
    if (rsp_data[31:0] !== 32'h1111_0001 || rsp_data[63:32] !== 32'h2222_0002 ||
        rsp_data[95:64] !== 32'h3333_0003 || rsp_data[127:96] !== 32'h4444_0004) begin
      $display("FAIL: rsp_data %08h %08h %08h %08h",
               rsp_data[31:0], rsp_data[63:32], rsp_data[95:64], rsp_data[127:96]);
      errs++;
    end
    @(posedge clk);

    // ---- C5: single-dword read, Last DW BE = 0 ----
    txn = 0;
    send_req(1'b0, ADDR, 10'd1, 512'h0);
    wait (txn >= 1);
    @(negedge clk);
    if (txb[0][63:32] !== {RID, TAG, 4'h0, 4'hF}) begin
      $display("FAIL: rd1 DW1=%08h exp=%08h", txb[0][63:32], {RID,TAG,4'h0,4'hF}); errs++;
    end
    send_cpl(3'b000, TAG, 1, 32'hDEAD_BEEF, 0, 0, 0);
    wait (rsp_valid);
    @(negedge clk);
    if (rsp_data[31:0] !== 32'hDEAD_BEEF) begin
      $display("FAIL: rd1 data=%08h", rsp_data[31:0]); errs++;
    end
    if (rsp_err) begin $display("FAIL: rd1 rsp_err"); errs++; end
    @(posedge clk);

    // ---- C6: UR completion sets rsp_err ----
    txn = 0;
    send_req(1'b0, ADDR, 10'd1, 512'h0);
    wait (txn >= 1);
    send_cpl(3'b001, TAG, 0, 0, 0, 0, 0);
    wait (rsp_valid);
    @(negedge clk);
    if (!rsp_err) begin $display("FAIL: UR did not set rsp_err"); errs++; end
    @(posedge clk);

    // ---- C7: wrong tag sets rsp_err ----
    txn = 0;
    send_req(1'b0, ADDR, 10'd1, 512'h0);
    wait (txn >= 1);
    send_cpl(3'b000, 8'h99, 1, 32'h0, 0, 0, 0);
    wait (rsp_valid);
    @(negedge clk);
    if (!rsp_err) begin $display("FAIL: wrong tag did not set rsp_err"); errs++; end

    if (errs == 0) $display("PASS: nvme_host_mem");
    else           $display("FAILED with %0d errors", errs);
    $finish;
  end

endmodule
