// Runs one 1x1, 3x3 or depthwise 3x3 convolution on N-EUREKA from Wally, with the weights held in the MRAM model.
#include "driver.h"
#include "layer.h"

// activation SRAM layout (offsets, as seen by the accelerator)
#define A_IN    0x1000    // padded layers start "before" the input, so leave room in front
#define A_OUT   0x8000
#define A_SCALE 0xC000
#define A_BIAS  0xC400
#define A_WTCDM 0x10000   // weight copy, only for the comparison run
#define M_WEIGHT 0x1000   // weights inside the MRAM

_Static_assert(sizeof(l_input) <= 0x7000 && sizeof(l_golden) <= 0x4000 &&
               sizeof(l_weight) <= 0x30000 && L_PAD * (L_WIN + 1) * L_KIN <= 0x1000, "layer too large for the SRAM layout");

static const layer_t layer = {L_H, L_W, L_HIN, L_WIN, L_KIN, L_KOUT, L_FS, L_DW, L_PAD, L_SHIFT, L_STREAM,
                              A_IN, A_OUT, A_SCALE, A_BIAS, L_PAD, L_STRIDE == 1 ? L_PAD : 0, L_STRIDE, 128, 0};

static uint64_t plain_busy;   // busy cycles of the first, undisturbed job

static int check(void) {
  int errors = 0;
  for (uint32_t i = 0; i < sizeof(l_golden); i++) {
    uint8_t got = *(volatile uint8_t *)(TCDM + A_OUT + i);
    if (got != l_golden[i] && errors++ < 4) {
      puts_("  mismatch at "); putu(i); puts_(": got "); putu(got); kv(" expected ", l_golden[i]);
    }
  }
  return errors;
}

static int experiment(const char *name, uint32_t weights, uint32_t flags, uint32_t expect_reads) {
  for (uint32_t i = 0; i < sizeof(l_golden); i += 8) R64(TCDM + A_OUT + i) = 0xA5A5A5A5A5A5A5A5UL;
  run_layer(&layer, weights, flags | (L_SIGNED ? SIGNED_W : 0));
  uint64_t busy = BUSY_CYCLES, reads = WEIGHT_READS, acc = TCDM_ACC, err = ERRORS, drops = WEIGHT_DROPS;
  if (!plain_busy) plain_busy = busy;
  int e = check();
  puts_("== "); puts_(name); putch('\n');
  kv("  wrong output bytes      ", e);
  kv("  accelerator cycles      ", busy);
  kv("  256-bit reads from MRAM ", reads);
  if (drops) kv("  of which read ahead and not used ", drops);
  kv("  accesses to SRAM port   ", acc);
  if (err) kv("  MRAM errors             ", err);
  if (reads - drops != expect_reads) { kv("  unexpected number of MRAM reads, wanted ", expect_reads); e++; }
  return e + (int)err;
}

// The three experiments below put the accelerator into situations that the plain runs never create. Their cycle
// counts depend on what the CPU does meanwhile, so they are printed under another name than "accelerator cycles".
static int finish(const char *name, uint32_t expect_reads) {
  uint64_t busy = BUSY_CYCLES, reads = WEIGHT_READS, err = ERRORS, drops = WEIGHT_DROPS;
  int e = check();
  puts_("== "); puts_(name); putch('\n');
  kv("  wrong output bytes      ", e);
  kv("  busy cycles             ", busy);
  if (err) kv("  MRAM errors             ", err);
  if (reads - drops != expect_reads) { kv("  unexpected number of MRAM reads, wanted ", expect_reads); e++; }
  return e + (int)err;
}
static void clear_output(void) {
  for (uint32_t i = 0; i < sizeof(l_golden); i += 8) R64(TCDM + A_OUT + i) = 0xA5A5A5A5A5A5A5A5UL;
}
#define JUNK 0x0123456789ABCDEFUL
#define W_BYTES (sizeof(l_weight) < 1024 ? (sizeof(l_weight) + 31) & ~31UL : 1024)   // short enough to finish during a job

// The accelerator reads its weights from the MRAM while both DMAs copy the same weights out of it, in turns.
// The MRAM port has one owner at a time; the copies must arrive whole and the accelerator must not notice them.
static int experiment_dma(uint32_t first, uint32_t expect_reads) {
  static const transfer_t t = {M_WEIGHT, A_WTCDM, W_BYTES, 0, 1, 0, 8};   // gap 8: lands in every second word
  uint32_t copies = first, during = 0;
  int e = 0;
  clear_output();
  for (uint32_t i = 0; i < 2 * W_BYTES; i += 8) R64(TCDM + A_WTCDM + i) = JUNK;
  start_layer(&layer, M_WEIGHT, FROM_MRAM | PREFETCH | (L_SIGNED ? SIGNED_W : 0));
  do {
    uint32_t queued = copies & 1, step = queued ? 16 : 8;
    if (queued) l2dma_wait(0, l2dma_start(&t));
    else { dma_start(A_WTCDM, M_WEIGHT, W_BYTES); dma_wait(); }
    if (!done) during++;
    for (uint32_t i = 0; i < W_BYTES / 8; i++) {
      e += R64(TCDM + A_WTCDM + step*i) != ((const uint64_t *)l_weight)[i];
      if (queued) e += R64(TCDM + A_WTCDM + 16*i + 8) != JUNK;   // the words in the gaps stay as they were
      R64(TCDM + A_WTCDM + step*i) = JUNK;
    }
    copies++;
  } while (!done || copies < first + 2);
  wait_layer();
  e += finish(first ? "weights from MRAM while the DMAs copy from it, queued DMA first"
                    : "weights from MRAM while the DMAs copy from it, fast DMA first", expect_reads);
  kv("  copies checked          ", copies - first);
  kv("  of which finished during the job ", during);
  kv("  wrong bytes in the copies ", e);
  // A small layer can be over before the first copy ends; then this part tested nothing. `make check` refuses that
  // for its own layers, a random layer may be that small.
  if (!during) puts_("  no copy finished while the accelerator was busy\n");
  return e;
}

// The CPU reads the input from the activation SRAM while the accelerator works on it. The accelerator has priority,
// but the CPU is promised a slot after eight refused cycles.
static int experiment_cpu(uint32_t expect_reads) {
  uint64_t worst = 0;
  uint32_t n = 0;
  int e = 0;
  clear_output();
  start_layer(&layer, M_WEIGHT, FROM_MRAM | PREFETCH | (L_SIGNED ? SIGNED_W : 0));
  while (!done) {
    uint32_t words = sizeof(l_input) / 8, i = words ? n % words : 0;   // an input under 8 bytes is read, not compared
    n++;
    __asm__ volatile("csrc mstatus, 8");           // keep the interrupt at the end of the job out of the measurement
    uint64_t t0 = cycle(), v = R64(TCDM + A_IN + 8*i), t = cycle() - t0;
    __asm__ volatile("csrs mstatus, 8");
    if (words) e += v != ((const uint64_t *)l_input)[i];
    if (t > worst) worst = t;
  }
  wait_layer();
  e += finish("weights from MRAM while the CPU reads the SRAM", expect_reads);
  kv("  CPU reads               ", n);
  kv("  wrong values read       ", e);
  kv("  longest read, cycles    ", worst);
  return e;
}

#if L_FS == 3
// 3x3 weight words straddle two MRAM words, and the weight port keeps the last MRAM word it read. Here a second copy
// of the weights is written to start in exactly that word, so a word kept over the end of a job would be stale.
static int experiment_moved(uint32_t used, uint32_t expect_reads) {
  uint32_t at = (M_WEIGHT + used - 1) & ~31u;
  MRAM_LOCK = 0;
  copy_to_window(MRAM + at, l_weight, sizeof(l_weight));
  MRAM_LOCK = 1;
  clear_output();
  run_layer(&layer, at, FROM_MRAM | PREFETCH | (L_SIGNED ? SIGNED_W : 0));
  return finish("weights rewritten where the last job stopped reading", expect_reads);
}
#endif

// Wrong addresses. Each of these mistakes must be counted, with its kind and address kept, and must leave the
// memories as they were.
static int expect_error(const char *what, uint32_t kind, uint32_t address) {
  uint64_t n = ERRORS, info = ERR_INFO;
  BUSY_CYCLES = 0;                               // clears the counters and the kept error
  if (n == 1 && ERR_KIND(info) == kind && (uint32_t)info == address && ERRORS == 0 && ERR_INFO == 0) return 0;
  puts_("  not reported: "); puts_(what); kv(", errors ", n); kv("    kind ", ERR_KIND(info)); kv("    address ", (uint32_t)info);
  return 1;
}
static int experiment_errors(void) {
  int e = 0;
  uint64_t first = R64(TCDM), sram = 256 * 1024;
  BUSY_CYCLES = 0;
  e += R64(TCDM + sram) != 0;                                   // behind the activation SRAM: reads 0 ...
  e += expect_error("CPU read behind the activation SRAM", 2, sram);
  R64(TCDM + sram) = ~first;                                    // ... and a write changes nothing
  e += expect_error("CPU write behind the activation SRAM", 2, sram);
  e += R64(TCDM) != first;
  e += R64(CTRL + 0x88) != 0;
  e += expect_error("read of a control register that does not exist", 2, 0x810088);
  e += R64(WIN + 0xA00000) != 0;
  e += expect_error("read between the registers and the end of the window", 2, 0xA00000);
  dma_start(sram - 32, M_WEIGHT, 64);                           // would end 32 bytes behind the SRAM
  e += DMA_LEN != 0;                                            // it must not have started
  e += expect_error("DMA copy that leaves the activation SRAM", 5, sram - 32);
  dma_start(0, 4 * 1024 * 1024 - 32, 64);
  e += DMA_LEN != 0;
  e += expect_error("DMA copy that leaves the MRAM", 5, 0);
  e += R64(TCDM) != first;
  // with the interrupt switched on, one error is one interrupt
  ERR_INFO = ERR_IRQ;
  (void)R64(TCDM + sram);
  for (volatile int i = 0; i < 50; i++);
  ERR_INFO = 0;
  if (error_irqs != 1) { kv("  interrupts for one error: ", error_irqs); e++; }
  e += expect_error("CPU read with the error interrupt on", 2, sram);
  // The queued DMA: a copy from the MRAM on its second channel, which has no MRAM port. It must be reported and not
  // taken, or the channel waits for the MRAM for ever: the channel's next transfer must still finish.
  uint32_t finished = (uint32_t)(L2DMA_DONE >> 32);
  L2DMA_ADDR = (uint64_t)0x100 << 32 | 0x40; L2DMA_ROW = 8; L2DMA_GO = (uint64_t)(1 << 2 | 0) << 32 | 1;
  e += expect_error("MRAM copy on the queued DMA's second channel", 3, 0x40);
  L2DMA_ADDR = (uint64_t)A_OUT << 32 | 0x40; L2DMA_ROW = 8; L2DMA_GO = (uint64_t)(1 << 2 | 2) << 32 | 1;   // 8 bytes to L2
  for (int i = 0; i < 2000 && (uint32_t)(L2DMA_DONE >> 32) == finished; i++);
  if ((uint32_t)(L2DMA_DONE >> 32) != finished + 1) { puts_("  the queued DMA is stuck after a refused transfer\n"); e++; }
  // the accelerator: a job whose weights lie behind the MRAM. (Its addresses in the activation SRAM may wrap around.)
  run_layer(&layer, 4 * 1024 * 1024, FROM_MRAM | PREFETCH | (L_SIGNED ? SIGNED_W : 0));
  uint64_t n = ERRORS, info = ERR_INFO;
  if (!n || ERR_KIND(info) != 4 || (uint32_t)info != 4 * 1024 * 1024) { kv("  weights behind the MRAM not reported, errors ", n); e++; }
  puts_("== wrong addresses\n");
  kv("  mistakes not reported or not harmless ", e);
  return e;
}

static uint32_t differs(uint64_t at, const void *want, uint32_t bytes) {   // counts words, and the bytes of the tail
  uint32_t n = 0, i = 0;
  for (; i + 8 <= bytes; i += 8) n += R64(at + i) != *(const uint64_t *)((const uint8_t *)want + i);
  for (; i < bytes; i++) n += *(volatile uint8_t *)(at + i) != ((const uint8_t *)want)[i];
  return n;
}
// A job is given up in the middle with a soft clear, at up to eight places spread over its length, and then run again
// from the start. The accelerator must stop at once, must not report a job as done, and the next job must be right and
// take as long as an undisturbed one. (After the mid-run clear and reset tests of core-v-verif.)
static int experiment_abort(uint32_t expect_reads) {
  static const uint32_t source[3] = {FROM_MRAM | PREFETCH, FROM_MRAM, FROM_TCDM};
  int e = 0, stopped = 0;
  uint64_t worst = 0;
  copy_to_window(TCDM + A_WTCDM, l_weight, sizeof(l_weight));   // the DMA experiments left junk there
  for (uint64_t k = 1; k <= 8; k++) {
    uint64_t stop = k * plain_busy / 10 + k;
    uint32_t from = source[k % 3];               // the job given up takes its weights from each source in turn
    clear_output();
    start_layer(&layer, from == FROM_TCDM ? A_WTCDM : M_WEIGHT, from | (L_SIGNED ? SIGNED_W : 0));
    while (BUSY_CYCLES < stop && !done);
    if (done) continue;                          // a very short job can be over before the CPU looks
    stopped++;
    R32(ACC + 0x14) = 0;                         // soft clear
    uint64_t at = BUSY_CYCLES;
    for (volatile int i = 0; i < 50; i++);
    uint64_t later = BUSY_CYCLES;
    if (later - at > 4) { puts_("  still busy after the soft clear at "); putu(stop); kv(", cycles ", later - at); e++; }
    if (done) {                                  // a short job can also finish between the CPU's look and its clear:
      if (check()) { kv("  a job given up reported itself done, stop at ", stop); e++; }   // then its output is whole
      else stopped--;
    }
    uint32_t changed = differs(TCDM + A_IN, l_input, sizeof(l_input)) + differs(TCDM + A_SCALE, l_scale, sizeof(l_scale)) +
                       differs(TCDM + A_BIAS, l_bias, sizeof(l_bias)) + differs(TCDM + A_WTCDM, l_weight, sizeof(l_weight));
    if (changed) { puts_("  a job given up at "); putu(stop); kv(" changed its own inputs, words ", changed); e++; }
    clear_output();
    run_layer(&layer, M_WEIGHT, FROM_MRAM | PREFETCH | (L_SIGNED ? SIGNED_W : 0));
    uint64_t busy = BUSY_CYCLES, d = busy > plain_busy ? busy - plain_busy : plain_busy - busy;
    if (d > worst) worst = d;
    int wrong = check();
    if (wrong) { puts_("  after a stop at "); putu(stop); kv(": wrong output bytes ", wrong); e += wrong; }
    if (WEIGHT_READS - WEIGHT_DROPS != expect_reads) { kv("  unexpected number of MRAM reads after a stop at ", stop); e++; }
    if (ERRORS) { kv("  errors counted after a stop at ", stop); e++; }
  }
  puts_("== job given up with a soft clear, then run again\n");
  kv("  jobs given up           ", stopped);
  kv("  complaints              ", e);
  kv("  busy cycles differ from an undisturbed job by at most ", worst);
#ifndef RANDOM_TIMING                             // with random memory timing no two jobs take the same time
  if (worst > 2) e++;
#endif
  return e;
}

#ifdef CPU_REFERENCE
static uint8_t cpu_out[sizeof(l_golden)];
static int cpu_reference(void) {
  uint64_t t0 = cycle();
  const int ki = L_DW ? 1 : L_KIN;               // l_weight_plain is [out][in][3][3]
  for (int p = 0; p < L_H * L_W; p++)
    for (int o = 0; o < L_KOUT; o++) {
      int32_t acc = 0;
      for (int k = 0; k < L_FS * L_FS; k++) {
        int r = p / L_W * L_STRIDE + k / L_FS - L_PAD, c = p % L_W * L_STRIDE + k % L_FS - L_PAD;
        if (r < 0 || r >= L_HIN || c < 0 || c >= L_WIN) continue;
        const uint8_t *w = l_weight_plain + o * ki * L_FS * L_FS + k;
        const uint8_t *x = l_input + (r * L_WIN + c) * L_KIN + (L_DW ? o : 0);
        for (int i = 0; i < ki; i++) acc += x[i] * ((int)w[i * L_FS * L_FS] - 128);
      }
      int32_t v = (acc * l_scale[o] + l_bias[o]) >> L_SHIFT;
      cpu_out[p * L_KOUT + o] = v < 0 ? 0 : v > 255 ? 255 : v;
    }
  uint64_t t = cycle() - t0;
  int e = 0;
  for (uint32_t i = 0; i < sizeof(l_golden); i++) e += cpu_out[i] != l_golden[i];
  puts_("== same layer in plain C on Wally\n");
  kv("  wrong output bytes      ", e);
  kv("  Wally cycles            ", t);
  return e;
}
#endif

int main(void) {
  int fail = 0;
  platform_init();
  if (L_SIGNED) check_features(F_SIGNED);
  if (F_AHEAD(FEATURES) != 16 || (FEATURES >> 40 & 255) != 18 || (FEATURES >> 48 & 255) != 22) { puts_("feature register: wrong sizes\n"); fail++; }
  FEATURES = 0;                                  // read only: a write changes nothing
  if (F_MAGIC(FEATURES) != 0xA7) { puts_("feature register changed by a write\n"); fail++; }
#ifdef AHEAD
  READ_AHEAD = AHEAD;   // make ... AHEAD=0 switches the read-ahead of weights off
#endif

  // program the weights once, then write-protect the MRAM and read back
  uint64_t t0 = cycle();
  copy_to_window(MRAM + M_WEIGHT, l_weight, sizeof(l_weight));
  kv("MRAM programming cycles   ", cycle() - t0);
  // a write of one byte must leave the other seven bytes of the word alone
  uint64_t word = R64(MRAM + M_WEIGHT + 8);
  volatile uint8_t *byte = (volatile uint8_t *)(MRAM + M_WEIGHT + 8 + 5);
  uint8_t old = *byte;
  *byte = (uint8_t)~old;
  if (R64(MRAM + M_WEIGHT + 8) != (word ^ (0xFFUL << 40))) { puts_("byte write to the MRAM failed\n"); fail++; }
  *byte = old;
  MRAM_LOCK = 1;
  for (uint32_t i = 0; i < sizeof(l_weight) / 8; i++)
    fail += R64(MRAM + M_WEIGHT + 8*i) != ((const uint64_t *)l_weight)[i];
  kv("MRAM read-back mismatches ", fail);
  uint64_t before = R64(MRAM + M_WEIGHT);
  BUSY_CYCLES = 0;
  R64(MRAM + M_WEIGHT) = ~before;                // must be ignored and counted
  if (R64(MRAM + M_WEIGHT) != before || ERRORS != 1) { puts_("write protection failed\n"); fail++; }

  // surround the input with junk, so that a read outside the image shows up as a wrong output
  for (uint32_t i = 0; i < A_OUT; i += 8) R64(TCDM + i) = 0x5AC3A5E17B96D23CUL;
  copy_to_window(TCDM + A_IN, l_input, sizeof(l_input));
  copy_to_window(TCDM + A_SCALE, l_scale, sizeof(l_scale));
  copy_to_window(TCDM + A_BIAS, l_bias, sizeof(l_bias));
  copy_to_window(TCDM + A_WTCDM, l_weight, sizeof(l_weight));

  // every weight word is read once per output patch (4x4 or 6x6 pixels); padding up to 32 output channels is never read
  uint32_t used = (L_DW ? tiles(L_KOUT, 32) : L_KOUT * tiles(L_KIN, 32)) * (L_FS == 1 ? 32 : 288);
  uint32_t reads = used / 32 * tiles((L_H - 1) * L_STRIDE + 1, PE_DIM) * tiles((L_W - 1) * L_STRIDE + 1, PE_DIM);
  fail += experiment("weights from MRAM, prefetch", M_WEIGHT, FROM_MRAM | PREFETCH, reads);
  fail += experiment("weights from MRAM, no prefetch", M_WEIGHT, FROM_MRAM, reads);
  fail += experiment("weights from shared SRAM port", A_WTCDM, FROM_TCDM, 0);
#ifdef QUICK
  return fail;
#endif
  fail += experiment_dma(0, reads);
  fail += experiment_dma(1, reads);
  fail += experiment_cpu(reads);
  fail += experiment_abort(reads);          // before the weights are moved
#if L_FS == 3
  fail += experiment_moved(used, reads);
#endif
#ifdef CPU_REFERENCE
  fail += cpu_reference();
#endif
  fail += experiment_errors();
  return fail;
}
