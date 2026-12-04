// nvme_lba_ram.sv
// LBA data backend: 256 sectors of 512 bytes (128 KiB), addressed in 64-byte
// blocks so one block is exactly one TLP payload.
//
// WHY 128 KiB
// -----------
// The xc7a35t has 1800 Kbit (225 KiB) of block RAM. The backend must leave room
// for the TLP buffers, the config shadow, the MSI-X table and the identify/log
// images, so it is 128 KiB: 1024 Kbit, a little over half the available RAM.
// The donor claims 1 TB; the namespace is sized honestly instead of pretending,
// and a transfer beyond the backend completes with LBA Out of Range rather than
// aliasing onto the same bytes.
//
// The read port is registered (one cycle), which is what lets it infer block RAM
// rather than distributed RAM.

`timescale 1ns/1ps

module nvme_lba_ram #(
  parameter int SECTORS = 256
)(
  input  logic          clk,
  input  logic [10:0]   addr,        // 64-byte block index: sector*8 + block
  input  logic          we,
  input  logic [511:0]  wdata,
  output logic [511:0]  rdata
);

  localparam int BLOCKS = SECTORS * 8;

  logic [511:0] mem [0:BLOCKS-1];

  always_ff @(posedge clk) begin
    if (we) mem[addr] <= wdata;
    rdata <= mem[addr];
  end

endmodule
