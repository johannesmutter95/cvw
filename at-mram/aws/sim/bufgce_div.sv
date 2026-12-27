// Simulation model of AMD's clock divider, only what cl_at_mram.sv uses.
module BUFGCE_DIV #(parameter int BUFGCE_DIVIDE = 1) (input logic I, CE, CLR, output logic O);
  int n = 0;
  initial O = 0;
  always @(posedge I)
    if (CE & ~CLR) begin
      O <= n < BUFGCE_DIVIDE / 2;
      n <= (n == BUFGCE_DIVIDE - 1) ? 0 : n + 1;
    end
endmodule
