// tcdm.sv - banked, single-cycle activation memory shared by the accelerator and the CPU.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// 16 word-interleaved 32-bit banks (256 KiB by default), as in Siracusa's L1.
// The accelerator port is nine consecutive 32-bit words (288 bit) and has priority. The CPU gets
// a guaranteed slot after CPU_MAX_WAIT refused cycles, so it can never be starved. The same holds for the
// two 64-bit DMA ports, which come last (port 0 before port 1, unless port 1 has waited its limit).

module tcdm #(
  parameter int unsigned SIZE_BYTES   = 256*1024,
  parameter int unsigned CPU_MAX_WAIT = 8,
  parameter int unsigned DMA_MAX_WAIT = 8
) (
  input  logic             clk_i,
  input  logic             rst_ni,
  // accelerator: all nine words are granted together
  input  logic             acc_req_i,
  output logic             acc_gnt_o,
  input  logic [8:0][31:0] acc_add_i,
  input  logic             acc_wen_i,    // 1: read, 0: write
  input  logic [8:0][3:0]  acc_be_i,
  input  logic [8:0][31:0] acc_wdata_i,
  output logic             acc_valid_o,
  output logic [8:0][31:0] acc_rdata_o,
  // CPU: one aligned 64-bit word
  input  logic             cpu_req_i,
  output logic             cpu_gnt_o,
  input  logic [31:0]      cpu_add_i,
  input  logic             cpu_we_i,
  input  logic [7:0]       cpu_be_i,
  input  logic [63:0]      cpu_wdata_i,
  output logic [63:0]      cpu_rdata_o,  // valid the cycle after the grant
  // DMA: two ports, one aligned 64-bit word each
  input  logic [1:0]       dma_req_i,
  output logic [1:0]       dma_gnt_o,
  input  logic [1:0][31:0] dma_add_i,
  input  logic [1:0]       dma_we_i,
  input  logic [1:0][63:0] dma_wdata_i,
  output logic [1:0][63:0] dma_rdata_o   // valid the cycle after the grant
);

  localparam int unsigned NB   = 16;
  localparam int unsigned ROWS = SIZE_BYTES/4/NB;
  localparam int unsigned RW   = $clog2(ROWS);

  logic [NB-1:0]         b_req, b_acc, b_we;
  logic [NB-1:0][RW-1:0] b_row;
  logic [NB-1:0][3:0]    b_be;
  logic [NB-1:0][31:0]   b_wdata, b_rdata;

  // ---- arbitration ----
  logic [NB-1:0]      acc_banks, cpu_banks;
  logic [1:0][NB-1:0] dma_banks;
  logic [1:0]         dma_conflict, dma_force;
  logic [1:0][7:0]    dma_wait_q;
  logic          conflict, cpu_force;
  logic [7:0]    wait_q;
  always_comb begin
    acc_banks = '0;
    for (int i = 0; i < 9; i++) acc_banks[acc_add_i[i][5:2]] = 1'b1;
    dma_banks = '0;
    for (int d = 0; d < 2; d++) begin
      dma_banks[d][{dma_add_i[d][5:3], 1'b0}] = 1'b1;
      dma_banks[d][{dma_add_i[d][5:3], 1'b1}] = 1'b1;
    end
    cpu_banks = '0;
    cpu_banks[{cpu_add_i[5:3], 1'b0}] = 1'b1;
    cpu_banks[{cpu_add_i[5:3], 1'b1}] = 1'b1;
  end
  assign conflict  = acc_req_i & cpu_req_i & (|(acc_banks & cpu_banks));
  assign cpu_force = wait_q == 8'(CPU_MAX_WAIT);
  // Random-timing test (simulation only, tb/sim_jitter.sv): a quarter of the accelerator's and of each DMA port's
  // grants are refused. Off without +jitter=<seed>.
  logic       jit_on;
  logic [7:0] jit;
  logic [2:0] jit_ref;
`ifdef VERILATOR
  sim_jitter #(.SALT(2)) i_jitter (.clk_i, .on_o(jit_on), .rnd_o(jit));
`else
  assign jit_on = 1'b0;
  assign jit    = '0;
`endif
  assign jit_ref   = {3{jit_on}} & {jit[5:4] == 2'b00, jit[3:2] == 2'b00, jit[1:0] == 2'b00};
  assign acc_gnt_o = acc_req_i & ~(conflict &  cpu_force) & ~(|(dma_conflict & dma_force)) & ~jit_ref[0];
  for (genvar d = 0; d < 2; d++) begin : dma_arb
    assign dma_conflict[d] = acc_req_i & dma_req_i[d] & (|(acc_banks & dma_banks[d]));
    assign dma_force[d]    = dma_wait_q[d] == 8'(DMA_MAX_WAIT);
    always_ff @(posedge clk_i or negedge rst_ni)
      if (~rst_ni)                           dma_wait_q[d] <= '0;
      else if (~dma_req_i[d] | dma_gnt_o[d]) dma_wait_q[d] <= '0;
      else if (~dma_force[d])                dma_wait_q[d] <= dma_wait_q[d] + 1'b1;
  end
  // Port 0 comes before port 1, except when port 1 has waited its limit and port 0 has not: without that, port 0
  // and the CPU could keep port 1 from its banks for ever by taking turns (found by the proof at the end).
  logic dma_yield;
  assign dma_yield    = dma_req_i[1] & dma_force[1] & ~dma_force[0] & (dma_banks[0] == dma_banks[1]);
  assign dma_gnt_o[0] = dma_req_i[0] & ~(dma_conflict[0] & acc_gnt_o) & ~(cpu_gnt_o & (|(cpu_banks & dma_banks[0])))
                      & ~dma_yield & ~jit_ref[1];
  assign dma_gnt_o[1] = dma_req_i[1] & ~(dma_conflict[1] & acc_gnt_o) & ~(cpu_gnt_o & (|(cpu_banks & dma_banks[1])))
                      & ~(dma_gnt_o[0] & (dma_banks[0] == dma_banks[1])) & ~jit_ref[2];
  assign cpu_gnt_o = cpu_req_i & ~(conflict & ~cpu_force);
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni)                    wait_q <= '0;
    else if (cpu_req_i & ~cpu_gnt_o) wait_q <= wait_q + 1'b1;
    else                            wait_q <= '0;

  // ---- request routing ----
  always_comb begin
    b_req = '0; b_we = '0; b_row = '0; b_be = '0; b_wdata = '0;
    if (cpu_gnt_o)
      for (int i = 0; i < 2; i++) begin
        b_req  [{cpu_add_i[5:3], i[0]}] = 1'b1;
        b_we   [{cpu_add_i[5:3], i[0]}] = cpu_we_i;
        b_row  [{cpu_add_i[5:3], i[0]}] = cpu_add_i[6 +: RW];
        b_be   [{cpu_add_i[5:3], i[0]}] = cpu_be_i[4*i +: 4];
        b_wdata[{cpu_add_i[5:3], i[0]}] = cpu_wdata_i[32*i +: 32];
      end
    for (int d = 0; d < 2; d++) if (dma_gnt_o[d])
      for (int i = 0; i < 2; i++) begin
        b_req  [{dma_add_i[d][5:3], i[0]}] = 1'b1;
        b_we   [{dma_add_i[d][5:3], i[0]}] = dma_we_i[d];
        b_row  [{dma_add_i[d][5:3], i[0]}] = dma_add_i[d][6 +: RW];
        b_be   [{dma_add_i[d][5:3], i[0]}] = '1;
        b_wdata[{dma_add_i[d][5:3], i[0]}] = dma_wdata_i[d][32*i +: 32];
      end
    if (acc_gnt_o)
      for (int i = 0; i < 9; i++) begin
        b_req  [acc_add_i[i][5:2]] = 1'b1;
        b_we   [acc_add_i[i][5:2]] = ~acc_wen_i;
        b_row  [acc_add_i[i][5:2]] = acc_add_i[i][6 +: RW];
        b_be   [acc_add_i[i][5:2]] = acc_be_i[i];
        b_wdata[acc_add_i[i][5:2]] = acc_wdata_i[i];
      end
  end

`ifndef FORMAL   // the proofs are about who is granted, not about what is stored
  for (genvar b = 0; b < NB; b++) begin : bank
    (* ram_style = "block" *) logic [31:0] mem [ROWS];
    always_ff @(posedge clk_i)
      if (b_req[b]) begin
        if (b_we[b]) begin
          for (int k = 0; k < 4; k++) if (b_be[b][k]) mem[b_row[b]][8*k +: 8] <= b_wdata[b][8*k +: 8];
        end else b_rdata[b] <= mem[b_row[b]];
      end
  end

  // ---- responses, one cycle later ----
  logic [8:0][3:0] acc_bank_q;
  logic [2:0]      cpu_bank_q;
  logic [1:0][2:0] dma_bank_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) acc_valid_o <= 1'b0;
    else         acc_valid_o <= acc_gnt_o;
  always_ff @(posedge clk_i) begin
    if (acc_gnt_o) for (int i = 0; i < 9; i++) acc_bank_q[i] <= acc_add_i[i][5:2];
    if (cpu_gnt_o) cpu_bank_q <= cpu_add_i[5:3];
    for (int d = 0; d < 2; d++) if (dma_gnt_o[d]) dma_bank_q[d] <= dma_add_i[d][5:3];
  end
  always_comb for (int i = 0; i < 9; i++) acc_rdata_o[i] = b_rdata[acc_bank_q[i]];
  always_comb for (int d = 0; d < 2; d++) dma_rdata_o[d] = {b_rdata[{dma_bank_q[d], 1'b1}], b_rdata[{dma_bank_q[d], 1'b0}]};
  assign cpu_rdata_o = {b_rdata[{cpu_bank_q, 1'b1}], b_rdata[{cpu_bank_q, 1'b0}]};
`endif


`ifdef FORMAL
  // ---- proofs (formal/tcdm.sby, make prove): hold for every sequence of requests, not only the simulated ones ----
  // What is assumed about the outside:
  // - the CPU port does not ask again in the cycle after a grant (an AHB transfer takes at least two cycles);
  // - a DMA port that was granted a word does not ask for the same pair of banks in the next cycle (both DMAs move
  //   on by at least one word);
  // - a DMA port that was refused asks again for the same word.
  // tb/checks.sv checks all three in every simulation.
  // the longest wait of the accelerator port and of the two DMA ports; one less and the proof fails
  localparam int unsigned F_ACC = 4, F_DMA0 = DMA_MAX_WAIT + 1, F_DMA1 = DMA_MAX_WAIT + 3;
  logic        f_cpu_gnt_q;
  logic [1:0]      f_dma_gnt_q;
  logic [1:0][2:0] f_dma_pair_q;
  logic [1:0]       f_dma_open_q;               // asked and not granted in the cycle before
  logic [1:0][31:0] f_dma_add_q;
  logic [15:0] f_used, f_twice;
  logic [7:0]  f_acc_wait, f_dma_wait [2];
  always_comb begin
    f_used = '0; f_twice = '0;
    if (acc_gnt_o) f_used = acc_banks;
    if (cpu_gnt_o) begin f_twice |= f_used & cpu_banks; f_used |= cpu_banks; end
    for (int d = 0; d < 2; d++) if (dma_gnt_o[d]) begin f_twice |= f_used & dma_banks[d]; f_used |= dma_banks[d]; end
  end
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      f_cpu_gnt_q <= 1'b0; f_dma_gnt_q <= '0; f_dma_pair_q <= '0; f_dma_open_q <= '0; f_dma_add_q <= '0; f_acc_wait <= '0; f_dma_wait[0] <= '0; f_dma_wait[1] <= '0;
    end else begin
      f_cpu_gnt_q <= cpu_gnt_o;
      f_dma_gnt_q <= dma_gnt_o;
      f_dma_open_q <= dma_req_i & ~dma_gnt_o; f_dma_add_q <= dma_add_i;
      for (int d = 0; d < 2; d++) f_dma_pair_q[d] <= dma_add_i[d][5:3];
      f_acc_wait  <= acc_req_i & ~acc_gnt_o ? f_acc_wait + 1'b1 : '0;
      for (int d = 0; d < 2; d++) f_dma_wait[d] <= dma_req_i[d] & ~dma_gnt_o[d] ? f_dma_wait[d] + 1'b1 : '0;
    end
  logic f_first = 1'b1;                        // the first cycle is a reset
  always_ff @(posedge clk_i) f_first <= 1'b0;
  always_comb if (f_first) assume (~rst_ni);
  always @(posedge clk_i) if (rst_ni) begin
    assume (~(f_cpu_gnt_q & cpu_req_i));
    for (int d = 0; d < 2; d++) assume (~(f_dma_gnt_q[d] & dma_req_i[d] & (dma_add_i[d][5:3] == f_dma_pair_q[d])));
    for (int d = 0; d < 2; d++) assume (~f_dma_open_q[d] | (dma_req_i[d] & (dma_add_i[d] == f_dma_add_q[d])));
    // 1. a bank serves one port per cycle
    assert (f_twice == '0);
    // 2. a grant needs a request
    assert ((~acc_gnt_o | acc_req_i) & (~cpu_gnt_o | cpu_req_i) & ((dma_gnt_o & ~dma_req_i) == '0));
    // 3. the CPU's promise: granted at the latest after CPU_MAX_WAIT refused cycles
    assert (wait_q <= 8'(CPU_MAX_WAIT));
    assert (~(cpu_req_i & cpu_force) | cpu_gnt_o);
    // 4. nobody starves: the longest any port can be refused
    assert (dma_wait_q[0] <= 8'(DMA_MAX_WAIT) & dma_wait_q[1] <= 8'(DMA_MAX_WAIT));
    assert (f_acc_wait <= 8'(F_ACC));
    assert (f_dma_wait[0] <= 8'(F_DMA0));
    assert (f_dma_wait[1] <= 8'(F_DMA1));
    // each port can be granted, and the forced slots can occur
    cover (acc_gnt_o & cpu_gnt_o & dma_gnt_o[0] & dma_gnt_o[1]);
    cover (cpu_req_i & cpu_force & conflict);
    cover (dma_force[0] & dma_conflict[0]);
  end
`endif

endmodule
