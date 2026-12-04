// tb_tlp_rx_framer.sv
// Self-checking testbench for tlp_rx_framer.
//
// Covers the framings the core actually produces on the 128-bit RX interface
// (PG054: a packet starts on the lower or upper QWORD only, so at DW0 or DW2):
//
//   S1  4-DW packet, one full beat, aligned at DW0
//   S2  two 3-DW packets trimmed by tkeep, back to back
//   S3  straddle: 6-DW packet P ends at DW1 while 3-DW packet Q starts at DW2
//   S4  8-DW packet spanning two beats
//   S5  same as S1 with downstream backpressure
//
// The scoreboard rebuilds each packet from the framed output (honouring
// m_tkeep), compares DW-for-DW against the expected list, and additionally
// requires m_tkeep to be a contiguous low-aligned mask (a non-contiguous keep
// means the segment length was computed wrong) and m_tuser_sop to pulse exactly
// once per packet.

`timescale 1ns/1ps

module tb_tlp_rx_framer;

  logic         clk = 0;
  logic         rst = 1;

  logic [127:0] s_tdata  = '0;
  logic [15:0]  s_tkeep  = '0;
  logic [21:0]  s_tuser  = '0;
  logic         s_tvalid = 0;
  logic         s_tready;

  logic [127:0] m_tdata;
  logic [15:0]  m_tkeep;
  logic         m_tlast;
  logic         m_tvalid;
  logic         m_tuser_sop;
  logic         m_tready = 1;

  always #4 clk = ~clk;   // 125 MHz

  tlp_rx_framer dut (
    .clk        (clk),
    .rst        (rst),
    .s_tdata    (s_tdata),
    .s_tkeep    (s_tkeep),
    .s_tuser    (s_tuser),
    .s_tvalid   (s_tvalid),
    .s_tready   (s_tready),
    .m_tdata    (m_tdata),
    .m_tkeep    (m_tkeep),
    .m_tlast    (m_tlast),
    .m_tvalid   (m_tvalid),
    .m_tuser_sop(m_tuser_sop),
    .m_tready   (m_tready)
  );

  // =========================================================================
  // Scoreboard
  // =========================================================================
  int  errs  = 0;
  int  got_n = 0;
  int  got_len [0:63];
  logic [31:0] got [0:63][0:63];

  int  exp_n = 0;
  int  exp_len [0:63];
  logic [31:0] exp_dw [0:63][0:63];

  int  cur_n = 0;
  logic [31:0] cur [0:63];

  function automatic bit contiguous_keep(input logic [15:0] k);
    bit seen_zero = 0;
    contiguous_keep = 1;
    for (int i = 0; i < 16; i++) begin
      if (k[i] == 1'b0) seen_zero = 1;
      else if (seen_zero) contiguous_keep = 0;   // a hole below a valid byte
    end
  endfunction

  always @(posedge clk) begin
    if (m_tvalid && m_tready) begin
      if (!contiguous_keep(m_tkeep)) begin
        $display("FAIL: non-contiguous tkeep 0x%04h", m_tkeep);
        errs++;
      end
      if (m_tuser_sop && cur_n != 0) begin
        $display("FAIL: sop arrived with %0d DWs already buffered", cur_n);
        errs++;
      end

      for (int i = 0; i < 4; i++) begin
        if (m_tkeep[4*i +: 4] != 4'h0) begin
          if (cur_n >= 64) begin
            $display("FAIL: packet overflow");
            errs++;
          end else begin
            cur[cur_n] = m_tdata[32*i +: 32];
            cur_n++;
          end
        end
      end

      if (m_tlast) begin
        for (int i = 0; i < cur_n; i++) got[got_n][i] = cur[i];
        got_len[got_n] = cur_n;
        got_n++;
        cur_n = 0;
      end
    end
  end

  // =========================================================================
  // Helpers
  // =========================================================================
  function automatic logic [127:0] pack4(input logic [31:0] d0, d1, d2, d3);
    pack4 = {d3, d2, d1, d0};
  endfunction

  task automatic beat(
    input logic [127:0] data,
    input logic [15:0]  keep,
    input logic         sop,
    input logic [3:0]   sop_byte,
    input logic         eof
  );
    begin
      @(negedge clk);
      s_tdata       = data;
      s_tkeep       = keep;
      s_tuser       = '0;
      s_tuser[21]   = eof;
      s_tuser[14]   = sop;
      s_tuser[13:10]= sop_byte;
      s_tvalid      = 1'b1;
      do @(posedge clk); while (!s_tready);
      @(negedge clk);
      s_tvalid = 1'b0;
    end
  endtask

  task automatic add_exp(input int len, input logic [31:0] d0, d1, d2, d3);
    begin
      exp_len[exp_n]   = len;
      exp_dw[exp_n][0] = d0;
      exp_dw[exp_n][1] = d1;
      exp_dw[exp_n][2] = d2;
      exp_dw[exp_n][3] = d3;
      exp_n++;
    end
  endtask

  task automatic add_exp_dw(input int idx, input int pos, input logic [31:0] d);
    exp_dw[idx][pos] = d;
  endtask

  // =========================================================================
  // Watchdog: never let a ready-wait hang the run silently again.
  // =========================================================================
  initial begin
    #200000;
    $display("FAILED: watchdog timeout at %0t ns", $time);
    $finish;
  end

  // =========================================================================
  // Stimulus
  // =========================================================================
  initial begin
    repeat (4) @(posedge clk);
    rst = 0;
    repeat (2) @(posedge clk);

    // ---- S1: single-beat 4-DW packet, aligned -----------------------------
    add_exp(4, 32'hA0, 32'hA1, 32'hA2, 32'hA3);
    beat(pack4(32'hA0, 32'hA1, 32'hA2, 32'hA3), 16'hFFFF, 1'b1, 4'd0, 1'b1);

    // ---- S2: two 3-DW packets trimmed by keep -----------------------------
    add_exp(3, 32'hB0, 32'hB1, 32'hB2, 32'h0);
    beat(pack4(32'hB0, 32'hB1, 32'hB2, 32'hDEAD), 16'h0FFF, 1'b1, 4'd0, 1'b1);

    add_exp(3, 32'hC0, 32'hC1, 32'hC2, 32'h0);
    beat(pack4(32'hC0, 32'hC1, 32'hC2, 32'hDEAD), 16'h0FFF, 1'b1, 4'd0, 1'b1);

    // ---- S3: straddle. P = 6 DW, Q = 3 DW --------------------------------
    add_exp(6, 32'h90, 32'h91, 32'h92, 32'h93);   // P[0..3]
    add_exp_dw(exp_n-1, 4, 32'h94);
    add_exp_dw(exp_n-1, 5, 32'h95);
    add_exp(3, 32'hD0, 32'hD1, 32'hD2, 32'h0);    // Q

    // P starts aligned, first four DWs, not finished
    beat(pack4(32'h90, 32'h91, 32'h92, 32'h93), 16'hFFFF, 1'b1, 4'd0, 1'b0);
    // beat: P[4],P[5] at DW0..1, Q[0],Q[1] at DW2..3, P ends here, Q continues
    beat(pack4(32'h94, 32'h95, 32'hD0, 32'hD1), 16'hFFFF, 1'b1, 4'd8, 1'b0);
    // Q[2] alone, ends Q
    beat(pack4(32'hD2, 32'h0, 32'h0, 32'h0),    16'h000F, 1'b0, 4'd0, 1'b1);

    // ---- S4: 8-DW packet across two beats --------------------------------
    add_exp(8, 32'hE0, 32'hE1, 32'hE2, 32'hE3);
    add_exp_dw(exp_n-1, 4, 32'hE4);
    add_exp_dw(exp_n-1, 5, 32'hE5);
    add_exp_dw(exp_n-1, 6, 32'hE6);
    add_exp_dw(exp_n-1, 7, 32'hE7);
    beat(pack4(32'hE0, 32'hE1, 32'hE2, 32'hE3), 16'hFFFF, 1'b1, 4'd0, 1'b0);
    beat(pack4(32'hE4, 32'hE5, 32'hE6, 32'hE7), 16'hFFFF, 1'b0, 4'd0, 1'b1);

    // ---- S5: backpressure -------------------------------------------------
    // m_tready is driven on the negedge. Changing it on the posedge makes the
    // scoreboard see a transfer the DUT's always_ff never sampled, which shows
    // up as a phantom duplicate packet.
    add_exp(4, 32'hF0, 32'hF1, 32'hF2, 32'hF3);
    fork
      begin
        @(negedge clk);
        m_tready = 0;
        repeat (25) @(negedge clk);
        m_tready = 1;
      end
      beat(pack4(32'hF0, 32'hF1, 32'hF2, 32'hF3), 16'hFFFF, 1'b1, 4'd0, 1'b1);
    join

    repeat (30) @(posedge clk);

    // =====================================================================
    // Check
    // =====================================================================
    if (got_n != exp_n) begin
      $display("FAIL: packet count got=%0d exp=%0d", got_n, exp_n);
      errs++;
    end

    for (int p = 0; p < exp_n; p++) begin
      if (p >= got_n) break;
      if (got_len[p] != exp_len[p]) begin
        $display("FAIL: pkt %0d len got=%0d exp=%0d", p, got_len[p], exp_len[p]);
        errs++;
      end
      for (int i = 0; i < exp_len[p] && i < got_len[p]; i++) begin
        if (got[p][i] !== exp_dw[p][i]) begin
          $display("FAIL: pkt %0d dw %0d got=0x%08h exp=0x%08h",
                   p, i, got[p][i], exp_dw[p][i]);
          errs++;
        end
      end
    end

    if (errs == 0) $display("PASS: tlp_rx_framer, %0d packets", got_n);
    else           $display("FAILED with %0d errors", errs);

    $finish;
  end

endmodule
