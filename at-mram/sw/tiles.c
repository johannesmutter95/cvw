// Runs a tiled block of layers. Input, output and quantisation parameters live in the second-level SRAM, the DMA
// moves tiles while the accelerator works on the other set of buffers. The test bench loads the memories and checks
// the result.
#include "driver.h"

typedef struct {
  layer_t    cfg;
  uint32_t   weights, flags, first, n_in;   // first: first tile of a layer, needs the previous layer's full output
  transfer_t in[5], out;
} tile_t;

#define AVERAGE_POOL (1u << 31)               // in flags: Wally does this one

#include "tiles.h"

// Average over all pixels, rounded, channel by channel. Reads eight channels at a time; sums fit 16 bits up to 257 pixels.
static void average_pool(const layer_t *l) {
  const uint64_t even = 0x00FF00FF00FF00FFUL;
  const uint32_t n = l->hin * l->win, inverse = (1u << 26) / n + 1;
  for (uint32_t c = 0; c < l->kin; c += 8) {
    uint64_t lo = 0, hi = 0, out = 0, at = TCDM + l->in + c;
    for (uint32_t p = 0; p < n; p++, at += l->kin) {
      uint64_t v = R64(at);
      lo += v & even;
      hi += (v >> 8) & even;
    }
    for (int i = 0; i < 4; i++) {
      uint64_t a = ((lo >> 16*i & 0xFFFF) + n / 2) * inverse >> 26, b = ((hi >> 16*i & 0xFFFF) + n / 2) * inverse >> 26;
      out |= (b << 8 | a) << 16*i;
    }
    R64(TCDM + l->out + c) = out;
  }
}

#include "answer.h"

int main(void) {
  platform_init();
  uint64_t busy = 0, waiting = 0, errors = 0, reads = 0, sram = 0;
  uint32_t stored[2] = {0, 0};              // tickets: last result of each set of buffers
  uint32_t ready = 0, next_ready = 0;       // tickets: input of this tile, input of the next one
#ifdef N_LAYERS
  static uint64_t begin[N_LAYERS + 1], layer_busy[N_LAYERS];
  int layer = -1;
#endif
  uint64_t start = cycle();
  for (int i = 0; i < N_TILES; i++) {
    const tile_t *t = &tiles_[i];
    if (t->first) {
      l2dma_wait_all();                     // the previous layer is complete
#ifdef N_LAYERS
      begin[++layer] = cycle();
#endif
      for (uint32_t k = 0; k < t->n_in; k++) l2dma_start(&t->in[k]);
      next_ready = l2dma_ticket[0];
    }
    ready = next_ready;
    uint64_t t0 = cycle();
    l2dma_wait(0, ready);
    l2dma_wait(TWO_WAY, stored[i & 1]);     // this output buffer is free again
    waiting += cycle() - t0;
    if (i + 1 < N_TILES && !tiles_[i + 1].first) {
      for (uint32_t k = 0; k < tiles_[i + 1].n_in; k++) l2dma_start(&tiles_[i + 1].in[k]);
      next_ready = l2dma_ticket[0];
    }
    if (t->flags & AVERAGE_POOL) {
      average_pool(&t->cfg);
      stored[i & 1] = l2dma_start(&t->out);
      continue;
    }
    run_layer(&t->cfg, t->weights, t->flags);
#ifdef N_LAYERS
    layer_busy[layer] += BUSY_CYCLES;
#endif
    busy += BUSY_CYCLES; reads += WEIGHT_READS; sram += TCDM_ACC; errors += ERRORS;
    stored[i & 1] = l2dma_start(&t->out);
  }
  l2dma_wait_all();
  uint64_t total = cycle() - start;
#ifdef N_LAYERS
  begin[N_LAYERS] = cycle();
  for (int i = 0; i < N_LAYERS; i++) {
    puts_("  layer "); putu(i + 1); puts_(": "); putu(begin[i + 1] - begin[i]); puts_(" cycles, accelerator busy "); putu(layer_busy[i]);
    puts_(", "); puts_(layer_names[i]); putch('\n');
  }
#endif
  kv("  block cycles            ", total);
  kv("  of which accelerator    ", busy);
  kv("  of which waiting for DMA before a tile ", waiting);
  kv("  256-bit reads from MRAM ", reads);
  kv("  accelerator SRAM accesses ", sram);
  if (errors) kv("  errors                  ", errors);
#ifdef N_CLASSES
  print_answer();
#endif
  return (int)errors;
}
