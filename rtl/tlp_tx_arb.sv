// tlp_tx_arb.sv
// 3-way round-robin arbiter for the 128-bit transmit stream.
//
// WHY IT IS NEEDED
// ----------------
// Three independent blocks produce TLPs: the configuration responder (CplD/Cpl
// for the two forwarded config windows), the BAR0 memory engine (CplD for
// register reads) and the host-memory requester (MemRd/MemWr for the admin
// engine and the NVM data path). Only one AXI-Stream exists, and a TLP must
// never be interleaved with another because the receiver has no per-beat
// source tag.
//
// GRANT POLICY
// ------------
// The grant is registered. A source is selected only when the stream is idle,
// and from then on the owner is held until that source asserts tlast. That
// guarantees packet atomicity without inspecting tdata.
//
// Registering the grant costs one idle cycle per packet. At 125 MHz with
// 16-byte beats that is a worst case of 2 Gbit/s per source on the beat
// boundaries, and 1 GB/s for a long burst, which is above the Gen2 x4 limit of
// this link, so it never becomes the bottleneck.
//
// Round-robin (not fixed priority) is deliberate: the host-memory requester can
// issue long bursts of reads, and a fixed-priority config path would either
// starve those reads or let them starve the configuration completions the host
// is blocking on.
//
// A source must hold tvalid and its payload stable from the cycle it is granted
// until tlast is accepted, which is the normal AXI-Stream contract.

`timescale 1ns/1ps

module tlp_tx_arb (
  input  logic          clk,
  input  logic          rst,          // active HIGH: user_reset_out

  // ---- sources: 0 = config responder, 1 = BAR0 engine, 2 = host-memory requester ----
  input  logic [2:0]        s_tvalid,
  output logic [2:0]        s_tready,
  input  logic [2:0][127:0] s_tdata,
  input  logic [2:0][15:0]  s_tkeep,
  input  logic [2:0]        s_tlast,

  // ---- core transmit stream ----
  output logic          tx_tvalid,
  output logic [127:0]  tx_tdata,
  output logic [15:0]   tx_tkeep,
  output logic          tx_tlast,
  input  logic          tx_tready
);

  logic [1:0] owner_q;
  logic       locked_q;
  logic [1:0] last_q;

  // Next owner, starting the search after the previous one so a busy source
  // cannot monopolise the stream.
  function automatic logic [1:0] pick(input logic [2:0] r, input logic [1:0] last);
    case (last)
      2'd0:    pick = r[1] ? 2'd1 : (r[2] ? 2'd2 : 2'd0);
      2'd1:    pick = r[2] ? 2'd2 : (r[0] ? 2'd0 : 2'd1);
      default: pick = r[0] ? 2'd0 : (r[1] ? 2'd1 : 2'd2);
    endcase
  endfunction

  // A grant is only ever asserted for the registered owner, so the cycle in
  // which a source is chosen is an idle cycle on the stream.
  logic [2:0] gnt;
  assign gnt = locked_q ? (3'b001 << owner_q) : 3'b000;

  assign s_tready = gnt & {3{tx_tready}};

  assign tx_tvalid = |(gnt & s_tvalid);
  assign tx_tdata  = s_tdata[owner_q];
  assign tx_tkeep  = s_tkeep[owner_q];
  assign tx_tlast  = s_tlast[owner_q];

  always_ff @(posedge clk) begin
    if (rst) begin
      owner_q  <= 2'd0;
      locked_q <= 1'b0;
      last_q   <= 2'd2;
    end else if (!locked_q) begin
      if (|s_tvalid) begin
        owner_q  <= pick(s_tvalid, last_q);
        locked_q <= 1'b1;
      end
    end else if (tx_tready && s_tlast[owner_q]) begin
      locked_q <= 1'b0;
      last_q   <= owner_q;
    end
  end

endmodule
