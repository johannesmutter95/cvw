// Stands in for Amazon's FPGA library: run_f2.c is compiled unchanged against these functions, which play Amazon's shell
// on the OCL interface of the simulated design. Random gaps and an early or late address check the handshakes.
#include <cstdio>
#include <cstdlib>
#include "Vcl_at_mram.h"
#include "verilated.h"
extern "C" {
#include "fpga_mgmt.h"
#include "fpga_pci.h"
}

static VerilatedContext context;
static Vcl_at_mram *top;
static uint32_t seed = 1;
static uint32_t rnd() { seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5; return seed; }

static void tick() {                         // outputs are read and inputs are set between two rising edges
  top->clk_main_a0 = 1; top->eval();
  top->clk_main_a0 = 0; top->eval();
}

extern "C" int fpga_mgmt_init(void) {
  if (top) return 0;
  context.randReset(2);                      // memories and registers start with random values
  if (getenv("SEED")) seed = atoi(getenv("SEED"));
  context.randSeed(seed);
  static const char *none[] = {"cl_at_mram"};  // the memories ask for their random-timing option; none is given here
  context.commandArgs(1, none);
  top = new Vcl_at_mram(&context);
  top->rst_main_n = 0;
  top->clk_main_a0 = 0;
  top->ocl_cl_awvalid = top->ocl_cl_wvalid = top->ocl_cl_arvalid = top->ocl_cl_bready = top->ocl_cl_rready = 0;
  for (int i = 0; i < 40; i++) tick();
  top->rst_main_n = 1;
  for (int i = 0; i < 40; i++) tick();
  return 0;
}
extern "C" int fpga_pci_attach(int, int, int, uint32_t, pci_bar_handle_t *handle) { *handle = 0; return 0; }
extern "C" int fpga_pci_detach(pci_bar_handle_t) { return 0; }

static const int TIMEOUT = 2000;             // the real shell gives up after 8 microseconds, 2000 cycles

extern "C" int fpga_pci_poke(pci_bar_handle_t, uint64_t offset, uint32_t value) {
  int aw_in = rnd() % 4 ? 0 : rnd() % 8, w_in = rnd() % 4 ? 0 : rnd() % 8, b_in = rnd() % 3;
  bool aw = false, w = false;
  for (int t = 0; t < TIMEOUT; t++) {
    top->ocl_cl_awvalid = !aw && t >= aw_in; top->ocl_cl_awaddr = top->ocl_cl_awvalid ? (uint32_t)offset : rnd();
    top->ocl_cl_wvalid  = !w && t >= w_in;   top->ocl_cl_wdata = top->ocl_cl_wvalid ? value : rnd();
    top->ocl_cl_wstrb   = 15;
    top->ocl_cl_bready  = t >= b_in;
    top->eval();
    bool aw_now = top->ocl_cl_awvalid && top->cl_ocl_awready, w_now = top->ocl_cl_wvalid && top->cl_ocl_wready;
    bool b_now = top->cl_ocl_bvalid && top->ocl_cl_bready;
    if (b_now && !(aw && w)) { fprintf(stderr, "answer before the write was complete\n"); return 1; }
    tick();
    aw |= aw_now; w |= w_now;
    if (b_now) { top->ocl_cl_bready = 0; return 0; }
  }
  fprintf(stderr, "write to %llx not answered\n", (unsigned long long)offset);
  return 1;
}

extern "C" int fpga_pci_peek(pci_bar_handle_t, uint64_t offset, uint32_t *value) {
  int r_in = rnd() % 3;
  bool ar = false;
  for (int t = 0; t < TIMEOUT; t++) {
    top->ocl_cl_arvalid = !ar; top->ocl_cl_araddr = ar ? rnd() : (uint32_t)offset;
    top->ocl_cl_rready  = t >= r_in;
    top->eval();
    bool ar_now = top->ocl_cl_arvalid && top->cl_ocl_arready, r_now = top->cl_ocl_rvalid && top->ocl_cl_rready;
    if (r_now) *value = top->cl_ocl_rdata;
    tick();
    ar |= ar_now;
    if (r_now) { top->ocl_cl_rready = 0; return 0; }
  }
  fprintf(stderr, "read from %llx not answered\n", (unsigned long long)offset);
  return 1;
}
