// l2_dma.sv - second-level SRAM and a queued DMA, 8 bytes per cycle, as in Siracusa's cluster.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// The Siracusa paper gives its cluster DMA a sustained 23 Gbit/s at 360 MHz, i.e. 8 bytes per cycle.
// One transfer moves `rows` rows of `row_bytes`. Rows are `stride` bytes apart on the far side (MRAM or
// L2) and packed on the activation SRAM (L1) side, or with a gap after every 8-byte word. Everything is a multiple of 8 bytes; MRAM
// transfers are one row, 32-byte aligned. Transfers of a channel run strictly in the order in which they were queued.
// There are two channels with a queue each. Using only channel 0 gives a DMA that moves data in one direction at a
// time. Sending the L1 to L2 transfers to channel 1 lets data go in and out at the same time, 8 bytes per cycle each,
// as a bus with separate read and write channels (AXI) allows. The L2 serves both without conflicts.
// The L2 content is loaded and checked by the test bench, or through the host port while the CPU is in reset.

module l2_dma #(
  parameter int unsigned L2_BYTES = 2*1024*1024
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              push_i,
  input  logic              channel_i,    // which channel gets the transfer; MRAM transfers only on channel 0
  input  logic [1:0]        kind_i,
  input  logic [31:0]       far_i, l1_i, row_bytes_i, rows_i, stride_i,
  input  logic [15:0]       gap_i,        // bytes left out after every 8-byte word in L1
  output logic [1:0][31:0]  completed_o,
  output logic              err_o,
  output logic              m_req_o,
  input  logic              m_gnt_i,
  output logic [31:0]       m_add_o,
  input  logic              m_valid_i,
  input  logic [255:0]      m_data_i,
  output logic              m_ready_o,
  output logic [1:0]        l1_req_o,
  input  logic [1:0]        l1_gnt_i,
  output logic [1:0]        l1_we_o,
  output logic [1:0][31:0]  l1_add_o,
  output logic [1:0][63:0]  l1_wdata_o,
  input  logic [1:0][63:0]  l1_rdata_i,
  // loading and checking from outside while the CPU is in reset: takes over the port of channel 0
  input  logic              host_sel_i,
  input  logic              host_we_i,
  input  logic [31:0]       host_add_i,    // byte offset, 8-byte aligned
  input  logic [63:0]       host_wdata_i,
  output logic [63:0]       host_rdata_o   // one cycle later
);
  localparam int unsigned LW = $clog2(L2_BYTES/8);
  (* ram_style = "block" *) logic [63:0] l2 [L2_BYTES/8];   // block RAM in an FPGA: two ports that read and write

  logic [1:0]         re, we, err, m_req, m_ready;
  logic [1:0][LW-1:0] add;
  logic [1:0][63:0]   wdata, rdata_q;
  logic [1:0][31:0]   m_add;
  // The second channel has no MRAM port. A copy from the MRAM pushed there is reported and not taken; taken, it
  // would wait for the MRAM for ever and block the channel (found by line coverage: no test had raised this error).
  logic bad_push;
  assign bad_push  = push_i & channel_i & (kind_i == 0);
  assign err_o     = (|err) | bad_push;
  assign m_req_o   = m_req[0];
  assign m_add_o   = m_add[0];
  assign m_ready_o = m_ready[0];

  for (genvar c = 0; c < 2; c++) begin : channel
    l2_dma_channel #(.L2_BYTES(L2_BYTES)) i_channel (
      .clk_i, .rst_ni, .push_i(push_i & (channel_i == c[0]) & ~bad_push), .kind_i, .far_i, .l1_i, .row_bytes_i, .rows_i, .stride_i, .gap_i,
      .completed_o(completed_o[c]), .busy_o(), .err_o(err[c]),
      .l2_re_o(re[c]), .l2_we_o(we[c]), .l2_add_o(add[c]), .l2_wdata_o(wdata[c]), .l2_rdata_i(rdata_q[c]),
      .m_req_o(m_req[c]), .m_gnt_i(m_gnt_i & (c == 0)), .m_add_o(m_add[c]), .m_valid_i(m_valid_i & (c == 0)),
      .m_data_i, .m_ready_o(m_ready[c]),
      .l1_req_o(l1_req_o[c]), .l1_gnt_i(l1_gnt_i[c]), .l1_we_o(l1_we_o[c]), .l1_add_o(l1_add_o[c]),
      .l1_wdata_o(l1_wdata_o[c]), .l1_rdata_i(l1_rdata_i[c])
    );
  end
  assign host_rdata_o = rdata_q[0];

  // One process per port: the form that FPGA tools recognise as a memory with two independent ports.
  // A channel never reads and writes in the same cycle.
  for (genvar c = 0; c < 2; c++) begin : port
    wire          sel  = host_sel_i & (c == 0);
    wire          p_we = sel ? host_we_i : we[c];
    wire          p_re = sel | re[c];
    wire [LW-1:0] p_add   = sel ? host_add_i[LW+2:3] : add[c];
    wire [63:0]   p_wdata = sel ? host_wdata_i : wdata[c];
    always @(posedge clk_i)
      if (p_we)      l2[p_add] <= p_wdata;
      else if (p_re) rdata_q[c] <= l2[p_add];
  end
endmodule

module l2_dma_channel #(
  parameter int unsigned L2_BYTES = 2*1024*1024,
  parameter int unsigned QUEUE    = 16
) (
  input  logic         clk_i,
  input  logic         rst_ni,
  // queue
  input  logic         push_i,           // software never has more than QUEUE transfers waiting
  input  logic [1:0]   kind_i,           // 0: MRAM to L1, 1: L2 to L1, 2: L1 to L2
  input  logic [31:0]  far_i, l1_i, row_bytes_i, rows_i, stride_i,
  input  logic [15:0]  gap_i,
  output logic [31:0]  completed_o,      // transfers finished since reset
  output logic         busy_o,
  output logic         err_o,            // pulses if a transfer is pushed into a full queue
  // L2 port, 64 bit, always granted; read data comes one cycle later
  output logic                          l2_re_o, l2_we_o,
  output logic [$clog2(L2_BYTES/8)-1:0] l2_add_o,
  output logic [63:0]                   l2_wdata_o,
  input  logic [63:0]                   l2_rdata_i,
  // MRAM read port
  output logic         m_req_o,
  input  logic         m_gnt_i,
  output logic [31:0]  m_add_o,
  input  logic         m_valid_i,
  input  logic [255:0] m_data_i,
  output logic         m_ready_o,
  // L1 port, 64 bit; read data comes one cycle after the grant
  output logic         l1_req_o,
  input  logic         l1_gnt_i,
  output logic         l1_we_o,
  output logic [31:0]  l1_add_o,
  output logic [63:0]  l1_wdata_o,
  input  logic [63:0]  l1_rdata_i
);
  localparam int unsigned QW = $clog2(QUEUE);
  localparam int unsigned LW = $clog2(L2_BYTES/8);
  localparam int unsigned FD = 8;                      // data FIFO, 64-bit words

  typedef struct packed {
    logic [1:0]  kind;
    logic [31:0] far, l1;
    logic [28:0] row_beats;
    logic [31:0] rows, stride;
    logic [15:0] gap;
  } xfer_t;

  // ---- queue ----
  xfer_t [QUEUE-1:0] q;
  xfer_t             cur;
  logic [QW-1:0]     qw_q, qr_q;
  logic [QW:0]       qn_q;
  logic              active_q, last_write, pop;
  assign cur    = q[qr_q];
  assign pop    = last_write;
  assign busy_o = qn_q != 0;
  logic q_take;                                          // a push into a full queue is reported and not taken
  assign err_o  = push_i & (qn_q == (QW+1)'(QUEUE));
  assign q_take = push_i & ~err_o;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      qw_q <= '0; qr_q <= '0; qn_q <= '0; completed_o <= '0;
    end else begin
      if (q_take) qw_q <= qw_q + 1'b1;
      if (pop) begin qr_q <= qr_q + 1'b1; completed_o <= completed_o + 1; end
      qn_q <= qn_q + (QW+1)'(q_take) - (QW+1)'(pop);
    end
  always_ff @(posedge clk_i)
    if (q_take) q[qw_q] <= '{kind: kind_i, far: far_i, l1: l1_i, row_beats: row_bytes_i[31:3], rows: rows_i, stride: stride_i,
                              gap: gap_i};

  // ---- position of the far side and of the L1 side ----
  logic [31:0] far_row_q, rows_q, far_add, l1_q;
  logic [28:0] beat_q;
  logic        far_step, l1_step, far_done_q, far_last;
  logic [60:0] left_q;                                 // beats still to be written at the destination
  logic        dst_step, load;
  assign load       = ~active_q & (qn_q != 0);
  assign far_add    = far_row_q + {beat_q, 3'b0};
  assign far_last   = (beat_q == cur.row_beats - 1) & (rows_q == 1);
  assign last_write = active_q & dst_step & (left_q == 1);

  // ---- data FIFO with credits for reads in flight ----
  logic [63:0] fifo [FD];
  logic [2:0]  fw_q, fr_q;
  logic [3:0]  fn_q;                                   // words stored or on their way
  logic        fpush, fpop, take, rd_q;
  logic [3:0]  have_q;                                 // words stored
  logic [63:0] fin;
  assign take = active_q & (fn_q != 4'(FD));           // room for one more read

  // ---- MRAM words, four beats each ----
  logic [1:0]  mbeat_q;
  logic [28:0] mreq_q;                                 // 32-byte words still to request
  assign m_req_o   = active_q & (cur.kind == 0) & (mreq_q != 0);
  assign m_add_o   = cur.far + {(cur.row_beats[28:2] - mreq_q[26:0]), 5'b0};
  wire   mram_beat = active_q & (cur.kind == 0) & m_valid_i & take;
  assign m_ready_o = mram_beat & (mbeat_q == 2'd3);

  // ---- source side ----
  logic [31:0] srcl1_q;
  logic [60:0] srcleft_q;
  wire   l2_read  = take & (cur.kind == 1) & ~far_done_q;
  wire   l1_read  = take & (cur.kind == 2) & (srcleft_q != 0);
  wire   l2_write = active_q & (cur.kind == 2) & (have_q != 0);
  wire   l1_write = active_q & (cur.kind != 2) & (have_q != 0);
  assign l1_req_o   = l1_read | l1_write;
  assign l1_we_o    = l1_write;
  assign l1_add_o   = l1_write ? l1_q : srcl1_q;
  assign l1_wdata_o = fifo[fr_q];
  assign dst_step   = l2_write | (l1_write & l1_gnt_i);
  assign far_step   = l2_read | l2_write;
  assign l1_step    = l1_write & l1_gnt_i;
  assign fpop       = dst_step;
  wire   issue      = l2_read | (l1_read & l1_gnt_i) | mram_beat;

  assign l2_re_o    = l2_read;
  assign l2_we_o    = l2_write;
  assign l2_add_o   = far_add[LW+2:3];
  assign l2_wdata_o = fifo[fr_q];
  assign fpush = rd_q | mram_beat;
  assign fin   = mram_beat ? m_data_i[64*mbeat_q +: 64] : (cur.kind == 1) ? l2_rdata_i : l1_rdata_i;
  always_ff @(posedge clk_i) if (fpush) fifo[fw_q] <= fin;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      active_q <= 1'b0; rd_q <= 1'b0; fw_q <= '0; fr_q <= '0; fn_q <= '0; have_q <= '0; mbeat_q <= '0;
      far_row_q <= '0; rows_q <= '0; beat_q <= '0; far_done_q <= 1'b0; l1_q <= '0; srcl1_q <= '0;
      left_q <= '0; srcleft_q <= '0; mreq_q <= '0;
    end else begin
      rd_q   <= l2_read | (l1_read & l1_gnt_i);
      if (fpush) fw_q <= fw_q + 1'b1;
      if (fpop)  fr_q <= fr_q + 1'b1;
      fn_q   <= fn_q + 4'(issue) - 4'(fpop);
      have_q <= have_q + 4'(fpush) - 4'(fpop);
      if (mram_beat) mbeat_q <= mbeat_q + 1'b1;
      if (m_req_o & m_gnt_i) mreq_q <= mreq_q - 1'b1;
      if (far_step) begin
        if (far_last) far_done_q <= 1'b1;
        if (beat_q == cur.row_beats - 1) begin
          beat_q <= '0; rows_q <= rows_q - 1; far_row_q <= far_row_q + cur.stride;
        end else beat_q <= beat_q + 1'b1;
      end
      if (l1_step) l1_q <= l1_q + 8 + 32'(cur.gap);
      if (l1_read & l1_gnt_i) begin srcl1_q <= srcl1_q + 8 + 32'(cur.gap); srcleft_q <= srcleft_q - 1'b1; end
      if (dst_step) left_q <= left_q - 1'b1;
      if (last_write) active_q <= 1'b0;
      if (load) begin
        active_q <= 1'b1; far_done_q <= 1'b0; beat_q <= '0;
        far_row_q <= cur.far; rows_q <= cur.rows; l1_q <= cur.l1; srcl1_q <= cur.l1;
        left_q <= cur.row_beats * cur.rows; srcleft_q <= cur.row_beats * cur.rows;
        mreq_q <= {2'b0, cur.row_beats[28:2]};
      end
    end
endmodule
