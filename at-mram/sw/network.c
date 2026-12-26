// Runs a small network layer by layer on N-EUREKA from Wally and compares where the weights are:
//   1. in the MRAM, where they stay
//   2. MRAM as plain storage: a DMA copies them into the activation SRAM before every layer
//   3. the same, but the DMA already copies the next layer's weights while a layer runs (two buffers)
//   4. in main memory, copied into the activation SRAM by Wally before every layer
//   5. already in the activation SRAM, all of them, copied beforehand and not counted
#include "driver.h"
#include "network.h"

#define M_WEIGHT 0x1000   // weights inside the MRAM

enum { IN_MRAM, DMA_EACH, DMA_AHEAD, COPY_EACH, IN_SRAM };

// bit mask of the variants to run; the simulator runs on one core, so several can run in parallel processes
#ifndef VARIANTS
#define VARIANTS 31
#endif

static uint64_t t_layer[N_LAYERS], t_copy[N_LAYERS], t_busy[N_LAYERS];

static int run_network(const char *name, int where) {
  for (uint32_t i = A_ACT_BEGIN; i < A_ACT_END; i += 8) R64(TCDM + i) = 0xA5A5A5A5A5A5A5A5UL;
  for (uint32_t i = 0; i < 2 * STAGE_BYTES; i += 8) R64(TCDM + A_STAGING + i) = 0xA5A5A5A5A5A5A5A5UL;
  uint64_t reads = 0, sram = 0, errors = 0;
  for (int i = 0; i < N_LAYERS; i++) {
    uint64_t t0 = cycle();
    uint32_t weights = M_WEIGHT + net[i].weight_at, flags = FROM_MRAM;
    if (where == COPY_EACH) {
      copy_to_window(TCDM + A_STAGING, net[i].weight, net[i].weight_bytes);
      weights = A_STAGING; flags = FROM_TCDM;
    } else if (where == DMA_EACH) {
      dma_start(A_STAGING, weights, net[i].weight_bytes);
      dma_wait();
      weights = A_STAGING; flags = FROM_TCDM;
    } else if (where == DMA_AHEAD) {
      if (i == 0) dma_start(A_STAGING, weights, net[i].weight_bytes);
      dma_wait();                                   // this layer's weights
      if (i + 1 < N_LAYERS)
        dma_start(A_STAGING + ((i + 1) & 1) * STAGE_BYTES, M_WEIGHT + net[i + 1].weight_at, net[i + 1].weight_bytes);
      weights = A_STAGING + (i & 1) * STAGE_BYTES; flags = FROM_TCDM;
    } else if (where == IN_SRAM) {
      weights = A_ALL_WEIGHTS + net[i].weight_at; flags = FROM_TCDM;
    } else flags |= PREFETCH;
    uint64_t t1 = cycle();
    run_layer(&net[i].cfg, weights, flags);
    t_copy[i] = t1 - t0;
    t_layer[i] = cycle() - t0;
    t_busy[i] = BUSY_CYCLES; reads += WEIGHT_READS; sram += TCDM_ACC; errors += ERRORS;
  }
  uint64_t total = 0, copy = 0, busy = 0, wrong = 0;
  puts_("== "); puts_(name); putch('\n');
  for (int i = 0; i < N_LAYERS; i++) {
    uint64_t bad = 0;
    for (uint32_t k = 0; k < net[i].out_bytes; k += 8) {      // eight bytes per bus access, compared one by one
      uint64_t got = R64(TCDM + net[i].cfg.out + k);
      for (uint32_t b = 0; b < 8 && k + b < net[i].out_bytes; b++) bad += (uint8_t)(got >> 8*b) != net[i].golden[k + b];
    }
    puts_("  "); puts_(net[i].name); puts_(": total "); putu(t_layer[i]); puts_(", copy "); putu(t_copy[i]);
    puts_(", accelerator "); putu(t_busy[i]); kv(", wrong bytes ", bad);
    total += t_layer[i];                            // reading the counters between layers is left out
    copy += t_copy[i]; busy += t_busy[i]; wrong += bad;
  }
  kv("  network cycles          ", total);
  kv("  of which copying        ", copy);
  kv("  of which accelerator    ", busy);
  kv("  256-bit reads from MRAM ", reads);
  kv("  accelerator SRAM accesses ", sram);
  kv("  wrong output bytes      ", wrong);
  if (errors) kv("  MRAM errors             ", errors);
  return (int)(wrong + errors);
}

int main(void) {
  int fail = 0;
  platform_init();
  for (int i = 0; i < N_LAYERS; i++) {
    copy_to_window(MRAM + M_WEIGHT + net[i].weight_at, net[i].weight, net[i].weight_bytes);
    copy_to_window(TCDM + net[i].cfg.scale, net[i].scale, net[i].cfg.kout);
    copy_to_window(TCDM + net[i].cfg.bias, net[i].bias, 4 * net[i].cfg.kout);
  }
  MRAM_LOCK = 1;                                  // programmed once, never written again
  copy_to_window(TCDM + A_INPUT, n_input, sizeof(n_input));

  if (VARIANTS >> IN_MRAM & 1) fail += run_network("weights stay in MRAM", IN_MRAM);
  if (VARIANTS >> DMA_EACH & 1) fail += run_network("weights copied from MRAM to SRAM by DMA before each layer", DMA_EACH);
  if (VARIANTS >> DMA_AHEAD & 1) fail += run_network("weights copied from MRAM to SRAM by DMA during the previous layer", DMA_AHEAD);
  if (VARIANTS >> COPY_EACH & 1) fail += run_network("weights copied from main memory to SRAM by Wally", COPY_EACH);
  for (int i = 0; i < N_LAYERS && VARIANTS >> IN_SRAM & 1; i++)
    copy_to_window(TCDM + A_ALL_WEIGHTS + net[i].weight_at, net[i].weight, net[i].weight_bytes);
  if (VARIANTS >> IN_SRAM & 1) fail += run_network("all weights already in SRAM", IN_SRAM);
  return fail;
}
