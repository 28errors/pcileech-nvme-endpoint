// tb_nvme_admin.sv
// Self-checking testbench for nvme_admin with a host-memory model.
//
// Host memory layout:
//   0x1000  admin submission queue (16 entries x 64 B)
//   0x2000  PRP1 data buffer (4 KiB)
//   0x3000  admin completion queue
//
// Cases:
//   C1 Identify Controller (CNS 1): 4 KiB of id_ctrl.mem written to 0x2000,
//      completion posted at 0x3000 with SQHD=1, phase=1, CID=1, SC=0
//   C2 Identify Namespace (CNS 0): 4 KiB of id_ns.mem
//   C3 Get Log Page (LID 2): 4 KiB of log_02.mem
//   C4 unsupported opcode: completion with SC = Invalid Opcode (0x01)
//   C5 Get Features (FID 7): CDW0 = {3,3} (4 IO queues)

`timescale 1ns/1ps

module tb_nvme_admin;

  logic         clk = 0;
  logic         rst = 1;

  logic [31:0]  cc = 0, aqa = 0;
  logic [63:0]  asq = 0, acq = 0;

  logic         db_we = 0;
  logic [15:0]  db_qid = 0;
  logic         db_is_cq = 0;
  logic [15:0]  db_val = 0;

  logic         hm_valid, hm_ready, hm_is_wr;
  logic [63:0]  hm_addr;
  logic [9:0]   hm_len;
  logic [511:0] hm_wdata;

  logic         rsp_valid = 0, rsp_err = 0;
  logic [511:0] rsp_data = 0;
  logic [9:0]   rsp_len = 0;
  logic         rsp_ready;

  logic         irq;
  logic [9:0]   irq_vec;
  logic [15:0]  sq_head, cq_tail;

  logic [31:0]  hostmem [0:8191];
  logic [31:0]  id_ctrl_ref [0:1023];
  logic [31:0]  id_ns_ref   [0:1023];
  logic [31:0]  log2_ref    [0:1023];

  logic         cpl_ready;

  int  errs = 0;
  int  cq_n = 0;             // number of completion writes seen
  int  irq_n = 0;

  always #4 clk = ~clk;

  nvme_admin i_admin (
    .clk      (clk),
    .rst      (rst),
    .cc       (cc),
    .aqa      (aqa),
    .asq      (asq),
    .acq      (acq),
    .db_we    (db_we),
    .db_qid   (db_qid),
    .db_is_cq (db_is_cq),
    .db_val   (db_val),
    .hm_valid (hm_valid),
    .hm_ready (hm_ready),
    .hm_is_wr (hm_is_wr),
    .hm_addr  (hm_addr),
    .hm_len   (hm_len),
    .hm_wdata (hm_wdata),
    .rsp_valid(rsp_valid),
    .rsp_data (rsp_data),
    .rsp_len  (rsp_len),
    .rsp_err  (rsp_err),
    .rsp_ready(cpl_ready),
    .irq      (irq),
    .irq_vec  (irq_vec),
    .sq_head  (sq_head),
    .cq_tail  (cq_tail)
  );

  // ---- host model: answers reads from hostmem ----
  always @(posedge clk) if (irq) irq_n = irq_n + 1;

  logic [3:0] prev_st = 0;
  always @(posedge clk) begin
    if (i_admin.state !== prev_st) begin
      $display("[admin] %0d -> %0d sh=%0d st=%0d cc=%b",
               prev_st, i_admin.state, i_admin.sh_q, i_admin.st_q, cc[0]);
      prev_st = i_admin.state;
    end
  end

  // Present a whole read response in one cycle, which is the contract the
  // engine expects from nvme_host_mem (rsp_valid held until rsp_ready).
  task automatic respond_rd(input logic [63:0] a, input int ndw);
    begin
      repeat (2) @(posedge clk);
      rsp_data = 512'h0;
      for (int i = 0; i < ndw; i++)
        rsp_data[32*i +: 32] = hostmem[(a >> 2) + i];
      rsp_err = 1'b0;
      @(negedge clk);
      rsp_valid = 1'b1;
      do @(posedge clk); while (!cpl_ready);
      @(negedge clk);
      rsp_valid = 1'b0;
    end
  endtask

  // ---- capture requests (hm_ready is the requester ack) ----
  logic        busy = 0;
  logic [63:0] pend_addr;
  logic [9:0]  pend_len;
  logic        pend_wr;

  always @(posedge clk) begin
    if (hm_valid && hm_ready) begin
      pend_addr = hm_addr;
      pend_len  = hm_len;
      pend_wr   = hm_is_wr;
      if (hm_is_wr) begin
        for (int i = 0; i < hm_len; i++)
          hostmem[(hm_addr >> 2) + i] = hm_wdata[32*i +: 32];
        if ((hm_addr & 64'hFFFF_FFFF_FFFF_F000) == 64'h3000) cq_n = cq_n + 1;
      end else begin
        respond_rd(hm_addr, hm_len);
      end
    end
  end

  // hm_ready is high whenever the requester can take a command
  logic hm_ready_q = 1;
  assign hm_ready = 1'b1;

  // =========================================================================
  task automatic ring_sq(input logic [15:0] tail);
    begin
      @(negedge clk);
      db_qid = 0; db_is_cq = 0; db_val = tail; db_we = 1;
      @(negedge clk);
      db_we = 0;
    end
  endtask

  task automatic put_cmd(input int slot, input logic [7:0] opc, input int cid,
                        input logic [63:0] prp1, input logic [31:0] cdw10);
    begin
      for (int i = 0; i < 16; i++) hostmem[(32'h1000 >> 2) + slot*16 + i] = 32'h0;
      hostmem[(32'h1000 >> 2) + slot*16 + 0] = {cid[15:0], 8'h00, opc};
      hostmem[(32'h1000 >> 2) + slot*16 + 1] = 32'h1;
      hostmem[(32'h1000 >> 2) + slot*16 + 6] = prp1[31:0];
      hostmem[(32'h1000 >> 2) + slot*16 + 7] = prp1[63:32];
      hostmem[(32'h1000 >> 2) + slot*16 + 10] = cdw10;
    end
  endtask

  task automatic wait_cq(input int n);
    int guard = 0;
    while ((cq_n < n) && (guard < 20000)) begin @(posedge clk); guard++; end
    if (cq_n < n) begin
      $display("FAIL: completion %0d never posted (cq_n=%0d)", n, cq_n);
      errs++;
    end
  endtask

  task automatic check_completion(input int idx, input logic [15:0] cid,
                                  input logic [7:0] sc, input logic [31:0] cdw0);
    logic [31:0] w0, w2, w3;
    begin
      w0 = hostmem[(32'h3000 >> 2) + idx*4 + 0];
      w2 = hostmem[(32'h3000 >> 2) + idx*4 + 2];
      w3 = hostmem[(32'h3000 >> 2) + idx*4 + 3];
      if (w0 !== cdw0) begin $display("FAIL: cpl %0d DW0=%08h exp=%08h", idx, w0, cdw0); errs++; end
      if (w2[15:0] !== idx+1) begin
        $display("FAIL: cpl %0d SQHD=%0d exp=%0d", idx, w2[15:0], idx+1); errs++;
      end
      if (w2[31:16] !== 16'd0) begin $display("FAIL: cpl %0d SQID=%0d", idx, w2[31:16]); errs++; end
      if (w3[15:0] !== cid) begin $display("FAIL: cpl %0d CID=%0d exp=%0d", idx, w3[15:0], cid); errs++; end
      if (w3[16] !== 1'b1)  begin $display("FAIL: cpl %0d phase=%b", idx, w3[16]); errs++; end
      if (w3[24:17] !== sc) begin $display("FAIL: cpl %0d SC=%02h exp=%02h", idx, w3[24:17], sc); errs++; end
    end
  endtask

  task automatic check_data(input int base, input int ndw, input string what);
    logic [31:0] exp;
    begin
      for (int i = 0; i < ndw; i++) begin
        case (what)
          "id_ctrl": exp = id_ctrl_ref[i];
          "id_ns":   exp = id_ns_ref[i];
          default:   exp = log2_ref[i];
        endcase
        if (hostmem[(base >> 2) + i] !== exp) begin
          $display("FAIL: %s dword %0d = %08h exp %08h", what, i,
                   hostmem[(base >> 2) + i], exp);
          errs++;
        end
      end
    end
  endtask

  // =========================================================================
  initial begin #2000000; $display("FAILED: watchdog"); $finish; end

  initial begin
    $readmemh("id_ctrl.mem", id_ctrl_ref);
    $readmemh("id_ns.mem",   id_ns_ref);
    $readmemh("log_02.mem",  log2_ref);
    for (int i = 0; i < 8192; i++) hostmem[i] = 32'h0;

    aqa = (32'd15 << 16) | 32'd15;     // 16 SQ entries, 16 CQ entries
    asq = 64'h1000;
    acq = 64'h3000;

    repeat (4) @(posedge clk);
    rst = 0;
    repeat (2) @(posedge clk);
    cc = 32'h0000_0001;                // EN

    // ---- C1: Identify Controller ----
    put_cmd(0, 8'h06, 1, 64'h2000, 32'h0000_0001);
    ring_sq(16'd1);
    wait_cq(1);
    check_completion(0, 16'd1, 8'h00, 32'h0);
    check_data(32'h2000, 1024, "id_ctrl");
    repeat (5) @(posedge clk);
    if (irq_n == 0) begin $display("FAIL: no interrupt for C1"); errs++; end

    // ---- C2: Identify Namespace ----
    put_cmd(1, 8'h06, 2, 64'h2000, 32'h0000_0000);
    ring_sq(16'd2);
    wait_cq(2);
    check_completion(1, 16'd2, 8'h00, 32'h0);
    check_data(32'h2000, 1024, "id_ns");

    // ---- C3: Get Log Page LID 2 ----
    put_cmd(2, 8'h02, 3, 64'h2000, 32'h03FF_0002);
    ring_sq(16'd3);
    wait_cq(3);
    check_completion(2, 16'd3, 8'h00, 32'h0);
    check_data(32'h2000, 1024, "log2");

    // ---- C4: unsupported opcode ----
    put_cmd(3, 8'h7F, 4, 64'h2000, 32'h0);
    ring_sq(16'd4);
    wait_cq(4);
    check_completion(3, 16'd4, 8'h01, 32'h0);

    // ---- C5: Get Features FID 7 ----
    put_cmd(4, 8'h0A, 5, 64'h2000, 32'h0000_0007);
    ring_sq(16'd5);
    wait_cq(5);
    check_completion(4, 16'd5, 8'h00, 32'h0003_0003);

    if (errs == 0) $display("PASS: nvme_admin, %0d completions, %0d irq", cq_n, irq_n);
    else           $display("FAILED with %0d errors", errs);
    $finish;
  end

endmodule
