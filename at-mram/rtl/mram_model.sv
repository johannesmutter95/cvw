// mram_model.sv - behavioural stand-in for an embedded MRAM macro plus its controller.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Works in simulation and as block RAM in an FPGA: one port reads 256 bits for the accelerator, the other one reads
// and writes 64 bits for the CPU, both with registered outputs. Figures follow the Siracusa paper (arXiv 2312.14750):
//   - 4 MiB, read through a dedicated 256-bit read-only port
//   - the array runs at half the accelerator clock and delivers 512 bit per array cycle,
//     organised as two word-interleaved 256-bit halves
//   - READ_LATENCY accelerator cycles from grant to data (paper: 9)
// Not modelled: ECC, power states, write endurance, read errors.
// PROG_CYCLES (time to program one 64-bit word) is an assumption, not a figure from the paper.

module mram_model #(
  parameter int unsigned SIZE_BYTES   = 4*1024*1024,
  parameter int unsigned READ_LATENCY = 9,
  parameter int unsigned FIFO_DEPTH   = 16,   // maximum outstanding reads
  parameter int unsigned PROG_CYCLES  = 16
) (
  input  logic         clk_i,
  input  logic         rst_ni,
  // weight read port (accelerator)
  input  logic         rd_req_i,
  output logic         rd_gnt_o,
  input  logic [31:0]  rd_add_i,      // byte offset in the array, 32-byte aligned
  output logic         rd_valid_o,
  output logic [255:0] rd_data_o,
  input  logic         rd_ready_i,
  // slow programming / readback port (CPU)
  input  logic         prog_req_i,    // held until prog_done_o
  input  logic         prog_we_i,
  input  logic [31:0]  prog_add_i,    // byte offset, 8-byte aligned
  input  logic [7:0]   prog_be_i,
  input  logic [63:0]  prog_wdata_i,
  output logic         prog_done_o,
  output logic [63:0]  prog_rdata_o,
  // loading from outside while the CPU is in reset: takes over the programming port, one access per cycle
  input  logic         host_sel_i,
  input  logic         host_we_i,
  input  logic [31:0]  host_add_i,    // byte offset, 8-byte aligned
  input  logic [63:0]  host_wdata_i,  // the word read appears on prog_rdata_o after one cycle
  input  logic         lock_i,        // 1: writes are ignored and flagged
  output logic         err_o          // pulses on a write while locked or a misaligned read
);

  localparam int unsigned WORDS = SIZE_BYTES/32;
  localparam int unsigned AW    = $clog2(WORDS);
  localparam int unsigned CW    = $clog2(FIFO_DEPTH+1);
  localparam int unsigned PW    = $clog2(FIFO_DEPTH);

  (* ram_style = "ultra" *) logic [255:0] array [WORDS];   // UltraRAM in an AMD FPGA

  // ---- array clock at clk/2: each interleaved half accepts one read per array cycle ----
  logic       phase_q;
  logic [1:0] half_busy_q;
  logic       half;
  logic       accept;
  assign half   = rd_add_i[5];

  // ---- outstanding-read credits guarantee FIFO space ----
  logic [CW-1:0] credits_q;
  logic          pop;
  // Random-timing test (simulation only, tb/sim_jitter.sv): a quarter of the grants are refused, and a word may
  // become visible up to three cycles late. Off without +jitter=<seed>.
  logic       jit_gnt, jit_on;
  logic [7:0] jit;
`ifdef VERILATOR
  sim_jitter #(.SALT(1)) i_jitter (.clk_i, .on_o(jit_on), .rnd_o(jit));
`else
  assign jit_on = 1'b0;
  assign jit    = '0;
`endif
  assign jit_gnt  = jit_on & (jit[1:0] == 2'b00);
  assign rd_gnt_o = rd_req_i & (credits_q != 0) & ~half_busy_q[half] & ~jit_gnt;
  assign accept   = rd_gnt_o;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      phase_q     <= 1'b0;
      half_busy_q <= '0;
      credits_q   <= CW'(FIFO_DEPTH);
    end else begin
      phase_q <= ~phase_q;
      if (phase_q) half_busy_q <= '0;                  // new array cycle starts
      else if (accept) half_busy_q[half] <= 1'b1;
      credits_q <= credits_q + CW'(pop) - CW'(accept);
    end

  // ---- fixed-latency pipeline, then response FIFO ----
  logic [READ_LATENCY-2:0]         pipe_v_q;
  logic [READ_LATENCY-2:0][AW-1:0] pipe_a_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) pipe_v_q <= '0;
    else         pipe_v_q <= {pipe_v_q[READ_LATENCY-3:0], accept};
  always_ff @(posedge clk_i) pipe_a_q <= {pipe_a_q[READ_LATENCY-3:0], rd_add_i[AW+4:5]};

  logic [255:0]  fifo [FIFO_DEPTH];
  logic [PW-1:0] wp_q, rp_q;
  logic [CW-1:0] cnt_q;
  logic          push;
  assign push       = pipe_v_q[READ_LATENCY-2];
  logic [1:0]    gap_q;                              // random-timing test: cycles until the next word shows
  assign rd_valid_o = (cnt_q != 0) & (gap_q == 0);
  assign rd_data_o  = fifo[rp_q];
  assign pop        = rd_valid_o & rd_ready_i;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      wp_q <= '0; rp_q <= '0; cnt_q <= '0;
    end else begin
      if (push) wp_q <= wp_q + 1'b1;
      if (pop)  rp_q <= rp_q + 1'b1;
      cnt_q <= cnt_q + CW'(push) - CW'(pop);
    end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni)         gap_q <= '0;
    else if (pop)        gap_q <= (jit_on & jit[4]) ? jit[3:2] : 2'd0;
    else if (gap_q != 0) gap_q <= gap_q - 1'b1;
  logic [255:0] rword_q;                             // registered output of the memory
  always_ff @(posedge clk_i) rword_q <= array[pipe_a_q[READ_LATENCY-3]];
  always_ff @(posedge clk_i) if (push) fifo[wp_q] <= rword_q;

  // ---- programming port ----
  logic [15:0] prog_cnt_q;
  assign prog_done_o  = prog_req_i & (prog_cnt_q == 16'(PROG_CYCLES-1));
  // One write enable per byte of the 256-bit word, and no read in the cycle of a write: the form that FPGA tools map to
  // block RAM or UltraRAM. The address is stable for PROG_CYCLES (at least 2) cycles, so the registered word is ready in time.
  logic [255:0] pword_q;
  logic [31:0]  p_add, p_be;
  logic [63:0]  p_wdata;
  logic         p_we;
  assign p_add   = host_sel_i ? host_add_i   : prog_add_i;
  assign p_wdata = host_sel_i ? host_wdata_i : prog_wdata_i;
  assign p_we    = host_sel_i ? host_we_i    : prog_done_o & prog_we_i & ~lock_i;
  assign p_be    = 32'(host_sel_i ? 8'hFF : prog_be_i) << {p_add[4:3], 3'b0};
  always_ff @(posedge clk_i)
    if (p_we) begin
      for (int i = 0; i < 32; i++) if (p_be[i]) array[p_add[AW+4:5]][8*i +: 8] <= p_wdata[8*(i%8) +: 8];
    end else pword_q <= array[p_add[AW+4:5]];
  assign prog_rdata_o = pword_q[64*p_add[4:3] +: 64];
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni)                       prog_cnt_q <= '0;
    else if (prog_done_o | ~prog_req_i) prog_cnt_q <= '0;
    else                               prog_cnt_q <= prog_cnt_q + 1'b1;

  assign err_o = (prog_done_o & prog_we_i & lock_i) | (accept & (|rd_add_i[4:0]));

endmodule
