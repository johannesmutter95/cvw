// N-EUREKA modes that MobileNet-V2 never uses and that no other test reaches (line coverage showed it):
// sums written out unscaled, a shift per output channel, sums that start from values read from memory.
#include "driver.h"
#include "modes.h"

#define A_IN     0x1000
#define A_OUT    0x8000
#define A_SCALE  0xC000
#define A_BIAS   0xC400
#define A_SHIFTS 0xC800
#define A_RAW    0x10000
#define A_PRE32  0x20000
#define A_PRE8   0x30000
#define M_WEIGHT 0x1000

// the buffers above must not run into each other
_Static_assert(A_IN + sizeof(l_input) <= A_OUT && sizeof(l_golden) <= A_SCALE - A_OUT && sizeof(l_scale) <= 0x400 &&
               sizeof(l_bias) <= 0x400 && sizeof(l_raw) + 64 <= A_PRE32 - A_RAW && sizeof(l_pre8) <= 0x10000,
               "layer too large for the memory map of modes.c");

enum { RAW_OUT = 1 << 4, QUANT_32 = 2 << 21, SHIFTS = 1 << 24, PRELOAD = 1 << 14, PRELOAD_32 = 1 << 15 };

static layer_t layer = {L_H, L_W, L_HIN, L_WIN, L_KIN, L_KOUT, L_FS, L_DW, L_PAD, L_SHIFT, L_STREAM,
                        A_IN, A_OUT, A_SCALE, A_BIAS, L_PAD, L_PAD, 1, 128, 0};

// one job; set and clear change CONFIG0, shifts and preload are the two pointers the plain driver leaves at 0
static void run(uint32_t set, uint32_t clear, uint32_t shifts, uint32_t preload) {
  uint32_t r[25];
  layer_regs(&layer, M_WEIGHT, FROM_MRAM | PREFETCH, r);
  r[23] = (r[23] | set) & ~clear;
  r[4]  = shifts;
  r[24] = preload;
  R32(ACC + 0x14) = 0;
  for (volatile int i = 0; i < 10; i++);
  while ((int32_t)R32(ACC + 0x04) < 0);
  for (int i = 0; i < 25; i++) R32(ACC + 0x20 + 4*i) = r[i];
  done = 0;
  BUSY_CYCLES = 0;
  R32(ACC + 0x00) = 0;
  wait_layer();
}

static int compare8(const char *name, const uint8_t *want) {
  int e = 0;
  for (uint32_t i = 0; i < sizeof(l_golden); i++) {
    uint8_t got = *(volatile uint8_t *)(TCDM + A_OUT + i);
    if (got != want[i] && e++ < 4) { puts_("  at "); putu(i); puts_(": got "); putu(got); kv(" expected ", want[i]); }
  }
  puts_("== "); puts_(name); putch('\n');
  kv("  wrong output bytes      ", e);
  kv("  accelerator cycles      ", BUSY_CYCLES);
  if (ERRORS) { kv("  errors counted          ", ERRORS); e++; }
  return e;
}

static void junk(uint32_t at, uint32_t bytes) { for (uint32_t i = 0; i < bytes; i += 8) R64(TCDM + at + i) = 0xA5A5A5A5A5A5A5A5UL; }

int main(void) {
  int fail = 0;
  platform_init();
  copy_to_window(MRAM + M_WEIGHT, l_weight, sizeof(l_weight));
  MRAM_LOCK = 1;
  for (uint32_t i = 0; i < A_OUT; i += 8) R64(TCDM + i) = 0x5AC3A5E17B96D23CUL;
  copy_to_window(TCDM + A_IN, l_input, sizeof(l_input));
  copy_to_window(TCDM + A_SCALE, l_scale, sizeof(l_scale));
  copy_to_window(TCDM + A_BIAS, l_bias, sizeof(l_bias));
  copy_to_window(TCDM + A_SHIFTS, l_shifts, sizeof(l_shifts));
  copy_to_window(TCDM + A_PRE32, l_pre32, sizeof(l_pre32));
  copy_to_window(TCDM + A_PRE8, l_pre8, sizeof(l_pre8));

  junk(A_OUT, sizeof(l_golden));
  run(0, 0, 0, 0);
  fail += compare8("as MobileNet-V2 uses it", l_golden);

  // the sums themselves: 32 bits per channel, so four times the room per pixel
  junk(A_RAW, sizeof(l_raw) + 64);
  layer.out = A_RAW; layer.out_step = 4 * L_KOUT; layer.out_line = 4 * L_KOUT * L_W;
  run(QUANT_32, RAW_OUT, 0, 0);
  layer.out = A_OUT; layer.out_step = 0; layer.out_line = 0;
  int e = 0;
  for (uint32_t i = 0; i < sizeof(l_raw) / 4; i++) {
    int32_t got = (int32_t)R32(TCDM + A_RAW + 4*i);
    if (got != l_raw[i] && e++ < 4) { puts_("  at "); putu(i); puts_(": got "); putu((uint32_t)got); kv(" expected ", (uint32_t)l_raw[i]); }
  }
  if (R64(TCDM + A_RAW + sizeof(l_raw)) != 0xA5A5A5A5A5A5A5A5UL) { puts_("  wrote behind the output\n"); e++; }
  puts_("== sums written out unscaled, 32 bits each\n");
  kv("  wrong output words      ", e);
  kv("  accelerator cycles      ", BUSY_CYCLES);
  fail += e;

  junk(A_OUT, sizeof(l_golden));
  run(SHIFTS, 0, A_SHIFTS, 0);
  fail += compare8("a shift per output channel", l_golden_shifts);

  junk(A_OUT, sizeof(l_golden));
  run(PRELOAD | PRELOAD_32, 0, 0, A_PRE32);
  fail += compare8("sums start from 32-bit values", l_golden_pre32);

  junk(A_OUT, sizeof(l_golden));
  run(PRELOAD, 0, 0, A_PRE8);
  fail += compare8("sums start from 8-bit values", l_golden_pre8);

  junk(A_OUT, sizeof(l_golden));
  run(0, 0, 0, 0);
  fail += compare8("as MobileNet-V2 uses it, once more", l_golden);
  return fail;
}
