// tb_at_mram.sv - Wally (unmodified) + at-MRAM subsystem, running a bare-metal program.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
`include "config.vh"
import cvw::*;

module tb_at_mram #(parameter int unsigned PE = 4);
`include "parameter-defs.vh"

  logic clk = 0, reset_ext = 1;
  always #1 clk = ~clk;

  logic [P.AHBW-1:0]    HRDATAEXT, HWDATA;
  logic                 HREADYEXT, HRESPEXT, HSELEXT, HCLK, HRESETn, HWRITE, HREADY;
  logic [P.PA_BITS-1:0] HADDR;
  logic [P.XLEN/8-1:0]  HWSTRB;
  logic [1:0]           HTRANS;
  logic                 irq;

  // +sleep: Wally's clock stands still while Wally waits in wfi for the accelerator (after the sleep unit of
  // cv32e40p). The clock stops only when the bus to the subsystem is idle, and runs again in the cycle in which the
  // subsystem raises its interrupt, so the interrupt travels through GPIO and PLIC as usual. The subsystem itself
  // keeps its clock. Wally is not changed: the test bench reads the core's own "waiting in wfi" signal; a chip
  // would need that signal as an output of wallypipelinedsoc. While the clock stands, mcycle and the CLINT timer
  // stand too, so a program that sleeps this way must not wait for a timer interrupt.
  logic   sleep_on, sleep, clk_cpu;
  longint slept = 0;
  initial sleep_on = $test$plusargs("sleep");
  assign sleep = sleep_on & ~reset_ext & soc.core.WaitM & ~irq & (HTRANS == 2'b00) & HREADYEXT;
  clock_gate i_sleep_gate (.clk_i(clk), .en_i(~sleep), .clk_o(clk_cpu));
  always_ff @(posedge clk) if (sleep) slept <= slept + 1;

  wallypipelinedsoc #(P) soc (
    .clk(clk_cpu), .reset_ext, .reset(),
    .HRDATAEXT, .HREADYEXT, .HRESPEXT, .HSELEXT, .ExternalStall(1'b0),
    .HCLK, .HRESETn, .HADDR, .HWDATA, .HWSTRB, .HWRITE, .HSIZE(), .HBURST(), .HPROT(), .HTRANS,
    .HMASTLOCK(), .HREADY,
    .GPIOIN({31'b0, irq}), .GPIOOUT(), .GPIOEN(),
    .UARTSin(1'b1), .UARTSout(), .SPIIn(1'b1), .SPIOut(), .SPICS(), .SPICLK(),
    .SDCIn(1'b1), .SDCCmd(), .SDCCS(), .SDCCLK(), .PWMGPIO()
  );

  at_mram_subsystem #(.PE_H(PE), .PE_W(PE)) sub (
    .clk_i(clk), .rst_ni(HRESETn),               // never the gated clock
    .hsel_i(HSELEXT), .haddr_i(HADDR[31:0]), .hwdata_i(HWDATA), .hwstrb_i(HWSTRB), .hwrite_i(HWRITE),
    .htrans_i(HTRANS), .hready_i(HREADY), .hrdata_o(HRDATAEXT), .hreadyout_o(HREADYEXT),
    .hresp_o(HRESPEXT), .irq_o(irq),
    .host_sel_i(1'b0), .host_l2_i(1'b0), .host_we_i(1'b0), .host_add_i('0), .host_wdata_i('0), .host_rdata_o()
  );

  // expected content of the second-level SRAM at the end of the program
  localparam int L2_WORDS = 2*1024*1024/8;
  logic [63:0] expect_mem [L2_WORDS];
  int          bad;

  // program image
  string  image, l2_image, l2_expect, mram_image;
  longint cycles, max_cycles, reset_busy, busy_total = 0;
  int     resets = 0;
  always_ff @(posedge clk) if (sub.busy) busy_total <= busy_total + 1;
  initial begin
    if (!$value$plusargs("image=%s", image)) $fatal(1, "missing +image=");
    if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = 5_000_000;
    $readmemh(image, soc.uncoregen.uncore.ram.ram.memory.ram.RAM);
    // optional: preload the MRAM and the second-level SRAM, instead of having Wally write them
    if ($value$plusargs("mram=%s", mram_image)) $readmemh(mram_image, sub.i_mram.array);
    if ($value$plusargs("l2=%s", l2_image)) $readmemh(l2_image, sub.i_l2_dma.l2);
    if (!$value$plusargs("l2_expect=%s", l2_expect)) l2_expect = "";
    repeat (20) @(posedge clk);
    reset_ext <= 0;
    // +reset_busy=<n>: one more reset, in the cycle in which the accelerator has been busy for n cycles in total, so in
    // the middle of a job. The memories keep their content, as on a chip, and the program starts again from its first
    // instruction; it has to pass as if nothing had happened.
    if ($value$plusargs("reset_busy=%d", reset_busy)) begin
      while (busy_total < reset_busy) @(posedge clk);
      $display("\n[tb] reset at cycle %0d: accelerator %s, fast DMA %s, %0d MRAM answers on their way", cycles,
               sub.busy ? "busy" : "idle", sub.dma_busy ? "copying" : "idle", sub.mr_cnt_q);
      reset_ext <= 1;
      repeat (20) @(posedge clk);
      reset_ext <= 0;
      resets = 1;
    end
  end

  // simulation-only console and exit: stores to the unused boot-ROM-side word 0x9FFFF0/F8 of the window
  logic        con_q, exit_q;
  always_ff @(posedge HCLK) begin
    if (~HRESETn) begin con_q <= 0; exit_q <= 0; end
    else begin
      if (HREADY) begin
        con_q  <= HSELEXT & HTRANS[1] & HWRITE & (HADDR[23:0] == 24'h9FFFF0);
        exit_q <= HSELEXT & HTRANS[1] & HWRITE & (HADDR[23:0] == 24'h9FFFF8);
      end
      if (con_q  & HREADY) $write("%c", HWDATA[7:0]);
      if (exit_q & HREADY) begin
        $display("[tb] program exit code %0d after %0d cycles", HWDATA[31:0], cycles);
        if (HWDATA[31:0] != 0) $fatal(1, "[tb] FAIL");
        if (l2_expect != "") begin
          $readmemh(l2_expect, expect_mem);
          bad = 0;
          for (int i = 0; i < L2_WORDS; i++) if (sub.i_l2_dma.l2[i] !== expect_mem[i]) bad++;
          $display("[tb] second-level SRAM: %0d of %0d words differ from the reference", bad, L2_WORDS);
          if (bad != 0) $fatal(1, "[tb] FAIL");
        end
        if (sub.i_checks.withdrawn != 0)
          $display("[tb] note: the accelerator took back %0d weight requests before they were granted", sub.i_checks.withdrawn);
        if ($test$plusargs("reset_busy") && resets == 0) $fatal(1, "[tb] FAIL: the program ended before the reset");
        if (sleep_on) $display("[tb] Wally's clock stood still for %0d of %0d cycles", slept, cycles);
        $display("[tb] PASS");
        $finish;
      end
    end
  end

  initial cycles = 0;
  always_ff @(posedge clk) begin
    cycles <= cycles + 1;
    if (cycles > max_cycles) $fatal(1, "[tb] TIMEOUT");
  end
endmodule


// clock_gate - stops a clock without a glitch: the enable is taken over only while the clock is low.
//
// The usual latch-and-AND cell; a chip uses the cell of its library here, an FPGA a BUFGCE.
module clock_gate (
  input  logic clk_i,
  input  logic en_i,
  output logic clk_o
);
  logic en_q;
  /* verilator lint_off LATCH */
  always_latch if (~clk_i) en_q = en_i;
  /* verilator lint_on LATCH */
  assign clk_o = clk_i & en_q;
endmodule
