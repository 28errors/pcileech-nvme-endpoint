// tlp_rx_framer.sv
// Normalise the 7-series 128-bit AXI-Stream receive interface into
// packet-aligned beats, one segment per output beat.
//
// WHY THIS EXISTS
// ---------------
// The core does not hand you one TLP per beat. On the 128-bit RX interface:
//   * m_axis_rx_tlast is TIED LOW and must not be used (PG054). End of packet
//     is signalled by m_axis_rx_tuser[21] (rx_is_eof).
//   * A TLP may begin on the upper QWORD of a beat, and a packet may end in the
//     same beat in which the next one begins (PG054, rx_is_sof / rx_is_eof).
// A consumer that reads the header from tdata[31:0] and trusts tlast will drop
// packets and mis-parse headers. Every downstream block (config responder, NVMe
// command parser, queue engine) would otherwise carry this logic.
//
// tuser encoding (128-bit interface, PG054 "rx_is_sof[4:0]" / "rx_is_eof"):
//   rx_is_sof = m_axis_rx_tuser[14:10]
//       [14]     a new packet starts in this beat
//       [13:10]  byte offset of its first byte (0..15), so start_dw = >>2
//   rx_is_eof = m_axis_rx_tuser[21:17]
//       [21]     a packet ends in this beat
//   [13:10] is a BYTE offset. A DW-aligned TLP starts at 0 or 8, so start_dw is
//   0 or 2. Slicing [12:11] instead would map byte 4 to DW 2, hence >>2.
//
// OUTPUT CONTRACT
//   * m_tuser_sop is high on the first beat of every packet and only there.
//   * DW0 of the packet is m_tdata[31:0] on that beat.
//   * A packet is never split across a beat boundary; the split happens between
//     segments, so a consumer never has to reassemble one beat from two packets.
//   * m_tkeep marks valid bytes with a contiguous low-aligned mask.
//   * m_tlast is a real end-of-packet marker (the core's tlast is tied low).
//
// SEGMENT MODEL
//   A beat holds at most two segments:
//     seg0 - the packet already in progress when the beat arrives
//     seg1 - a new packet that starts part-way into the beat
//   Two segments are only possible when the in-progress packet ends at DW1 and
//   the next starts at DW2: a TLP header is 3 DW, so a packet starting at DW0
//   cannot finish early enough to allow a second start (starts are DW0/DW2
//   only). At most one rx_is_sof per beat confirms this.
//
// THROUGHPUT / ARBITRATION
//   One beat is buffered, so s_tready is simply "buffer empty". That removes any
//   s_tready<->m_tready dependency, so a stalled consumer can never wedge the
//   producer into a wait on a ready that will not come. Cost is one dead cycle
//   between input beats: 16 B / 2 clk = 8 B/clk = 1.0 GB/s at 125 MHz. That is
//   deliberately below the 2.0 GB/s an x4 Gen2 link carries; the BRAM LBA
//   backend cannot sustain 2 GB/s anyway. Documented ceiling, not an accident.

`timescale 1ns/1ps

module tlp_rx_framer
(
  input  logic         clk,
  input  logic         rst,          // active HIGH: user_reset_out

  // ---- raw receive stream from the PCIe core ----
  input  logic [127:0] s_tdata,
  input  logic [15:0]  s_tkeep,
  input  logic [21:0]  s_tuser,
  input  logic         s_tvalid,
  output logic         s_tready,

  // ---- packet-aligned stream ----
  output logic [127:0] m_tdata,
  output logic [15:0]  m_tkeep,
  output logic         m_tlast,
  output logic         m_tvalid,
  output logic         m_tuser_sop,
  input  logic         m_tready
);

  // =========================================================================
  // Raw beat decode
  // =========================================================================
  wire       s_sop    = s_tuser[14];
  wire       s_eof    = s_tuser[21];
  wire [1:0] s_sop_dw = s_tuser[13:10] >> 2;   // byte offset -> DW index

  function automatic logic [1:0] last_valid_dw(input logic [15:0] k);
    if      (k[15:12] != 4'h0) last_valid_dw = 2'd3;
    else if (k[11:8]  != 4'h0) last_valid_dw = 2'd2;
    else if (k[7:4]   != 4'h0) last_valid_dw = 2'd1;
    else                       last_valid_dw = 2'd0;
  endfunction

  wire [1:0] s_last_dw = last_valid_dw(s_tkeep);

  // =========================================================================
  // Segment geometry, computed from the raw beat
  // =========================================================================
  // A packet is already in progress at DW0 unless this beat starts one there.
  wire has_seg0 = !(s_sop && (s_sop_dw == 2'd0));

  wire [1:0] seg0_start  = 2'd0;
  wire [1:0] seg0_end    = s_sop  ? (s_sop_dw - 2'd1)
                         : s_eof  ? s_last_dw
                         :          2'd3;
  wire       seg0_is_new = 1'b0;                 // continuation, never a SOP
  wire       seg0_is_end = s_sop ? 1'b1 : s_eof;

  wire       has_seg1    = s_sop;
  wire [1:0] seg1_start  = s_sop_dw;
  wire [1:0] seg1_end    = (s_eof && !has_seg0) ? s_last_dw : 2'd3;
  wire       seg1_is_end = s_eof && !has_seg0;

  // =========================================================================
  // Buffered segment state
  // =========================================================================
  logic [127:0] beat_q;
  logic         valid_q;

  logic [1:0]   start_q;
  logic [1:0]   end_q;
  logic         is_new_q;
  logic         is_end_q;

  logic         two_q;          // 1 if a second segment is pending in beat_q
  logic [1:0]   s1_start_q;
  logic [1:0]   s1_end_q;
  logic         s1_is_end_q;

  wire load = s_tvalid && s_tready;
  wire emit = valid_q && m_tready;

  // Single in-flight segment: ready only when the buffer is free. No dependence
  // on m_tready, so backpressure cannot deadlock the producer.
  assign s_tready = !valid_q;

  // 3 bits: a full segment is 4 DW and 4-0+1 truncates to 0 in 2 bits.
  wire [2:0] n_dw = {1'b0, end_q} - {1'b0, start_q} + 3'd1;

  // Slide the first DW of the segment down to [31:0]. Right-shift a
  // zero-extended copy so result[i] = beat_q[i + start_q]; `<<` would push the
  // selected DW above bit 127 and emit zeros instead.
  wire [255:0] shifted = {128'h0, beat_q} >> (start_q * 32);

  assign m_tvalid    = valid_q;
  assign m_tdata     = shifted[127:0];
  assign m_tkeep     = 16'hFFFF >> ((3'd4 - n_dw) * 4);
  assign m_tuser_sop = valid_q && is_new_q;   // segment always starts at DW0 of m_tdata
  assign m_tlast     = valid_q && is_end_q;

  // =========================================================================
  // Sequential
  // =========================================================================
  always_ff @(posedge clk) begin
    if (rst) begin
      beat_q     <= '0;
      valid_q    <= 1'b0;
      start_q    <= 2'd0;
      end_q      <= 2'd0;
      is_new_q   <= 1'b0;
      is_end_q   <= 1'b0;
      two_q      <= 1'b0;
      s1_start_q <= 2'd0;
      s1_end_q   <= 2'd0;
      s1_is_end_q<= 1'b0;
    end else begin
      if (emit) begin
        if (two_q) begin
          // second segment of this beat takes over the buffer
          start_q    <= s1_start_q;
          end_q      <= s1_end_q;
          is_new_q   <= 1'b1;              // it is a fresh packet header
          is_end_q   <= s1_is_end_q;
          two_q      <= 1'b0;
        end else begin
          valid_q    <= 1'b0;
        end
      end

      // Load has priority and can only coincide with a free buffer, because
      // s_tready is asserted only then.
      if (load) begin
        beat_q  <= s_tdata;
        valid_q <= 1'b1;
        if (has_seg0) begin
          start_q     <= seg0_start;
          end_q       <= seg0_end;
          is_new_q    <= seg0_is_new;
          is_end_q    <= seg0_is_end;
          two_q       <= has_seg1;
          s1_start_q  <= seg1_start;
          s1_end_q    <= seg1_end;
          s1_is_end_q <= seg1_is_end;
        end else begin
          // beat begins with a header: only seg1 exists
          start_q     <= seg1_start;
          end_q       <= seg1_end;
          is_new_q    <= 1'b1;
          is_end_q    <= seg1_is_end;
          two_q       <= 1'b0;
          s1_start_q  <= 2'd0;
          s1_end_q    <= 2'd0;
          s1_is_end_q <= 1'b0;
        end
      end
    end
  end

endmodule
