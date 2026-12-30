// checks.sv - rules the memories and their ports must keep in every cycle of every simulation.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// The tests compare output bytes at the end of a job. These checks watch the wires meanwhile, the way the bus-rule
// assertions of core-v-verif (uvma_obi_memory_assert.sv) and of cv32e40p (sva/, rtl/*.sv) watch the memory ports of
// those cores. A broken rule stops the simulation in the cycle it is broken, with the name of the rule, instead
// of as a wrong byte thousands of cycles later, or not at all. They are bound to the modules from outside, so the
// design files stay as they are. Simulation only.

// ---- activation memory ----
module tcdm_checks #(
  parameter int unsigned SIZE_BYTES = 256*1024,
  parameter int unsigned CPU_MAX_WAIT = 8,
  parameter int unsigned MAX_WAIT = 4096       // nobody waits longer than this for a grant
) (
  input logic             clk_i, rst_ni,
  input logic             acc_req_i, acc_gnt_o, acc_wen_i,
  input logic [8:0][31:0] acc_add_i,
  input logic [8:0][3:0]  acc_be_i,
  input logic             cpu_req_i, cpu_gnt_o,
  input logic [31:0]      cpu_add_i,
  input logic [1:0]       dma_req_i, dma_gnt_o,
  input logic [1:0][31:0] dma_add_i,
  input logic [15:0]      acc_banks, cpu_banks,
  input logic [1:0][15:0] dma_banks,
  input logic [7:0]       wait_q
);
  logic armed = 1'b0;                          // the rules hold from the first reset on
  always_ff @(posedge clk_i) if (~rst_ni) armed <= 1'b1;
  // a bank serves one port per cycle
  logic [15:0] twice;
  always_comb begin
    logic [15:0] used;
    used = '0; twice = '0;
    if (acc_gnt_o) used = acc_banks;
    if (cpu_gnt_o) begin twice |= used & cpu_banks; used |= cpu_banks; end
    for (int d = 0; d < 2; d++) if (dma_gnt_o[d]) begin twice |= used & dma_banks[d]; used |= dma_banks[d]; end
  end
  a_bank_one_port: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) twice == '0)
    else $fatal(1, "[check] activation memory: banks %h granted to two ports in one cycle", twice);

  // a grant needs a request
  a_gnt_needs_req: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed)
      (!acc_gnt_o || acc_req_i) && (!cpu_gnt_o || cpu_req_i) && ((dma_gnt_o & ~dma_req_i) == '0))
    else $fatal(1, "[check] activation memory: grant without a request");

  // the nine words of the accelerator port lie in nine different banks
  a_acc_nine_banks: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) acc_gnt_o |-> $countones(acc_banks) == 9)
    else $fatal(1, "[check] activation memory: accelerator words share a bank, first address %h", acc_add_i[0]);

  // An access beyond the end of the memory wraps around. The subsystem counts those in its ERRORS register, and the
  // test programs fail if it is not 0 at the end, so there is no rule for them here.

  // What the proofs of the arbiter (make prove) assume about the three ports that are not the accelerator's: the CPU
  // does not ask again in the cycle after a grant, a DMA port that was granted a word moves on to another pair of
  // banks, and a DMA port that was refused asks again for the same word. Here the real CPU and DMAs are held to it.
  logic             cpu_gnt_q;
  logic [1:0]       dma_gnt_q, dma_open_q;
  logic [1:0][31:0] dma_add_q;
  always_ff @(posedge clk_i) begin
    cpu_gnt_q <= cpu_gnt_o; dma_gnt_q <= dma_gnt_o; dma_open_q <= dma_req_i & ~dma_gnt_o; dma_add_q <= dma_add_i;
  end
  a_cpu_pause: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) !(cpu_gnt_q && cpu_req_i))
    else $fatal(1, "[check] activation memory: the CPU asks again right after a grant, which the proofs exclude");
  for (genvar d = 0; d < 2; d++) begin : dma_rules
    a_dma_moves: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed)
        !(dma_gnt_q[d] && dma_req_i[d] && dma_add_i[d][5:3] == dma_add_q[d][5:3]))
      else $fatal(1, "[check] activation memory: DMA port %0d asks for the same banks right after a grant", d);
    a_dma_stays: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed)
        !dma_open_q[d] || (dma_req_i[d] && dma_add_i[d] == dma_add_q[d]))
      else $fatal(1, "[check] activation memory: DMA port %0d was refused and did not ask again for the same word", d);
  end

  // the CPU's promise, and nobody starves
  a_cpu_promise: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) wait_q <= 8'(CPU_MAX_WAIT))
    else $fatal(1, "[check] activation memory: the CPU waited more than %0d cycles", CPU_MAX_WAIT);
  int unsigned waited [3];
  always_ff @(posedge clk_i)
    if (~rst_ni | ~armed) waited <= '{default: 0};
    else begin
      waited[0] <= acc_req_i    & ~acc_gnt_o    ? waited[0] + 1 : 0;
      waited[1] <= dma_req_i[0] & ~dma_gnt_o[0] ? waited[1] + 1 : 0;
      waited[2] <= dma_req_i[1] & ~dma_gnt_o[1] ? waited[2] + 1 : 0;
      for (int i = 0; i < 3; i++)
        if (waited[i] > MAX_WAIT) $fatal(1, "[check] activation memory: port %0d (0 accelerator, 1 2 DMA) waits %0d cycles", i, waited[i]);
    end
endmodule

// ---- MRAM ----
module mram_checks #(
  parameter int unsigned SIZE_BYTES = 4*1024*1024,
  parameter int unsigned FIFO_DEPTH = 16,
  parameter int unsigned PIPE = 8
) (
  input logic            clk_i, rst_ni,
  input logic            rd_req_i, rd_gnt_o, rd_valid_o, rd_ready_i,
  input logic [31:0]     rd_add_i,
  input logic [255:0]    rd_data_o,
  input logic            prog_req_i,
  input logic [31:0]     prog_add_i,
  input logic [31:0]     credits, in_fifo,
  input logic [PIPE-1:0] pipe_v_q
);
  logic armed = 1'b0;                          // the rules hold from the first reset on
  always_ff @(posedge clk_i) if (~rst_ni) armed <= 1'b1;
  // every read that was granted is in the pipeline, in the FIFO, or was handed over: nothing lost, nothing made up
  a_reads_kept: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) credits + $countones(pipe_v_q) + in_fifo == FIFO_DEPTH)
    else $fatal(1, "[check] MRAM: %0d credits, %0d reads under way, %0d words waiting do not add up to %0d",
                credits, $countones(pipe_v_q), in_fifo, FIFO_DEPTH);
  a_prog_inside: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) prog_req_i |-> prog_add_i < SIZE_BYTES)
    else $fatal(1, "[check] MRAM: CPU access outside the memory at %h", prog_add_i);
  // a word that was shown stays until it is taken
  a_word_stays: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) rd_valid_o & ~rd_ready_i |=> rd_valid_o & $stable(rd_data_o))
    else $fatal(1, "[check] MRAM: a word changed or vanished before it was taken");
endmodule

// ---- the ports between accelerator, weight adapter, DMAs and memories ----
module subsystem_checks #(
  parameter int unsigned STUCK = 20000         // cycles a busy accelerator may go without touching a memory
) (
  input logic         clk_i, rst_ni,
  input logic         busy, t_gnt, m_gnt, w_valid, w_ready, w_gnt,
  input logic [287:0] w_rdata,
  input logic         w_req0,
  input logic [31:0]  w_add0,
  input logic         own_dma, own_dma_q, mr_gnt, mr_valid, mr_ready,
  input logic [4:0]   mr_cnt_q,
  input logic [1:0]   state_q
);
  logic armed = 1'b0;                          // the rules hold from the first reset on
  always_ff @(posedge clk_i) if (~rst_ni) armed <= 1'b1;
  // The accelerator's weight request. A memory port should keep a request up until it is granted (rule R-3.1.2 of
  // the bus these cores use). N-EUREKA's weight source does not: when the multipliers cannot take weights, it takes
  // the request back and asks again later (seen with random timing, for 25 cycles). The weight adapter can live
  // with that as long as the request comes back for the same word, so that is the rule checked here.
  logic        asked_q;
  logic [31:0] asked_add_q;
  always_ff @(posedge clk_i)
    if (~rst_ni | ~busy | w_gnt) asked_q <= 1'b0;
    else if (w_req0) begin asked_q <= 1'b1; asked_add_q <= w_add0; end
  a_weight_req_returns: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) w_req0 & asked_q |-> w_add0 == asked_add_q)
    else $fatal(1, "[check] weight port: the accelerator asked for %h, was not granted, and now asks for %h", asked_add_q, w_add0);
  int unsigned withdrawn;                       // how often it took a request back; printed by the test bench
  always_ff @(posedge clk_i)
    if (~rst_ni | ~armed) withdrawn <= 0;
    else if (asked_q & ~w_req0 & busy) withdrawn <= withdrawn + 32'($past(w_req0));
  a_weight_word_stays: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) w_valid & ~w_ready |=> w_valid & $stable(w_rdata))
    else $fatal(1, "[check] weight port: a weight word changed or vanished before the accelerator took it");

  // the MRAM answers in order, so its read port may change owner only while no answer is outstanding
  a_owner_change: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) mr_gnt & (own_dma != own_dma_q) |-> mr_cnt_q == 0)
    else $fatal(1, "[check] MRAM read port changed owner with %0d answers outstanding", mr_cnt_q);
  a_answer_expected: assert property (@(posedge clk_i) disable iff (~rst_ni | ~armed) mr_valid & mr_ready |-> mr_cnt_q != 0)
    else $fatal(1, "[check] MRAM read port: an answer was taken that nobody had asked for");

  // a hang shows after STUCK cycles, with a name, instead of at the end of the test bench's time limit
  int unsigned idle, bus_wait;
  always_ff @(posedge clk_i)
    if (~rst_ni | ~armed) begin idle <= 0; bus_wait <= 0; end
    else begin
      idle     <= busy & ~t_gnt & ~m_gnt & ~(w_valid & w_ready) ? idle + 1 : 0;
      bus_wait <= state_q == 2'd1 ? bus_wait + 1 : 0;
      if (idle > STUCK) $fatal(1, "[check] the accelerator is busy and has not touched a memory for %0d cycles", idle);
      if (bus_wait > STUCK) $fatal(1, "[check] a CPU access to the subsystem has waited %0d cycles", bus_wait);
    end
endmodule

bind tcdm tcdm_checks #(.SIZE_BYTES(SIZE_BYTES), .CPU_MAX_WAIT(CPU_MAX_WAIT)) i_checks (.*);
bind mram_model mram_checks #(.SIZE_BYTES(SIZE_BYTES), .FIFO_DEPTH(FIFO_DEPTH), .PIPE(READ_LATENCY-1)) i_checks (
  .credits(32'(credits_q)), .in_fifo(32'(cnt_q)), .*);
bind at_mram_subsystem subsystem_checks i_checks (.w_req0(w_req[0]), .w_add0(w_add[0]), .*);
