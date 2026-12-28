// at_mram_subsystem.sv - N-EUREKA + activation SRAM + MRAM behind one AHB-Lite subordinate port.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Offsets inside the 16 MiB window (Wally sees the window as uncached I/O):
//   0x000000  activation SRAM (TCDM), 256 KiB
//   0x400000  MRAM programming / readback window, 4 MiB
//   0x800000  N-EUREKA registers
//   0x810000  control registers:
//     +0x00 IRQ_STATUS   bit 0 = job done, bit 1 = an error was counted; write 1 to a bit to clear it
//     +0x08 MRAM_LOCK    bit 0 = write-protect the MRAM
//     +0x10 BUSY_CYCLES  cycles N-EUREKA was busy, write clears all counters
//     +0x18 WEIGHT_READS 256-bit words read from MRAM by N-EUREKA
//     +0x20 TCDM_ACCESSES accelerator accesses on the activation port
//     +0x28 ERRORS       mistakes of the software, counted (one per cycle at most): see ERR_INFO for the kinds
//     +0x30 DMA_SRC      MRAM offset    \
//     +0x38 DMA_DST      SRAM offset     } multiples of 32 bytes
//     +0x40 DMA_LEN      bytes; a write starts the copy, a read returns 1 while it runs
//     +0x48 L2DMA_ADDR   {SRAM offset, MRAM or L2 offset}     \
//     +0x50 L2DMA_ROW    {stride, bytes per row}               } see l2_dma.sv
//     +0x58 L2DMA_GO     {gap (16 bits), 13 zeros, channel, kind (2 bits), rows}; a write queues it /
//     +0x60 L2DMA_DONE   transfers completed since reset, {channel 1, channel 0}
//     +0x68 READ_AHEAD   MRAM words the weight port reads ahead, 0 to 16; 8 after reset, 0 switches it off
//     +0x70 WEIGHT_DROPS weight reads from the MRAM that were read ahead and not used (included in WEIGHT_READS)
//     +0x78 ERR_INFO     the first error since the counters were cleared: bits 35:32 kind, bits 31:0 address
//                          1 write to the locked MRAM, or weight read not aligned to 32 bytes
//                          2 CPU access to an address of the window where nothing is (reads 0, write ignored)
//                          3 second-level DMA: transfer pushed into a full queue, or of a kind its channel cannot do
//                          4 weight read beyond the end of the MRAM (it wraps around)
//                          5 copy of the fast DMA that would leave the MRAM or the activation SRAM (it does not start)
//                        bit 63 (read and write): 1 = an error also raises the interrupt, IRQ_STATUS bit 1, write 1 to clear
//     +0x80 FEATURES     read only, what this hardware is:
//                          bits  7:0   rows of processing elements      bits 15:8   columns
//                          bits 20:16  most MRAM words READ_AHEAD takes (16)
//                          bit  24     weights may be stored signed (CONFIG0 bits 27 and 28)
//                          bit  25     early input loading (CONFIG0 bit 29)
//                          bit  26     built for an FPGA (AT_MRAM_FPGA)
//                          bits 39:32  version of this register map (1)
//                          bits 47:40  log2 of the activation SRAM in bytes (18)   bits 55:48  of the MRAM (22)
//                          bits 63:56  0xA7, so that a program can tell the register is there
// The CPU cannot reach beyond a memory without being counted. The accelerator can, on purpose: its addresses in the
// activation SRAM wrap around at the end, which the photo program uses as a ring (model/gen_fused.py), and for a padded
// layer it reads from before the buffer. Wally ignores the error response of its bus, so hresp_o stays 0.
// The 16 MiB above the window, if Wally's configuration maps them (AT_MRAM_BOOT), show the MRAM only, as cacheable memory.
// Wally can start from there: it does not fetch instructions from the uncached window.
//
// N-EUREKA addresses are offsets from the start of the SRAM (activations, quantisation
// parameters) or from the start of the MRAM (weights).

module at_mram_subsystem #(
  parameter int unsigned PE_H = 4,   // N-EUREKA processing elements (rows, columns)
  parameter int unsigned PE_W = 4,
  // 1: a register between the MRAM's read data and everything that takes it (the weight port, both DMAs, and through
  // the fast DMA the activation SRAM). The MRAM's read path then ends at a flip-flop instead of at the multipliers or
  // at the SRAM's write port; every word arrives a cycle later. For a clock that the long path would not meet.
  parameter bit          MRAM_REG = 1'b0
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  // AHB-Lite subordinate, 64 bit
  input  logic        hsel_i,
  input  logic [31:0] haddr_i,
  input  logic [63:0] hwdata_i,
  input  logic [7:0]  hwstrb_i,
  input  logic        hwrite_i,
  input  logic [1:0]  htrans_i,
  input  logic        hready_i,
  output logic [63:0] hrdata_o,
  output logic        hreadyout_o,
  output logic        hresp_o,
  output logic        irq_o,
  // loading and reading the MRAM and the second-level SRAM from outside, only while rst_ni is low; tie to 0 if unused
  input  logic        host_sel_i,
  input  logic        host_l2_i,     // 0: MRAM, 1: second-level SRAM
  input  logic        host_we_i,
  input  logic [31:0] host_add_i,    // byte offset, 8-byte aligned
  input  logic [63:0] host_wdata_i,
  output logic [63:0] host_rdata_o   // one cycle later, while host_l2_i and host_add_i stay the same
);

  typedef enum logic [1:0] {R_TCDM, R_MRAM, R_ACC, R_CTRL} region_e;
  typedef enum logic [1:0] {S_IDLE, S_REQ, S_RESP} state_e;
  localparam int unsigned TCDM_BYTES = 256*1024;
  localparam int unsigned MRAM_BYTES = 4*1024*1024;
  localparam int unsigned LAST_REG   = 16;          // index (offset/8) of the last control register

`ifdef AT_MRAM_FPGA
  localparam logic IS_FPGA = 1'b1;
`else
  localparam logic IS_FPGA = 1'b0;
`endif
  localparam logic [63:0] FEATURES = {8'hA7, 8'($clog2(MRAM_BYTES)), 8'($clog2(TCDM_BYTES)), 8'd1, 5'b0, IS_FPGA, 2'b11, 3'b0, 5'd16, 8'(PE_W), 8'(PE_H)};

  // Is anything at this address of the window? The two words at 0x9FFFF0 belong to the console outside.
  function automatic logic nothing_there(input logic [24:0] a);
    if (a[24])                  return a[23:22] != 2'b00;                         // MRAM as cacheable memory: 4 MiB
    if (a[23:4] == 20'h9FFFF)   return 1'b0;
    if (a[23])                  return (a[22:17] != '0) | (a[16] & (a[15:3] > 13'(LAST_REG)));
    if (a[22])                  return 1'b0;                                      // MRAM window: 4 MiB
    return a[21:0] >= 22'(TCDM_BYTES);
  endfunction

  // ---------------- AHB front end: one transfer at a time ----------------
  state_e      state_q;
  region_e     region_q;
  logic [23:0] add_q;
  logic        we_q, bad_q;
  logic        start, gnt;
  logic [63:0] rdata;
  assign start = hsel_i & hready_i & htrans_i[1];

  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      state_q <= S_IDLE; region_q <= R_TCDM; add_q <= '0; we_q <= 1'b0; bad_q <= 1'b0;
    end else case (state_q)
      S_REQ:   if (gnt) state_q <= S_RESP;
      default: if (start) begin
                 state_q  <= S_REQ;
                 add_q    <= haddr_i[23:0];
                 we_q     <= hwrite_i;
                 bad_q    <= nothing_there(haddr_i[24:0]);
                 region_q <= haddr_i[24] ? R_MRAM : haddr_i[23] ? (haddr_i[16] ? R_CTRL : R_ACC) : (haddr_i[22] ? R_MRAM : R_TCDM);
               end else state_q <= S_IDLE;
    endcase
  assign hreadyout_o = state_q != S_REQ;
  assign hresp_o     = 1'b0;

  logic req_tcdm, req_mram, req_acc, req_ctrl;
  assign req_tcdm = (state_q == S_REQ) & (region_q == R_TCDM) & ~bad_q;
  assign req_mram = (state_q == S_REQ) & (region_q == R_MRAM) & ~bad_q;
  assign req_acc  = (state_q == S_REQ) & (region_q == R_ACC) & ~bad_q;
  assign req_ctrl = (state_q == S_REQ) & (region_q == R_CTRL) & ~bad_q;

  // ---------------- accelerator ----------------
  localparam int unsigned MP = 9;
  logic [MP-1:0]       t_req, t_wen, w_req, w_wen;
  logic [MP-1:0][31:0] t_add, t_wdata, t_rdata, w_add, w_rdata, w_wdata;
  logic [MP-1:0][3:0]  t_be, w_be;
  logic                t_gnt, t_valid, w_gnt, w_valid, w_ready, w_wide;
  logic                acc_gnt, busy;
  logic [31:0]         acc_rdata;
  logic [neureka_package::NR_CORES-1:0][1:0] evt;

  neureka_top_wrap #(.PE_H(PE_H), .PE_W(PE_W)) i_neureka (
    .clk_i, .rst_ni, .test_mode_i(1'b0),
    .evt_o(evt), .busy_o(busy),
    .tcdm_req(t_req), .tcdm_gnt({MP{t_gnt}}), .tcdm_add(t_add), .tcdm_wen(t_wen), .tcdm_be(t_be),
    .tcdm_data(t_wdata), .tcdm_r_data(t_rdata), .tcdm_r_valid({MP{t_valid}}),
    .tcdm_w_req(w_req), .tcdm_w_gnt({MP{w_gnt}}), .tcdm_w_add(w_add), .tcdm_w_wen(w_wen), .tcdm_w_be(w_be),
    .tcdm_w_data(w_wdata), .tcdm_w_r_data(w_rdata), .tcdm_w_r_valid({MP{w_valid}}), .tcdm_w_r_ready(w_ready),
    .tcdm_w_wide(w_wide),
    .periph_req(req_acc), .periph_gnt(acc_gnt), .periph_add({8'b0, add_q}), .periph_wen(~we_q),
    .periph_be(add_q[2] ? hwstrb_i[7:4] : hwstrb_i[3:0]),
    .periph_data(add_q[2] ? hwdata_i[63:32] : hwdata_i[31:0]),
    .periph_id('0), .periph_r_data(acc_rdata), .periph_r_valid(), .periph_r_id()
  );

  // 288-bit weight words (3x3 layers) over the 256-bit MRAM port
  logic                m_req, m_gnt, m_valid, m_ready;
  logic [31:0]         m_add;
  logic [255:0]        m_data;
  logic [4:0]          w_drop;
  logic [4:0]          ahead_q;
  weight_port_adapter i_weight_adapter (
    .clk_i, .rst_ni, .flush_i(~busy), .wide_i(w_wide),
    .ahead_i(ahead_q), .hold_i(dma_busy ? d_rd_req : l2_mr_req), .drop_o(w_drop),
    .req_i(w_req[0]), .gnt_o(w_gnt), .add_i(w_add[0]), .valid_o(w_valid), .data_o(w_rdata), .ready_i(w_ready),
    .m_req_o(m_req), .m_gnt_i(m_gnt), .m_add_o(m_add), .m_valid_i(m_valid), .m_data_i(m_data), .m_ready_o(m_ready)
  );

  // ---------------- DMA: MRAM to activation SRAM ----------------
  logic [31:0] dma_src_q, dma_dst_q;
  logic        dma_start, dma_bad, dma_busy, d_rd_req, d_rd_gnt, d_rd_valid, d_wr_req, d_wr_gnt;
  logic [31:0] d_rd_add, d_wr_add;
  mram_dma i_dma (
    .clk_i, .rst_ni, .start_i(dma_start & ~dma_bad), .src_i(dma_src_q), .dst_i(dma_dst_q), .len_i(hwdata_i[31:0]),
    .busy_o(dma_busy), .rd_req_o(d_rd_req), .rd_gnt_i(d_rd_gnt), .rd_add_o(d_rd_add), .rd_valid_i(d_rd_valid),
    .wr_req_o(d_wr_req), .wr_gnt_i(d_wr_gnt), .wr_add_o(d_wr_add)
  );

  // The MRAM returns data in order, so its read port changes owner only when nothing is outstanding.
  // The accelerator goes first; a waiting accelerator stops further DMA reads.
  logic        l2_mr_req, l2_mr_ready;      // MRAM side of the DMA in l2_dma.sv, further down
  logic [31:0] l2_mr_add;
  logic         own_dma_q, own_dma, mr_req, mr_gnt, mr_valid, mr_ready;
  logic [31:0]  mr_add;
  logic [4:0]   mr_cnt_q;
  assign own_dma    = (mr_cnt_q == 0) ? ~m_req : own_dma_q;
  assign mr_req     = own_dma ? (dma_busy ? d_rd_req : l2_mr_req) & ~m_req : m_req;
  assign mr_add     = own_dma ? (dma_busy ? d_rd_add : l2_mr_add) : m_add;
  assign mr_ready   = own_dma_q ? (dma_busy ? d_wr_gnt : l2_mr_ready) : m_ready;
  assign m_gnt      = mr_gnt & ~own_dma;
  assign d_rd_gnt   = mr_gnt & own_dma;
  assign m_valid    = mr_valid & ~own_dma_q;
  assign d_rd_valid = mr_valid & own_dma_q;

  // ---------------- second-level SRAM and its DMA ----------------
  // Software uses one DMA at a time, so both share the DMA side of the MRAM port.
  logic        l2_push, l2_err;
  logic [1:0]  l2_l1_req, l2_l1_gnt, l2_l1_we;
  logic [1:0][31:0] l2_done, l2_l1_add;
  logic [1:0][63:0] l2_l1_wdata, l2_l1_rdata;
  logic [63:0] l2_addr_q, l2_row_q, host_l2_rdata;
  l2_dma i_l2_dma (
    .clk_i, .rst_ni, .push_i(l2_push), .channel_i(hwdata_i[34]), .kind_i(hwdata_i[33:32]), .far_i(l2_addr_q[31:0]), .l1_i(l2_addr_q[63:32]),
    .row_bytes_i(l2_row_q[31:0]), .rows_i(hwdata_i[31:0]), .stride_i(l2_row_q[63:32]), .gap_i(hwdata_i[63:48]),
    .completed_o(l2_done), .err_o(l2_err),
    .m_req_o(l2_mr_req), .m_gnt_i(d_rd_gnt & ~dma_busy), .m_add_o(l2_mr_add), .m_valid_i(d_rd_valid & ~dma_busy),
    .m_data_i(m_data), .m_ready_o(l2_mr_ready),
    .l1_req_o(l2_l1_req), .l1_gnt_i(l2_l1_gnt), .l1_we_o(l2_l1_we), .l1_add_o(l2_l1_add),
    .l1_wdata_o(l2_l1_wdata), .l1_rdata_i(l2_l1_rdata),
    .host_sel_i(host_sel_i & host_l2_i), .host_we_i, .host_add_i, .host_wdata_i, .host_rdata_o(host_l2_rdata)
  );
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      own_dma_q <= 1'b0; mr_cnt_q <= '0;
    end else begin
      if (mr_gnt) own_dma_q <= own_dma;
      mr_cnt_q <= mr_cnt_q + 5'(mr_gnt) - 5'(mr_valid & mr_ready);
    end

  // The DMA writes through the accelerator's SRAM port in cycles in which the accelerator does not use it.
  // Eight plus nine words can never fit into 16 banks at once, so a port of its own would gain nothing.
  logic             sel_dma, s_gnt, s_valid, dma_wr_q;
  logic [8:0][31:0] d_add;
  assign sel_dma  = ~t_req[0];
  assign t_gnt    = s_gnt & ~sel_dma;
  assign d_wr_gnt = s_gnt & sel_dma;
  assign t_valid  = s_valid & ~dma_wr_q;
  always_comb for (int i = 0; i < 9; i++) d_add[i] = d_wr_add + 32'(4*i);
  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) dma_wr_q <= 1'b0;
    else         dma_wr_q <= d_wr_gnt;

  // The optional register on the MRAM's read data (MRAM_REG). It takes a word whenever it is empty or its word is
  // being taken, so it costs a cycle per word once and no throughput.
  logic         raw_valid, raw_ready;
  logic [255:0] raw_data;
  if (MRAM_REG) begin : mram_reg
    logic         valid_q;
    logic [255:0] data_q;
    assign raw_ready = ~valid_q | mr_ready;
    assign mr_valid  = valid_q;
    assign m_data    = data_q;
    always_ff @(posedge clk_i or negedge rst_ni)
      if (~rst_ni) begin
        valid_q <= 1'b0; data_q <= '0;
      end else if (raw_ready) begin
        valid_q <= raw_valid;
        if (raw_valid) data_q <= raw_data;
      end
  end else begin : no_mram_reg
    assign raw_ready = mr_ready;
    assign mr_valid  = raw_valid;
    assign m_data    = raw_data;
  end

  // ---------------- memories ----------------
  logic        cpu_t_gnt, mram_done, mram_err, lock_q;
  logic [63:0] cpu_t_rdata, mram_rdata;

  tcdm #(.SIZE_BYTES(TCDM_BYTES)) i_tcdm (
    .clk_i, .rst_ni,
    .acc_req_i(sel_dma ? d_wr_req : t_req[0]), .acc_gnt_o(s_gnt), .acc_add_i(sel_dma ? d_add : t_add),
    .acc_wen_i(sel_dma ? 1'b0 : t_wen[0]), .acc_be_i(sel_dma ? {4'h0, 32'hFFFFFFFF} : t_be),
    .acc_wdata_i(sel_dma ? {32'b0, m_data} : t_wdata), .acc_valid_o(s_valid), .acc_rdata_o(t_rdata),
    .cpu_req_i(req_tcdm), .cpu_gnt_o(cpu_t_gnt), .cpu_add_i({14'b0, add_q[17:0]}), .cpu_we_i(we_q),
    .cpu_be_i(hwstrb_i), .cpu_wdata_i(hwdata_i), .cpu_rdata_o(cpu_t_rdata),
    .dma_req_i(l2_l1_req), .dma_gnt_o(l2_l1_gnt), .dma_add_i({14'b0, l2_l1_add[1][17:0], 14'b0, l2_l1_add[0][17:0]}), .dma_we_i(l2_l1_we),
    .dma_wdata_i(l2_l1_wdata), .dma_rdata_o(l2_l1_rdata)
  );

  mram_model #(.SIZE_BYTES(MRAM_BYTES)) i_mram (
    .clk_i, .rst_ni,
    .rd_req_i(mr_req), .rd_gnt_o(mr_gnt), .rd_add_i(mr_add), .rd_valid_o(raw_valid),
    .rd_data_o(raw_data), .rd_ready_i(raw_ready),
    .prog_req_i(req_mram), .prog_we_i(we_q), .prog_add_i({10'b0, add_q[21:0]}), .prog_be_i(hwstrb_i),
    .prog_wdata_i(hwdata_i), .prog_done_o(mram_done), .prog_rdata_o(mram_rdata),
    .host_sel_i(host_sel_i & ~host_l2_i), .host_we_i, .host_add_i, .host_wdata_i,
    .lock_i(lock_q), .err_o(mram_err)
  );
  assign host_rdata_o = host_l2_i ? host_l2_rdata : mram_rdata;

  // ---------------- control registers and counters ----------------
  logic        irq_q, irq_err_q, err_irq_en_q;
  logic [63:0] busy_cnt_q, wread_cnt_q, tcdm_cnt_q, err_cnt_q, wdrop_cnt_q;
  logic [35:0] err_info_q;
  logic        wr_ctrl;
  logic [12:0] reg_i;
  assign reg_i   = add_q[15:3];
  assign wr_ctrl = req_ctrl & we_q;
  assign irq_o   = irq_q | (irq_err_q & err_irq_en_q);
  assign dma_start = wr_ctrl & reg_i == 13'd8;
  assign l2_push   = wr_ctrl & reg_i == 13'd11;

  // ---- mistakes of the software: counted, and the first one kept ----
  logic        cpu_err, w_err, dma_err, any_err;
  logic [35:0] err_info;
  assign cpu_err = (state_q == S_REQ) & bad_q;
  assign w_err   = w_gnt & (w_add[0] >= MRAM_BYTES);
  assign dma_bad = ({1'b0, dma_src_q} + {1'b0, hwdata_i[31:0]} > 33'(MRAM_BYTES)) | ({1'b0, dma_dst_q} + {1'b0, hwdata_i[31:0]} > 33'(TCDM_BYTES));
  assign dma_err = dma_start & ~dma_busy & dma_bad;   // the queued DMA may wrap around in the activation SRAM, like the accelerator
  assign any_err = mram_err | cpu_err | l2_err | w_err | dma_err;
  always_comb
    if      (cpu_err)  err_info = {4'd2, 8'b0, add_q};
    else if (mram_err) err_info = {4'd1, req_mram ? {10'b0, add_q[21:0]} : mr_add};
    else if (l2_err)   err_info = {4'd3, l2_addr_q[31:0]};
    else if (w_err)    err_info = {4'd4, w_add[0]};
    else               err_info = {4'd5, dma_dst_q};

  always_ff @(posedge clk_i or negedge rst_ni)
    if (~rst_ni) begin
      irq_q <= 1'b0; lock_q <= 1'b0; dma_src_q <= '0; dma_dst_q <= '0; l2_addr_q <= '0; l2_row_q <= '0;
      busy_cnt_q <= '0; wread_cnt_q <= '0; tcdm_cnt_q <= '0; err_cnt_q <= '0; wdrop_cnt_q <= '0; ahead_q <= 5'd8;
      irq_err_q <= 1'b0; err_irq_en_q <= 1'b0; err_info_q <= '0;
    end else begin
      if (wr_ctrl & reg_i == 13'd0 & hwdata_i[0]) irq_q <= 1'b0;
      if (wr_ctrl & reg_i == 13'd0 & hwdata_i[1]) irq_err_q <= 1'b0;
      if (evt[0][0]) irq_q <= 1'b1;
      if (any_err & err_irq_en_q) irq_err_q <= 1'b1;
      if (wr_ctrl & reg_i == 13'd1) lock_q <= hwdata_i[0];
      if (wr_ctrl & reg_i == 13'd6) dma_src_q <= hwdata_i[31:0];
      if (wr_ctrl & reg_i == 13'd7) dma_dst_q <= hwdata_i[31:0];
      if (wr_ctrl & reg_i == 13'd9) l2_addr_q <= hwdata_i;
      if (wr_ctrl & reg_i == 13'd10) l2_row_q <= hwdata_i;
      if (wr_ctrl & reg_i == 13'd13) ahead_q <= (hwdata_i[4:0] > 5'd16) ? 5'd16 : hwdata_i[4:0];
      if (wr_ctrl & reg_i == 13'd15) err_irq_en_q <= hwdata_i[63];
      busy_cnt_q  <= busy_cnt_q  + 64'(busy);
      wread_cnt_q <= wread_cnt_q + 64'(m_gnt);
      tcdm_cnt_q  <= tcdm_cnt_q  + 64'(t_gnt);
      err_cnt_q   <= err_cnt_q   + 64'(any_err);
      wdrop_cnt_q <= wdrop_cnt_q + 64'(w_drop);
      if (any_err & (err_info_q[35:32] == 4'd0)) err_info_q <= err_info;
      if (wr_ctrl & reg_i == 13'd2) begin
        busy_cnt_q <= '0; wread_cnt_q <= '0; tcdm_cnt_q <= '0; err_cnt_q <= '0; wdrop_cnt_q <= '0; err_info_q <= '0;
      end
    end

  // ---------------- response ----------------
  logic [63:0] ctrl_rdata, hold_q;
  always_comb case (reg_i)
    13'd0:   ctrl_rdata = 64'({irq_err_q, irq_q});
    13'd1:   ctrl_rdata = 64'(lock_q);
    13'd2:   ctrl_rdata = busy_cnt_q;
    13'd3:   ctrl_rdata = wread_cnt_q;
    13'd4:   ctrl_rdata = tcdm_cnt_q;
    13'd5:   ctrl_rdata = err_cnt_q;
    13'd6:   ctrl_rdata = 64'(dma_src_q);
    13'd7:   ctrl_rdata = 64'(dma_dst_q);
    13'd8:   ctrl_rdata = 64'(dma_busy);
    13'd12:  ctrl_rdata = l2_done;
    13'd13:  ctrl_rdata = 64'(ahead_q);
    13'd14:  ctrl_rdata = wdrop_cnt_q;
    13'd15:  ctrl_rdata = {err_irq_en_q, 27'b0, err_info_q};
    13'd16:  ctrl_rdata = FEATURES;
    default: ctrl_rdata = '0;
  endcase
  always_ff @(posedge clk_i) hold_q <= bad_q ? '0 : (region_q == R_MRAM) ? mram_rdata : ctrl_rdata;

  assign gnt = req_ctrl | (req_tcdm & cpu_t_gnt) | (req_acc & acc_gnt) | (req_mram & mram_done) | cpu_err;
  always_comb case (region_q)
    R_TCDM:  rdata = bad_q ? '0 : cpu_t_rdata;
    R_ACC:   rdata = bad_q ? '0 : {acc_rdata, acc_rdata};
    default: rdata = hold_q;
  endcase
  assign hrdata_o = rdata;   // state S_RESP; valid for exactly the cycle hreadyout_o rises

endmodule
