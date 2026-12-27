// sim_jitter.sv - a stream of random bits for the random-timing test (make check JITTER=<seed>).
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Simulation only. The memories use it to refuse grants and to delay answers at random, which moves every memory
// access against everything else that goes on. A design that is correct must compute the same bytes under any
// such timing; only the cycle counts may change. Without +jitter=<seed> (or with seed 0) on_o stays low and the
// timing is the normal one. The idea is taken from the Cache-22 project (random memory latency in every regression).

module sim_jitter #(
  parameter int unsigned SALT = 0            // makes the streams of several instances differ
) (
  input  logic       clk_i,
  output logic       on_o,
  output logic [7:0] rnd_o
);
  int unsigned seed;
  logic [31:0] s, n;
  initial begin
    if (!$value$plusargs("jitter=%d", seed)) seed = 0;
    on_o = seed != 0;
    s    = (seed + SALT) * 32'h9E3779B9 + 32'd1;
    if (s == 0) s = 32'd1;
  end
  always_comb begin                          // xorshift32
    n = s ^ (s << 13);
    n = n ^ (n >> 17);
    n = n ^ (n << 5);
  end
  always @(posedge clk_i) s <= n;
  assign rnd_o = s[15:8];
endmodule
