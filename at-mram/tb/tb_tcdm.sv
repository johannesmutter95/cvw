// tb_tcdm.sv - test bench for the activation memory (rtl/tcdm.sv) alone: make check-tcdm
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Two things that no program on Wally can show. The planted-bug run (scripts/mutation.py) found them unnoticed:
//   1. The promises of the arbitration. The accelerator has priority, but the CPU and each DMA port get a slot after
//      a fixed number of refused cycles, and the accelerator loses no more than that one cycle. In a real program the
//      accelerator leaves gaps by itself, so the promise is hardly ever needed; here the accelerator asks in every cycle.
//   2. The data under every mix of accesses: random reads and writes on all four ports at once, each read compared
//      with a plain byte array.
// The method (a test bench of its own for a block whose mistakes no program result shows) is Cache-22's.

module tb_tcdm;
  localparam int unsigned BYTES = 4096;      // 64 rows of 16 banks
  localparam int unsigned WAIT  = 8;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  logic             acc_req, acc_gnt, acc_wen, acc_valid, cpu_req, cpu_gnt, cpu_we;
  logic [8:0][31:0] acc_add, acc_wdata, acc_rdata;
  logic [8:0][3:0]  acc_be;
  logic [31:0]      cpu_add;
  logic [7:0]       cpu_be;
  logic [63:0]      cpu_wdata, cpu_rdata;
  logic [1:0]       dma_req, dma_gnt, dma_we;
  logic [1:0][31:0] dma_add;
  logic [1:0][63:0] dma_wdata, dma_rdata;

  tcdm #(.SIZE_BYTES(BYTES), .CPU_MAX_WAIT(WAIT), .DMA_MAX_WAIT(WAIT)) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .acc_req_i(acc_req), .acc_gnt_o(acc_gnt), .acc_add_i(acc_add), .acc_wen_i(acc_wen), .acc_be_i(acc_be),
    .acc_wdata_i(acc_wdata), .acc_valid_o(acc_valid), .acc_rdata_o(acc_rdata),
    .cpu_req_i(cpu_req), .cpu_gnt_o(cpu_gnt), .cpu_add_i(cpu_add), .cpu_we_i(cpu_we), .cpu_be_i(cpu_be),
    .cpu_wdata_i(cpu_wdata), .cpu_rdata_o(cpu_rdata),
    .dma_req_i(dma_req), .dma_gnt_o(dma_gnt), .dma_add_i(dma_add), .dma_we_i(dma_we), .dma_wdata_i(dma_wdata),
    .dma_rdata_o(dma_rdata)
  );

  int errors = 0;
  task automatic fail(input string what);
    errors++;
    if (errors <= 10) $display("[tb_tcdm] cycle %0t: %s", $time / 10, what);
  endtask

  // ---------------- reference: a plain byte array ----------------
  logic [7:0] model [BYTES];
  // what the reads granted in the last cycle must return
  logic             x_acc, x_cpu, was_acc_gnt;
  logic [1:0]       x_dma;
  logic [8:0][31:0] want_acc;
  logic [63:0]      want_cpu;
  logic [1:0][63:0] want_dma;

  function automatic logic [31:0] word32(input logic [31:0] a);
    return {model[a+3], model[a+2], model[a+1], model[a]};
  endfunction
  function automatic logic [63:0] word64(input logic [31:0] a);
    return {word32(a + 4), word32(a)};
  endfunction

  // Called in the middle of a cycle, when the grants for the requests on the ports have settled.
  task automatic follow();
    x_acc = acc_gnt & acc_wen; x_cpu = cpu_gnt & ~cpu_we; x_dma = dma_gnt & ~dma_we; was_acc_gnt = acc_gnt;
    for (int i = 0; i < 9; i++) want_acc[i] = word32(acc_add[i]);
    want_cpu = word64(cpu_add);
    for (int d = 0; d < 2; d++) want_dma[d] = word64(dma_add[d]);
    if (acc_gnt & ~acc_wen)
      for (int i = 0; i < 9; i++) for (int k = 0; k < 4; k++) if (acc_be[i][k]) model[acc_add[i] + k] = acc_wdata[i][8*k +: 8];
    if (cpu_gnt & cpu_we)
      for (int k = 0; k < 8; k++) if (cpu_be[k]) model[cpu_add + k] = cpu_wdata[8*k +: 8];
    for (int d = 0; d < 2; d++) if (dma_gnt[d] & dma_we[d])
      for (int k = 0; k < 8; k++) model[dma_add[d] + k] = dma_wdata[d][8*k +: 8];
  endtask

  // Called at the start of the next cycle, before the ports change.
  task automatic check();
    if (acc_valid !== was_acc_gnt) fail("accelerator: answer flag does not follow the grant");
    if (x_acc && acc_rdata !== want_acc) fail("accelerator read wrong data");
    if (x_cpu && cpu_rdata !== want_cpu) fail("CPU read wrong data");
    for (int d = 0; d < 2; d++) if (x_dma[d] && dma_rdata[d] !== want_dma[d]) fail($sformatf("DMA port %0d read wrong data", d));
  endtask

  task automatic idle();
    acc_req = 0; cpu_req = 0; dma_req = '0;
  endtask
  task automatic acc_at(input logic [31:0] first, input logic write);   // nine consecutive words
    acc_req = 1; acc_wen = ~write;
    for (int i = 0; i < 9; i++) begin
      acc_add[i] = (first + 4*i) % BYTES; acc_be[i] = 4'($urandom); acc_wdata[i] = $urandom;
    end
  endtask
  task automatic step();
    #1 follow();
    @(negedge clk) check();
  endtask

  // ---------------- 1. the promises ----------------
  // The accelerator asks for the same nine banks in every cycle. `who`: 0 CPU, 1 and 2 the DMA ports.
  task automatic promise(input int who);
    int refused = 0, acc_lost = 0, served = 0;
    for (int n = 0; n < 200; n++) begin
      acc_at(32'h100, n[0]);
      cpu_req = who == 0; cpu_add = 32'h108; cpu_we = n[1]; cpu_be = 8'hFF; cpu_wdata = {$urandom, $urandom};
      dma_req = who == 0 ? 2'b00 : 2'(1 << (who - 1));
      for (int d = 0; d < 2; d++) begin dma_add[d] = 32'h110; dma_we[d] = n[1]; dma_wdata[d] = {$urandom, $urandom}; end
      #1;
      if (who == 0 ? cpu_gnt : dma_gnt[who - 1]) begin
        if (acc_gnt) fail("two ports were granted the same banks");
        if (refused != WAIT) fail($sformatf("port %0d served after %0d refused cycles, promised %0d", who, refused, WAIT));
        refused = 0; served++;
      end else begin
        refused++;
        if (refused > WAIT) fail($sformatf("port %0d refused for more than %0d cycles", who, WAIT));
      end
      if (~acc_gnt) acc_lost++;
      follow();
      @(negedge clk) check();
    end
    if (served != 200 / (WAIT + 1)) fail($sformatf("port %0d was served %0d times in 200 cycles", who, served));
    if (acc_lost != served) fail("the accelerator lost more cycles than the other port was served");
    idle(); step();
  endtask

  // ---------------- 2. random accesses on all ports ----------------
  task automatic random_mix(input int cycles);
    for (int n = 0; n < cycles; n++) begin
      // a request that was refused must stay as it is; a new one is drawn when the port is free
      if (~acc_req | acc_gnt) begin
        if ($urandom_range(3) != 0) acc_at(4 * $urandom_range(BYTES/4 - 1), $urandom_range(1)); else acc_req = 0;
      end
      if (~cpu_req | cpu_gnt) begin
        cpu_req = $urandom_range(2) != 0; cpu_add = 8 * $urandom_range(BYTES/8 - 1); cpu_we = $urandom_range(1);
        cpu_be = 8'($urandom); cpu_wdata = {$urandom, $urandom};
      end
      for (int d = 0; d < 2; d++) if (~dma_req[d] | dma_gnt[d]) begin
        dma_req[d] = $urandom_range(2) != 0; dma_add[d] = 8 * $urandom_range(BYTES/8 - 1); dma_we[d] = $urandom_range(1);
        dma_wdata[d] = {$urandom, $urandom};
      end
      step();
    end
    idle(); step();
  endtask

  initial begin
    idle(); acc_wen = 1; acc_add = '0; acc_be = '0; acc_wdata = '0; cpu_add = '0; cpu_we = 0; cpu_be = '0; cpu_wdata = '0;
    dma_add = '0; dma_we = '0; dma_wdata = '0; x_acc = 0; x_cpu = 0; x_dma = '0; was_acc_gnt = 0;
    repeat (3) @(negedge clk);
    rst_n = 1;
    @(negedge clk);
    // fill the memory through the CPU port, so that the reference and the memory start equal
    for (int a = 0; a < BYTES; a += 8) begin
      cpu_req = 1; cpu_add = a; cpu_we = 1; cpu_be = 8'hFF; cpu_wdata = {$urandom, $urandom};
      step();
    end
    idle(); step();
    for (int who = 0; who < 3; who++) promise(who);
    random_mix(20000);
    if (errors != 0) $fatal(1, "[tb_tcdm] FAIL, %0d errors", errors);
    $display("[tb_tcdm] PASS: promises kept, 20000 cycles of random accesses read back right");
    $finish;
  end
endmodule
