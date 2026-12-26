// run_f2.c - runs the at-MRAM design on an Amazon EC2 F2 instance: loads the memories, starts Wally, prints its
// console and compares the second-level SRAM with the reference.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
//   sudo ./run_f2 [-s slot] [-m mram.bin] [-i l2.bin] [-e l2_expect.bin] [-t seconds]
//     -m   weights and program. The MRAM keeps them, so later runs with other photos do not need it.
//     -i   photo and parameters; needed for every run, because a run overwrites the second-level SRAM
//     -e   expected content of the second-level SRAM after the run
// Exit code 0 only if the program ended with 0, no console output was lost and everything compared is equal.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include "fpga_mgmt.h"
#include "fpga_pci.h"

enum {
  MRAM = 0x0000000, MRAM_BYTES = 4 << 20, L2 = 0x0400000, L2_BYTES = 2 << 20,
  ID = 0x0600000, RUN = 0x0600004, STATUS = 0x0600008, EXIT_CODE = 0x060000C, CONSOLE = 0x0600010,
  CYCLES_LO = 0x0600014, CYCLES_HI = 0x0600018, BUILD = 0x060001C
};
enum { DONE = 1, LOST = 2, AWAKE = 4 };

static pci_bar_handle_t bar = PCI_BAR_HANDLE_INIT;

static void die(const char *what) { fprintf(stderr, "run_f2: %s\n", what); exit(2); }
static void poke(uint32_t add, uint32_t v) { if (fpga_pci_poke(bar, add, v)) die("write to the FPGA failed"); }
static uint32_t peek(uint32_t add) { uint32_t v; if (fpga_pci_peek(bar, add, &v)) die("read from the FPGA failed"); return v; }
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + 1e-9 * t.tv_nsec; }

static uint32_t *read_file(const char *name, size_t bytes) {
  uint32_t *data = malloc(bytes);
  FILE *f = fopen(name, "rb");
  if (!f) { perror(name); exit(2); }
  if (!data || fread(data, 1, bytes, f) != bytes || fgetc(f) != EOF) {
    fprintf(stderr, "run_f2: %s does not have %zu bytes\n", name, bytes);
    exit(2);
  }
  fclose(f);
  return data;
}

static void load(const char *name, uint32_t at, size_t bytes) {
  uint32_t *data = read_file(name, bytes);
  double t = now();
  for (size_t i = 0; i < bytes / 4; i += 2) {      // lower half of each 64-bit word first
    poke(at + 4 * i, data[i]);
    poke(at + 4 * i + 4, data[i + 1]);
  }
  // Writes are posted. Reading back a few words waits for the last one and catches a dead connection.
  for (size_t i = 0; i < bytes / 4; i += bytes / 4 / 64 + 1)
    if (peek(at + 4 * i) != data[i]) die("a word read back from the FPGA is not the one that was written");
  if (peek(at + bytes - 4) != data[bytes / 4 - 1]) die("the last word read back is not the one that was written");
  printf("loaded %s in %.2f s\n", name, now() - t);
  free(data);
}

static void drain_console(void) {
  uint32_t c;
  while ((c = peek(CONSOLE)) & 0x100) putchar(c & 0xFF);
  fflush(stdout);
}

static void wait_status(uint32_t mask, uint32_t value) {
  for (int i = 0; i < 1000; i++) if ((peek(STATUS) & mask) == value) return;
  die("Wally's reset does not follow the RUN register");
}

int main(int argc, char **argv) {
  const char *mram = 0, *l2 = 0, *expect = 0;
  int slot = 0, o;
  double limit = 10;
  while ((o = getopt(argc, argv, "s:m:i:e:t:")) != -1) switch (o) {
    case 's': slot = atoi(optarg); break;
    case 'm': mram = optarg; break;
    case 'i': l2 = optarg; break;
    case 'e': expect = optarg; break;
    case 't': limit = atof(optarg); break;
    default: die("usage: run_f2 [-s slot] [-m mram.bin] [-i l2.bin] [-e l2_expect.bin] [-t seconds]");
  }
  if (fpga_mgmt_init()) die("cannot start Amazon's FPGA library (run with sudo?)");
  if (fpga_pci_attach(slot, FPGA_APP_PF, APP_PF_BAR0, 0, &bar)) die("cannot reach the FPGA (run with sudo, image loaded?)");
  if (peek(ID) != 0x4D52414D) die("the FPGA does not hold this design");
  uint32_t build = peek(BUILD);
  double mhz = 250.0 / (build >> 8 & 0xFF);
  printf("%ux%u processing elements, %.1f MHz\n", build & 0xFF, build & 0xFF, mhz);

  poke(RUN, 0);
  wait_status(AWAKE, 0);
  if (mram) load(mram, MRAM, MRAM_BYTES);
  if (l2) load(l2, L2, L2_BYTES);

  poke(RUN, 1);
  double start = now();
  uint32_t status;
  do {
    drain_console();
    status = peek(STATUS);
    if (now() - start > limit) {
      drain_console();
      poke(RUN, 0);
      die("the program did not end in time");
    }
  } while (!(status & DONE));
  drain_console();
  status = peek(STATUS);
  uint32_t code = peek(EXIT_CODE);
  uint64_t cycles = peek(CYCLES_LO);
  cycles |= (uint64_t)peek(CYCLES_HI) << 32;
  printf("exit code %u after %llu cycles (%.1f ms, start-up and printing included)\n", code, (unsigned long long)cycles,
         cycles / mhz / 1000);
  poke(RUN, 0);
  wait_status(AWAKE, 0);

  size_t bad = 0;
  if (expect) {
    uint32_t *data = read_file(expect, L2_BYTES);
    for (size_t i = 0; i < L2_BYTES / 4; i++) bad += peek(L2 + 4 * i) != data[i];
    printf("second-level SRAM: %zu of %d words differ from the reference\n", bad, L2_BYTES / 4);
    free(data);
  }
  if (status & LOST) printf("console characters were lost\n");
  fpga_pci_detach(bar);
  int ok = !code && !bad && !(status & LOST);
  printf("%s\n", ok ? "PASS" : "FAIL");
  return !ok;
}
