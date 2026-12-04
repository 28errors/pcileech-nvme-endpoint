// nvme_admin.sv
// NVMe admin submission/completion queue engine.
//
// WHAT IT DOES
// ------------
// Watches the SQ0 tail doorbell, fetches the 64-byte command from host memory at
// ASQ + head*64, executes it, streams data to the PRP1 address, and posts a
// 16-byte completion entry at ACQ + tail*16 with the correct phase tag.
//
// COMMANDS IMPLEMENTED
//   Identify (0x06)          CNS 0 -> namespace, CNS 1 -> controller,
//                            CNS 2 -> active namespace list (single NSID)
//   Get Log Page (0x02)      LID 1,2,3,5,6 served from the captured blocks
//   Create IO SQ/CQ (0x01/05) accepted
//   Delete IO SQ/CQ (0x00/04) accepted
//   Set/Get Features (0x09/0A) plausible values, Number of Queues granted
//   Abort (0x08)             completed successfully, nothing to abort
//   Async Event Request      consumed and deliberately left outstanding
//   anything else            completion status Invalid Opcode (0x01)
//
// DELIBERATE LIMITS
// -----------------
// The PRP list is not walked: the data buffer must be one contiguous page
// described by PRP1, which is exactly how a driver allocates the 4 KiB Identify
// and log buffers and the 4-byte namespace list.
//
// The Async Event Request is consumed without a completion, which is what a
// device with no events to report does. Completing it immediately would make the
// Linux driver re-submit in a tight loop.
//
// CQ flow control is not enforced: the engine assumes the host keeps up, which
// is true for admin traffic. The host's CQ head doorbell is accepted and ignored.
//
// COMPLETION ENTRY (NVMe 1.4, Figure 137)
//   DW0  command specific
//   DW1  reserved
//   DW2  SQHD[15:0], SQID[31:16]
//   DW3  CID[15:0], P[16], SC[24:17], SCT[27:25], CRD[29:28], M[30], DNR[31]

`timescale 1ns/1ps

module nvme_admin #(
  parameter string ID_CTRL_FILE = "id_ctrl.mem",
  parameter string ID_NS_FILE   = "id_ns.mem",
  parameter string LOG_01_FILE  = "log_01.mem",
  parameter string LOG_02_FILE  = "log_02.mem",
  parameter string LOG_03_FILE  = "log_03.mem",
  parameter string LOG_05_FILE  = "log_05.mem",
  parameter string LOG_06_FILE  = "log_06.mem"
)(
  input  logic          clk,
  input  logic          rst,

  // ---- controller configuration / state ----
  input  logic [31:0]   cc,
  input  logic [31:0]   aqa,
  input  logic [63:0]   asq,
  input  logic [63:0]   acq,

  // ---- SQ0 tail doorbell ----
  input  logic          db_we,
  input  logic [15:0]   db_qid,
  input  logic          db_is_cq,
  input  logic [15:0]   db_val,

  // ---- host-memory requester ----
  output logic          hm_valid,
  input  logic          hm_ready,
  output logic          hm_is_wr,
  output logic [63:0]   hm_addr,
  output logic [9:0]    hm_len,
  output logic [511:0]  hm_wdata,

  input  logic          rsp_valid,
  input  logic [511:0]  rsp_data,
  input  logic [9:0]    rsp_len,
  input  logic          rsp_err,
  output logic          rsp_ready,

  // ---- interrupt ----
  output logic          irq,
  output logic [9:0]    irq_vec,

  // ---- queue bookkeeping ----
  output logic [15:0]   sq_head,
  output logic [15:0]   cq_tail,

  // ---- created I/O queue pair 1 (used by the NVM engine) ----
  output logic [63:0]   io_sq_base,
  output logic [63:0]   io_cq_base,
  output logic [15:0]   io_sq_size,
  output logic [15:0]   io_cq_size
);

  // =========================================================================
  // Static data blocks (4 KiB each, little-endian dwords from the capture)
  // =========================================================================
  logic [31:0] id_ctrl [0:1023];
  logic [31:0] id_ns   [0:1023];
  logic [31:0] log01   [0:1023];
  logic [31:0] log02   [0:1023];
  logic [31:0] log03   [0:1023];
  logic [31:0] log05   [0:1023];
  logic [31:0] log06   [0:1023];

  initial begin
    $readmemh(ID_CTRL_FILE, id_ctrl);
    $readmemh(ID_NS_FILE,   id_ns);
    $readmemh(LOG_01_FILE,  log01);
    $readmemh(LOG_02_FILE,  log02);
    $readmemh(LOG_03_FILE,  log03);
    $readmemh(LOG_05_FILE,  log05);
    $readmemh(LOG_06_FILE,  log06);
  end

  // =========================================================================
  // Queue state
  // =========================================================================
  logic [15:0] sh_q, st_q;      // SQ head / tail (entry index)
  logic [15:0] ct_q;            // CQ tail
  logic        phase_q;         // completion phase tag, starts at 1

  wire [11:0] sq_size = aqa[11:0] + 12'd1;
  wire [11:0] cq_size = aqa[27:16] + 12'd1;

  assign sq_head = sh_q;
  assign cq_tail = ct_q;

  // =========================================================================
  // Execution state
  // =========================================================================
  typedef enum logic [3:0] {
    S_IDLE, S_FETCH, S_FWAIT, S_DECODE, S_DATA, S_GAP, S_CPL, S_IRQ
  } state_t;

  state_t state;

  logic [31:0] cmd  [0:15];
  logic [31:0] cdw0_q;
  logic [15:0] cid_q;
  logic [7:0]  opc_q;
  logic [63:0] prp1_q;

  logic [6:0]  chunk_q;
  logic [15:0] total_dw_q;
  logic [1:0]  src_sel_q;       // 0 id_ctrl, 1 id_ns, 2 log, 3 ns list
  logic [2:0]  log_sel_q;
  logic [7:0]  sc_q;
  logic        irq_q;

  logic [63:0] io_sq_base_q, io_cq_base_q;
  logic [15:0] io_sq_size_q, io_cq_size_q;

  assign io_sq_base = io_sq_base_q;
  assign io_cq_base = io_cq_base_q;
  assign io_sq_size = io_sq_size_q;
  assign io_cq_size = io_cq_size_q;

  assign irq     = irq_q;
  assign irq_vec = 10'd0;       // admin completion queue vector

  wire [15:0] next_sh = (sh_q + 16'd1 == {4'd0, sq_size}) ? 16'd0 : sh_q + 16'd1;
  wire [15:0] next_ct = (ct_q + 16'd1 == {4'd0, cq_size}) ? 16'd0 : ct_q + 16'd1;

  wire [63:0] sq_addr   = asq + {42'd0, sh_q, 6'd0};          // + head*64
  wire [63:0] cq_addr   = acq + {44'd0, ct_q, 4'd0};          // + tail*16
  wire [63:0] data_addr = prp1_q + {51'd0, chunk_q, 6'd0};    // + chunk*64

  // Remaining dwords in the data phase, and this chunk's length.
  wire [15:0] rem_dw  = total_dw_q - {5'd0, chunk_q, 4'd0};
  wire [9:0]  cur_dw  = (rem_dw > 16'd16) ? 10'd16 : rem_dw[9:0];

  // =========================================================================
  // Data payload: 16 dwords from the selected block, zero beyond total_dw
  // =========================================================================
  logic [511:0] data_payload;
  logic [31:0]  ns_list;

  assign ns_list = 32'h0000_0001;    // one namespace, NSID 1

  always_comb begin
    data_payload = 512'h0;
    for (int i = 0; i < 16; i++) begin
      case (src_sel_q)
        2'd0: data_payload[32*i +: 32] = id_ctrl[chunk_q*16 + i];
        2'd1: data_payload[32*i +: 32] = id_ns[chunk_q*16 + i];
        2'd2: begin
          case (log_sel_q)
            3'd1:    data_payload[32*i +: 32] = log01[chunk_q*16 + i];
            3'd2:    data_payload[32*i +: 32] = log02[chunk_q*16 + i];
            3'd3:    data_payload[32*i +: 32] = log03[chunk_q*16 + i];
            3'd5:    data_payload[32*i +: 32] = log05[chunk_q*16 + i];
            default: data_payload[32*i +: 32] = log06[chunk_q*16 + i];
          endcase
        end
        default: data_payload[32*i +: 32] = (i == 0) ? ns_list : 32'h0;
      endcase
    end
  end

  // =========================================================================
  // Completion entry
  // =========================================================================
  wire [31:0] cpl_dw0 = cdw0_q;
  wire [31:0] cpl_dw1 = 32'h0;
  wire [31:0] cpl_dw2 = {16'd0, next_sh};                        // SQID 0
  wire [31:0] cpl_dw3 = {1'b0, 1'b0, 2'b00, 3'b000, sc_q, phase_q, cid_q};

  wire [511:0] cpl_entry = {384'h0, cpl_dw3, cpl_dw2, cpl_dw1, cpl_dw0};

  // =========================================================================
  // Host-memory request mux
  // =========================================================================
  always_comb begin
    hm_valid = 1'b0;
    hm_is_wr = 1'b0;
    hm_addr  = 64'h0;
    hm_len   = 10'd0;
    hm_wdata = 512'h0;

    case (state)
      S_FETCH: begin
        hm_valid = 1'b1;
        hm_addr  = sq_addr;
        hm_len   = 10'd16;             // 64-byte command
      end
      S_DATA: begin
        hm_valid = 1'b1;
        hm_is_wr = 1'b1;
        hm_addr  = data_addr;
        hm_len   = cur_dw;
        hm_wdata = data_payload;
      end
      S_CPL: begin
        hm_valid = 1'b1;
        hm_is_wr = 1'b1;
        hm_addr  = cq_addr;
        hm_len   = 10'd4;              // 16-byte completion
        hm_wdata = cpl_entry;
      end
      default: ;
    endcase
  end

  assign rsp_ready = (state == S_FWAIT);

  // =========================================================================
  // Control
  // =========================================================================
  always_ff @(posedge clk) begin
    if (rst) begin
      state     <= S_IDLE;
      sh_q      <= '0;
      st_q      <= '0;
      ct_q      <= '0;
      phase_q   <= 1'b1;
      cid_q     <= '0;
      opc_q     <= '0;
      prp1_q    <= '0;
      cdw0_q    <= '0;
      chunk_q   <= '0;
      total_dw_q<= 16'd1024;
      src_sel_q <= 2'd3;
      log_sel_q <= 3'd0;
      sc_q      <= 8'h0;
      irq_q     <= 1'b0;
      io_sq_base_q <= 64'h0;
      io_cq_base_q <= 64'h0;
      io_sq_size_q <= 16'd0;
      io_cq_size_q <= 16'd0;
    end else begin
      irq_q <= 1'b0;

      // New SQ0 tail value.
      if (db_we && (db_qid == 16'd0) && !db_is_cq)
        st_q <= db_val;

      case (state)
        S_IDLE: if (cc[0] && (sh_q != st_q)) state <= S_FETCH;

        S_FETCH: if (hm_ready) state <= S_FWAIT;

        S_FWAIT: if (rsp_valid) begin
          if (rsp_err) begin
            // The command could not be fetched; do not execute stale data.
            cid_q  <= rsp_data[31:16];
            cdw0_q <= 32'h0;
            sc_q   <= 8'h06;               // Internal Error
            state  <= S_CPL;
          end else begin
            for (int i = 0; i < 16; i++)
              cmd[i] <= rsp_data[32*i +: 32];
            cid_q  <= rsp_data[31:16];                    // DW0[31:16]
            opc_q  <= rsp_data[7:0];                      // DW0[7:0]
            // NVMe 1.4 Figure 88: DW4-5 = MPTR, DW6-7 = PRP1.
            prp1_q <= {rsp_data[255:224], rsp_data[223:192]};
            state  <= S_DECODE;
          end
        end

        S_DECODE: begin
          sc_q       <= 8'h00;
          cdw0_q     <= 32'h0;
          chunk_q    <= 7'd0;
          total_dw_q <= 16'd1024;
          src_sel_q  <= 2'd3;

          case (opc_q)
            // ---- Identify ----
            8'h06: begin
              case (cmd[10][7:0])
                8'h00: begin src_sel_q <= 2'd1; state <= S_DATA; end
                8'h01: begin src_sel_q <= 2'd0; state <= S_DATA; end
                8'h02: begin
                  src_sel_q  <= 2'd3;
                  total_dw_q <= 16'd1;
                  state      <= S_DATA;
                end
                default: begin sc_q <= 8'h02; state <= S_CPL; end
              endcase
            end

            // ---- Get Log Page ----
            8'h02: begin
              src_sel_q <= 2'd2;
              total_dw_q <= {6'd0, cmd[10][31:16]} + 16'd1;   // NUMDL + 1
              case (cmd[10][7:0])
                8'h01: begin log_sel_q <= 3'd1; state <= S_DATA; end
                8'h02: begin log_sel_q <= 3'd2; state <= S_DATA; end
                8'h03: begin log_sel_q <= 3'd3; state <= S_DATA; end
                8'h05: begin log_sel_q <= 3'd5; state <= S_DATA; end
                8'h06: begin log_sel_q <= 3'd6; state <= S_DATA; end
                default: begin src_sel_q <= 2'd3; sc_q <= 8'h09; state <= S_CPL; end
              endcase
            end

            // ---- Get Features ----
            8'h0A: begin
              case (cmd[10][7:0])
                8'h07: cdw0_q <= {16'd3, 16'd3};   // 4 IO SQ / 4 IO CQ
                8'h06: cdw0_q <= 32'h0000_0001;    // volatile write cache present
                default: cdw0_q <= 32'h0;
              endcase
              state <= S_CPL;
            end

            // ---- Set Features ----
            8'h09: begin
              cdw0_q <= (cmd[10][7:0] == 8'h07) ? {16'd3, 16'd3} : cmd[11];
              state  <= S_CPL;
            end

            8'h01: begin                       // Create I/O SQ
              if (cmd[10][15:0] == 16'd1) begin
                io_sq_base_q <= prp1_q;
                io_sq_size_q <= cmd[10][31:16] + 16'd1;
              end
              state <= S_CPL;
            end

            8'h05: begin                       // Create I/O CQ
              if (cmd[10][15:0] == 16'd1) begin
                io_cq_base_q <= prp1_q;
                io_cq_size_q <= cmd[10][31:16] + 16'd1;
              end
              state <= S_CPL;
            end

            8'h00, 8'h04: state <= S_CPL;     // Delete IO SQ / CQ
            8'h08:        state <= S_CPL;     // Abort
            8'h0C:        state <= S_IDLE;    // Async Event Request stays pending

            default: begin
              sc_q  <= 8'h01;                 // Invalid Opcode
              state <= S_CPL;
            end
          endcase
        end

        // ---- stream the data phase, one 64-byte TLP at a time ----
        S_DATA: if (hm_ready) begin
          if ({5'd0, chunk_q, 4'd0} + cur_dw >= total_dw_q)
            state <= S_CPL;
          else begin
            chunk_q <= chunk_q + 7'd1;
            state   <= S_GAP;                 // one idle cycle before re-arming
          end
        end

        S_GAP: state <= S_DATA;

        // ---- post the completion ----
        S_CPL: if (hm_ready) begin
          ct_q  <= next_ct;
          if (next_ct == 16'd0) phase_q <= ~phase_q;
          sh_q  <= next_sh;
          state <= S_IRQ;
        end

        S_IRQ: begin
          irq_q <= 1'b1;
          state <= S_IDLE;
        end

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
