// weight_port_adapter.sv - lets N-EUREKA's 288-bit weight fetches run over a 256-bit MRAM port.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// 1x1 layers use 256-bit weight words: every request is one MRAM read.
// 3x3 layers use 288-bit words (9 kernel positions x 32 channels x 1 bit), stored back to back.
// Each of them straddles two MRAM words. The last MRAM word is kept, so a consecutive run of
// eight 288-bit words costs nine MRAM reads and the port stays 256 bits wide.
//
// Below the adapter sits mram_read_ahead (second module in this file). N-EUREKA asks for the weights of one
// group of channels, computes, and only then asks for the next group, so the multipliers wait one MRAM latency
// per group. The weights lie in the MRAM in the order they are read, so the next words are read before they
// are asked for.

module weight_port_adapter #(
  parameter int unsigned DEPTH = 16          // maximum outstanding requests
) (
  input  logic [4:0]   ahead_i,              // MRAM words to read ahead, 0 to DEPTH; 0 switches it off
  input  logic         hold_i,               // somebody else wants the MRAM port: give up what was read ahead
  output logic [4:0]   drop_o,               // MRAM words given up in this cycle: read ahead and not used
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic         flush_i,              // forget the kept word (weights may have been rewritten)
  input  logic         wide_i,               // 1: 288-bit words; stable while requests are outstanding
  // accelerator side
  input  logic         req_i,
  output logic         gnt_o,
  input  logic [31:0]  add_i,                // byte address, 4-byte aligned
  output logic         valid_o,
  output logic [287:0] data_o,
  input  logic         ready_i,
  // MRAM side
  output logic         m_req_o,
  input  logic         m_gnt_i,
  output logic [31:0]  m_add_o,
  input  logic         m_valid_i,
  input  logic [255:0] m_data_i,
  output logic         m_ready_o
);

  // MRAM side of the adapter proper; the read-ahead stage sits between it and the MRAM
  logic         a_req, a_gnt, a_valid, a_ready;
  logic [31:0]  a_add;
  logic [255:0] a_data;
  mram_read_ahead #(.DEPTH(DEPTH)) i_read_ahead (
    .clk_i, .rst_ni, .flush_i, .hold_i, .ahead_i, .drop_o,
    .req_i(a_req), .gnt_o(a_gnt), .add_i(a_add), .valid_o(a_valid), .data_o(a_data), .ready_i(a_ready),
    .m_req_o, .m_gnt_i, .m_add_o, .m_valid_i, .m_data_i, .m_ready_o
  );

  localparam int unsigned PW = $clog2(DEPTH);
  typedef struct packed {
    logic       wide;
    logic       reuse;    // first word is the one already kept
    logic [2:0] offs;     // position of the first byte inside the first word, in 32-bit units
  } meta_t;

  // ---------------- requests ----------------
  logic        second_q, last_valid_q, reuse, issue_first, full, push, pop;
  logic [26:0] last_q, word;
  assign word        = add_i[31:5];
  assign reuse       = last_valid_q & (last_q == word) & ~second_q;
  assign issue_first = ~wide_i | (~second_q & ~reuse);
  assign a_req     = req_i & ~full;
  // narrow requests pass the full address on, so that the MRAM can flag a misaligned one
  assign a_add     = ~wide_i ? add_i : issue_first ? {word, 5'b0} : {word + 27'd1, 5'b0};
  assign gnt_o       = a_gnt & a_req & (~wide_i | ~issue_first);
  assign push        = gnt_o;

  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      second_q <= 1'b0; last_valid_q <= 1'b0; last_q <= '0;
    end else begin
      if (a_req & a_gnt) begin
        second_q     <= wide_i & issue_first;
        last_q       <= a_add[31:5];
        last_valid_q <= 1'b1;
      end
      if (flush_i) begin second_q <= 1'b0; last_valid_q <= 1'b0; end
    end

  // ---------------- request descriptors, in order ----------------
  meta_t [DEPTH-1:0] meta_q;
  meta_t             head;
  logic [PW-1:0]     wp_q, rp_q;
  logic [PW:0]       cnt_q;
  assign full = cnt_q == (PW+1)'(DEPTH);
  assign head = meta_q[rp_q];
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      wp_q <= '0; rp_q <= '0; cnt_q <= '0;
    end else begin
      if (push) wp_q <= wp_q + 1'b1;
      if (pop)  rp_q <= rp_q + 1'b1;
      cnt_q <= cnt_q + (PW+1)'(push) - (PW+1)'(pop);
      // a job that is given up leaves requests behind whose answers the read-ahead stage throws away
      if (flush_i) begin wp_q <= '0; rp_q <= '0; cnt_q <= '0; end
    end
  always_ff @(posedge clk_i)
    if (push) meta_q[wp_q] <= '{wide: wide_i, reuse: ~second_q, offs: add_i[4:2]};

  // ---------------- responses ----------------
  // A first word may arrive before its descriptor is pushed; it then waits in the MRAM's FIFO.
  logic         have_first_q, first, some;
  logic [255:0] keep_q;
  logic [511:0] pair;
  assign some      = cnt_q != 0;
  assign first     = head.wide & ~head.reuse & ~have_first_q;   // this word only fills the keep register
  assign valid_o   = some & a_valid & ~first;
  assign a_ready = some & (first | ready_i);
  assign pop       = valid_o & ready_i;
  assign pair      = {a_data, keep_q} >> {head.offs, 5'b0};
  assign data_o    = head.wide ? pair[287:0] : {32'b0, a_data};
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni)                have_first_q <= 1'b0;
    else if (flush_i)           have_first_q <= 1'b0;
    else if (a_valid & a_ready) have_first_q <= first;
  always_ff @(posedge clk_i)
    if (a_valid & a_ready) keep_q <= a_data;

endmodule


// mram_read_ahead - reads the MRAM words that will be asked for next, before they are asked for.
//
// Which word comes next: N-EUREKA reads the weights of one group of output channels front to back, once per image
// patch, and then moves on to the next group. So the address normally goes up by one word, and at the end of a run
// it jumps back to the start of the run. The stage learns the run from the first jump it sees (start_q, end_q) and
// from then on jumps back by itself. When the accelerator moves on instead, the guess is wrong once and the window
// moves up by its own length.
//
// Reads go to the MRAM in a fixed order and come back in the same order. Each one is in one of three states:
// asked for by the adapter ("claimed"), read ahead and still waiting to be asked for, or read ahead and given up
// ("dropped"). A request for exactly the oldest waiting word is granted at once without a new MRAM read. A request
// for any other address drops everything that waits and is read as usual, so a wrong guess costs no time, only the
// MRAM reads that are thrown away. Reading ahead stops while flush_i or hold_i is high and resumes after the next
// request. The data itself stays in the MRAM's response FIFO; this stage only keeps the bookkeeping.
module mram_read_ahead #(
  parameter int unsigned DEPTH = 16          // maximum outstanding reads; not more than the MRAM's FIFO depth
) (
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic         flush_i,
  input  logic         hold_i,
  input  logic [4:0]   ahead_i,
  output logic [4:0]   drop_o,
  // adapter side
  input  logic         req_i,
  output logic         gnt_o,
  input  logic [31:0]  add_i,
  output logic         valid_o,
  output logic [255:0] data_o,
  input  logic         ready_i,
  // MRAM side
  output logic         m_req_o,
  input  logic         m_gnt_i,
  output logic [31:0]  m_add_o,
  input  logic         m_valid_i,
  input  logic [255:0] m_data_i,
  output logic         m_ready_o
);

  localparam int unsigned PW = $clog2(DEPTH);
  // issue, claim and response pointers; reads rp..cp-1 are claimed (or dropped), cp..ip-1 wait to be asked for
  logic [PW:0]      ip_q, cp_q, rp_q, waiting, outstanding;
  logic [DEPTH-1:0] drop_q;
  logic             armed_q;                 // the registers below follow a request made since the last stop
  logic [31:0]      next_q;                  // address to read ahead next
  logic [31:0]      wait_q;                  // address of the oldest waiting read
  logic [31:0]      seq_q;                   // address after the last word the adapter asked for
  logic             jump_q, jump_d;          // start and end describe a run
  logic [31:0]      start_q, end_q, start_d, end_d;
  logic             stop, hit, kill, real_req, spec_req, issue, room;

  function automatic logic [31:0] succ(input logic [31:0] a, input logic j, input logic [31:0] s, input logic [31:0] e);
    return (j && a + 32'd32 == e) ? s : a + 32'd32;
  endfunction

  assign waiting     = ip_q - cp_q;
  assign outstanding = ip_q - rp_q;
  assign room        = outstanding < (PW+1)'(DEPTH);
  assign stop        = flush_i | hold_i;
  assign hit         = req_i & ~stop & (waiting != 0) & (add_i == wait_q);
  assign kill        = (waiting != 0) & (stop | (req_i & ~hit));
  assign real_req    = req_i & ~hit & room;
  assign spec_req    = armed_q & ~stop & (~req_i | hit) & room & (waiting - (PW+1)'(hit) < (PW+1)'(ahead_i));
  assign m_req_o     = real_req | spec_req;
  assign m_add_o     = real_req ? add_i : next_q;
  assign issue       = m_req_o & m_gnt_i;
  assign gnt_o       = hit | (real_req & m_gnt_i);
  assign drop_o      = kill ? 5'(waiting) : 5'd0;

  // what a request that had to be read from the MRAM says about the run
  always_comb begin
    jump_d = jump_q; start_d = start_q; end_d = end_q;
    if (issue & real_req) begin
      if (~armed_q) begin                               // first request of a job
        jump_d = 1'b0; start_d = add_i;
      end else if (add_i != seq_q) begin                // the accelerator jumped: the run is start_d up to end_d
        jump_d = 1'b1; start_d = add_i; end_d = seq_q;
      end else if (jump_q & (seq_q == end_q)) begin     // it went on where a jump back was expected: next run
        start_d = add_i; end_d = add_i + (end_q - start_q);
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      ip_q <= '0; cp_q <= '0; armed_q <= 1'b0; next_q <= '0; wait_q <= '0; seq_q <= '0; drop_q <= '0;
      jump_q <= 1'b0; start_q <= '0; end_q <= '0;
    end else begin
      jump_q <= jump_d; start_q <= start_d; end_q <= end_d;
      if (gnt_o) seq_q <= add_i + 32'd32;
      if (hit) begin
        cp_q   <= cp_q + 1'b1;
        wait_q <= succ(wait_q, jump_q, start_q, end_q);
      end
      if (kill) begin
        cp_q <= ip_q;
        for (int unsigned i = 0; i < DEPTH; i++)
          if (PW'(i - 32'(cp_q[PW-1:0])) < waiting) drop_q[i] <= 1'b1;
      end
      // The end of a job, or a soft clear in the middle of one: nobody will take the answers still on their way, not
      // even those the accelerator had asked for itself. Left alone, such an answer would stay at the head and be
      // handed to the next job as its first weight word.
      if (flush_i) begin
        cp_q <= ip_q;
        for (int unsigned i = 0; i < DEPTH; i++)
          if (PW'(i - 32'(rp_q[PW-1:0])) < outstanding) drop_q[i] <= 1'b1;
      end
      if (stop) armed_q <= 1'b0;
      if (issue) begin
        ip_q                 <= ip_q + 1'b1;
        drop_q[ip_q[PW-1:0]] <= 1'b0;
        next_q               <= succ(m_add_o, jump_d, start_d, end_d);
        if (real_req) begin cp_q <= ip_q + 1'b1; armed_q <= 1'b1; end
        else if (waiting == 0) wait_q <= next_q;
      end
    end

  logic head_drop, head_claimed;
  assign head_drop    = drop_q[rp_q[PW-1:0]];
  assign head_claimed = cp_q != rp_q;
  assign valid_o      = m_valid_i & ~head_drop & head_claimed;
  assign data_o       = m_data_i;
  assign m_ready_o    = m_valid_i & (head_drop | (head_claimed & ready_i));
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni)                    rp_q <= '0;
    else if (m_valid_i & m_ready_o) rp_q <= rp_q + 1'b1;

endmodule
