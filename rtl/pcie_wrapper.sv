// pcie_wrapper.sv
// Instance wrapper around the generated 7-series PCIe endpoint core.
//
// Core configuration (build/pcie_ip, verified by read-back, tools/build_pcie_ip.log):
//   part          xc7a35tcsg325-2
//   link          5.0 GT/s (Gen2), Maximum_Link_Width X4, down-trains to x2/x1
//   interface     128-bit AXI4-Stream, user clock 125 MHz
//   BAR0          16 KiB, 64-bit, non-prefetchable
//   MSI-X         16 vectors, table 0x2000 / PBA 0x2100 in BAR0
//   MSI           8 vectors, 64-bit
//   ids           2646:5017, class 010802, rev 03, SVID/SSID 2646:5017
//   ext caps      DSN on at 0x100 (AER off: served from the shadow image at
//                 0x10C, where the core's DSN Next Cap points)
//
// HIERARCHY: the IP owns transceiver placement. Keep the top-level instance
// name stable so the path is predictable:
//   i_pcie_endpoint/i_pcie_7x_0/inst/inst/gt_top_i/...
//
// Things that are deliberately NOT here:
//   - No data-lane IBUFDS/OBUFDS. On 7 series the serial pins connect to the
//     transceiver primitive directly; only the reference clock is buffered.
//   - No clock-domain crossing. Everything downstream runs on user_clk.

`timescale 1ns/1ps

module pcie_wrapper
(
  // ---- board pins (names local to the wrapper) ----
  input  logic         refclk_p,
  input  logic         refclk_n,
  input  logic         perst_n,
  input  logic [3:0]   pci_rx_p,
  input  logic [3:0]   pci_rx_n,
  output logic [3:0]   pci_tx_p,
  output logic [3:0]   pci_tx_n,

  // ---- clocks / link state ----
  output logic         user_clk,
  output logic         user_rst,        // active-high, from the core
  output logic         link_up,

  // ---- receive stream (TLPs from the host) ----
  output logic [127:0] rx_tdata,
  output logic [15:0]  rx_tkeep,
  output logic         rx_tlast,
  output logic         rx_tvalid,
  output logic [21:0]  rx_tuser,
  input  logic         rx_tready,

  // ---- transmit stream (TLPs to the host) ----
  input  logic [127:0] tx_tdata,
  input  logic [15:0]  tx_tkeep,
  input  logic         tx_tlast,
  input  logic         tx_tvalid,
  input  logic [3:0]   tx_tuser,
  output logic         tx_tready,

  // ---- identity / status the endpoint logic needs ----
  output logic [7:0]   cfg_bus_number,
  output logic [4:0]   cfg_device_number,
  output logic [2:0]   cfg_function_number,
  output logic [15:0]  cfg_command,
  output logic [15:0]  cfg_status,
  output logic [15:0]  cfg_lstatus,
  output logic [15:0]  cfg_dstatus,
  output logic [2:0]   cfg_pcie_link_state,

  // ---- interrupt request interface ----
  input  logic         cfg_interrupt,
  input  logic         cfg_interrupt_assert,
  input  logic [7:0]   cfg_interrupt_di,
  input  logic [4:0]   cfg_interrupt_msgnum,
  input  logic         cfg_interrupt_stat,
  output logic         cfg_interrupt_rdy,
  output logic         cfg_interrupt_msienable,
  output logic         cfg_interrupt_msixenable,
  output logic         cfg_interrupt_msixfm,
  output logic [2:0]   cfg_interrupt_mmenable,

  // ---- config-space management (cfg_mgmt path; the window TLPs go to
  //      nvme_cfg_responder instead) ----
  input  logic         cfg_mgmt_rd_en,
  input  logic         cfg_mgmt_wr_en,
  input  logic         cfg_mgmt_wr_readonly,
  input  logic [9:0]   cfg_mgmt_dwaddr,
  input  logic [31:0]  cfg_mgmt_di,
  input  logic [3:0]   cfg_mgmt_byte_en,
  output logic [31:0]  cfg_mgmt_do,
  output logic         cfg_mgmt_rd_wr_done,

  // ---- link training observability (bring-up) ----
  output logic [5:0]   ltssm_state,
  output logic [2:0]   initial_link_width,
  output logic         phy_lnk_up
);

  // =========================================================================
  // Reference clock: dedicated GTP reference-clock buffer.
  // 100 MHz differential from the M.2 edge, bank 216.
  // =========================================================================
  logic sys_clk;

  IBUFDS_GTE2 #(
    .CLKCM_CFG    ("TRUE"),
    .CLKRCV_TRST  ("TRUE"),
    .CLKSWING_CFG (2'b11)
  ) i_refclk_buf (
    .O     (sys_clk),
    .ODIV2 (),
    .I     (refclk_p),
    .IB    (refclk_n),
    .CEB   (1'b0)          // active-high disable; must be driven, not floating
  );

  // =========================================================================
  // Core
  // =========================================================================
  pcie_7x_0 i_pcie_7x_0 (
    // ---- serial lanes ----
    .pci_exp_txp                    (pci_tx_p),
    .pci_exp_txn                    (pci_tx_n),
    .pci_exp_rxp                    (pci_rx_p),
    .pci_exp_rxn                    (pci_rx_n),

    // ---- PIPE debug bus: unused in the AXI-Stream configuration ----
    .pipe_pclk_in                   (1'b0),
    .pipe_rxusrclk_in               (1'b0),
    .pipe_rxoutclk_in               (4'b0000),
    .pipe_dclk_in                   (1'b0),
    .pipe_userclk1_in               (1'b0),
    .pipe_userclk2_in               (1'b0),
    .pipe_oobclk_in                 (1'b0),
    .pipe_mmcm_lock_in              (1'b1),
    .pipe_txoutclk_out              (),
    .pipe_rxoutclk_out              (),
    .pipe_pclk_sel_out              (),
    .pipe_gen3_out                  (),

    // ---- clocks / reset / link ----
    .user_clk_out                   (user_clk),
    .user_reset_out                 (user_rst),
    .user_lnk_up                    (link_up),
    .user_app_rdy                   (),
    .tx_buf_av                      (),
    .tx_cfg_req                     (),
    .tx_err_drop                    (),

    // ---- transmit stream ----
    .s_axis_tx_tready               (tx_tready),
    .s_axis_tx_tdata                (tx_tdata),
    .s_axis_tx_tkeep                (tx_tkeep),
    .s_axis_tx_tlast                (tx_tlast),
    .s_axis_tx_tvalid               (tx_tvalid),
    .s_axis_tx_tuser                (tx_tuser),
    .tx_cfg_gnt                     (1'b1),

    // ---- receive stream ----
    .m_axis_rx_tdata                (rx_tdata),
    .m_axis_rx_tkeep                (rx_tkeep),
    .m_axis_rx_tlast                (rx_tlast),
    .m_axis_rx_tvalid               (rx_tvalid),
    .m_axis_rx_tready               (rx_tready),
    .m_axis_rx_tuser                (rx_tuser),
    .rx_np_ok                       (1'b1),
    .rx_np_req                      (1'b1),

    // ---- flow control status: not used, we never throttle on credits ----
    .fc_cpld                        (),
    .fc_cplh                        (),
    .fc_npd                         (),
    .fc_nph                         (),
    .fc_pd                          (),
    .fc_ph                          (),
    .fc_sel                         (3'b000),

    // ---- configuration space management ----
    .cfg_mgmt_do                    (cfg_mgmt_do),
    .cfg_mgmt_rd_wr_done            (cfg_mgmt_rd_wr_done),
    .cfg_mgmt_di                    (cfg_mgmt_di),
    .cfg_mgmt_byte_en               (cfg_mgmt_byte_en),
    .cfg_mgmt_dwaddr                (cfg_mgmt_dwaddr),
    .cfg_mgmt_wr_en                 (cfg_mgmt_wr_en),
    .cfg_mgmt_rd_en                 (cfg_mgmt_rd_en),
    .cfg_mgmt_wr_readonly           (cfg_mgmt_wr_readonly),
    .cfg_mgmt_wr_rw1c_as_rw         (1'b0),

    // ---- configuration status ----
    .cfg_status                     (cfg_status),
    .cfg_command                    (cfg_command),
    .cfg_dstatus                    (cfg_dstatus),
    .cfg_dcommand                   (),
    .cfg_lstatus                    (cfg_lstatus),
    .cfg_lcommand                   (),
    .cfg_dcommand2                  (),
    .cfg_pcie_link_state            (cfg_pcie_link_state),
    .cfg_pmcsr_pme_en               (),
    .cfg_pmcsr_powerstate           (),
    .cfg_pmcsr_pme_status           (),
    .cfg_received_func_lvl_rst      (),
    .cfg_bus_number                 (cfg_bus_number),
    .cfg_device_number              (cfg_device_number),
    .cfg_function_number            (cfg_function_number),
    .cfg_to_turnoff                 (),
    .cfg_turnoff_ok                 (1'b1),
    .cfg_pm_wake                    (1'b0),
    .cfg_pm_send_pme_to             (1'b0),
    .cfg_ds_bus_number              (8'h00),
    .cfg_ds_device_number           (5'h00),
    .cfg_ds_function_number         (3'h00),

    // ---- error reporting: nothing to report ----
    .cfg_err_ecrc                   (1'b0),
    .cfg_err_ur                     (1'b0),
    .cfg_err_cpl_timeout            (1'b0),
    .cfg_err_cpl_unexpect           (1'b0),
    .cfg_err_cpl_abort              (1'b0),
    .cfg_err_posted                 (1'b0),
    .cfg_err_cor                    (1'b0),
    .cfg_err_atomic_egress_blocked  (1'b0),
    .cfg_err_internal_cor           (1'b0),
    .cfg_err_malformed              (1'b0),
    .cfg_err_mc_blocked             (1'b0),
    .cfg_err_poisoned               (1'b0),
    .cfg_err_norecovery             (1'b0),
    .cfg_err_tlp_cpl_header         (48'h0),
    .cfg_err_cpl_rdy                (),
    .cfg_err_locked                 (1'b0),
    .cfg_err_acs                    (1'b0),
    .cfg_err_internal_uncor         (1'b0),
    .cfg_err_aer_headerlog          (128'h0),
    .cfg_aer_interrupt_msgnum       (5'h00),
    .cfg_err_aer_headerlog_set      (),
    .cfg_aer_ecrc_check_en          (),
    .cfg_aer_ecrc_gen_en            (),
    .cfg_vc_tcvc_map                (),
    .cfg_trn_pending                (1'b0),
    .cfg_pm_halt_aspm_l0s           (1'b0),
    .cfg_pm_halt_aspm_l1            (1'b0),
    .cfg_pm_force_state_en          (1'b0),
    .cfg_pm_force_state             (2'b00),
    .cfg_dsn                        (64'h0),

    // ---- interrupts ----
    .cfg_interrupt                  (cfg_interrupt),
    .cfg_interrupt_rdy              (cfg_interrupt_rdy),
    .cfg_interrupt_assert           (cfg_interrupt_assert),
    .cfg_interrupt_di               (cfg_interrupt_di),
    .cfg_interrupt_do               (),
    .cfg_interrupt_mmenable         (cfg_interrupt_mmenable),
    .cfg_interrupt_msienable        (cfg_interrupt_msienable),
    .cfg_interrupt_msixenable       (cfg_interrupt_msixenable),
    .cfg_interrupt_msixfm           (cfg_interrupt_msixfm),
    .cfg_interrupt_stat             (cfg_interrupt_stat),
    .cfg_pciecap_interrupt_msgnum   (cfg_interrupt_msgnum),

    // ---- message routing: root/bridge only, not used by an endpoint ----
    .cfg_msg_received               (),
    .cfg_msg_data                   (),
    .cfg_bridge_serr_en             (),
    .cfg_slot_control_electromech_il_ctl_pulse (),
    .cfg_root_control_syserr_corr_err_en       (),
    .cfg_root_control_syserr_non_fatal_err_en  (),
    .cfg_root_control_syserr_fatal_err_en      (),
    .cfg_root_control_pme_int_en               (),
    .cfg_aer_rooterr_corr_err_reporting_en     (),
    .cfg_aer_rooterr_non_fatal_err_reporting_en(),
    .cfg_aer_rooterr_fatal_err_reporting_en    (),
    .cfg_aer_rooterr_corr_err_received         (),
    .cfg_aer_rooterr_non_fatal_err_received    (),
    .cfg_aer_rooterr_fatal_err_received        (),
    .cfg_msg_received_err_cor          (),
    .cfg_msg_received_err_non_fatal    (),
    .cfg_msg_received_err_fatal        (),
    .cfg_msg_received_pm_as_nak        (),
    .cfg_msg_received_pm_pme           (),
    .cfg_msg_received_pme_to_ack       (),
    .cfg_msg_received_assert_int_a     (),
    .cfg_msg_received_assert_int_b     (),
    .cfg_msg_received_assert_int_c     (),
    .cfg_msg_received_assert_int_d     (),
    .cfg_msg_received_deassert_int_a   (),
    .cfg_msg_received_deassert_int_b   (),
    .cfg_msg_received_deassert_int_c   (),
    .cfg_msg_received_deassert_int_d   (),
    .cfg_msg_received_setslotpowerlimit(),

    // ---- directed link change: LTSSM owns negotiation ----
    .pl_directed_link_change        (2'b00),
    .pl_directed_link_width         (2'b00),
    .pl_directed_link_speed         (1'b0),
    .pl_directed_link_auton         (1'b0),
    .pl_upstream_prefer_deemph      (1'b0),
    .pl_sel_lnk_rate                (),
    .pl_sel_lnk_width               (),
    .pl_ltssm_state                 (ltssm_state),
    .pl_lane_reversal_mode          (),
    .pl_phy_lnk_up                  (phy_lnk_up),
    .pl_tx_pm_state                 (),
    .pl_rx_pm_state                 (),
    .pl_link_upcfg_cap              (),
    .pl_link_gen2_cap               (),
    .pl_link_partner_gen2_supported (),
    .pl_initial_link_width          (initial_link_width),
    .pl_directed_change_done        (),
    .pl_received_hot_rst            (),
    .pl_transmit_hot_rst            (1'b0),
    .pl_downstream_deemph_source    (1'b0),

    // ---- reset / clock / DRP ----
    .sys_clk                        (sys_clk),
    .sys_rst_n                      (perst_n),
    .pipe_mmcm_rst_n                (1'b1),
    .pcie_drp_clk                   (1'b0),
    .pcie_drp_en                    (1'b0),
    .pcie_drp_we                    (1'b0),
    .pcie_drp_addr                  (9'h000),
    .pcie_drp_di                    (16'h0000),
    .pcie_drp_do                    (),
    .pcie_drp_rdy                   ()
  );

endmodule
