// nvme_top.sv
// Top level: PCIe endpoint + configuration shadow + NVMe BAR0 controller.
//
// HIERARCHY (do not rename)
// -------------------------
// The IP owns transceiver and PCIe-block placement. Keep the wrapper instance
// name stable so the top-level path is predictable:
//   i_pcie_endpoint/i_pcie_7x_0/inst/inst/gt_top_i/...
//
// RECEIVE PATH
// ------------
//   core m_axis_rx -> tlp_rx_framer -> demux
//                                        |-> nvme_cfg_responder (config windows)
//                                        |-> nvme_bar0          (BAR0 registers)
// The framer is the only block that understands the core's tuser framing; every
// consumer sees packet-aligned beats with DW0 in tdata[31:0].
//
// The demux selects on cfg_hit, which is combinational from the beat's type and
// SOF flag. A configuration request is 3 or 4 DW and therefore always fits in
// one beat, so the selection can never change mid-packet. Backpressure is
// per-consumer: a config request that arrives while the responder is busy stalls
// the framer instead of being dropped.
//
// TRANSMIT PATH
// -------------
// Three producers share the single 128-bit TX stream through tlp_tx_arb, which
// holds the grant until tlast so packets are never interleaved: the config
// responder, the BAR0 engine, and the host-memory requester.
//
// The host-memory requester is shared by the admin and NVM engines: one tag
// space and one completion matcher for the control path and the data path.

`timescale 1ns/1ps

module nvme_top (
  // ---- board ----
  input  logic        clk,            // 100 MHz board oscillator (status only)
  input  logic        pcie_clk_p,
  input  logic        pcie_clk_n,
  input  logic        pcie_perst_n,
  input  logic        pcie_present,   // M.2 PRESENT#, pulled up by the host
  input  logic        pcie_wake_n,    // M.2 WAKE#, open drain; left tri-stated
  input  logic [3:0]  pcie_rx_p,
  input  logic [3:0]  pcie_rx_n,
  output logic [3:0]  pcie_tx_p,
  output logic [3:0]  pcie_tx_n,
  output logic        user_ld1,
  output logic        user_ld2
);

  // =========================================================================
  // Inter-block nets
  //
  // Declared before their first use on purpose. SystemVerilog simulators accept
  // a forward reference, but Vivado treats one as a 1-bit *implicit net*, which
  // silently truncates buses: ram_rdata became 1 bit and the 128 KiB backend was
  // optimised away in the first build.
  // =========================================================================
  logic        adm_rsp_valid, adm_rsp_ready;
  logic        io_rsp_valid,  io_rsp_ready;
  logic [1:0]  rd_owner_q;      // 0 = admin, 2 = NVM engine

  logic [63:0] io_sq_base, io_cq_base;
  logic [15:0] io_sq_size, io_cq_size;
  logic        io_hm_valid, io_hm_ready, io_hm_is_wr;
  logic [63:0] io_hm_addr;
  logic [9:0]  io_hm_len;
  logic [511:0] io_hm_wdata;
  logic        io_irq;
  logic [9:0]  io_irq_vec;
  logic [15:0] io_sq_head;

  logic [10:0] ram_addr;
  logic        ram_we;
  logic [511:0] ram_wdata, ram_rdata;

  logic        msix_hm_valid, msix_hm_ready, msix_hm_is_wr;
  logic [63:0] msix_hm_addr;
  logic [9:0]  msix_hm_len;
  logic [511:0] msix_hm_wdata;
  logic [5:0]  msix_raddr;
  logic [31:0] msix_rdata;


  // =========================================================================
  // PCIe core
  // =========================================================================
  logic         user_clk;
  logic         user_clk_core;      // unbuffered clock from the core
  logic         user_rst;
  logic         link_up;

  logic [127:0] rx_tdata;
  logic [15:0]  rx_tkeep;
  logic         rx_tlast;
  logic         rx_tvalid;
  logic [21:0]  rx_tuser;
  logic         rx_tready;

  logic [127:0] tx_tdata;
  logic [15:0]  tx_tkeep;
  logic         tx_tlast;
  logic         tx_tvalid;
  logic         tx_tready;

  logic [7:0]   cfg_bus_number;
  logic [4:0]   cfg_device_number;
  logic [2:0]   cfg_function_number;
  logic [15:0]  cfg_command;
  logic [15:0]  cfg_status;
  logic [15:0]  cfg_lstatus;
  logic [15:0]  cfg_dstatus;
  logic [2:0]   cfg_pcie_link_state;

  logic         cfg_interrupt_rdy;
  logic         cfg_interrupt_msienable;
  logic         cfg_interrupt_msixenable;
  logic         cfg_interrupt_msixfm;
  logic [2:0]   cfg_interrupt_mmenable;

  logic [31:0]  cfg_mgmt_do;
  logic         cfg_mgmt_rd_wr_done;

  logic [5:0]   ltssm_state;
  logic [2:0]   initial_link_width;
  logic         phy_lnk_up;

  pcie_wrapper i_pcie_endpoint (
    .refclk_p                (pcie_clk_p),
    .refclk_n                (pcie_clk_n),
    .perst_n                 (pcie_perst_n),
    .pci_rx_p                (pcie_rx_p),
    .pci_rx_n                (pcie_rx_n),
    .pci_tx_p                (pcie_tx_p),
    .pci_tx_n                (pcie_tx_n),

    .user_clk                (user_clk_core),
    .user_rst                (user_rst),
    .link_up                 (link_up),

    .rx_tdata                (rx_tdata),
    .rx_tkeep                (rx_tkeep),
    .rx_tlast                (rx_tlast),
    .rx_tvalid               (rx_tvalid),
    .rx_tuser                (rx_tuser),
    .rx_tready               (rx_tready),

    .tx_tdata                (tx_tdata),
    .tx_tkeep                (tx_tkeep),
    .tx_tlast                (tx_tlast),
    .tx_tvalid               (tx_tvalid),
    .tx_tuser                (4'b0000),      // SOP/EOP come from tlast
    .tx_tready               (tx_tready),

    .cfg_bus_number          (cfg_bus_number),
    .cfg_device_number       (cfg_device_number),
    .cfg_function_number     (cfg_function_number),
    .cfg_command             (cfg_command),
    .cfg_status              (cfg_status),
    .cfg_lstatus             (cfg_lstatus),
    .cfg_dstatus             (cfg_dstatus),
    .cfg_pcie_link_state     (cfg_pcie_link_state),

    // No interrupt is raised in this revision; the NVMe completion path will
    // drive this interface (MSI-X is generated by the user logic, not the core).
    .cfg_interrupt           (1'b0),
    .cfg_interrupt_assert    (1'b0),
    .cfg_interrupt_di        (8'h00),
    .cfg_interrupt_msgnum    (5'h00),
    .cfg_interrupt_stat      (1'b0),
    .cfg_interrupt_rdy       (cfg_interrupt_rdy),
    .cfg_interrupt_msienable (cfg_interrupt_msienable),
    .cfg_interrupt_msixenable(cfg_interrupt_msixenable),
    .cfg_interrupt_msixfm    (cfg_interrupt_msixfm),
    .cfg_interrupt_mmenable  (cfg_interrupt_mmenable),

    // The configuration windows are served from the TLP path, not from
    // cfg_mgmt, so this interface is left idle.
    .cfg_mgmt_rd_en          (1'b0),
    .cfg_mgmt_wr_en          (1'b0),
    .cfg_mgmt_wr_readonly    (1'b0),
    .cfg_mgmt_dwaddr         (10'h000),
    .cfg_mgmt_di             (32'h0),
    .cfg_mgmt_byte_en        (4'h0),
    .cfg_mgmt_do             (cfg_mgmt_do),
    .cfg_mgmt_rd_wr_done     (cfg_mgmt_rd_wr_done),

    .ltssm_state             (ltssm_state),
    .initial_link_width      (initial_link_width),
    .phy_lnk_up              (phy_lnk_up)
  );

  wire [15:0] cpl_id = {cfg_bus_number, cfg_device_number, cfg_function_number};

  // =========================================================================
  // User clock buffer
  //
  // The core's user_clk_out is clock-capable but unbuffered: the 7-series flow
  // expects a global clock buffer on it. It must live here, at the top level,
  // on the same side of the hierarchy as the registers it clocks. Inside the
  // wrapper it sits behind a preserved IP boundary and the clock never reaches
  // the top-level logic, which leaves the whole domain unclocked.
  // =========================================================================
  BUFG u_user_clk_buf (
    .I (user_clk_core),
    .O (user_clk)
  );

  // =========================================================================
  // Receive framing
  // =========================================================================
  logic [127:0] f_tdata;
  logic [15:0]  f_tkeep;
  logic         f_tlast;
  logic         f_tvalid;
  logic         f_sop;
  logic         f_tready;

  tlp_rx_framer i_framer (
    .clk        (user_clk),
    .rst        (user_rst),
    .s_tdata    (rx_tdata),
    .s_tkeep    (rx_tkeep),
    .s_tuser    (rx_tuser),
    .s_tvalid   (rx_tvalid),
    .s_tready   (rx_tready),
    .m_tdata    (f_tdata),
    .m_tkeep    (f_tkeep),
    .m_tlast    (f_tlast),
    .m_tvalid   (f_tvalid),
    .m_tuser_sop(f_sop),
    .m_tready   (f_tready)
  );

  // =========================================================================
  // RX demux
  // =========================================================================
  logic         cfg_hit;
  logic         cfg_tready;
  logic         cfg_m_valid;
  logic [127:0] cfg_m_tdata;
  logic [15:0]  cfg_m_tkeep;
  logic         cfg_m_tlast;
  logic         cfg_m_tready;

  logic         bar_tready;
  logic         bar_m_valid;
  logic [127:0] bar_m_tdata;
  logic [15:0]  bar_m_tkeep;
  logic         bar_m_tlast;
  logic         bar_m_tready;

  // Host-memory requester (MemRd/MemWr to host memory)
  logic         hm_valid, hm_ready, hm_is_wr;
  logic [63:0]  hm_addr;
  logic [9:0]   hm_len;
  logic [511:0] hm_wdata;

  logic         hm_rsp_valid, hm_rsp_err;
  logic [511:0] hm_rsp_data;
  logic [9:0]   hm_rsp_len;
  logic         hm_rsp_ready;

  logic         hm_tx_valid;
  logic [127:0] hm_tx_data;
  logic [15:0]  hm_tx_keep;
  logic         hm_tx_last;
  logic         hm_tx_ready;

  logic         hm_cpl_ready;

  // A completion (Type 01010) is the host answering a request we made; it must
  // never be mistaken for a memory request addressed to BAR0.
  wire is_cpl  = (f_tdata[28:24] == 5'b01010);
  wire cfg_sel = f_tvalid && cfg_hit;
  wire cpl_sel = f_tvalid && !cfg_hit && is_cpl;
  wire bar_sel = f_tvalid && !cfg_hit && !is_cpl;

  wire cfg_v = cfg_sel;
  wire bar_v = bar_sel;
  wire cpl_v = cpl_sel;

  assign f_tready = cfg_sel ? cfg_tready
                  : cpl_sel ? hm_cpl_ready
                  :           bar_tready;

  // =========================================================================
  // Configuration-space responder (the two forwarded windows)
  // =========================================================================
  nvme_cfg_responder i_cfg (
    .clk        (user_clk),
    .rst        (user_rst),
    .s_tvalid   (cfg_v),
    .s_tdata    (f_tdata),
    .s_tkeep    (f_tkeep),
    .s_tlast    (f_tlast),
    .s_tuser_sop(f_sop),
    .s_tready   (cfg_tready),
    .m_tvalid   (cfg_m_valid),
    .m_tdata    (cfg_m_tdata),
    .m_tkeep    (cfg_m_tkeep),
    .m_tlast    (cfg_m_tlast),
    .m_tready   (cfg_m_tready),
    .bus_num    (cfg_bus_number),
    .dev_num    (cfg_device_number),
    .fn_num     (cfg_function_number),
    .cfg_hit    (cfg_hit)
  );

  // =========================================================================
  // BAR0 controller registers
  // =========================================================================
  logic [13:0] reg_addr;
  logic [31:0] reg_wdata;
  logic [3:0]  reg_be;
  logic        reg_we;
  logic        reg_re;
  logic [31:0] reg_rdata;
  logic        reg_ready;

  logic [31:0] cc;
  logic [31:0] aqa;
  logic [63:0] asq;
  logic [63:0] acq;
  logic [31:0] intms;
  logic [31:0] intmc;
  logic        nssr_pulse;
  logic        db_we;
  logic [15:0] db_qid;
  logic        db_is_cq;
  logic [15:0] db_val;

  nvme_bar0 i_bar0 (
    .clk        (user_clk),
    .rst        (user_rst),
    .s_tvalid   (bar_v),
    .s_tdata    (f_tdata),
    .s_tkeep    (f_tkeep),
    .s_tlast    (f_tlast),
    .s_tuser_sop(f_sop),
    .s_tready   (bar_tready),
    .m_tvalid   (bar_m_valid),
    .m_tdata    (bar_m_tdata),
    .m_tkeep    (bar_m_tkeep),
    .m_tlast    (bar_m_tlast),
    .m_tready   (bar_m_tready),
    .reg_addr   (reg_addr),
    .reg_wdata  (reg_wdata),
    .reg_be     (reg_be),
    .reg_we     (reg_we),
    .reg_re     (reg_re),
    .reg_rdata  (reg_rdata),
    .cpl_id     (cpl_id),
    .drop_pulse ()
  );

  nvme_regs i_regs (
    .clk        (user_clk),
    .rst_n      (~user_rst),
    .reg_addr   (reg_addr),
    .reg_wdata  (reg_wdata),
    .reg_be     (reg_be),
    .reg_rdata  (reg_rdata),
    .reg_we     (reg_we),
    .reg_re     (reg_re),
    .reg_ready  (reg_ready),
    .csts_rdy   (1'b1),                 // controller ready once the link is up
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
    .db_val     (db_val),
    .msix_raddr (msix_raddr),
    .msix_rdata (msix_rdata)
  );

  // =========================================================================
  // Host-memory requester
  // =========================================================================
  nvme_host_mem i_host_mem (
    .clk      (user_clk),
    .rst      (user_rst),
    .req_valid(hm_valid),
    .req_ready(hm_ready),
    .req_is_wr(hm_is_wr),
    .req_addr (hm_addr),
    .req_len  (hm_len),
    .req_wdata(hm_wdata),
    .rsp_valid(hm_rsp_valid),
    .rsp_data (hm_rsp_data),
    .rsp_len  (hm_rsp_len),
    .rsp_err  (hm_rsp_err),
    .rsp_ready(hm_rsp_ready),
    .cpl_valid(cpl_v),
    .cpl_tdata(f_tdata),
    .cpl_tkeep(f_tkeep),
    .cpl_last (f_tlast),
    .cpl_ready(hm_cpl_ready),
    .tx_valid (hm_tx_valid),
    .tx_data  (hm_tx_data),
    .tx_keep  (hm_tx_keep),
    .tx_last  (hm_tx_last),
    .tx_ready (hm_tx_ready),
    .req_id   (cpl_id)
  );

  // =========================================================================
  // Admin queue engine
  // =========================================================================
  logic         adm_hm_valid, adm_hm_ready, adm_hm_is_wr;
  logic [63:0]  adm_hm_addr;
  logic [9:0]   adm_hm_len;
  logic [511:0] adm_hm_wdata;
  logic         adm_irq;
  logic [9:0]   adm_irq_vec;
  logic [15:0]  adm_sq_head, adm_cq_tail;

  nvme_admin i_admin (
    .clk      (user_clk),
    .rst      (user_rst),
    .cc       (cc),
    .aqa      (aqa),
    .asq      (asq),
    .acq      (acq),
    .db_we    (db_we),
    .db_qid   (db_qid),
    .db_is_cq (db_is_cq),
    .db_val   (db_val),
    .hm_valid (adm_hm_valid),
    .hm_ready (adm_hm_ready),
    .hm_is_wr (adm_hm_is_wr),
    .hm_addr  (adm_hm_addr),
    .hm_len   (adm_hm_len),
    .hm_wdata (adm_hm_wdata),
    .rsp_valid(adm_rsp_valid),
    .rsp_data (hm_rsp_data),
    .rsp_len  (hm_rsp_len),
    .rsp_err  (hm_rsp_err),
    .rsp_ready(adm_rsp_ready),
    .irq      (adm_irq),
    .irq_vec  (adm_irq_vec),
    .sq_head  (adm_sq_head),
    .cq_tail  (adm_cq_tail),
    .io_sq_base (io_sq_base),
    .io_cq_base (io_cq_base),
    .io_sq_size (io_sq_size),
    .io_cq_size (io_cq_size)
  );

  // =========================================================================
  // NVM (I/O) engine and LBA backend
  // =========================================================================
  nvme_io i_io (
    .clk      (user_clk),
    .rst      (user_rst),
    .cc       (cc),
    .sq_base  (io_sq_base),
    .cq_base  (io_cq_base),
    .sq_size  (io_sq_size),
    .cq_size  (io_cq_size),
    .db_we    (db_we),
    .db_qid   (db_qid),
    .db_is_cq (db_is_cq),
    .db_val   (db_val),
    .hm_valid (io_hm_valid),
    .hm_ready (io_hm_ready),
    .hm_is_wr (io_hm_is_wr),
    .hm_addr  (io_hm_addr),
    .hm_len   (io_hm_len),
    .hm_wdata (io_hm_wdata),
    .rsp_valid(io_rsp_valid),
    .rsp_data (hm_rsp_data),
    .rsp_len  (hm_rsp_len),
    .rsp_err  (hm_rsp_err),
    .rsp_ready(io_rsp_ready),
    .ram_addr (ram_addr),
    .ram_we   (ram_we),
    .ram_wdata(ram_wdata),
    .ram_rdata(ram_rdata),
    .irq      (io_irq),
    .irq_vec  (io_irq_vec),
    .sq_head_o(io_sq_head)
  );

  nvme_lba_ram i_lba_ram (
    .clk   (user_clk),
    .addr  (ram_addr),
    .we    (ram_we),
    .wdata (ram_wdata),
    .rdata (ram_rdata)
  );

  assign adm_rsp_valid = hm_rsp_valid && (rd_owner_q == 2'd0);
  assign io_rsp_valid  = hm_rsp_valid && (rd_owner_q == 2'd2);
  assign hm_rsp_ready  = (rd_owner_q == 2'd0) ? adm_rsp_ready : io_rsp_ready;

  // =========================================================================
  // MSI-X interrupt generation
  // =========================================================================
  nvme_msix i_msix (
    .clk         (user_clk),
    .rst         (user_rst),
    .irq         (adm_irq | io_irq),
    .irq_vec     (adm_irq ? adm_irq_vec : io_irq_vec),
    .msix_en     (cfg_interrupt_msixenable),
    .msix_fmask  (cfg_interrupt_msixfm),
    .tbl_raddr   (msix_raddr),
    .tbl_rdata   (msix_rdata),
    .hm_valid    (msix_hm_valid),
    .hm_ready    (msix_hm_ready),
    .hm_is_wr    (msix_hm_is_wr),
    .hm_addr     (msix_hm_addr),
    .hm_len      (msix_hm_len),
    .hm_wdata    (msix_hm_wdata)
  );

  // =========================================================================
  // Host-memory request arbitration
  //
  // Only the selected source may treat hm_ready as an acknowledgement, otherwise
  // several sources would latch the same handshake. Selection is fixed priority:
  // MSI-X, then admin, then NVM.
  // =========================================================================
  wire sel_msix = msix_hm_valid;
  wire sel_adm  = !sel_msix && adm_hm_valid;
  wire sel_io   = !sel_msix && !sel_adm && io_hm_valid;

  assign hm_valid = sel_msix | sel_adm | sel_io;

  always_comb begin
    if (sel_msix) begin
      hm_is_wr = msix_hm_is_wr; hm_addr = msix_hm_addr;
      hm_len   = msix_hm_len;   hm_wdata = msix_hm_wdata;
    end else if (sel_adm) begin
      hm_is_wr = adm_hm_is_wr;  hm_addr = adm_hm_addr;
      hm_len   = adm_hm_len;    hm_wdata = adm_hm_wdata;
    end else if (sel_io) begin
      hm_is_wr = io_hm_is_wr;   hm_addr = io_hm_addr;
      hm_len   = io_hm_len;     hm_wdata = io_hm_wdata;
    end
  end

  assign msix_hm_ready = hm_ready && sel_msix;
  assign adm_hm_ready  = hm_ready && sel_adm;
  assign io_hm_ready   = hm_ready && sel_io;

  always_ff @(posedge user_clk) begin
    if (user_rst) begin
      rd_owner_q <= 2'd0;
    end else begin
      if (hm_valid && hm_ready) begin
        // Remember who owns the outstanding read so the completion is delivered
        // to exactly one engine.
        if (!hm_is_wr) rd_owner_q <= sel_io ? 2'd2 : 2'd0;
      end
    end
  end

  // =========================================================================
  // Transmit arbitration
  // =========================================================================
  logic [2:0]        arb_valid;
  logic [2:0]        arb_ready;
  logic [2:0][127:0] arb_tdata;
  logic [2:0][15:0]  arb_tkeep;
  logic [2:0]        arb_tlast;

  assign arb_valid[0] = cfg_m_valid;
  assign arb_tdata[0] = cfg_m_tdata;
  assign arb_tkeep[0] = cfg_m_tkeep;
  assign arb_tlast[0] = cfg_m_tlast;
  assign cfg_m_tready = arb_ready[0];

  assign arb_valid[1] = bar_m_valid;
  assign arb_tdata[1] = bar_m_tdata;
  assign arb_tkeep[1] = bar_m_tkeep;
  assign arb_tlast[1] = bar_m_tlast;
  assign bar_m_tready = arb_ready[1];

  // Host-memory requester: MemRd/MemWr used by the admin and NVM engines.
  assign arb_valid[2] = hm_tx_valid;
  assign arb_tdata[2] = hm_tx_data;
  assign arb_tkeep[2] = hm_tx_keep;
  assign arb_tlast[2] = hm_tx_last;
  assign hm_tx_ready = arb_ready[2];

  tlp_tx_arb i_tx_arb (
    .clk       (user_clk),
    .rst       (user_rst),
    .s_tvalid  (arb_valid),
    .s_tready  (arb_ready),
    .s_tdata   (arb_tdata),
    .s_tkeep   (arb_tkeep),
    .s_tlast   (arb_tlast),
    .tx_tvalid (tx_tvalid),
    .tx_tdata  (tx_tdata),
    .tx_tkeep  (tx_tkeep),
    .tx_tlast  (tx_tlast),
    .tx_tready (tx_tready)
  );

  // =========================================================================
  // Status LEDs
  // =========================================================================
  logic [23:0] hb_q;

  always_ff @(posedge clk) hb_q <= hb_q + 24'd1;

  assign user_ld1 = link_up;
  assign user_ld2 = hb_q[23];

endmodule
