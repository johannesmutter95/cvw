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
#ifdef CPU_REFERENCE
  fail += cpu_reference();
#endif
  return fail;
}
