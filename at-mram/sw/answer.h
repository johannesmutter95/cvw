// Prints the five best classes of the trained network
#pragma once
#include "driver.h"

#ifdef N_CLASSES
static void print_answer(void) {
  const transfer_t back = {RESULT_AT, 0x1000, (N_CLASSES + 7) & ~7, 0, 1, 1};
  l2dma_start(&back);
  l2dma_wait_all();
  static uint8_t y[N_CLASSES];
  for (int i = 0; i < N_CLASSES; i++) y[i] = *(volatile uint8_t *)(TCDM + 0x1000 + i);
  puts_("answer: class ");
  for (int k = 0; k < 5; k++) {
    int best = 0;
    for (int i = 1; i < N_CLASSES; i++) if (y[i] > y[best]) best = i;
    if (k) puts_(", ");
    putu(best); puts_(" ("); putu(y[best]); putch(')');
    y[best] = 0;
  }
  putch('\n');
}
#endif
