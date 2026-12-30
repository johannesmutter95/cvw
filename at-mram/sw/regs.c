// Register test: values after reset, read back, what a write must not change, and writes while a copy runs.
// After the reset-value tests of core-v-verif (all_csr_por, csr_access_test).
#include "driver.h"

static int fail;
static void expect(const char *what, uint64_t got, uint64_t want) {
  if (got == want) return;
  puts_("  "); puts_(what); puts_(": got "); putu(got); kv(", expected ", want);
  fail++;
}

int main(void) {
  // ---- after reset, before anything is written ----
  static const struct { const char *name; uint32_t offset; uint64_t value; } reset[] = {
    {"IRQ_STATUS", 0x00, 0}, {"MRAM_LOCK", 0x08, 0}, {"BUSY_CYCLES", 0x10, 0}, {"WEIGHT_READS", 0x18, 0},
    {"TCDM_ACCESSES", 0x20, 0}, {"ERRORS", 0x28, 0}, {"DMA_SRC", 0x30, 0}, {"DMA_DST", 0x38, 0}, {"DMA_LEN", 0x40, 0},
    {"L2DMA_ADDR", 0x48, 0}, {"L2DMA_ROW", 0x50, 0}, {"L2DMA_GO", 0x58, 0}, {"L2DMA_DONE", 0x60, 0},
    {"READ_AHEAD", 0x68, 8}, {"WEIGHT_DROPS", 0x70, 0}, {"ERR_INFO", 0x78, 0},
  };
  for (unsigned i = 0; i < sizeof reset / sizeof *reset; i++) expect(reset[i].name, R64(CTRL + reset[i].offset), reset[i].value);
  uint64_t f = FEATURES;
  expect("FEATURES", f, 0xA7UL << 56 | 22UL << 48 | 18UL << 40 | 1UL << 32 | (f & F_FPGA) | F_EARLY | F_SIGNED | 16 << 16 | PE_DIM << 8 | PE_DIM);
  expect("ERRORS after reading every register", ERRORS, 0);
  platform_init();

  // ---- read back: every bit that exists, and only those ----
  MRAM_LOCK = ~0UL;               expect("MRAM_LOCK all ones", MRAM_LOCK, 1);
  MRAM_LOCK = 0;                  expect("MRAM_LOCK 0", MRAM_LOCK, 0);
  DMA_SRC = 0xFEDCBA9876543210UL; expect("DMA_SRC", DMA_SRC, 0x76543210UL);
  DMA_DST = 0x0123456789ABCDEFUL; expect("DMA_DST", DMA_DST, 0x89ABCDEFUL);
  DMA_SRC = 0; DMA_DST = 0;
  for (uint64_t v = 0; v < 32; v++) { READ_AHEAD = v | ~31UL; expect("READ_AHEAD", READ_AHEAD, v > 16 ? 16 : v); }
  READ_AHEAD = 8;
  ERR_INFO = ~0UL;                expect("ERR_INFO all ones", ERR_INFO, ERR_IRQ);
  ERR_INFO = 0;                   expect("ERR_INFO 0", ERR_INFO, 0);
  L2DMA_ADDR = ~0UL; L2DMA_ROW = ~0UL;      // write only
  expect("L2DMA_ADDR", L2DMA_ADDR, 0); expect("L2DMA_ROW", L2DMA_ROW, 0);
  L2DMA_ADDR = 0; L2DMA_ROW = 0;

  // ---- counters: only a write to BUSY_CYCLES changes them, and it clears all ----
  uint64_t junk = 0x1111111111111111UL;
  for (int i = 0; i < 8; i++) R64(MRAM + 0x1000 + 8*i) = junk * (i + 1);
  dma_start(0, 0x1000, 64); dma_wait();              // two weight words: no accelerator, so the counters stay 0 ...
  MRAM_LOCK = 1; R64(MRAM + 0x1000) = 0; MRAM_LOCK = 0;   // ... except the error counter
  expect("ERRORS after a locked write", ERRORS, 1);
  WEIGHT_READS = 99; TCDM_ACC = 99; ERRORS = 99; WEIGHT_DROPS = 99; L2DMA_DONE = 99; FEATURES = 0;
  expect("ERRORS after writes to the counters", ERRORS, 1);
  expect("WEIGHT_READS", WEIGHT_READS, 0); expect("TCDM_ACCESSES", TCDM_ACC, 0); expect("WEIGHT_DROPS", WEIGHT_DROPS, 0);
  expect("L2DMA_DONE", L2DMA_DONE, 0); expect("FEATURES after a write", FEATURES, f);
  BUSY_CYCLES = 0;
  expect("ERRORS after the clear", ERRORS, 0); expect("ERR_INFO after the clear", ERR_INFO, 0);

  // ---- writes while the fast DMA copies: the running copy keeps its own addresses and length ----
  enum { N = 2048 };                                 // bytes
  for (int i = 0; i < N / 8; i++) R64(MRAM + 0x2000 + 8*i) = junk * 7 + i;
  for (int i = 0; i < 2 * N / 8; i++) R64(TCDM + 0x1000 + 8*i) = ~0UL;
  dma_start(0x1000, 0x2000, N);
  DMA_SRC = 0x3000; DMA_DST = 0x1800; DMA_LEN = 64;  // all three while it runs; the second start is ignored
  expect("DMA busy right after the start", DMA_LEN, 1);
  dma_wait();
  for (int i = 0; i < N / 8; i++) if (R64(TCDM + 0x1000 + 8*i) != junk * 7 + i) { fail++; break; }
  for (int i = N / 8; i < 2 * N / 8; i++) if (R64(TCDM + 0x1000 + 8*i) != ~0UL) { fail++; break; }
  expect("DMA_SRC written during the copy", DMA_SRC, 0x3000);
  expect("ERRORS after the copy", ERRORS, 0);

  // ---- N-EUREKA's job registers hold what is written ----
  R32(ACC + 0x14) = 0;                               // soft clear
  for (volatile int i = 0; i < 10; i++);
  while ((int32_t)R32(ACC + 0x04) < 0);              // acquire a job slot
  for (uint32_t i = 0; i < 24; i++) R32(ACC + 0x20 + 4*i) = 0x01010101u * (i + 1);
  for (uint32_t i = 0; i < 24; i++) expect("N-EUREKA job register", R32(ACC + 0x20 + 4*i), 0x01010101u * (i + 1));
  R32(ACC + 0x14) = 0;

  kv("register test, complaints ", fail);
  return fail;
}
