// Bare-metal driver for the at-MRAM subsystem: console, interrupt path and N-EUREKA jobs.
#pragma once
#include <stdint.h>

#ifndef PE_DIM
#error "PE_DIM must match the PE parameter the simulator was built with"
#endif

#define WIN        0x90000000UL
#define TCDM       (WIN + 0x000000)
#define MRAM       (WIN + 0x400000)
#define ACC        (WIN + 0x800000)
#define CTRL       (WIN + 0x810000)
#define CONSOLE    (WIN + 0x9FFFF0)
#define R32(a)     (*(volatile uint32_t *)(a))
#define R64(a)     (*(volatile uint64_t *)(a))

#define IRQ_STATUS   R64(CTRL + 0x00)
#define MRAM_LOCK    R64(CTRL + 0x08)
#define BUSY_CYCLES  R64(CTRL + 0x10)
#define WEIGHT_READS R64(CTRL + 0x18)
#define TCDM_ACC     R64(CTRL + 0x20)
#define ERRORS       R64(CTRL + 0x28)   // mistakes of the software, counted
#define ERR_INFO     R64(CTRL + 0x78)   // the first of them: kind (bits 35:32) and address; bit 63: errors raise the interrupt
#define ERR_KIND(i)  ((uint32_t)((i) >> 32) & 15)
#define ERR_IRQ      (1UL << 63)
#define FEATURES     R64(CTRL + 0x80)   // what the hardware is, see rtl/at_mram_subsystem.sv
#define F_PE_H(f)    ((uint32_t)(f) & 255)
#define F_PE_W(f)    ((uint32_t)((f) >> 8) & 255)
#define F_AHEAD(f)   ((uint32_t)((f) >> 16) & 31)
#define F_SIGNED     (1UL << 24)
#define F_EARLY      (1UL << 25)
#define F_FPGA       (1UL << 26)
#define F_MAGIC(f)   ((uint32_t)((f) >> 56))
#define READ_AHEAD   R64(CTRL + 0x68)   // MRAM words the weight port reads ahead (0 to 16, 8 after reset)
#define WEIGHT_DROPS R64(CTRL + 0x70)   // part of WEIGHT_READS: read ahead and not used
#define DMA_SRC      R64(CTRL + 0x30)
#define DMA_DST      R64(CTRL + 0x38)
#define DMA_LEN      R64(CTRL + 0x40)   // write: start, read: busy

// Wally's GPIO and PLIC: the accelerator's "done" line is wired to GPIO pin 0
#define GPIO_INPUT_EN R32(0x10060004UL)
#define GPIO_HIGH_IE  R32(0x10060028UL)
#define GPIO_HIGH_IP  R32(0x1006002CUL)
#define PLIC_PRIO(i)  R32(0x0C000000UL + 4*(i))
#define PLIC_EN_M     R32(0x0C002000UL)
#define PLIC_THR_M    R32(0x0C200000UL)
#define PLIC_CLAIM_M  R32(0x0C200004UL)
#define IRQ_GPIO 3

// One convolution layer. in/out/scale/bias are offsets in the activation SRAM.
typedef struct {
  uint32_t h, w, hin, win, kin, kout, fs, dw, pad, shift, stream;   // pad: left and right
  uint32_t in, out, scale, bias;
  uint32_t pad_top, pad_bottom;
  uint32_t stride;                              // 1 or 2; 2 needs an even kout
  uint32_t w_zero, pad_value;                   // zero point of the weights; value of padded pixels (zero point of the input)
  uint32_t in_step, in_line, out_step, out_line;   // bytes from pixel to pixel and from row to row; 0 = packed
} layer_t;

static volatile int done, error_irqs;

static void putch(char c) { R64(CONSOLE) = c; }
static void puts_(const char *s) { while (*s) putch(*s++); }
static void putu(uint64_t v) { char b[20]; int n = 0; do b[n++] = '0' + v % 10; while (v /= 10); while (n) putch(b[--n]); }
static void kv(const char *k, uint64_t v) { puts_(k); putu(v); putch('\n'); }
static uint64_t cycle(void) { uint64_t c; __asm__ volatile("csrr %0, mcycle" : "=r"(c)); return c; }

void trap_handler(uint64_t cause, uint64_t epc) {
  if (cause == ((1UL << 63) | 11)) {
    uint32_t id = PLIC_CLAIM_M;
    if (id == IRQ_GPIO) {
      uint64_t what = IRQ_STATUS;         // bit 0: job done, bit 1: an error was counted (only if ERR_IRQ is set)
      IRQ_STATUS = what;                  // drop the line first ...
      (void)IRQ_STATUS;
      for (volatile int i = 0; i < 4; i++);  // ... let it pass the GPIO synchroniser ...
      GPIO_HIGH_IP = 1;                   // ... then clear the sticky pending bit
      if (what & 2) error_irqs++;
      if (what & 1) done = 1;
    }
    PLIC_CLAIM_M = id;
    return;
  }
  puts_("unexpected trap, cause "); putu(cause); kv(" epc ", epc);
  R64(WIN + 0x9FFFF8) = 99;
  for (;;);
}

static void copy_to_window(uint64_t dst, const void *src, uint64_t bytes) {
  const uint64_t *s = src;
  for (uint64_t i = 0; i < (bytes + 7) / 8; i++) R64(dst + 8*i) = s[i];
}

// MRAM to activation SRAM, all in multiples of 32 bytes. Returns at once; dma_wait() waits for the end.
static inline void dma_start(uint32_t dst, uint32_t src, uint32_t bytes) { DMA_SRC = src; DMA_DST = dst; DMA_LEN = bytes; }
static inline void dma_wait(void) { while (DMA_LEN); }

// Queued DMA at 8 bytes per cycle, see l2_dma.sv. Returns the ticket to wait for on its channel.
// kind 0: MRAM to L1, 1: L2 to L1, 2: L1 to L2; gap: bytes left out after every 8-byte word in L1
typedef struct { uint32_t far, l1, row_bytes, stride, rows, kind, gap; } transfer_t;
#define L2DMA_ADDR   R64(CTRL + 0x48)
#define L2DMA_ROW    R64(CTRL + 0x50)
#define L2DMA_GO     R64(CTRL + 0x58)
#define L2DMA_DONE   R64(CTRL + 0x60)
// With TWO_WAY, transfers to L2 use the second channel and run next to those into L1.
#ifndef TWO_WAY
#define TWO_WAY 0
#endif
static uint32_t l2dma_ticket[2];                 // last ticket of each channel
static inline uint32_t l2dma_start(const transfer_t *t) {
  uint32_t ch = TWO_WAY && t->kind == 2;
  L2DMA_ADDR = (uint64_t)t->l1 << 32 | t->far;
  L2DMA_ROW  = (uint64_t)t->stride << 32 | t->row_bytes;
  L2DMA_GO   = (uint64_t)t->gap << 48 | (uint64_t)(ch << 2 | t->kind) << 32 | t->rows;
  return ++l2dma_ticket[ch];
}
static inline void l2dma_wait(uint32_t ch, uint32_t ticket) {
  while ((int32_t)((uint32_t)(L2DMA_DONE >> 32*ch) - ticket) < 0);
}
static inline void l2dma_wait_all(void) { l2dma_wait(0, l2dma_ticket[0]); l2dma_wait(1, l2dma_ticket[1]); }

static uint32_t tiles(uint32_t n, uint32_t t) { return (n + t - 1) / t; }
static uint32_t rem(uint32_t n, uint32_t t) { return n % t ? n % t : t; }
#define CC(hi, lo) (((uint32_t)(hi) << 16) | (uint32_t)(lo))

// NO_OFFSET: the accelerator skips its weight offset pass; only right if the weights' zero point is 0.
// SIGNED_W: the weights are stored as two's complement (real value, top bit plane negative); no offset pass either.
// EARLY_LOAD (the default, make EARLY=0 switches it off): with prefetch, the next inputs are loaded already while results are scaled and written out.
#ifdef EARLY_LOAD
#define PREFETCH_BITS (1 << 10 | 1 << 29)
#else
#define PREFETCH_BITS (1 << 10)
#endif
enum { FROM_TCDM = 0, FROM_MRAM = 1 << 9, PREFETCH = PREFETCH_BITS, NO_OFFSET = 1 << 27, SIGNED_W = 1 << 28 | 1 << 27 };

// The accelerator's 24 job registers for one layer. They depend only on the layer, not on the image, so a program
// that runs the same jobs for every image can work them out once (sw/fused.c).
static void layer_regs(const layer_t *l, uint32_t weights, uint32_t flags, uint32_t *r) {
  const uint32_t PE = PE_DIM, SUB = 32;          // PE_DIM x PE_DIM processing elements, 32 channels
  const uint32_t EDGE = l->fs - 1;              // extra input rows and columns a 3x3 kernel needs
  const uint32_t UNIT = l->fs == 1 ? 32 : 288;  // bytes for one output channel and 32 input channels
  // Stride 2: the accelerator works through the image as with stride 1, with every second PE switched off in both
  // directions. Halving the output address steps then packs the results.
  const uint32_t S = l->stride, h = (l->h - 1) * S + 1, w = (l->w - 1) * S + 1;
  const uint32_t in_step = l->in_step ? l->in_step : l->kin, in_line = l->in_line ? l->in_line : l->win * in_step;
  const uint32_t out_step = l->out_step ? l->out_step : l->kout, out_line = l->out_line ? l->out_line : l->w * out_step;
  uint32_t nki = tiles(l->kin, SUB);
  uint32_t w_d1 = 0, w_group = 0;                // depthwise: one unit per 32 channels, no strides needed
  if (!l->dw) {
    w_d1    = l->stream ? UNIT : UNIT * nki;    // next output channel
    w_group = l->stream ? UNIT * SUB : 0;       // next input group; 0 = the accelerator's built-in UNIT
  }
  // The accelerator counts right and bottom padding from the edge of its full input buffer (PE + 2), also when the
  // last patch is narrower. Pad the unused columns and rows as well, or it reads pixels outside the image.
  uint32_t right = w + EDGE - l->pad - l->win;  // 0 with stride 2 and an even input width
  uint32_t pad_r = right ? right + PE - rem(w, PE) : 0, pad_b = l->pad_bottom ? l->pad_bottom + PE - rem(h, PE) : 0;
  uint32_t padding = (uint32_t)l->pad_top << 28 | pad_r << 24 | pad_b << 20 | (uint32_t)l->pad << 16 | l->pad_value;
  uint32_t mode = l->fs == 1 ? 2 : l->dw ? 1 : 0;
  const uint32_t v[24] = {
    weights, l->in - l->pad_top * in_line - l->pad * in_step, l->out, l->scale, 0, l->bias,
    in_step, in_line, 0,                         // input strides
    32, out_step / S, out_line / S,              // output strides
    l->fs == 1 ? 32 : 36, w_d1, w_group,        // weight strides
    CC(rem(l->kout, SUB), rem(l->kin, SUB)), CC(rem(h, PE), rem(w, PE)),
    CC(rem(h, PE) + EDGE, rem(w, PE) + EDGE),
    CC(tiles(l->kout, SUB), nki), CC(tiles(h, PE), tiles(w, PE)),
    padding, -l->w_zero, 0,                  // padding, weight offset, filter mask
    (1u << 25) | (l->shift << 16) | (1u << 11) | flags | (S - 1) << 8 | (mode << 5) | (1u << 4) | 7
    // bias on, shift, no rounding, source/prefetch, kernel mode, normalise+quantise, 8-bit weights
  };
  for (int i = 0; i < 24; i++) r[i] = v[i];
}

static void start_job(const uint32_t *r) {
  // Soft clear: without it a job that follows a prefetch job hangs, because the last prefetch leaves the
  // double input buffer in a half-used state. PULP's own driver also clears before running a layer.
  R32(ACC + 0x14) = 0;
  for (volatile int i = 0; i < 10; i++);
  while ((int32_t)R32(ACC + 0x04) < 0);          // acquire a job slot
  for (int i = 0; i < 24; i++) R32(ACC + 0x20 + 4*i) = r[i];
  done = 0;
  BUSY_CYCLES = 0;                               // clears all counters
  R32(ACC + 0x00) = 0;                           // trigger
}

static void start_layer(const layer_t *l, uint32_t weights, uint32_t flags) {
  uint32_t r[24];
  layer_regs(l, weights, flags, r);
  start_job(r);
}

static void wait_layer(void) {
  for (;;) {                                     // sleep until the interrupt; no lost wake-up
    __asm__ volatile("csrc mstatus, 8");
    if (done) break;
    __asm__ volatile("wfi");
    __asm__ volatile("csrs mstatus, 8");
  }
  __asm__ volatile("csrs mstatus, 8");
}

static void run_layer(const layer_t *l, uint32_t weights, uint32_t flags) { start_layer(l, weights, flags); wait_layer(); }

// A program is compiled for one size of the array (PE_DIM) and may use the signed weights and the early loading.
// On hardware that is something else it would compute wrong results without a word, so it stops here instead.
static void check_features(uint64_t needs) {
  uint64_t f = FEATURES;
  if (F_MAGIC(f) == 0xA7 && F_PE_H(f) == PE_DIM && F_PE_W(f) == PE_DIM && (f & needs) == needs) return;
  puts_("this program does not fit this hardware: built for "); putu(PE_DIM); puts_("x"); putu(PE_DIM);
  puts_(", found "); putu(F_PE_H(f)); puts_("x"); putu(F_PE_W(f)); kv(", feature bits missing ", (needs & ~f) >> 24);
  R64(WIN + 0x9FFFF8) = 98;
  for (;;);
}

static void platform_init(void) {
#ifdef EARLY_LOAD
  check_features(F_EARLY);
#else
  check_features(0);
#endif
  // interrupt path: accelerator -> GPIO pin 0 -> PLIC -> Wally
  GPIO_INPUT_EN = 1; GPIO_HIGH_IP = 1; GPIO_HIGH_IE = 1;
  PLIC_PRIO(IRQ_GPIO) = 1; PLIC_THR_M = 0; PLIC_EN_M = 1u << IRQ_GPIO;
  __asm__ volatile("csrs mie, %0" :: "r"(1UL << 11));
  __asm__ volatile("csrs mstatus, 8");
}
