// tb_nvme_io.sv
// Self-checking testbench for nvme_io + nvme_lba_ram with a host-memory model.
//
// Host memory:
//   0x1000  I/O submission queue (16 entries x 64 B)
//   0x3000  I/O completion queue
//   0x4000  single-page write source (512 B)
//   0x5000  single-page read destination
//   0x6000  multi-page write source, page 0
//   0x7000  PRP list for the write (entries 0x8000, 0x9000)
//   0x8000  multi-page write source, page 1
//   0x9000  multi-page write source, page 2
//   0xA000  multi-page read destination, page 0
//   0xB000  multi-page read destination, page 1
//   0xC000  multi-page read destination, page 2
//   0xD000  PRP list for the read
//
// Cases:
//   C1 NVM Write, 1 LBA (single page): SC=0
//   C2 NVM Read back, 1 LBA: data matches
//   C3 NVM Read of LBA 600: SC = LBA Out of Range (0x80)
//   C4 NVM Read with PRP1 not 64-byte aligned: SC = Invalid Field (0x02)
//   C5 NVM Write of 24 LBAs (12 KiB, 3 pages) via a PRP list: SC=0
//   C6 NVM Read of the same 24 LBAs via a second PRP list: data matches,
//      proving the engine walks PRP1 -> PRP2 list -> entries rather than
//      assuming one contiguous 4 KiB page

`timescale 1ns/1ps

module tb_nvme_io;

  logic         clk = 0;
  logic         rst = 1;

  logic [31:0]  cc = 0;
  logic [63:0]  sq_base = 64'h1000, cq_base = 64'h3000;
  logic [15:0]  sq_size = 16, cq_size = 16;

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

  logic [10:0]  ram_addr;
  logic         ram_we;
  logic [511:0] ram_wdata, ram_rdata;

  logic         irq;
  logic [9:0]   irq_vec;
  logic [15:0]  sq_head;

  logic [31:0]  hostmem [0:32767];
  int  errs = 0;
  int  cq_n = 0;
  int  irq_n = 0;

  always #4 clk = ~clk;

  nvme_io #(.SECTORS(256)) i_io (
    .clk      (clk),
    .rst      (rst),
    .cc       (cc),
    .sq_base  (sq_base),
    .cq_base  (cq_base),
    .sq_size  (sq_size),
    .cq_size  (cq_size),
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
    .rsp_ready(rsp_ready),
    .ram_addr (ram_addr),
    .ram_we   (ram_we),
    .ram_wdata(ram_wdata),
    .ram_rdata(ram_rdata),
    .irq      (irq),
    .irq_vec  (irq_vec),
    .sq_head_o(sq_head)
  );

  nvme_lba_ram #(.SECTORS(256)) i_ram (
    .clk   (clk),
    .addr  (ram_addr),
    .we    (ram_we),
    .wdata (ram_wdata),
    .rdata (ram_rdata)
  );

  assign hm_ready = 1'b1;

  always @(posedge clk) if (irq) irq_n = irq_n + 1;

  task automatic respond_rd(input logic [63:0] a, input int ndw);
    begin
      repeat (2) @(posedge clk);
      rsp_data = 512'h0;
      for (int i = 0; i < ndw; i++)
        rsp_data[32*i +: 32] = hostmem[(a >> 2) + i];
      rsp_err = 1'b0;
      @(negedge clk);
      rsp_valid = 1'b1;
      do @(posedge clk); while (!rsp_ready);
      @(negedge clk);
      rsp_valid = 1'b0;
    end
  endtask

  always @(posedge clk) begin
    if (hm_valid && hm_ready) begin
      if (hm_is_wr) begin
        for (int i = 0; i < hm_len; i++)
          hostmem[(hm_addr >> 2) + i] = hm_wdata[32*i +: 32];
        if ((hm_addr & 64'hFFFF_FFFF_FFFF_F000) == 64'h3000) cq_n = cq_n + 1;
      end else begin
        respond_rd(hm_addr, hm_len);
      end
    end
  end

  task automatic ring_sq(input logic [15:0] tail);
    begin
      @(negedge clk);
      db_qid = 1; db_is_cq = 0; db_val = tail; db_we = 1;
      @(negedge clk);
      db_we = 0;
    end
  endtask

  task automatic put_cmd(input int slot, input logic [7:0] opc, input int cid,
                        input logic [63:0] prp1, input logic [63:0] prp2,
                        input logic [63:0] slba, input logic [15:0] nlb);
    begin
      for (int i = 0; i < 16; i++) hostmem[(32'h1000 >> 2) + slot*16 + i] = 32'h0;
      hostmem[(32'h1000 >> 2) + slot*16 + 0]  = {cid[15:0], 8'h00, opc};
      hostmem[(32'h1000 >> 2) + slot*16 + 1]  = 32'h0000_0001;
      hostmem[(32'h1000 >> 2) + slot*16 + 6]  = prp1[31:0];
      hostmem[(32'h1000 >> 2) + slot*16 + 7]  = prp1[63:32];
      hostmem[(32'h1000 >> 2) + slot*16 + 8]  = prp2[31:0];
      hostmem[(32'h1000 >> 2) + slot*16 + 9]  = prp2[63:32];
      hostmem[(32'h1000 >> 2) + slot*16 + 10] = slba[31:0];
      hostmem[(32'h1000 >> 2) + slot*16 + 11] = slba[63:32];
      hostmem[(32'h1000 >> 2) + slot*16 + 12] = {16'd0, nlb};
    end
  endtask

  task automatic wait_cq(input int n);
    int guard = 0;
    while ((cq_n < n) && (guard < 60000)) begin @(posedge clk); guard++; end
    if (cq_n < n) begin
      $display("FAIL: completion %0d never posted (cq_n=%0d)", n, cq_n);
      errs++;
    end
  endtask

  task automatic check_cpl(input int idx, input logic [15:0] cid, input logic [7:0] sc);
    logic [31:0] w2, w3;
    begin
      w2 = hostmem[(32'h3000 >> 2) + idx*4 + 2];
      w3 = hostmem[(32'h3000 >> 2) + idx*4 + 3];
      if (w2[31:16] !== 16'd1) begin $display("FAIL: cpl %0d SQID=%0d", idx, w2[31:16]); errs++; end
      if (w2[15:0] !== idx+1)  begin $display("FAIL: cpl %0d SQHD=%0d", idx, w2[15:0]); errs++; end
      if (w3[15:0] !== cid)    begin $display("FAIL: cpl %0d CID=%0d", idx, w3[15:0]); errs++; end
      if (w3[16] !== 1'b1)     begin $display("FAIL: cpl %0d phase=%b", idx, w3[16]); errs++; end
      if (w3[24:17] !== sc)    begin $display("FAIL: cpl %0d SC=%02h exp=%02h", idx, w3[24:17], sc); errs++; end
    end
  endtask

  // compare `n` dwords at host address `a` against the pattern
  function automatic logic [31:0] pat(input int i);
    pat = 32'hC0DE_0000 | i;
  endfunction

  task automatic check_pattern(input logic [63:0] a, input int base, input int ndw);
    begin
      for (int i = 0; i < ndw; i++) begin
        if (hostmem[(a >> 2) + i] !== pat(base + i)) begin
          $display("FAIL: %08h dword %0d = %08h exp %08h", a, i,
                   hostmem[(a >> 2) + i], pat(base + i));
          errs++;
        end
      end
    end
  endtask

  // write 64-bit PRP list entry `idx` at byte address `a` with value `v`
  task automatic put_list(input logic [63:0] a, input int idx, input logic [63:0] v);
    begin
      hostmem[(a >> 2) + idx*2 + 0] = v[31:0];
      hostmem[(a >> 2) + idx*2 + 1] = v[63:32];
    end
  endtask

  initial begin #4000000; $display("FAILED: watchdog"); $finish; end

  initial begin
    for (int i = 0; i < 32768; i++) hostmem[i] = 32'h0;

    // single-page source pattern
    for (int i = 0; i < 128; i++) hostmem[(32'h4000 >> 2) + i] = 32'hBEEF_0000 | i;

    // multi-page source: 12 KiB spread over 0x6000, 0x8000, 0x9000
    for (int i = 0; i < 1024; i++) hostmem[(32'h6000 >> 2) + i] = pat(i);
    for (int i = 0; i < 1024; i++) hostmem[(32'h8000 >> 2) + i] = pat(1024 + i);
    for (int i = 0; i < 1024; i++) hostmem[(32'h9000 >> 2) + i] = pat(2048 + i);
    put_list(64'h7000, 0, 64'h8000);
    put_list(64'h7000, 1, 64'h9000);

    // multi-page destination lists
    put_list(64'hD000, 0, 64'hB000);
    put_list(64'hD000, 1, 64'hC000);

    repeat (4) @(posedge clk);
    rst = 0;
    repeat (2) @(posedge clk);
    cc = 32'h1;

    // ---- C1: single-page write, LBA 0 ----
    put_cmd(0, 8'h01, 16'd11, 64'h4000, 64'h0, 64'd0, 16'd0);
    ring_sq(16'd1);
    wait_cq(1);
    check_cpl(0, 16'd11, 8'h00);

    // ---- C2: single-page read back ----
    put_cmd(1, 8'h02, 16'd12, 64'h5000, 64'h0, 64'd0, 16'd0);
    ring_sq(16'd2);
    wait_cq(2);
    check_cpl(1, 16'd12, 8'h00);
    repeat (10) @(posedge clk);
    for (int i = 0; i < 128; i++) begin
      if (hostmem[(32'h5000 >> 2) + i] !== (32'hBEEF_0000 | i)) begin
        $display("FAIL: single-page readback dword %0d = %08h exp %08h", i,
                 hostmem[(32'h5000 >> 2) + i], 32'hBEEF_0000 | i);
        errs++;
      end
    end

    // ---- C3: LBA out of range ----
    put_cmd(2, 8'h02, 16'd13, 64'h5000, 64'h0, 64'd600, 16'd0);
    ring_sq(16'd3);
    wait_cq(3);
    check_cpl(2, 16'd13, 8'h80);

    // ---- C4: PRP1 not 64-byte aligned ----
    put_cmd(3, 8'h02, 16'd14, 64'h4020, 64'h0, 64'd0, 16'd0);
    ring_sq(16'd4);
    wait_cq(4);
    check_cpl(3, 16'd14, 8'h02);

    // ---- C5: 24 LBAs (12 KiB) written via a PRP list ----
    put_cmd(4, 8'h01, 16'd15, 64'h6000, 64'h7000, 64'd0, 16'd23);
    ring_sq(16'd5);
    wait_cq(5);
    check_cpl(4, 16'd15, 8'h00);

    // ---- C6: read the same 12 KiB back through a second list ----
    put_cmd(5, 8'h02, 16'd16, 64'hA000, 64'hD000, 64'd0, 16'd23);
    ring_sq(16'd6);
    wait_cq(6);
    check_cpl(5, 16'd16, 8'h00);
    repeat (20) @(posedge clk);
    check_pattern(64'hA000, 0,    1024);
    check_pattern(64'hB000, 1024, 1024);
    check_pattern(64'hC000, 2048, 1024);

    if (errs == 0) $display("PASS: nvme_io, %0d completions, %0d irq", cq_n, irq_n);
    else           $display("FAILED with %0d errors", errs);
    $finish;
  end

endmodule
