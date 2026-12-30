// host_soc.sv - Wally, the at-MRAM subsystem and the registers through which a host computer runs them. One clock.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Byte addresses on the host side, 32-bit accesses:
//   0x0000000  MRAM, 4 MiB                 \  only while Wally is stopped; reads return 0xDEADBEEF otherwise. Write the lower
//   0x0400000  second-level SRAM, 2 MiB    /  half of each 64-bit word first: the write takes place with the upper half.
//   0x0600000  ID          0x4D52414D
//   0x0600004  RUN         bit 0: 0 holds Wally in reset (state after loading the FPGA), 1 starts it from the MRAM
//   0x0600008  STATUS      bit 0: program finished, bit 1: console characters were lost, bit 2: Wally is out of reset
//   0x060000C  EXIT        exit code of the program, 0 = good
//   0x0600010  CONSOLE     takes the next character: bit 8 = there was one, bits 7:0
//   0x0600014  CYCLES_LO   clock cycles from the start to the end of the program, or until now
//   0x0600018  CYCLES_HI
//   0x060001C  BUILD       bits 7:0 rows of processing elements, bits 15:8 divider from Amazon's 250 MHz clock
// Starting Wally clears the console, STATUS, EXIT and CYCLES.
`include "config.vh"
import cvw::*;

module host_soc #(
  parameter int unsigned PE      = 4,
  parameter int unsigned CLK_DIV = 2,          // only reported to the host
  parameter int unsigned CONSOLE_BYTES = 16384
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        req_i,                   // one cycle; the fields stay valid until ack_o
  input  logic        we_i,
  input  logic [31:0] add_i,
  input  logic [31:0] wdata_i,
  output logic        ack_o,
  output logic [31:0] rdata_o
);
`include "parameter-defs.vh"

  logic [P.AHBW-1:0]    HRDATAEXT, HWDATA;
  logic                 HREADYEXT, HRESPEXT, HSELEXT, HCLK, HRESETn, HWRITE, HREADY, irq;
  logic [P.PA_BITS-1:0] HADDR;
  logic [P.XLEN/8-1:0]  HWSTRB;
  logic [1:0]           HTRANS;
  logic                 run_q, wally_rst_q;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) wally_rst_q <= 1'b1;
    else         wally_rst_q <= ~run_q;

  wallypipelinedsoc #(P) soc (
    .clk(clk_i), .reset_ext(wally_rst_q), .reset(),
    .HRDATAEXT, .HREADYEXT, .HRESPEXT, .HSELEXT, .ExternalStall(1'b0),
    .HCLK, .HRESETn, .HADDR, .HWDATA, .HWSTRB, .HWRITE, .HSIZE(), .HBURST(), .HPROT(), .HTRANS,
    .HMASTLOCK(), .HREADY,
    .GPIOIN({31'b0, irq}), .GPIOOUT(), .GPIOEN(),
    .UARTSin(1'b1), .UARTSout(), .SPIIn(1'b1), .SPIOut(), .SPICS(), .SPICLK(),
    .SDCIn(1'b1), .SDCCmd(), .SDCCS(), .SDCCLK(), .PWMGPIO()
  );

  // ---- host accesses to the memories ----
  logic        mem_req, mem_we;
  logic [31:0] low_q;
  logic [63:0] mem_rdata;
  logic [2:0]  wait_q;
  logic        in_mem, in_l2, in_regs, stopped;
  assign stopped = ~HRESETn;
  assign in_mem  = ~|add_i[31:23] & (add_i[22:21] != 2'b11);
  assign in_l2   = add_i[22];
  assign in_regs = add_i[31:5] == 27'(32'h0600000 >> 5);
  assign mem_req = req_i & in_mem & stopped;
  always_ff @(posedge clk_i) begin
    if (mem_req & we_i & ~add_i[2]) low_q <= wdata_i;
    mem_we <= mem_req & we_i & add_i[2];
  end

  at_mram_subsystem #(.PE_H(PE), .PE_W(PE)) sub (
    .clk_i(HCLK), .rst_ni(HRESETn),
    .hsel_i(HSELEXT), .haddr_i(HADDR[31:0]), .hwdata_i(HWDATA), .hwstrb_i(HWSTRB), .hwrite_i(HWRITE),
    .htrans_i(HTRANS), .hready_i(HREADY), .hrdata_o(HRDATAEXT), .hreadyout_o(HREADYEXT),
    .hresp_o(HRESPEXT), .irq_o(irq),
    .host_sel_i(stopped), .host_l2_i(in_l2), .host_we_i(mem_we), .host_add_i({10'b0, add_i[21] & ~in_l2, add_i[20:3], 3'b0}),
    .host_wdata_i({wdata_i, low_q}), .host_rdata_o(mem_rdata)
  );

  // ---- console and end of the program: Wally's stores to two words of the window ----
  localparam int unsigned CW = $clog2(CONSOLE_BYTES);
  logic [7:0]    console [CONSOLE_BYTES];
  logic [7:0]    con_char_q;
  logic [CW:0]   con_wp_q, con_rp_q;
  logic          con_q, exit_q, start, done_q, lost_q, pop, con_valid_q;
  logic [31:0]   code_q;
  logic [63:0]   cycles_q;
  wire           con_full  = con_wp_q == {~con_rp_q[CW], con_rp_q[CW-1:0]};
  wire           con_empty = con_wp_q == con_rp_q;
  wire           store     = HSELEXT & HTRANS[1] & HWRITE & ~HADDR[24];
  wire           con_push  = con_q & HREADY & ~con_full;
  always_ff @(posedge clk_i) begin
    if (con_push) console[con_wp_q[CW-1:0]] <= HWDATA[7:0];
    con_char_q <= console[con_rp_q[CW-1:0]];
    // Decided once per request: a character that arrives while the answer is under way has to wait for the next one.
    if (req_i) con_valid_q <= ~con_empty;
  end

  assign start = req_i & we_i & in_regs & (add_i[4:2] == 3'd1) & wdata_i[0] & ~run_q;
  assign pop   = ack_o & ~we_i & in_regs & (add_i[4:2] == 3'd4) & con_valid_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      run_q <= 1'b0; con_q <= 1'b0; exit_q <= 1'b0; con_wp_q <= '0; con_rp_q <= '0; done_q <= 1'b0; lost_q <= 1'b0;
      code_q <= '0; cycles_q <= '0;
    end else begin
      if (req_i & we_i & in_regs & (add_i[4:2] == 3'd1)) run_q <= wdata_i[0];
      if (stopped) begin
        con_q <= 1'b0; exit_q <= 1'b0;
      end else begin
        if (HREADY) begin
          con_q  <= store & (HADDR[23:0] == 24'h9FFFF0);
          exit_q <= store & (HADDR[23:0] == 24'h9FFFF8);
        end
        if (con_push) con_wp_q <= con_wp_q + 1'b1;
        if (con_q & HREADY & con_full) lost_q <= 1'b1;
        if (exit_q & HREADY & ~done_q) begin done_q <= 1'b1; code_q <= HWDATA[31:0]; end
        if (~done_q) cycles_q <= cycles_q + 1'b1;
      end
      if (pop) con_rp_q <= con_rp_q + 1'b1;
      if (start) begin
        con_wp_q <= '0; con_rp_q <= '0; done_q <= 1'b0; lost_q <= 1'b0; code_q <= '0; cycles_q <= '0;
      end
    end

  // ---- answer, three cycles after the request ----
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) wait_q <= '0;
    else         wait_q <= {wait_q[1:0], req_i};
  assign ack_o = wait_q[2];

  always_ff @(posedge clk_i) begin
    rdata_o <= 32'hDEADBEEF;
    if (in_mem & stopped) rdata_o <= add_i[2] ? mem_rdata[63:32] : mem_rdata[31:0];
    if (in_regs) case (add_i[4:2])
      3'd0: rdata_o <= 32'h4D52414D;
      3'd1: rdata_o <= 32'(run_q);
      3'd2: rdata_o <= {29'b0, ~stopped, lost_q, done_q};
      3'd3: rdata_o <= code_q;
      3'd4: rdata_o <= {23'b0, con_valid_q, con_char_q};
      3'd5: rdata_o <= cycles_q[31:0];
      3'd6: rdata_o <= cycles_q[63:32];
      3'd7: rdata_o <= {16'b0, 8'(CLK_DIV), 8'(PE)};
    endcase
  end
endmodule
