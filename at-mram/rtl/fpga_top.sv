// fpga_top.sv - Wally + at-MRAM subsystem without a test bench, the top level for an FPGA.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Everything is on the chip: program RAM, activation SRAM, second-level SRAM, and block RAM in place of the MRAM.
// Not board specific yet. A board needs a clock generator in front of clk_i, pin constraints and a way to load the memories.
`include "config.vh"
import cvw::*;

module fpga_top #(parameter int unsigned PE = 4) (
  input  logic clk_i,
  input  logic rst_i,       // active high, may be asynchronous
  input  logic uart_rx_i,
  output logic uart_tx_o,
  output logic irq_o        // accelerator job done
);
`include "parameter-defs.vh"

  logic [1:0] rst_q;
  always_ff @(posedge clk_i or posedge rst_i)
    if (rst_i) rst_q <= '1;
    else       rst_q <= {rst_q[0], 1'b0};

  logic [P.AHBW-1:0]    HRDATAEXT, HWDATA;
  logic                 HREADYEXT, HRESPEXT, HSELEXT, HCLK, HRESETn, HWRITE, HREADY;
  logic [P.PA_BITS-1:0] HADDR;
  logic [P.XLEN/8-1:0]  HWSTRB;
  logic [1:0]           HTRANS;

  wallypipelinedsoc #(P) soc (
    .clk(clk_i), .reset_ext(rst_q[1]), .reset(),
    .HRDATAEXT, .HREADYEXT, .HRESPEXT, .HSELEXT, .ExternalStall(1'b0),
    .HCLK, .HRESETn, .HADDR, .HWDATA, .HWSTRB, .HWRITE, .HSIZE(), .HBURST(), .HPROT(), .HTRANS,
    .HMASTLOCK(), .HREADY,
    .GPIOIN({31'b0, irq_o}), .GPIOOUT(), .GPIOEN(),
    .UARTSin(uart_rx_i), .UARTSout(uart_tx_o), .SPIIn(1'b1), .SPIOut(), .SPICS(), .SPICLK(),
    .SDCIn(1'b1), .SDCCmd(), .SDCCS(), .SDCCLK(), .PWMGPIO()
  );

  at_mram_subsystem #(.PE_H(PE), .PE_W(PE)) sub (
    .clk_i(HCLK), .rst_ni(HRESETn),
    .hsel_i(HSELEXT), .haddr_i(HADDR[31:0]), .hwdata_i(HWDATA), .hwstrb_i(HWSTRB), .hwrite_i(HWRITE),
    .htrans_i(HTRANS), .hready_i(HREADY), .hrdata_o(HRDATAEXT), .hreadyout_o(HREADYEXT),
    .hresp_o(HRESPEXT), .irq_o,
    .host_sel_i(1'b0), .host_l2_i(1'b0), .host_we_i(1'b0), .host_add_i('0), .host_wdata_i('0), .host_rdata_o()
  );
endmodule
