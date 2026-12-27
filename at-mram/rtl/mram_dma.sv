// mram_dma.sv - copies weights from the MRAM into the activation SRAM, 32 bytes per cycle at best.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Exists to compare at-MRAM compute with the usual scheme, where MRAM is only storage and weights are
// copied into SRAM first. Addresses and length are multiples of 32 bytes.

module mram_dma (
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic         start_i,      // ignored while busy
  input  logic [31:0]  src_i,        // byte offset in the MRAM
  input  logic [31:0]  dst_i,        // byte offset in the SRAM
  input  logic [31:0]  len_i,        // bytes
  output logic         busy_o,
  // MRAM read port
  output logic         rd_req_o,
  input  logic         rd_gnt_i,
  output logic [31:0]  rd_add_o,
  input  logic         rd_valid_i,
  // SRAM write port; the data goes straight from the MRAM port to the SRAM
  output logic         wr_req_o,
  input  logic         wr_gnt_i,
  output logic [31:0]  wr_add_o
);
  logic [31:0] src_q, dst_q;
  logic [26:0] to_read_q, to_write_q;    // 32-byte words
  assign busy_o   = to_write_q != 0;
  assign rd_req_o = to_read_q != 0;
  assign rd_add_o = src_q;
  assign wr_req_o = rd_valid_i & busy_o;
  assign wr_add_o = dst_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      src_q <= '0; dst_q <= '0; to_read_q <= '0; to_write_q <= '0;
    end else if (start_i & ~busy_o) begin
      src_q <= src_i; dst_q <= dst_i; to_read_q <= len_i[31:5]; to_write_q <= len_i[31:5];
    end else begin
      if (rd_req_o & rd_gnt_i) begin src_q <= src_q + 32; to_read_q  <= to_read_q  - 1'b1; end
      if (wr_req_o & wr_gnt_i) begin dst_q <= dst_q + 32; to_write_q <= to_write_q - 1'b1; end
    end
endmodule
