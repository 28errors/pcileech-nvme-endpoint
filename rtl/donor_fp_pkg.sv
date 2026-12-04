// donor_fp_pkg.sv
// Reference device constants for the public NVMe endpoint.
//
// The reference identity is a captured consumer NVMe SSD. The serial, NQN,
// EUI64 and NGUID below are synthetic; the model and firmware strings are the
// reference device's public values. The raw capture is not included in this
// repository.
//
// STATIC vs RUNTIME:
//   CAP and VS are device constants -> bake these.
//   CC, CSTS, INTMS, INTMC, AQA, ASQ, ACQ are host-programmed at runtime.
//   Their captured post-init values are kept as *_REF for simulation assertions,
//   NEVER as constants the RTL hardcodes. The RTL implements the fields.

`timescale 1ns/1ps

package donor_fp_pkg;

  // =========================================================================
  // PCI identity (config space 0x00..)
  // =========================================================================
  parameter logic [15:0] PCI_VENDOR_ID      = 16'h2646; // Kingston
  parameter logic [15:0] PCI_DEVICE_ID      = 16'h5017; // SM2267XT NV2
  parameter logic [15:0] PCI_SUBSYS_VENDOR  = 16'h2646;
  parameter logic [15:0] PCI_SUBSYS_DEVICE  = 16'h5017;
  parameter logic [7:0]  PCI_REVISION_ID    = 8'h03;
  parameter logic [23:0] PCI_CLASS_CODE     = 24'h010802; // base 01 / sub 08 / prog-if 02
  parameter logic [5:0]  PCI_BAR0_SIZE_LOG2 = 6'd14;      // 16 KiB
  parameter logic [31:0] PCI_BAR0_MASK      = 32'h0000_3FFF;

  // BAR0 is a 64-BIT memory BAR: donor reads 0xD1800004 at 0x10
  //   bit0=0 memory space, bit2=1 64-bit, bit3=0 non-prefetchable
  //   -> upper half lives in BAR1 (0x14), donor-assigned value 0x00000000
  // Sizing behaviour the replay MUST implement:
  //   write 0xFFFFFFFF to 0x10 -> reads 0xFFFFC004 (low mask, bit2 kept set)
  //   write 0xFFFFFFFF to 0x14 -> reads 0xFFFFFFFF (high mask)
  // Getting this wrong makes the OS allocate a 32-bit window for a 64-bit BAR.
  parameter logic [31:0] PCI_BAR0_SIZING_LO  = 32'hFFFF_C004;
  parameter logic [31:0] PCI_BAR0_SIZING_HI  = 32'hFFFF_FFFF;
  parameter logic [31:0] PCI_BAR0_BASE_REF_LO = 32'hD180_0000; // donor-assigned, NOT replayed
  parameter logic [31:0] PCI_BAR0_BASE_REF_HI = 32'h0000_0000;

  // =========================================================================
  // Capability chain (config space offsets; full 4096B replay from config.mem)
  // =========================================================================
  parameter logic [7:0] CAP_PTR          = 8'h40;
  parameter logic [7:0] CAP_PM_OFF       = 8'h40; // id 0x01, next 0x50
  parameter logic [7:0] CAP_MSI_OFF      = 8'h50; // id 0x05, next 0x70
  parameter logic [7:0] CAP_PCIE_OFF     = 8'h70; // id 0x10, next 0xB0
  parameter logic [7:0] CAP_MSIX_OFF     = 8'hB0; // id 0x11, next 0x00

  parameter logic [11:0] EXT_AER_OFF      = 12'h100; // ext-id 0x0001 v2
  parameter logic [11:0] EXT_SECPCIE_OFF  = 12'h158; // ext-id 0x0019 v1
  parameter logic [11:0] EXT_PHY16_OFF    = 12'h178; // ext-id 0x0026 v1
  parameter logic [11:0] EXT_LANEMARG_OFF = 12'h19C; // ext-id 0x0027 v1
  parameter logic [11:0] EXT_LTR_OFF      = 12'h1B4; // ext-id 0x0018 v1
  parameter logic [11:0] EXT_L1SS_OFF     = 12'h1BC; // ext-id 0x001E v1

  // =========================================================================
  // Interrupt geometry
  // =========================================================================
  parameter logic [15:0] MSI_MSGCTRL      = 16'h0186; // 64-bit addr, MME=3, capable
  parameter logic [10:0] MSIX_TABLE_SIZE  = 11'd16;
  parameter logic [31:0] MSIX_TABLE_OFF   = 32'h0000_2000; // BIR=0 (BAR0)
  parameter logic [31:0] MSIX_PBA_OFF     = 32'h0000_2100;

  // =========================================================================
  // BAR0 controller registers
  // =========================================================================
  parameter logic [63:0] NVME_CAP         = 64'h0010_0030_F001_00FF; // static
  parameter logic [31:0] NVME_VS          = 32'h0001_0400;           // 1.4, static

  // decoded CAP (0x00100030F00100FF)
  parameter logic [15:0] CAP_MQES         = 16'd255;  // 256 entries
  parameter logic [0:0]  CAP_CQR          = 1'b1;     // contiguous queues required
  parameter logic [1:0]  CAP_AMS          = 2'b00;    // round-robin only
  parameter logic [5:0]  CAP_TO           = 6'd0;     // 500 ms
  parameter logic [3:0]  CAP_DSTRD        = 4'd0;     // 4-byte doorbell stride
  parameter logic [0:0]  CAP_NSSRS        = 1'b1;     // NVM subsystem reset
  parameter logic [7:0]  CAP_CSS          = 8'h01;    // NVM command set
  parameter logic [0:0]  CAP_BPS          = 1'b0;
  parameter logic [1:0]  CAP_CPS          = 2'b00;
  parameter logic [3:0]  CAP_MPSMIN       = 4'd0;     // 4 KiB
  parameter logic [3:0]  CAP_MPSMAX       = 4'd1;     // 8 KiB
  parameter logic [3:0]  CAP_PMCR         = 4'd0;

  // RUNTIME post-init reference (host-programmed; for sim assertions only)
  parameter logic [31:0] CC_REF           = 32'h0046_0001; // EN=1 IOSQES=6 IOCQES=4
  parameter logic [31:0] CSTS_REF         = 32'h0000_0001; // RDY=1
  parameter logic [31:0] AQA_REF          = 32'h001F_001F; // ASQS=31 ACQS=31

  // =========================================================================
  // Identify Controller — strings
  //   SN/MN/FR : ASCII, space (0x20) padded
  //   SUBNQN   : ASCII, NUL (0x00) padded, 256 bytes
  // =========================================================================
  parameter string SN     = "PUBLIC0000000001";        // 16 / 20, synthetic
  parameter string MN     = "KINGSTON SNV2S1000G";     // 19 / 40, reference model
  parameter string FR     = "SBM02103";                //  8 /  8, reference firmware
  parameter string SUBNQN = "nqn.2026-12.example:nvme:public-endpoint";

  // =========================================================================
  // Identify Controller — scalars
  // =========================================================================
  parameter logic [15:0] ID_VID     = 16'h2646;
  parameter logic [15:0] ID_SSVID   = 16'h2646;
  parameter logic [23:0] ID_IEEE    = 24'h0026B7;      // OUI 00:26:B7
  parameter logic [7:0]  ID_RAB     = 8'd6;
  parameter logic [7:0]  ID_MDTS    = 8'd6;            // 2^6 * 4K = 256 KiB max transfer
  parameter logic [15:0] ID_CNTLID  = 16'h0001;
  parameter logic [31:0] ID_VER     = 32'h0001_0400;
  parameter logic [31:0] ID_RTD3R   = 32'h0001_86A0;
  parameter logic [31:0] ID_RTD3E   = 32'h0001_3880;
  parameter logic [31:0] ID_OAES    = 32'h0000_0200;
  parameter logic [15:0] ID_OACS    = 16'h0016;        // Format, Frmw_DL, Self_Test
  parameter logic [7:0]  ID_ACL     = 8'd4;
  parameter logic [7:0]  ID_AERL    = 8'd7;
  parameter logic [7:0]  ID_FRMW    = 8'h12;           // 1 slot, no reset
  parameter logic [7:0]  ID_LPA     = 8'h12;           // Cmd_Eff_Lg, Pers_Ev_Lg
  parameter logic [7:0]  ID_ELPE    = 8'd63;
  parameter logic [7:0]  ID_NPSS    = 8'd4;
  parameter logic [7:0]  ID_AVSCC   = 8'h01;
  parameter logic [7:0]  ID_APSTA   = 8'h01;
  parameter logic [15:0] ID_WCTEMP  = 16'd356;
  parameter logic [15:0] ID_CCTEMP  = 16'd363;
  parameter logic [15:0] ID_MTFA    = 16'd100;
  parameter logic [31:0] ID_HMPRE   = 32'd16384;
  parameter logic [31:0] ID_HMMIN   = 32'd16384;
  parameter logic [7:0]  ID_EDSTT   = 8'd10;
  parameter logic [7:0]  ID_DSTO    = 8'd1;
  parameter logic [7:0]  ID_FWUG    = 8'd4;
  parameter logic [15:0] ID_HCTMA   = 16'h0001;
  parameter logic [15:0] ID_MNTMT   = 16'd303;
  parameter logic [15:0] ID_MXTMT   = 16'd389;
  parameter logic [31:0] ID_SANICAP = 32'h6000_0002;
  parameter logic [15:0] ID_HMMAXD  = 16'd256;
  parameter logic [7:0]  ID_PELS    = 8'd1;
  parameter logic [7:0]  ID_SQES    = 8'h66;           // SQ entry: min 6 max 6
  parameter logic [7:0]  ID_CQES    = 8'h44;           // CQ entry: min 4 max 4
  parameter logic [15:0] ID_NN      = 16'd1;
  parameter logic [15:0] ID_ONCS    = 16'h009F;        // Comp, Wr_Unc, DS_Mgmt, Wr_Zero, Sav/Sel, Verify
  parameter logic [7:0]  ID_VWC     = 8'h07;
  parameter logic [15:0] ID_AWUN    = 16'd255;
  parameter logic [7:0]  ID_SGLS    = 8'h00;           // no SGL

  // =========================================================================
  // Identify Namespace 1
  // =========================================================================
  parameter logic [63:0] NS_NSZE    = 64'd256;          // 128 KiB backend
  parameter logic [63:0] NS_NCAP    = 64'd256;
  parameter logic [63:0] NS_NUSE    = 64'd256;
  parameter logic [63:0] NS_NVM_CAP = 64'd131072;       // 128 KiB
  parameter logic [63:0] NS_EUI64   = 64'h0200_0000_0000_0001;
  parameter logic [127:0] NS_NGUID  = 128'h0000_0000_0000_0000_0200_0000_0000_0001;
  parameter logic [7:0]  NS_NLBAF   = 8'd0;
  parameter logic [7:0]  NS_FLBAS   = 8'd0;
  parameter logic [7:0]  NS_LBAF0_LBADS = 8'd9;        // 512 bytes
  parameter logic [7:0]  NS_LBAF0       = 8'h00;       // ms=0 lbads=9 rp=0

  // =========================================================================
  // Power state descriptors (5 states)
  //   max_power in centiwatts, non_operational, entry/exit latencies in us
  // =========================================================================
  typedef struct packed {
    logic [15:0] max_power_cw;
    logic        non_operational;
    logic [15:0] entry_lat_us;
    logic [31:0] exit_lat_us;
    logic [7:0]  rrt, rrl, rwt, rwl;
  } psd_t;

  parameter psd_t PSD [0:4] = '{
    '{16'd500, 1'b0, 16'd0,    32'd0,     8'd0,8'd0,8'd0,8'd0},
    '{16'd350, 1'b0, 16'd0,    32'd200,   8'd1,8'd1,8'd1,8'd1},
    '{16'd250, 1'b0, 16'd0,    32'd1000,  8'd2,8'd2,8'd2,8'd2},
    '{16'd150, 1'b1, 16'd5000, 32'd5000,  8'd3,8'd3,8'd3,8'd3},
    '{16'd150, 1'b1, 16'd20000,32'd70000, 8'd4,8'd4,8'd4,8'd4}
  };

endpackage
