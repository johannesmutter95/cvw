// Runs the program that model/gen_fused.py made of the trained network: a list of accelerator jobs and DMA transfers whose
// order, L1 addresses and dependencies are fixed. The test bench loads the memories and checks the result.
#include "driver.h"

typedef struct {
  layer_t  cfg;
  uint32_t weights, flags;
  int32_t  layer;                           // -1: no accelerator job, only transfers
  uint32_t wait[2];                         // before the job: tickets that must be complete, for each DMA channel
  uint32_t first;                           // first transfer; they follow each other in this order:
  uint32_t n_pre, pre_wait;                 //   needed by this job itself, after ticket pre_wait of the channel to L2
  uint32_t n_with, with_wait;               //   for later jobs, start together with this one
  uint32_t n_end;                           //   results, start when the job is complete
} job_t;

#include "tiles.h"
#include "answer.h"

// The queue of each channel holds 16 transfers
static inline void start(const transfer_t *t) {
  uint32_t ch = TWO_WAY && t->kind == 2;
  l2dma_wait(ch, l2dma_ticket[ch] - 14);
  l2dma_start(t);
}

int main(void) {
  platform_init();
#ifdef AHEAD
  READ_AHEAD = AHEAD;   // make ... AHEAD=0 switches the read-ahead of weights off
#endif
  uint64_t busy = 0, waiting = 0, errors = 0, reads = 0, sram = 0, drops = 0;
  uint64_t first_error = 0;
  int error_layer = 0;
  static uint64_t layer_busy[N_LAYERS], layer_wait[N_LAYERS], layer_cycles[N_LAYERS];
  // The job registers are the same for every image: worked out once here, outside the time of an image.
  static uint32_t regs[N_JOBS][24];
  for (int i = 0; i < N_JOBS; i++) if (jobs_[i].layer >= 0) layer_regs(&jobs_[i].cfg, jobs_[i].weights, jobs_[i].flags, regs[i]);
  uint64_t begin = cycle(), last = begin;
  for (int i = 0; i < N_JOBS; i++) {
    const job_t *j = &jobs_[i];
    const transfer_t *t = &moves_[j->first];
    uint64_t t0 = cycle();
    if (j->n_pre) {
      l2dma_wait(1, j->pre_wait);
      for (uint32_t k = 0; k < j->n_pre; k++) start(t++);
    }
    l2dma_wait(0, j->wait[0]);
    l2dma_wait(1, j->wait[1]);
    uint64_t t1 = cycle();
    if (j->layer >= 0) start_job(regs[i]);
    if (j->n_with) {
      l2dma_wait(1, j->with_wait);
      for (uint32_t k = 0; k < j->n_with; k++) start(t++);
    }
    if (j->layer < 0) continue;
    wait_layer();
    for (uint32_t k = 0; k < j->n_end; k++) start(t++);
    uint64_t b = BUSY_CYCLES, now = cycle();
    busy += b; reads += WEIGHT_READS; drops += WEIGHT_DROPS; sram += TCDM_ACC; errors += ERRORS; waiting += t1 - t0;
    if (!first_error) { first_error = ERR_INFO; error_layer = j->layer; }
    layer_busy[j->layer] += b; layer_wait[j->layer] += t1 - t0; layer_cycles[j->layer] += now - last;
    last = now;
  }
  l2dma_wait_all();
  uint64_t total = cycle() - begin;
  for (int i = 0; i < N_LAYERS; i++) {
    puts_("  layer "); putu(i + 1); puts_(": "); putu(layer_cycles[i]); puts_(" cycles, accelerator busy "); putu(layer_busy[i]);
    puts_(", waiting "); putu(layer_wait[i]); puts_(", "); puts_(layer_names[i]); putch('\n');
  }
  kv("  block cycles            ", total);
  kv("  of which accelerator    ", busy);
  kv("  of which waiting for DMA before a job ", waiting);
  kv("  256-bit reads from MRAM ", reads);
  kv("  of which read ahead and not used ", drops);
  kv("  accelerator SRAM accesses ", sram);
  if (errors) kv("  errors                  ", errors);
  if (first_error) {
    puts_("  first error: kind "); putu(ERR_KIND(first_error)); puts_(" at address "); putu((uint32_t)first_error); kv(" in layer ", error_layer + 1);
  }
  print_answer();
  return (int)errors;
}
