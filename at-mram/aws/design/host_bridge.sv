// host_bridge.sv - AXI4-Lite subordinate in Amazon's clock domain, simple request port in the design's clock domain.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// One access at a time. The request is held in registers while a toggle crosses to the other domain; the answer comes
// back the same way. The clocks may have any relation. cl_timing_user.xdc limits the delay of the held registers.
// 32-bit accesses only, byte strobes are ignored.

module host_bridge (
  input  logic        clk_i,       // Amazon's clock
  input  logic        rst_ni,
  input  logic        awvalid_i,
  output logic        awready_o,
  input  logic [31:0] awaddr_i,
  input  logic        wvalid_i,
  output logic        wready_o,
  input  logic [31:0] wdata_i,
  output logic        bvalid_o,
  input  logic        bready_i,
  input  logic        arvalid_i,
  output logic        arready_o,
  input  logic [31:0] araddr_i,
  output logic        rvalid_o,
  input  logic        rready_i,
  output logic [31:0] rdata_o,

  input  logic        core_clk_i,
  input  logic        core_rst_ni,
  output logic        req_o,       // one cycle; the fields below stay valid until the answer
  output logic        we_o,
  output logic [31:0] add_o,
  output logic [31:0] wdata_o,
  input  logic        ack_i,       // one cycle, for writes as well
  input  logic [31:0] rdata_i
);
  typedef enum logic [2:0] {IDLE, SEND, WAIT, BRESP, RRESP} state_e;
  state_e      state_q;
  logic        aw_q, w_q;                               // write address, write data received
  logic        we_q, req_tgl_q, ack_tgl_q;
  logic [31:0] add_q, wdata_q, core_rdata_q;

  // ---- toggles into the other domain ----
  (* ASYNC_REG = "TRUE" *) logic [2:0] ack_sync_q;
  (* ASYNC_REG = "TRUE" *) logic [2:0] req_sync_q;
  wire ack = ack_sync_q[2] == req_tgl_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) ack_sync_q <= '0;
    else         ack_sync_q <= {ack_sync_q[1:0], ack_tgl_q};
  always_ff @(posedge core_clk_i or negedge core_rst_ni)
    if (~core_rst_ni) req_sync_q <= '0;
    else              req_sync_q <= {req_sync_q[1:0], req_tgl_q};

  // ---- Amazon's side; a write that has begun goes before a read ----
  assign awready_o = (state_q == IDLE) & ~aw_q;
  assign wready_o  = (state_q == IDLE) & ~w_q;
  assign arready_o = (state_q == IDLE) & ~aw_q & ~w_q & ~awvalid_i & ~wvalid_i;
  assign bvalid_o  = state_q == BRESP;
  assign rvalid_o  = state_q == RRESP;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      state_q <= IDLE; aw_q <= 1'b0; w_q <= 1'b0; req_tgl_q <= 1'b0; we_q <= 1'b0; add_q <= '0; wdata_q <= '0; rdata_o <= '0;
    end else case (state_q)
      IDLE: begin
        if (awvalid_i & awready_o) begin aw_q <= 1'b1; add_q <= awaddr_i; end
        if (wvalid_i & wready_o)   begin w_q <= 1'b1; wdata_q <= wdata_i; end
        if ((aw_q | awvalid_i) & (w_q | wvalid_i)) begin we_q <= 1'b1; state_q <= SEND; end
        if (arvalid_i & arready_o) begin add_q <= araddr_i; we_q <= 1'b0; state_q <= SEND; end
      end
      SEND: begin aw_q <= 1'b0; w_q <= 1'b0; req_tgl_q <= ~req_tgl_q; state_q <= WAIT; end
      WAIT: if (ack) begin
        rdata_o <= core_rdata_q;
        state_q <= we_q ? BRESP : RRESP;
      end
      BRESP: if (bready_i) state_q <= IDLE;
      RRESP: if (rready_i) state_q <= IDLE;
      default: state_q <= IDLE;
    endcase

  // ---- the design's side ----
  assign req_o   = req_sync_q[2] ^ req_sync_q[1];
  assign we_o    = we_q;
  assign add_o   = add_q;
  assign wdata_o = wdata_q;
  always_ff @(posedge core_clk_i or negedge core_rst_ni)
    if (~core_rst_ni) begin
      ack_tgl_q <= 1'b0; core_rdata_q <= '0;
    end else if (ack_i) begin
      ack_tgl_q <= ~ack_tgl_q; core_rdata_q <= rdata_i;
    end
endmodule
