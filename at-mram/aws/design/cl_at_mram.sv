// cl_at_mram.sv - the design as "custom logic" for an Amazon EC2 F2 FPGA (AMD VU47P).
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Amazon's shell owns PCIe and gives the design a 250 MHz clock. The host reaches the design through the OCL interface
// only (AXI4-Lite, BAR0 of the application function); see host_soc.sv for the addresses. Everything else is tied off.
// The design runs on that clock divided by CLK_DIV: 2 = 125 MHz, 3 = 83.3 MHz, 4 = 62.5 MHz, 5 = 50 MHz, 6 = 41.7 MHz, 8 = 31.25 MHz.

`include "cl_at_mram_defines.vh"
`include "cl_id_defines.vh"

module cl_at_mram #(
  parameter int unsigned CLK_DIV = 2,
  parameter int unsigned PE      = 4
) (
  `include "cl_ports.vh"
);

  // ---- clock and resets ----
  logic clk_core, rst_core_n;
  (* ASYNC_REG = "TRUE" *) logic [3:0] rst_main_q, rst_core_q;
  BUFGCE_DIV #(.BUFGCE_DIVIDE(CLK_DIV)) i_clk_div (.I(clk_main_a0), .CE(1'b1), .CLR(1'b0), .O(clk_core));

  always_ff @(posedge clk_main_a0 or negedge rst_main_n)
    if (~rst_main_n) rst_main_q <= '0;
    else             rst_main_q <= {rst_main_q[2:0], 1'b1};
  always_ff @(posedge clk_core or negedge rst_main_n)
    if (~rst_main_n) rst_core_q <= '0;
    else             rst_core_q <= {rst_core_q[2:0], 1'b1};
  assign rst_core_n = rst_core_q[3];

  // ---- the design ----
  logic        req, we, ack;
  logic [31:0] add, wdata, rdata;
  host_bridge i_bridge (
    .clk_i(clk_main_a0), .rst_ni(rst_main_q[3]),
    .awvalid_i(ocl_cl_awvalid), .awready_o(cl_ocl_awready), .awaddr_i(ocl_cl_awaddr),
    .wvalid_i(ocl_cl_wvalid), .wready_o(cl_ocl_wready), .wdata_i(ocl_cl_wdata),
    .bvalid_o(cl_ocl_bvalid), .bready_i(ocl_cl_bready),
    .arvalid_i(ocl_cl_arvalid), .arready_o(cl_ocl_arready), .araddr_i(ocl_cl_araddr),
    .rvalid_o(cl_ocl_rvalid), .rready_i(ocl_cl_rready), .rdata_o(cl_ocl_rdata),
    .core_clk_i(clk_core), .core_rst_ni(rst_core_n),
    .req_o(req), .we_o(we), .add_o(add), .wdata_o(wdata), .ack_i(ack), .rdata_i(rdata)
  );
  assign cl_ocl_bresp = 2'b00;
  assign cl_ocl_rresp = 2'b00;

  host_soc #(.PE(PE), .CLK_DIV(CLK_DIV)) i_soc (
    .clk_i(clk_core), .rst_ni(rst_core_n),
    .req_i(req), .we_i(we), .add_i(add), .wdata_i(wdata), .ack_o(ack), .rdata_o(rdata)
  );

  // ---- identity and unused parts of the shell ----
  assign cl_sh_id0           = `CL_SH_ID0;
  assign cl_sh_id1           = `CL_SH_ID1;
  assign cl_sh_flr_done      = 1'b1;
  assign cl_sh_status0       = '0;
  assign cl_sh_status1       = '0;
  assign cl_sh_status2       = '0;
  assign cl_sh_status_vled   = '0;
  assign cl_sh_dma_wr_full   = 1'b0;
  assign cl_sh_dma_rd_full   = 1'b0;
  assign cl_sh_apppf_irq_req = '0;
  assign tdo                 = 1'b0;

  // PCIe requests from the design
  assign {cl_sh_pcim_awid, cl_sh_pcim_awaddr, cl_sh_pcim_awlen, cl_sh_pcim_awsize, cl_sh_pcim_awburst, cl_sh_pcim_awcache,
          cl_sh_pcim_awlock, cl_sh_pcim_awprot, cl_sh_pcim_awqos, cl_sh_pcim_awuser, cl_sh_pcim_awvalid} = '0;
  assign {cl_sh_pcim_wid, cl_sh_pcim_wdata, cl_sh_pcim_wstrb, cl_sh_pcim_wlast, cl_sh_pcim_wuser, cl_sh_pcim_wvalid,
          cl_sh_pcim_bready} = '0;
  assign {cl_sh_pcim_arid, cl_sh_pcim_araddr, cl_sh_pcim_arlen, cl_sh_pcim_arsize, cl_sh_pcim_arburst, cl_sh_pcim_arcache,
          cl_sh_pcim_arlock, cl_sh_pcim_arprot, cl_sh_pcim_arqos, cl_sh_pcim_aruser, cl_sh_pcim_arvalid, cl_sh_pcim_rready} = '0;
  // bulk transfers from the host
  assign {cl_sh_dma_pcis_awready, cl_sh_dma_pcis_wready, cl_sh_dma_pcis_bid, cl_sh_dma_pcis_bresp, cl_sh_dma_pcis_bvalid,
          cl_sh_dma_pcis_arready, cl_sh_dma_pcis_rid, cl_sh_dma_pcis_rdata, cl_sh_dma_pcis_rresp, cl_sh_dma_pcis_rlast,
          cl_sh_dma_pcis_ruser, cl_sh_dma_pcis_rvalid} = '0;
  // second register interface
  assign {cl_sda_awready, cl_sda_wready, cl_sda_bresp, cl_sda_bvalid, cl_sda_arready, cl_sda_rdata, cl_sda_rresp,
          cl_sda_rvalid} = '0;
  // high-bandwidth memory monitor
  assign {hbm_apb_paddr_1, hbm_apb_pprot_1, hbm_apb_psel_1, hbm_apb_penable_1, hbm_apb_pwrite_1, hbm_apb_pwdata_1,
          hbm_apb_pstrb_1, hbm_apb_pready_1, hbm_apb_prdata_1, hbm_apb_pslverr_1} = '0;
  assign {hbm_apb_paddr_0, hbm_apb_pprot_0, hbm_apb_psel_0, hbm_apb_penable_0, hbm_apb_pwrite_0, hbm_apb_pwdata_0,
          hbm_apb_pstrb_0, hbm_apb_pready_0, hbm_apb_prdata_0, hbm_apb_pslverr_0} = '0;
  // card-to-card links
  assign {PCIE_EP_TXP, PCIE_EP_TXN, PCIE_RP_PERSTN, PCIE_RP_TXP, PCIE_RP_TXN} = '0;

  // Amazon's DRAM block has to be present because it holds the pins, here without a DRAM controller.
  // The file also ties off its status port. It expects this name for the reset.
  wire rst_main_n_sync = rst_main_q[3];
  `include "unused_ddr_template.inc"
endmodule
