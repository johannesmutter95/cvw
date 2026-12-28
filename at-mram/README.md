# Wally + at-MRAM compute: simulation

Wally (rv64gc, the sources of this repository, unmodified) starts convolution layers (1x1, 3x3 or depthwise 3x3) on PULP's
N-EUREKA accelerator. The weights come from an MRAM model over their own 256-bit read-only port. The design follows
ETH Zürich's Siracusa chip (https://pulp-platform.org/siracusa/), with Wally in place of its cores.

This directory holds everything that is not Wally: the memory subsystem (`rtl/`), the Wally configuration (`config/`),
the programs Wally runs (`sw/`), the Python reference models and generators (`model/`), patches for the PULP sources
(`patches/`, the sources themselves are downloaded by `make deps`), and the Amazon EC2 F2 version (`aws/`).

## Where it stands

Trained 8-bit MobileNet-V2 on one photo, complete network, results bit-identical to the Python model
(`make mobilenet`, default settings, one-way DMA):

| Cycles per photo | Weights stay in MRAM | Weights copied by DMA | saved | at 360 MHz, in MRAM |
|---|---|---|---|---|
| 6x6 processing elements | 1,831,434 | 3,080,447 | 41% | 5.1 ms |
| 4x4 processing elements | 2,737,716 | 3,862,596 | 29% | 7.6 ms |

The Siracusa paper reports 7.3 ms and 27% for its 6x6 chip. Read the comparison with care: the lead comes from the memory
flow described in "Keeping data in L1 between layers", this is a simulation with an ideal second-level memory, and
360 MHz has not been shown for this design. With the paper's own memory flow (`FLOW=layers`) this design takes 8.2 ms.
The sections below were written in the order the work happened, and each table shows the state at that time.

`make check` runs one layer of every kind in about a minute and runs on every push (`.github/workflows/at-mram.yml`);
the whole photo runs nightly (`make check-photo`).

    Wally --AHB 64 bit--> at_mram_subsystem
                            |- control registers, "done" line -> GPIO pin 0 -> PLIC -> Wally
                            |- activation SRAM, 256 KiB, 16 banks  <--288 bit--> N-EUREKA (4x4 or 6x6 PEs)
                            `- MRAM model, 4 MiB                    --256 bit--> N-EUREKA weights

## Run

Needs Verilator (tested with commit 60f166e1, the one Wally pins; 5.020 from Ubuntu is too old for Wally),
`riscv64-unknown-elf-gcc` (Ubuntu's `gcc-riscv64-unknown-elf` package is enough), Python 3 with numpy, and git.
Wally's own tool chain and `setup.sh` are not needed.

    make deps                      # pinned PULP sources + the patches, into deps/
    make check                     # one layer of every kind, about a minute after the first build
    make check-tiles               # four tiled blocks through the second-level memory and its DMA
    make check-tcdm                # the activation memory alone, see "Tests of the tests"
    make check-regs                # the registers: values after reset, read back, writes while a copy runs
    make check-reset               # a reset in the middle of a job, six times; the program must pass afterwards
    make check-modes               # N-EUREKA modes MobileNet-V2 never uses: unscaled sums, shift per channel, preloaded sums
    make check-same                # with their options off, our N-EUREKA patches must not show: cycle by cycle against a build without them
    make prove                     # proofs for the arbiter of the activation memory (pip install yowasp-yosys z3-solver)
    make check-model               # the cycle model against 422 simulated layers
    model/cycles.py --kernel 3 --height 14 --width 14 --kin 96 --kout 96   # cycles of a layer without simulating it
    make coverage                  # which lines of rtl/ no test reaches (a quarter of an hour)
    make check JITTER=1            # the same checks with random memory timing, see "Tests of the tests"
    make run                       # 8x8 pixels, 64 -> 64 channels
    make run H=7 W=5 KIN=40 KOUT=24 SEED=3
    make run KERNEL=3 PAD=1        # 3x3; KERNEL=3dw for depthwise; H and W are the output size
    make run KERNEL=3 PAD=1 STRIDE=2 # stride 2, needs an even KOUT
    make run LAYOUT=vendor         # weights in N-EUREKA's original order, for comparison
    make run H=4 W=4 CPU_REF=1     # also runs the layer in plain C on Wally
    make run AHEAD=0               # without reading weights ahead from the MRAM (0 to 16 words, default 8)
    make run SIGNED=1              # weights as two's complement, the accelerator skips its weight offset pass
    make net                       # 7-layer network, back to back (SIZE=16 SEED=1)
    make net NET=bottleneck SIZE=7 # MobileNet-V2 style layers
    make tiles STAGE=7x160 WEIGHTS=dma  # part of MobileNet-V2 with the paper's memory flow (or WEIGHTS=mram)
    make net PE=6 VARIANTS=3       # PE=6: 6x6 processing elements as in Siracusa, works with every target.
                                   # Slow (up to 40 minutes for all variants); VARIANTS picks some, see sw/network.c

The first build takes several minutes. A run exits non-zero if any output byte differs from the reference.

## What a run does

1. Wally writes the weights into the MRAM, locks it, reads it back, and checks that a write is refused.
2. Wally copies inputs and quantisation parameters into the activation SRAM.
3. It runs the layer three times: weights from MRAM with and without input prefetch, then weights from the
   activation SRAM over the shared port.
4. It sleeps until the accelerator's interrupt and compares every output byte with the reference, which
   `model/gen_layer.py` computes with plain integer numpy.

## Results with 4x4 processing elements (accelerator busy cycles, all outputs matched)

"Old order" is N-EUREKA's original weight layout, "new order" the one used by default now.

| Layer (HxW, in->out) | MRAM + prefetch, old order | MRAM + prefetch, new order | MRAM, new order | Shared SRAM port |
|---|---|---|---|---|
| 1x1, 4x4, 32->32 | 120 | 120 | 120 | 115 |
| 1x1, 7x5, 40->24 | 710 | 528 | 675 | 635 |
| 1x1, 4x4, 64->64 | 443 | 320 | 383 | 363 |
| 1x1, 8x8, 32->64 | 806 | 806 | 953 | 913 |
| 1x1, 8x8, 64->64 | 1702 | 1214 | 1529 | 1449 |
| 1x1, 8x8, 96->64 | 1622 | 1622 | 2105 | 1985 |
| 1x1, 8x8, 128->64 | 3014 | 2030 | 2681 | 2521 |
| 3x3 padded, 8x8, 32->64 | 2874 | 2874 | 3161 | 2865 |
| 3x3 padded, 8x8, 64->64 | 5819 | 5330 | 5945 | 5353 |
| 3x3 padded, 8x8, 96->64 | 7786 | 7786 | 8729 | 7841 |
| 3x3 depthwise padded, 8x8, 64 | 826 | 826 | 1113 | 1121 |

- The SRAM column assumes the weights are already in the SRAM; copying them there is not counted.
- Plain C on Wally needs 549,716 cycles for 1x1, 4x4, 64->64 and 939,747 for 3x3 padded, 4x4, 32->32
  (accelerator: 320 and 396, without set-up time). The C code is simple and not tuned.

### Weight order

N-EUREKA reads all output channels of one group of 32 input channels before the next group. Its original layout
stores the groups interleaved, so an even number of groups always hits the same one of the two MRAM halves and the
port delivers one word every two cycles. The new order stores weights exactly as they are read. Every read is then
consecutive and the port delivers one word per cycle. Cost: the number of output channels is padded to a
multiple of 32 in memory, and tools that pack weights for N-EUREKA must use this order.

### 3x3 weights over the 256-bit port

A 3x3 weight word is 288 bits (9 positions x 32 channels). `rtl/weight_port_adapter.sv` reads them, stored back to
back, over the 256-bit port and keeps the last MRAM word: eight weight words cost nine reads. This limit is why
standard 3x3 layers run at about the same speed from MRAM as from the 288-bit SRAM port.

## Small network, back to back

`make net` runs seven layers (3x3, depthwise 3x3 and 1x1; 35,712 weight bytes; 5.7 million multiplications) on a
16x16x3 input. Each layer uses the previous layer's output. Weights are random, so it classifies nothing.
Every output byte of every layer matched. Cycles are measured by Wally per layer and added up, including set-up of
each job, copying and the interrupt; checking outputs and reading counters is not included.

| Weights | 16x16 input (`make net`) | 8x8 input (`make net SIZE=8 SEED=3`) |
|---|---|---|
| Stay in MRAM | 34,947 | 12,515 |
| MRAM as storage, DMA copies them into SRAM before each layer | 39,853 | 14,370 |
| Same, DMA copies during the previous layer (two buffers) | 39,046 | 13,611 |
| In main memory, copied into SRAM by Wally before each layer | 79,994 | 54,556 |
| All already in SRAM (needs 35,712 bytes of it) | 38,455 | 13,051 |
| SRAM accesses for a run, weights in MRAM | 8,496 | 2,104 |
| SRAM accesses for a run, DMA (accelerator 24,400 / 6,080, plus 1,116 DMA writes) | 25,516 | 7,196 |

- Against a DMA, computing from MRAM saves 8 to 13% of the cycles here. The larger effect is on the SRAM: about 70%
  fewer accesses, and no weight buffers (18,432 bytes, or twice that when copying ahead).
- The accelerator accesses are 288 bits wide, the DMA writes 256 bits. This is an activity count, not an energy figure.
- `rtl/mram_dma.sv` copies 32 bytes per cycle at best and shares the MRAM read port and the accelerator's SRAM port,
  where the accelerator has priority. It only copies weights from MRAM to SRAM; Wally still loads inputs,
  scale and bias values.
- Not counted in any row: programming the MRAM once, and loading scale and bias values into SRAM.

## 6x6 processing elements

Eight layer shapes (1x1, 3x3 and depthwise, with and without padding, stride 2, partial patches) matched byte for byte.
Network runs, total cycles, all outputs matched. "Bottleneck" is two MobileNet-V2 style blocks (1x1 64->384, 3x3
depthwise 384, 1x1 384->64; 105,216 weight bytes) on 7x7 pixels, MobileNet-V2's last resolution.

| Network | PEs | Weights stay in MRAM | DMA before each layer | DMA during previous layer | Already in SRAM |
|---|---|---|---|---|---|
| Small, 16x16 | 4x4 | 34,947 | 39,853 | 39,046 | 38,455 |
| Small, 16x16 | 6x6 | 24,189 | 29,182 | 28,429 | 27,852 |
| Small, 8x8 | 4x4 | 12,515 | 14,370 | 13,611 | 13,051 |
| Small, 8x8 | 6x6 | 11,121 | 13,468 | 12,717 | 12,164 |
| Bottleneck, 7x7 | 4x4 | 38,046 | 51,305 | 48,894 | 47,866 |
| Bottleneck, 7x7 | 6x6 | 41,506 | 62,800 | 60,345 | 59,334 |

- At 6x6, MRAM saves 17 to 34% against a DMA copy before each layer and 13 to 31% against copying ahead.
- The 7x7 bottleneck is slower at 6x6 than at 4x4. 7x7 pixels need four patches either way, and N-EUREKA always
  loads a full patch, 36 pixels instead of 16.
- SRAM accesses including DMA writes, 6x6: small 16x16 8,892 against 18,954; bottleneck 24,856 against 41,200.
- These runs copy weights at 32 bytes per cycle and leave activations in place. The next section uses the paper's
  slower DMA and moves activations too.
- Totals can differ by up to 2% after a rebuild, because the control program's code layout changes. The
  accelerator's own cycles stay the same.

## MobileNet-V2 with the paper's memory flow

`make tiles` runs one part of MobileNet-V2 at 224x224, mostly an inverted bottleneck (1x1, 3x3 depthwise, 1x1).
Activations and quantisation parameters live in a 2 MiB second-level SRAM. `rtl/l2_dma.sv` moves tiles to and from
the 256 KiB accelerator SRAM at 8 bytes per cycle (the paper: 23 Gbit/s at 360 MHz), while the accelerator works on
the other set of buffers. Weights stay in the MRAM or are copied from it by the same DMA. `model/gen_tiles.py` picks
the tile sizes for each variant with the same cost estimate. The test bench loads the memories and compares the whole
second-level SRAM with the reference afterwards; it matched in all 60 runs.

| Part (pixels, channels) | Occurs | 4x4: MRAM | 4x4: DMA | saved | 6x6: MRAM | 6x6: DMA | saved |
|---|---|---|---|---|---|---|---|
| first convolution, 3x3 stride 2 (`first`) | 1 | 1,104,512 | 1,118,030 | 1% | 540,280 | 587,175 | 8% |
| 112x112, 32 to 16 (`112x32`) | 1 | 237,371 | 255,852 | 7% | 231,937 | 236,835 | 2% |
| 112x112, 16 to 24, stride 2 (`112x16s2`) | 1 | 601,883 | 722,393 | 17% | 564,707 | 603,260 | 6% |
| 56x56, 24 (`56x24`) | 1 | 351,282 | 413,154 | 15% | 324,662 | 349,982 | 7% |
| 56x56, 24 to 32, stride 2 (`56x24s2`) | 1 | 248,072 | 316,239 | 22% | 220,439 | 242,418 | 9% |
| 28x28, 32 (`28x32`) | 2 | 118,863 | 137,408 | 13% | 111,680 | 122,879 | 9% |
| 28x28, 32 to 64, stride 2 (`28x32s2`) | 1 | 92,258 | 114,544 | 19% | 81,203 | 93,238 | 13% |
| 14x14, 64 (`14x64`) | 3 | 91,310 | 114,881 | 21% | 74,682 | 95,296 | 22% |
| 14x14, 64 to 96 (`14x64to96`) | 1 | 101,949 | 130,177 | 22% | 80,091 | 106,627 | 25% |
| 14x14, 96 (`14x96`) | 2 | 161,194 | 208,375 | 23% | 127,751 | 172,000 | 26% |
| 14x14, 96 to 160, stride 2 (`14x96s2`) | 1 | 121,652 | 165,566 | 27% | 103,675 | 146,399 | 29% |
| 7x7, 160 (`7x160`) | 2 | 96,882 | 136,920 | 29% | 102,278 | 167,114 | 39% |
| 7x7, 160 to 320 (`7x160to320`) | 1 | 128,891 | 183,538 | 30% | 134,173 | 227,004 | 41% |
| last 1x1 convolution, 320 to 1280 (`last`) | 1 | 95,848 | 135,010 | 29% | 99,199 | 171,157 | 42% |
| classifier, 1280 to 1000 (`classifier`) | 1 | 67,113 | 217,565 | 69% | 68,096 | 241,922 | 72% |
| **All of the above** | | 4,178,639 | 5,082,117 | 18% | 3,355,926 | 4,215,891 | 20% |

- The last row is calculated: each part runs on its own and is counted as often as it occurs in the network.
- The gain is largest where there are the most weights per pixel. The first convolution takes 14 to 26% of the time
  and has only 864 weights, so it dilutes the total.
- The paper reports 27% for the whole network, see below.
- Input prefetch is only on when weights come from MRAM; with weights in the SRAM both would share one port.
- At 7x7 the 6x6 array is slower than the 4x4 array: both need 2x2 patches, and each patch takes longer at 6x6.
- Left out: additions at the end of residual blocks and average pooling, which cost the same in both variants.
  Weights and inputs are random here; see below for the complete trained network.
- Stride 2 uses N-EUREKA's strided mode, which switches off three of four PEs. Such a layer takes as long as with
  stride 1 on the same input. `sw/driver.h` halves the output address steps, so that the results are stored packed.

### Two-way DMA

`make tiles DMA_WAYS=2` lets the DMA bring tiles in and take results out at the same time, 8 bytes per cycle each way.
A bus with separate read and write channels, such as AXI, allows that. All 60 runs matched. The second-level SRAM
serves both directions without conflicts here; real banks would sometimes collide.

| Part | 4x4: MRAM | 4x4: DMA | saved | 6x6: MRAM | 6x6: DMA | saved |
|---|---|---|---|---|---|---|
| `first` | 1,104,725 | 1,118,226 | 1% | 540,573 | 587,487 | 8% |
| `112x32` | 180,616 | 219,343 | 18% | 170,409 | 179,028 | 5% |
| `112x16s2` | 571,741 | 710,246 | 20% | 503,449 | 547,246 | 8% |
| `56x24` | 304,273 | 377,148 | 19% | 264,939 | 298,990 | 11% |
| `56x24s2` | 238,328 | 301,357 | 21% | 201,744 | 223,623 | 10% |
| `28x32` | 110,689 | 136,281 | 19% | 96,039 | 109,188 | 12% |
| `28x32s2` | 91,600 | 115,045 | 20% | 81,288 | 90,549 | 10% |
| `14x64` | 91,535 | 115,253 | 21% | 68,928 | 95,454 | 28% |
| `14x64to96` | 102,173 | 130,506 | 22% | 74,342 | 106,718 | 30% |
| `14x96` | 156,176 | 208,503 | 25% | 119,453 | 167,272 | 29% |
| `14x96s2` | 122,099 | 166,217 | 27% | 102,377 | 146,898 | 30% |
| `7x160` | 96,498 | 137,480 | 30% | 101,865 | 167,593 | 39% |
| `7x160to320` | 128,510 | 184,033 | 30% | 133,752 | 227,385 | 41% |
| `last` | 95,881 | 135,204 | 29% | 99,206 | 170,825 | 42% |
| `classifier` | 67,182 | 219,388 | 69% | 68,165 | 243,667 | 72% |
| **All of the above** | 4,008,459 | 4,987,000 | 20% | 3,081,742 | 3,996,884 | 23% |

- The whole network gets 8% faster at 6x6 with weights in MRAM, and 5% faster with weights copied. The copied weights
  use the inbound direction, so that variant gains less.
- Where the 3,081,742 cycles (6x6, MRAM) go: accelerator busy 72%, waiting for activations 17%, the rest (job set-up,
  interrupts, waiting at the end of a layer) 11%.

## Trained MobileNet-V2 on real images

    pip install tflite pillow
    scripts/fetch_model.sh                               # TensorFlow's 8-bit MobileNet-V2, into deps/
    make mobilenet IMAGE=photo.jpg                       # about 4 minutes at 4x4, 5 at 6x6
    make mobilenet IMAGE=photo.jpg PE=6 WEIGHTS=dma DMA_WAYS=2

This runs the complete network as one program: 53 convolutions (classifier included), 10 residual additions and the average
pooling. Wally prints the five best classes. The test bench compares the second-level SRAM with the reference in `model/mobilenet.py`.

- **Accuracy.** On 1,000 ImageNet photos, one per class (https://github.com/EliSchwartz/imagenet-sample-images), the Python
  model of the hardware gets 844 right (962 within the best five). The original model gets 850 (963). They agree on the
  first answer for 977 photos. These photos probably come from the training set, so do not read this as the model's
  accuracy on new photos.
- **Simulation.** 11 of these photos ran through the simulated hardware at 4x4. All results were bit-identical to the
  Python model, and 9 were classified correctly. One photo also ran at 6x6.
- **Number format.** N-EUREKA multiplies by an 8-bit scale, TensorFlow by a 32-bit one. That is the only approximation. Zero
  points and rounding go into the bias.
- **Additions** run on N-EUREKA as 1x1 layers from 2C to C channels. The two operands are stored side by side, which
  the layers that produce them do by leaving gaps in L2.
- **Average pooling** runs on N-EUREKA as two depthwise 3x3 layers in the default flow (24,000 cycles with their set-up). They add
  up 3x3 windows, then the nine windows that cover the 7x7 pixels once. Two scales of 8 bits replace the division by 49, so an
  average can differ from the exact one by one step. On the 1,000 photos this changes nothing: again 844 and 962 right.
  With `FLOW=layers` it runs on Wally (115,000 cycles).

`make mobilenet` has two memory flows. `FLOW=fused`, the default, is described in "Keeping data in L1 between layers" below.
`FLOW=layers` moves the input and output of every layer through L2, as we understand the paper. Everything in this section up to
"Keeping data in L1" was measured with `FLOW=layers`.

Cycles for one photo, everything included. The number does not depend on the photo.

| | Weights in MRAM | Weights copied by DMA | saved |
|---|---|---|---|
| 4x4, one-way DMA | 3,661,390 | 4,615,081 | 21% |
| 4x4, two-way DMA | 3,490,018 | 4,515,909 | 23% |
| 6x6, one-way DMA | 3,229,750 | 4,124,653 | 22% |
| 6x6, two-way DMA | 2,944,752 | 3,901,538 | 25% |

At 360 MHz the 6x6 version with MRAM takes 9.0 ms (one-way DMA) or 8.2 ms (two-way). At 6x6 with the two-way DMA,
convolutions take 2,687,724 cycles, additions 141,355 and pooling 115,673.

### Faster first convolution

The first convolution (3x3, stride 2, 3 input channels) used the accelerator badly: N-EUREKA switches off three of four
processing elements for stride 2, and only 3 of its 32 input channels carried data. `pixel_blocks` in
`model/mobilenet.py` turns it into a stride 1 layer on blocks of 2x2 image pixels, 12 used channels per block. The
results are bit-identical.

| | First convolution, before | now | Whole network, before | now |
|---|---|---|---|---|
| 6x6, two-way DMA, weights in MRAM | 540,745 | 150,175 | 3,328,367 | 2,944,752 (12% less) |
| 6x6, two-way DMA, weights copied | 587,653 | 164,664 | 4,311,811 | 3,901,538 (10% less) |
| 4x4, two-way DMA, weights in MRAM | 1,104,912 | 292,661 | 4,291,210 | 3,490,018 (19% less) |

- **Image format.** The image must have four bytes per pixel in L2 (red, green, blue, one unused), which needs 50 KB more.
- **DMA.** It needed one addition: a gap after every 8-byte word on the L1 side, to put two image rows side by side.
- **Checked with** 3 photos at 4x4 and 1 at 6x6. The 11 photos above ran with the earlier version.
- `make tiles STAGE=first` and the tables in the sections above still use the plain stride 2 layer.

### Keeping data in L1 between layers

`model/gen_fused.py` and `sw/fused.c` (`FLOW=fused`) remove most of the traffic to the second-level SRAM.

| | Weights in MRAM | Weights copied by DMA | saved |
|---|---|---|---|
| 4x4, one-way DMA | 2,899,443 | 3,932,969 | 26% |
| 4x4, two-way DMA | 2,899,851 | 3,934,085 | 26% |
| 6x6, one-way DMA | 2,028,771 | 3,144,700 | 35% |
| 6x6, two-way DMA | 2,029,184 | 3,146,173 | 36% |

At 360 MHz, 6x6 with MRAM takes **5.6 ms** (before: 9.0 ms with the one-way DMA, 8.2 ms with the two-way one). The
accelerator computes 93% of the time (before: 65%). The two-way DMA no longer helps, because there is little left to move.

- **Layers 1 to 13 run in four groups, a few rows at a time.** An inverted bottleneck has six times as many channels in the middle
  as at its ends. Those large tensors now exist only in L1, as a moving window of rows. Only the small ends pass through L2.
- **From layer 14 on everything stays in L1.** A depthwise layer writes its result over its own input, seven rows behind.
  Both operands of an addition sit side by side in L1.
- **The generator decides everything beforehand:** L1 addresses, the start of every transfer, and what each job waits for. Wally only
  walks through a list of 126 jobs (279 with copied weights at 6x6). The program shrinks from 95 to 32 KiB.
- **Traffic:** the DMA moves 1.3 MB of activations and parameters per photo.
- **Hardware:** unchanged. The driver only sets strides that the accelerator already had.
- **Copied weights** compete with the activations for the SRAM port, as before: the accelerator needs 2.78 million busy cycles
  instead of 1.90 million. This is most of the difference between the two columns.

**Checked:** 6 photos, at 4x4 and 6x6, with weights in MRAM and copied, one-way and two-way DMA. All results in L2 were
bit-identical to the Python model. `CHECK=i/n` also stores tensors that normally stay in L1. At 4x4 this covered every one of them
from layer 14 on. The groups in layers 1 to 13 are checked at their ends.

### Reading weights ahead

Added after the tables above; they show the state before this change.

N-EUREKA asks for the weights of one group of 32 channels, computes, and only then asks for the next group, so the
multipliers wait one MRAM latency per group. `mram_read_ahead` (in `rtl/weight_port_adapter.sv`, below the adapter)
reads the next MRAM words before they are asked for. The accelerator reads the weights of one group of output channels
front to back once per image patch, so the stage also learns where a run ends and jumps back to its start by itself.

| Whole photo, `FLOW=fused`, one-way DMA, weights in MRAM | off (`AHEAD=0`) | on (8 words, default) | saved |
|---|---|---|---|
| 6x6, cycles | 2,029,917 | 1,970,677 | 2.9% |
| 6x6, 256-bit MRAM reads | 675,236 | 690,268 (15,032 not used) | 2.2% more |
| 4x4, cycles | 2,899,920 | 2,780,252 | 4.1% |
| 4x4, 256-bit MRAM reads | 1,088,758 | 1,112,614 (23,856 not used) | 2.2% more |

At 360 MHz, 6x6 now takes 5.5 ms instead of 5.6 ms, and the energy estimate goes from 1.47 to 1.43 mJ
(`results/goldfish_6x6_mram_1way_fused_readahead.log`). All results in L2 are bit-identical to the Python model.

- **A wrong guess costs no time.** A request for another address than the one read ahead drops the waiting words and is
  read as before. The cost is the MRAM reads that are thrown away. They are counted (`WEIGHT_DROPS`, control register
  +0x70) and included in the total, so the energy estimate sees them.
- **The DMA goes first.** When a DMA wants the MRAM port, the words read ahead are given up at once. Runs with copied
  weights read no weights from the MRAM and take the same time as before (3,145,935 cycles at 6x6).
- **Depth.** `READ_AHEAD` (control register +0x68) sets how many words are read ahead, 0 to 16, 8 after reset. On a
  single 1x1 layer 8 was fastest; `make run AHEAD=n` and `make mobilenet AHEAD=n` set it from software.
- **Less than hoped.** A cycle profile had shown the multipliers waiting for weight words in 12% of all cycles. Only
  about a third of that was MRAM latency. The rest is inside N-EUREKA: after the last word of a group it idles about
  6 cycles before it asks for the next one, and its weight source pauses about 3 cycles shortly after it starts again.
  Removing that needs a change to N-EUREKA's control.

### Prepared job settings, and weights without the offset pass

Two further changes, measured on top of the read-ahead (whole photo, `FLOW=fused`, one-way DMA, weights in MRAM):

| Cycles per photo | read-ahead only | + prepared job settings | + signed weights (`SIGNED=1`) |
|---|---|---|---|
| 6x6 | 1,970,677 | 1,944,228 | 1,935,750 |
| 4x4 | 2,780,252 | 2,745,409 | 2,625,280 |

- **Prepared job settings (always on).** The accelerator's 24 register values of a job depend only on the network,
  not on the image. `sw/fused.c` now works them out once before the first image instead of before every job. Software
  only, results bit-identical, 1.3% fewer cycles.
- **No offset pass where the zero point is 0 (always on).** N-EUREKA reads weights as unsigned numbers and corrects for
  their zero point in a separate pass per patch. Additions and the average pooling have zero point 0, so the pass does
  nothing there. A new configuration bit (27, `NO_OFFSET`) skips it. Bit-identical.
- **Signed weights (`SIGNED=1`, off by default).** With configuration bit 28 (`SIGNED_W`) the accelerator counts the
  top bit plane of the weights negative, so weights stored as two's complement need no offset pass at all. TensorFlow's
  weights use all 256 steps around an arbitrary zero point, so one to five weights per layer (about 80 of 3.6 million)
  do not fit into -128..127 and are clipped (`mobilenet.signed_weights`). This changes the network slightly: the Python
  model gets 840 of 1,000 sample photos right instead of 844, the first five answers contain the right one 962 times
  in both cases. Hardware and Python model stay bit-identical to each other.
- **What it brings depends on the size.** At 4x4, signed weights save 4.4%. At 6x6 they save 0.4%: there the offset
  pass mostly ran while the accelerator was waiting for the next image patch anyway. A cycle profile by accelerator
  state had suggested 13%; time spent in a state is not time saved by removing it.
- **Checked:** the goldfish photo at 4x4 and 6x6 with and without `SIGNED=1`, and with copied weights; single 1x1, 3x3,
  depthwise and stride-2 layers with `make run SIGNED=1`. All outputs matched.

### Loading the next inputs early

Added after everything above; the tables above show the state before this change.

A cycle trace of single layers showed what limits the accelerator at 6x6: the memory port for activations, not the
multipliers. A 1x1 layer needs 36 accesses to load the inputs of one group of 32 channels and computes on them for
32 cycles; a depthwise layer loads 64 words per image patch and computes for about 50 cycles. After every patch the
results are scaled and written out, which takes 67 cycles at 6x6, and for 22 of them the port is idle. N-EUREKA started
to load the inputs of the patch after next only when the next computation began.

With configuration bit 29 (`PREFETCH_TAIL`, `patches/neureka-early-input-load.patch`) that load starts as soon as the
finished patch's input buffer is free, while its results are scaled and written out. The input features get a source
of their own in N-EUREKA's streamer, and a priority stage at the memory port lets the scale, bias and output accesses
go first, so the load only uses cycles that were idle. `make EARLY=0` switches it off.

| Cycles per photo, `FLOW=fused`, one-way DMA, weights in MRAM | before | early loading (default) | early loading + `SIGNED=1` |
|---|---|---|---|
| 6x6 | 1,944,228 | 1,831,434 (5.8% fewer) | 1,792,657 (7.8% fewer) |
| 4x4 | 2,745,409 | 2,737,716 (0.3% fewer) | 2,430,618 (11.5% fewer) |

- **Results are unchanged.** All runs are bit-identical to the Python model; `make check` and `make net` pass with the
  option on and off.
- **Where it helps.** At 6x6 the depthwise layers and the pooling get 15 to 18% faster, 1x1 layers and additions 2 to 3%,
  standard 3x3 nothing. At 4x4 loading a patch is quicker than computing on it, so there was nothing to wait for; with
  signed weights the computation gets shorter and the two changes together save more than either alone (4.4% + 0.3%
  alone, 11.5% together).
- **Cost.** One more address generator with its output register in the streamer, and a 2:1 multiplexer on the
  288-bit memory port. On an FPGA that is about 2,000 LUTs and 590 flip-flops (Yosys, see "Getting it onto an FPGA").
- **Amazon version.** `make f2-image` and `make f2-sim` build their program with the option as well (4x4, two-way DMA,
  simulated through Amazon's register interface): 2,739,029 cycles per photo with it, 2,746,724 without, and
  2,431,930 with `SIGNED=1` on top. All three match the reference.
- **What is left.** At 6x6 a wide 1x1 layer still needs 36 port cycles per 32 computing cycles, so the port stays the
  limit there. Going further means fewer or wider accesses per group (the port carries 36 bytes, a load uses 32), or a
  second port on the activation memory.

## Energy estimate

    python3 model/energy.py results/goldfish_6x6_mram_2way.log results/goldfish_6x6_dma_2way.log

This is an estimate, not a measurement. The access counts and cycles come from the simulation of one photo at 6x6. The
energy figures are published ones for ETH chips. `results/` holds the output of the 6x6 runs with both memory flows
(`_fused` in the name: data kept in L1 between layers).

| Per photo, 0.8 V, 360 MHz | Weights in MRAM | Weights copied by DMA | saved |
|---|---|---|---|
| Data kept in L1, middle values (one-way and two-way DMA) | 1.5 mJ | 1.9 mJ | 23% (range 6 to 30%) |
| `FLOW=layers`, two-way DMA, middle values | 1.8 mJ | 2.2 mJ | 17% (range 4 to 24%) |
| `FLOW=layers`, one-way DMA, middle values | 1.9 mJ | 2.2 mJ | 16% (range 3 to 23%) |
| Paper, https://arxiv.org/abs/2312.14750 | 1.4 mJ | 2.2 mJ (calculated from the other two) | 37% |

- The first row gains from the shorter run time. Its break-even point is 3.9 pJ per MRAM bit (1.5 to 6.0). The notes below use
  the numbers of `FLOW=layers`.
- **Computing in place reads the MRAM more.** N-EUREKA reads the weights again for every patch of the image: 21.5 MB per
  photo, against 3.7 MB when each tile's weights are copied once. This costs about 0.12 mJ. The shorter run time saves
  about 0.44 mJ and fewer SRAM reads about 0.04 mJ (middle values, two-way DMA).
- **It depends on the MRAM.** Computing in place saves energy as long as a read costs less than about 3.4 pJ per bit
  (1.3 to 5.3 over the range of the other values). Siracusa's figures give 0.75 to 0.90 if its MRAM power was
  measured at full read rate. Vega, an older 22 nm chip, needs about 2.5 for a transfer from MRAM to L2, which would
  leave about 6%.
- **Faster first convolution.** Before it, the estimate was 2.1 mJ in MRAM, 2.5 mJ copied and 14% saved. The estimate
  uses the same power for every computing cycle. The new first layer keeps more processing elements busy, so its real
  gain may be smaller.
- **Sources.** Siracusa (16 nm): 332 mW for the cluster, 69 mW or 25% of it for the MRAM, 92 Gbit/s MRAM bandwidth, and
  1.4 mJ in 7.3 ms on average. Vega (22 nm, https://arxiv.org/abs/2110.09101): 1.4 pJ per byte from L2 to L1, 0.9 for
  L1, 20 for MRAM. The copy of Vega's table that we could read has the MRAM and HyperRAM rows swapped compared with
  its text; we follow the text.
- **Assumptions.** The cluster uses 30 to 70% of its power while the accelerator does not compute. Accelerator cycles
  spent waiting for weights cost between that and full power. The second one matters most.
- **Not included.** Wally itself (the figures are for Siracusa's cluster with its own cores), the L2 on its own, leakage
  outside the cluster and the MRAM's standby power. The totals can count part of the SRAM and DMA energy twice, because
  the cluster power already contains it (at most 0.2 mJ with weights in MRAM, 0.3 mJ with copied weights).

## Comparison with the paper

**With our own memory flow the 6x6 version is faster than the paper's chip at the same clock: 5.6 ms against 7.3 ms.** With the
flow that follows the paper it stays slower, 8.2 ms. So the lead comes from the order of the computation, not from
better hardware, and the chip could probably gain from the same change. Ours is a simulation with an ideal L2, and
whether Wally and this memory system would reach 360 MHz has not been examined.

Read from the text of https://arxiv.org/abs/2312.14750 through a summarising tool, not from the figures.

| | Paper | Here, 6x6, one-way DMA | Here, 6x6, two-way DMA |
|---|---|---|---|
| Time saved, whole network | 27% | 20% | 23% |
| Time with weights in MRAM, at 360 MHz | 7.3 ms | 9.3 ms | 8.6 ms |
| Complete trained network with the faster first convolution, weights in MRAM | 7.3 ms | 9.0 ms | 8.2 ms |
| Same, time saved | 27% | 22% | 25% |
| **Same network, data kept in L1 between layers (`FLOW=fused`)** | 7.3 ms | **5.6 ms** | **5.6 ms** |
| Same, time saved | 27% | 35% | 36% |
| Time with weights copied by DMA | 10.0 ms (calculated from the two numbers above) | 11.7 ms (`FLOW=fused`: 8.7 ms) | 11.1 ms (`FLOW=fused`: 8.7 ms) |
| 1x1 layer, 6x6 pixels, 224 input channels: speed-up of MRAM over SRAM | 1.3x | 1.55x (224 outputs), 1.45x (32 outputs) | same |
| 3x3 depthwise, 6x6 pixels, 224 channels: same | about 1.2x | 1.29x | same |

- Same in both, except for `FLOW=fused`: 8-bit weights, 224x224 input, 256 KiB L1, 2 MiB L2, one DMA for weights and activations at 23 Gbit/s
  (8 bytes per cycle), double buffering, prefetch only with weights in MRAM.
- Input prefetch started halfway through the computation of a patch in the open N-EUREKA code. That is too late for 6x6.
  It now starts with the patch. This raised the saving from 13% to 20% at 6x6 and from 15% to 18% at 4x4. We do not
  know when the chip starts it.
- The paper says that with double buffering the slowest step sets the latency. It measured the MRAM case on the chip. The
  text on the DMA case mentions measured transfer energies, so that case looks calculated rather than run. Our numbers
  come from running both, with job set-up, waiting between layers and SRAM bank conflicts.
- The paper does not say whether its DMA moves data both ways at once. Our DMA loses to the accelerator when both want
  the same SRAM bank.
- The paper does not say whether the classifier and the first convolution are included. With the
  two-way DMA we get 20% without the classifier and 25% without the first convolution.

## Getting it onto an FPGA

`rtl/fpga_top.sv` is a top level without a test bench: Wally, the accelerator and all memories, with block RAM in place of
the MRAM. It has been synthesised with the open-source tool Yosys, not with Vivado, and it has not run on a board.

**What had to change** (results and cycle counts are the same as before: 7 single layers, and the complete network at 4x4
and 6x6)

- N-EUREKA switches clocks off to save power and stores its input buffer and job registers in latches. FPGAs handle both
  badly. They are now clock enables and flip-flops (`patches/neureka-fpga.patch`, `patches/hwpe-ctrl-fpga.patch`).
- The MRAM model now reads through output registers on both ports and has byte enables, so it maps to UltraRAM or block RAM.
- With `AT_MRAM_FPGA` defined, Wally's program RAM is 128 KiB instead of 1 MiB. The MobileNet-V2 program needs 32 KiB (95 KiB with `FLOW=layers`).
  `make mobilenet FPGA=1` simulates that configuration.

**Size** (`scripts/fpga_size.sh`, UltraScale+)

| Part | LUTs | DSP | 36 Kbit block RAMs | UltraRAMs |
|---|---|---|---|---|
| Wally with program RAM and peripherals | 64,000 | 28 | 34 | 0 |
| Memories and DMA (4 MiB MRAM, 2 MiB L2, 256 KiB L1) | 27,000 | 8 | 576 | 114 |
| N-EUREKA 4x4 | 433,000 | 137 | 0 | 0 |
| N-EUREKA 6x6 | 950,000 | 297 | 0 | 0 |
| **Total 4x4** | **524,000** | 173 | 610 | 114 |
| **Total 6x6** | **1,041,000** | 333 | 610 | 114 |

The MRAM model sits in UltraRAM. An FPGA without UltraRAM needs about 1,000 more block RAMs instead.
N-EUREKA was measured in pieces: one processing element (6,978 LUTs), one accumulator (15,769) and the rest (68,762 at
4x4, 131,446 at 6x6). The rest includes the logic for loading the next inputs early, which was measured by synthesising
it with and without that patch: 1,962 LUTs and 587 flip-flops at 4x4, 1,908 and 587 at 6x6, about 0.4% of the 4x4 design. Optimisation across these borders is missing, and Yosys usually needs more LUTs than Vivado. Expect
the real numbers to be lower; how much is not known.

**Which FPGA**

| FPGA | LUTs | Block RAMs | 4x4 | 6x6 |
|---|---|---|---|---|
| XC7K325T (Genesys 2) | 203,800 | 445 | no | no |
| ZU19EG, the largest Zynq UltraScale+ | 522,720 | 984 + 128 UltraRAMs | no, 98% of the LUTs | no |
| VU9P (VCU118) | 1,182,000 | 2,160 + 960 UltraRAMs | yes, 44% of the LUTs, 28% of the block RAM | no, 88% of the LUTs is too full to route reliably |
| VU47P (Amazon EC2 F2, rented by the hour) | about 1,300,000 | about 2,000 | yes | doubtful, Amazon's own logic takes part of it |

- **Speed:** whether the accelerator reaches a given clock is not known before a Vivado run. It was designed for a chip and
  does much work per cycle.

## Amazon EC2 F2

The 4x4 design as an image for Amazon's rented FPGA (AMD VU47P). Everything for it is in `aws/`.

**Status:** simulated completely, from the register interface of Amazon's shell to the answer, with the same host program
that runs on the rented machine. **Not yet done:** a Vivado run (timing, final size) and a run on the real FPGA. Both need
an AWS account.

**How it works**

- `aws/design/cl_at_mram.sv` fits Amazon's shell. The host uses one interface only: 32-bit registers over PCIe ("OCL",
  BAR0). `host_soc.sv` has the address map.
- The design is set to 125 MHz, half of Amazon's 250 MHz clock (`CLK_DIV=2`), and to signed weights. Both are a choice
  made on 28 December 2026 for speed; before, it was 62.5 MHz and unsigned weights. **125 MHz is a target, not a result:**
  no Vivado run has been made, and Wally on an FPGA usually runs well below that. If Vivado cannot meet the timing, a
  larger divider makes the design slower: `CLK_DIV=3` is 83 MHz, `4` is 62.5 MHz, up to `8`. `host_bridge.sv` is the crossing between the two clocks.
- While Wally is held in reset, the host writes weights and program into the MRAM and the photo into the second-level SRAM.
  Wally then starts from the MRAM: `sw/boot.S` copies the program to the program RAM and jumps to it. Wally's sources are
  unchanged. Its configuration maps the MRAM a second time at 0x91000000 as cacheable memory, because it does not fetch
  instructions from the uncached window.
- `aws/host/run_f2.c` loads the files, starts Wally, prints its output and compares the second-level SRAM with the reference.
  The MRAM keeps the weights until another image is loaded, so further photos only need `-i` and `-e`.

**Try it in simulation** (about 15 minutes)

```
git clone --depth 1 -b f2 https://github.com/aws/aws-fpga.git ../aws-fpga
make f2-sim IMAGE=photo.jpg DMA_WAYS=2 AWS=../aws-fpga
```

**1. Prepare the files** (any Linux computer with the tools from "Run")

```
make deps && scripts/fetch_model.sh
make f2-image IMAGE=photo.jpg DMA_WAYS=2      # build/f2/fused_photo_mram_2/{mram,l2,l2_expect}.bin
```

**2. Build the image with Vivado** on an ordinary AWS machine without FPGA. Start Amazon's "FPGA Developer AMI" (Ubuntu 24.04,
Vivado included) on a memory-optimised instance; Amazon asks for at least 4 vCPUs and 32 GiB, a design of this size is better
off with 64 to 128 GiB. Clone this repository there and run `make deps` in `at-mram/`.

```
git clone -b f2 https://github.com/aws/aws-fpga.git
cvw/at-mram/aws/make_cl.sh aws-fpga
cd aws-fpga && source hdk_setup.sh
export CL_DIR=$PWD/hdk/cl/developer_designs/cl_at_mram
cd $CL_DIR/build/scripts
./aws_build_dcp_from_cl.py -c cl_at_mram --no-encrypt      # several hours; CLK_DIV=3 in front for 83 MHz, 4 for 62.5 MHz
```

Look at the result before going on:

- `build/checkpoints/*.post_route.dcp` without `VIOLATED` in its name: the timing is met. Otherwise build again with a larger
  `CLK_DIV`. `build/reports/*.post_route_timing.rpt` shows the slowest paths.
- `build/reports/*.post_synth_memories.rpt`: the MRAM must be in UltraRAM, L2 and L1 in block RAM.

**3. Register the image:** `$AWS_FPGA_REPO_DIR/hdk/scripts/create_afi.py` uploads the result to an S3 bucket and returns an
"agfi-..." number. It needs an IAM role, see `developer_resources/Setting_up_IAM_roles_for_devkit_use.md` in aws-fpga.
Then stop the build machine.

**4. Run it** on an f2.6xlarge in the same region (about $2 per hour; stop it afterwards, it costs money while it is idle)

```
cd aws-fpga && source sdk_setup.sh
cp -r cvw/at-mram/aws/host ~/run_f2 && cd ~/run_f2 && make
sudo fpga-load-local-image -S 0 -I agfi-...
sudo ./run_f2 -m mram.bin -i l2.bin -e l2_expect.bin
```

The last lines should be "answer: class ...", "0 of 524288 words differ from the reference" and "PASS". In simulation one photo
takes 21.7 ms at 125 MHz with signed weights (2,707,537 cycles, start-up and printing included). The same at 83 MHz
would be 32.5 ms and at 62.5 MHz 43.3 ms; with unsigned weights (`SIGNED=0` for `make f2-image`) it is 3,014,804 cycles,
48.2 ms at 62.5 MHz. Signed weights change a few weights of the network (840 instead of 844 of 1,000 photos right), see
"Prepared job settings, and weights without the offset pass".

**Checked in simulation**

| Check | Result |
|---|---|
| Complete network, all accesses over Amazon's register interface with random delays, memories random at the start | right answer (class 2, goldfish), all 524,288 words equal the reference, 2,899,903 cycles (3,490,065 with `FLOW=layers`) |
| Second photo without loading the weights again (with `FLOW=layers`) | all 524,288 words equal the reference |
| 50 MHz (divider 5), small program: stop in the middle, restart, run twice, wrong addresses, access while Wally runs | as expected, results equal to the reference |
| Earlier tests after the changes to the memories: 7 single layers, network at 4x4 (two variants) and 6x6 | same results and same cycle counts as before |
| All sources in Amazon's directory layout read by a second tool (Yosys with slang) | no errors |

**What Vivado may still show:** the timing of the accelerator, and constructs that Verilator and Yosys accept but Vivado does not.

## Tests of the tests

Three checks taken from the [Cache-22](https://github.com/IamSid44/Cache-22) project, a teaching processor whose
verification is its strongest part. Its hardware (caches, prefetchers, a second cache level, out-of-order execution)
has little to offer here: Wally already has larger caches and a better branch predictor, and the accelerator is busy
for 93% of a photo (6x6), so a faster processor could save 7% at most.

**Random timing** (`make check JITTER=1`, any seed, any target that simulates). The MRAM refuses a quarter of its read
grants and shows each word up to three cycles late; the activation memory refuses a quarter of the grants of the
accelerator and of each DMA port. Every output byte must stay the same. The layers pass with seeds 1, 2 and 3, the four
tiled blocks with seeds 1 and 5, and the whole photo with seed 1. The hooks are in `rtl/mram_model.sv` and `rtl/tcdm.sv` under `ifdef VERILATOR`
(`tb/sim_jitter.sv`); without `+jitter=` the cycle counts are the same as before, checked on the whole photo (2,737,716).

**Planted bugs** (`scripts/mutation.py`, about an hour; `--photo` adds the nightly test). 27 bugs are planted one at a
time, each a one-line change: 23 in the files of `rtl/`, 4 in our changes to N-EUREKA. A bug that no test notices is a
hole in the tests.

| | Bugs noticed, of 27 |
| --- | ---: |
| `make check` as it was (six layers) | 11 |
| with `make check-tiles` (four tiled blocks, 16 seconds; they existed but ran in no automatic check) | 17 |
| with the cycle counts compared and a one-byte write to the MRAM | 19 |
| with the nightly whole photo | 20 |
| with the layer test extended as described below | 25 |

Random timing noticed none that the normal timing had missed. The first run left seven bugs that nothing noticed,
and each pointed at something the layer test (`sw/main.c`) never did. It now does:

| What the layer test does now | Planted bugs it notices |
| --- | --- |
| Both DMAs copy weights out of the MRAM while the accelerator reads its weights from it, each of them first once; the copies are compared | the MRAM read port changes owner while answers are outstanding; read-ahead does not make way for the DMA; the accelerator sees an answer that was the DMA's |
| The queued DMA writes with a gap after every word, and the words in the gaps must stay as they were | the DMA ignores the gap (before: only the nightly photo) |
| For 3x3 layers the weights are written a second time, starting in the MRAM word the last job read last, and the layer runs from there | the kept MRAM word survives the end of a job |
| One more layer with the weights in the vendor's order (`LAYOUT=vendor`) | the MRAM array answers at the full clock instead of half: 1,212 instead of 1,700 cycles. In our own weight order consecutive words lie in different halves and the half rate costs nothing. |
| The CPU reads the input from the activation memory during a job and compares it | none, see below |

With these, `make check` alone notices 22 of the 27 and the tiles 3 more. The last two cannot show in any program
on Wally, and were settled in other ways:

**The CPU is never given its guaranteed slot.** In a program the accelerator leaves gaps by itself, so the promise
is hardly ever needed: the longest CPU read in the layer test takes 28 cycles instead of 24. The activation memory
therefore has a test bench of its own, `make check-tcdm` (`tb/tb_tcdm.sv`, a few seconds). There the accelerator asks
for the same banks in every cycle, and the CPU and each DMA port must be served after exactly eight refused cycles,
with the accelerator losing only that one cycle. Then 20,000 cycles of random reads and writes on all four ports are
compared with a plain byte array. It notices this bug, and each of the other three planted in the activation memory.

**An early load starts although its buffer is still in use.** The guard against that was counted instead: in how
many cycles could an early load start, and in how many did the guard hold it back? In 59 runs (layers, tiles and the
whole photo; 4x4 and 6x6; normal and random timing) the answer to the second is zero. By the time the accelerator
scales its results, the buffer to load next has always been read out. The guard stays in as a safety net, and the
planted bug stays in the list marked as a guard, so that it shows the day a test does reach it.

| | Bugs noticed, of 27 |
| --- | ---: |
| `make check`, `check-tiles` and `check-tcdm` now, all in the automatic check | 26 |
| not reachable in any run (the guard above) | 1 |

**Cycle counts in the check.** A bug that only slows the design down leaves every byte right. `make check` now also
compares the accelerator's busy cycles of every layer with `results/check_cycles.txt`. Two cycles of play are allowed
(`scripts/check_cycles.py`): the MRAM array runs at half the clock, so a job it limits takes a cycle more or less
depending on the clock phase in which the program started it. That noticed the planted bug
"read-ahead never jumps back to the start of a run", which no comparison of bytes can see.

**Is the read-ahead in time?** Cache-22 measures a prefetcher by whether its lines arrive before they are needed,
and found its own 99.8% right and never in time. Counted the same way on the whole photo (4x4), ours is in time:

| Words read ahead | Cycles in which the accelerator waits for a weight word that has not arrived | Whole photo, cycles |
| ---: | ---: | ---: |
| 0 | 279,616 | 2,863,841 |
| 8 (default) | 1,008 | 2,737,798 |
| 16 | 1,008 | 2,758,247 |

So the weight side has nothing left to give. 16 words are slower than 8 because the extra reads get in the way of
real ones, the effect Cache-22 describes for prefetches that compete with misses.

## Random layers and bus rules

Two checks taken from the test environments of other RISC-V cores:
[core-v-verif](https://github.com/openhwgroup/core-v-verif) and [cv32e40p](https://github.com/openhwgroup/cv32e40p)
(OpenHW), with [CVA6](https://github.com/openhwgroup/cva6), [Cheshire](https://github.com/pulp-platform/cheshire) and
[BOOM](https://github.com/riscv-boom/riscv-boom) read alongside. Their processors have nothing for this design, for
the reason given above: the accelerator is busy for 93% of a photo.

**Random layers** (`make check-random COUNT=20 RSEED=1`, `RJITTER=1` adds random memory timing; `scripts/random_layers.py`).
Those cores are tested with programs drawn at random (riscv-dv, csmith). The counterpart here is a layer drawn at
random: kernel, padding, stride, weight order, signed weights, read-ahead depth, early loading, and sizes taken
mostly from the edges, that is channel counts next to multiples of 32 and image sizes next to multiples of the patch.
Both bugs found in N-EUREKA so far sat at such an edge. Each layer is one `make run`; a failure prints the line that
repeats it. 105 layers ran (45 from seed 1, 60 from seed 2 with random timing), and every output byte matched.

The first runs failed eight times. Seven were faults of the test program, not of the hardware: a job of a few hundred
cycles ends before a DMA copy can end "during the job" (now a note; `make check` still demands it of its own layers),
and an input shorter than 8 bytes made the CPU read test divide by zero. The eighth is the bus rule described below.

**Bus rules** (`tb/checks.sv`, in every simulation). The tests compare bytes at the end of a job. These checks watch
the wires in every cycle and stop the simulation where a rule breaks, with its name. They are bound to the modules
from outside; the files in `rtl/` are unchanged and the FPGA scripts leave the file out.

| Where | Rule |
| --- | --- |
| Activation memory | a bank serves one port per cycle; a grant needs a request; the nine words of the accelerator port lie in nine banks; the CPU never waits longer than promised; no port waits more than 4,096 cycles |
| MRAM | credits, reads under way and words waiting always add up to 16; no CPU access beyond the end; a word that is shown stays until it is taken |
| Weight port | a weight word stays until the accelerator takes it; a request that was not granted comes back for the same word |
| MRAM read port | it changes owner only while no answer is outstanding; no answer is taken that nobody asked for |
| Whole subsystem | a busy accelerator that touches no memory for 20,000 cycles, or a CPU access that waits that long, is reported as stuck at once instead of at the time limit |

All rules hold in `make check`, `check-tiles`, with random timing, and in the 105 random layers. One had to be
written differently than planned. The bus these blocks use says that a request stays up until it is granted. In one
random layer with random timing N-EUREKA's weight source took a request back for 25 cycles, because the multipliers
could not take weights, and then asked again for the same word. The weight adapter copes with that, and the outputs
were right. A memory that starts work on a request before it grants it would not cope. The rule now checked is the one the
adapter needs, and the test bench prints how often a request was taken back.

**Lines never reached.** With Verilator's line coverage (`make run VERILATOR="verilator --coverage-line" B=build/cov
SIMARGS=+verilator+coverage+file+build/cov/c.dat`, then `verilator_coverage --annotate`; about fifteen times slower) the
first four layers of `make check` reach every line of `rtl/` except the second-level DMA, which only the tiles use.
In N-EUREKA's control they never reach four things: loading the accumulators from memory before a job (`STREAMIN`),
output without scaling (32 bit), and the wait states `UPDATEIDX_WAIT` and `NORMQUANT_SHIFT`. The driver uses none of
them, so they are untested here, not known to be wrong.

## Wrong addresses are counted

Taken from Cheshire's bus-error unit and the bus errors of cv32e40p. Before, every address of the 32 MiB window
answered: an access behind the 256 KiB of activation SRAM landed somewhere inside it, a register that does not exist
read as 0, and nothing told the program. Now the subsystem counts these mistakes in `ERRORS` and keeps the first one
(kind and address) in the new register `ERR_INFO` (+0x78); bit 63 of it lets an error raise the interrupt
(`IRQ_STATUS` bit 1). Wally ignores the error line of its bus, so a counter is all that can reach the program.

| Kind | Mistake | What happens |
| ---: | --- | --- |
| 1 | write to the locked MRAM, weight read not aligned to 32 bytes | as before: ignored and counted |
| 2 | CPU access where nothing is: behind the activation SRAM, behind the MRAM, a register that does not exist, the unused 6 MiB | reads 0, a write is ignored |
| 3 | queued DMA: transfer into a full queue, or of a kind its channel cannot do | as before |
| 4 | weight read behind the end of the MRAM | counted; it still wraps around |
| 5 | copy of the fast DMA that would leave the MRAM or the activation SRAM | the copy does not start |

The first version also counted every access of the accelerator and of the queued DMA beyond the end of the activation
SRAM. The whole photo then reported 155,768 errors, all of them intended: N-EUREKA reads the pixels around a padded
image from before the buffer and replaces them, and the photo program uses the activation SRAM as a ring, so results
are written across its end on purpose (`model/gen_fused.py`). Those wrap-arounds are therefore not errors. The short
tests had not shown this; only the photo did.

`sw/main.c` makes each mistake of kinds 2, 4 and 5 once and demands the right count, kind and address, unchanged
memory, and exactly one interrupt when that is switched on. With the old wrap-around planted back into the hardware
the test fails (7 complaints). `make check`, `check-tiles`, random timing, 10 random layers and the whole photo pass;
the accelerator's cycle counts are unchanged. The whole photo takes 2,741,042 cycles instead of 2,737,716 (+0.1%),
because the interrupt routine and the photo program each read one more register per job.

## Feature register

Taken from Cheshire's `hw_features`. The read-only register `FEATURES` (+0x80) says what the hardware is: rows and
columns of processing elements, the most words the read-ahead takes, whether signed weights and early input loading
exist, whether it is the FPGA build, the sizes of the two memories, a version, and 0xA7 in the top byte so that a
program can tell the register is there. `platform_init()` in `sw/driver.h` compares it with what the program was
compiled for and stops with exit code 98 and one line of text if they differ.

Tried with the check taken out: a program for 6x6 on the 4x4 hardware gets 1,789 of 4,096 output bytes wrong and says
nothing else. A program for 4x4 on the 6x6 hardware computed the plain 1x1 layer correctly; padded layers were not
tried, and their padding is counted from the edge of the array, so the check asks for the same size in both
directions. The Amazon host program does not read the register yet: it reaches only its own registers.

## Register test

`make check-regs` (`sw/regs.c`, under a second; after the reset-value and access tests of core-v-verif). It needs no
weights and no layer, and runs before anything else has written a register:

- every control register reads its reset value (all 0, `READ_AHEAD` 8, `FEATURES` as built), and reading them counts
  no error;
- each writable register keeps exactly the bits that exist: `MRAM_LOCK` one bit, `DMA_SRC` and `DMA_DST` 32,
  `READ_AHEAD` every value from 0 to 31 (above 16 it becomes 16), `ERR_INFO` only the interrupt switch;
- the counters and `FEATURES` do not change when written, and a write to `BUSY_CYCLES` clears all of them together
  with the first error;
- `DMA_SRC`, `DMA_DST` and `DMA_LEN` are written while a copy of 2,048 bytes runs: the copy arrives whole at its own
  destination, nothing lands behind it, and the second start is ignored;
- N-EUREKA's 24 job registers hold what is written.

It found no fault. Seven bugs planted in these registers and in the error counting of the section above
(`scripts/mutation.py --only C1,C2,C3,C4,C5,C6,C7`) are all noticed: four by this test (`READ_AHEAD` not limited, a
copy restarted by a write, the first error kept over a clear, `MRAM_LOCK` taking the wrong bit) and three by the
wrong-address experiment at the end of `make check`. `scripts/mutation.py` now plants 37 bugs; the tables in "Tests
of the tests" are from the run of the first 27.

## Giving a job up: soft clear and reset

Two things no test did before: stop a job in the middle. (After the mid-run clear and reset tests of core-v-verif.)

**Soft clear** (part of every `make run`, so of `make check` and of every random layer). The test program starts the
layer, waits until the accelerator has been busy for a tenth of the job, two tenths, up to eight tenths, and writes
N-EUREKA's soft clear. The job given up takes its weights from the MRAM with and without prefetch and from the SRAM
in turns. Then the layer runs again from the start. The accelerator must stop within four cycles and must not report
a job as done; its inputs, scales, biases and weights must be untouched; the next job must be right, read as many
weight words and take as long as an undisturbed job (2 cycles allowed).

This found a fault in our own weight port. A weight word that the accelerator had asked for and that was still on its
way out of the MRAM at the moment of the clear stayed at the head of the MRAM's answers. The next job received it as
its first weight word, every later word arrived one place late, and every job after that was wrong too, until a
reset: 1,776 to 1,893 wrong output bytes on the 3x3 layers of `make check`. Whether it happens depends on the cycle
of the clear, so the first layers tried passed. A job that ends by itself never leaves such a word behind, which is
why the fault could not show before; software that gives a job up, for example after a time limit, would have met it.
The fix is in `rtl/weight_port_adapter.sv`: when the accelerator is not busy, the read-ahead stage throws away every
answer still on its way, also the ones that had been asked for, and the list of open requests is emptied. A complete
job takes exactly as many cycles as before (`results/check_cycles.txt` is unchanged). Taking either half of the
fix out again (`scripts/mutation.py --only G1,G2`) makes `make check` fail.

**Reset** (`make check-reset`, about two minutes; `+reset_busy=<n>` for the test bench). The test bench pulls the
reset in the cycle in which the accelerator has been busy for n cycles in total, so always inside a job, for six
values of n: with up to nine MRAM answers on their way, and once while the fast DMA copies. The memories keep their
content, as on a chip. The program starts again from its first instruction and must pass every experiment. It does,
at all six places.

## Sleep: Wally's clock stops while it waits

During a photo the CPU does almost nothing: it starts a job, executes `wfi` and waits for the interrupt. In `wfi`
Wally stalls its pipeline, but its clock keeps running, and a running clock is most of what an idle core costs.
cv32e40p has a sleep unit that stops the core's clock for that time; `SLEEP=1` does the same here, for any target
that simulates.

The clock of the whole Wally SoC (core, caches, RAM, CLINT, PLIC, GPIO) passes a clock gate. It stands still while

- the core says that it waits in `wfi`,
- the subsystem's interrupt line is low,
- and the bus to the subsystem is idle, so that no answer of the subsystem can be missed.

It runs again in the cycle in which the subsystem raises its interrupt. The interrupt then travels through GPIO and
PLIC to the core as usual. The subsystem (accelerator, memories, DMAs) keeps its clock. Wally itself is not
changed: the gate and the three conditions are in the test bench (`tb/tb_at_mram.sv`), which reads the core's own
signal `WaitM`. A chip or an FPGA needs that signal as an output of `wallypipelinedsoc`, a three-line change in Wally
that is not made here, and its library's gate cell (a BUFGCE on an FPGA).

| 4x4 | Without sleep | `SLEEP=1` |
|---|---:|---:|
| whole photo, cycles from start to end of the program | 2,908,478 | 2,905,921 |
| of which Wally's clock stands still | 0 | 2,631,452 (91%) |
| wrong output values | 0 | 0 |
| `make check`: accelerator cycles of the seven layers | as recorded | as recorded |

Checked with `SLEEP=1`: `make check`, also with random memory timing, `make check-tiles` (clock off for 80% of a
block), `make check-photo`, `make check-regs` and a reset in the middle of a job. Two bugs planted by hand: without
the interrupt in the condition Wally never wakes and the run ends at the time limit, so the tests notice. Without
the bus in the condition every test still passes, because Wally has finished its bus accesses before it reaches
`wfi` in all our programs; that condition is a safety net no test reaches.

What it is worth in energy is not in the estimate above: that model has one figure for the whole cluster and none
for the cores alone. The figure that can be given is the 91%.

Limits. While the clock stands, `mcycle` and the CLINT's timer stand too. A program therefore must not sleep this
way while it waits for a timer interrupt, and the cycle counts the programs print with `SLEEP=1` leave the sleeping
time out (the test bench's count and `BUSY_CYCLES` are right). A chip would keep the timer on the running clock.

## Modes MobileNet-V2 never uses

Line coverage had shown that no test reaches three of N-EUREKA's modes. `make check-modes` (`sw/modes.c`,
`model/gen_modes.py`; four layers, a few seconds each) runs one layer in each of them and compares every output
with what Python computes:

| Mode | CONFIG0 | What N-EUREKA does |
|---|---|---|
| unscaled sums | bit 4 off, bits 22:21 = 2 | writes the sums themselves, 32 bits per output channel, four times the bytes per pixel |
| shift per channel | bit 24 | reads one shift per output channel from memory (pointer in job register 4) |
| preloaded sums, 32 bits | bits 14 and 15 | the sums start from values in memory (pointer in job register 24) instead of from 0 |
| preloaded sums, 8 bits | bit 14 | the same with bytes, which it takes as two's complement |

The four layers are a 1x1 layer, a 1x1 and a 3x3 layer whose image is no multiple of the array and that have more
than 32 output channels (40 and 64), and a depthwise layer. Each program ends with a plain job, to see that no mode
leaves something behind.

The first three modes worked at once. The preloaded sums were wrong, in 159 of 2,240 bytes, in exactly one
situation: prefetch, an image that is no multiple of the array, and more than 32 output channels. The cause is our
own early input loading ("Loading the next inputs early"): it loads the next inputs while the results are written
out, and a job with preloaded sums reads its preload values through the same port right after that. Early loading
is now switched off for jobs with preloaded sums (`patches/neureka-early-input-load.patch`, one term). Nothing
changes for other jobs: the cycle counts of `make check` and of the whole photo are as before. MobileNet-V2 does not
use preloaded sums, so no earlier result was affected.

Checked: 4x4 and 6x6, random memory timing; with the term taken out again (`scripts/mutation.py --only N5`) the
test fails. Not covered: 16-bit scales and outputs, and the control state `UPDATEIDX_WAIT`, which is a matter of
timing inside N-EUREKA and cannot be asked for.

### Residual additions through preloaded sums: measured, not built

MobileNet-V2 has ten residual additions. Here each is a job of its own, a 1x1 layer from both operands to the sum
(`model/mobilenet.py`, `add_layer`); together they take 118,267 of the 2,739,621 cycles of a photo, 4.3%. The idea
was to let the layer before the addition start its sums from the other operand, so that the addition costs no job.

It does not work out, for two reasons.

- The preload is added to the sums as it is, before the layer's own scale. The other operand needs a factor of its
  own first (the two operands have different scales), and N-EUREKA cannot multiply the preload. The 8-bit preload
  is therefore of no use. A 32-bit preload has to be computed by a job with unscaled output, so a job remains.
- Timed on the shape of the additions at 14x14 with 96 channels: the addition as it is takes 14,573 cycles. A job
  with unscaled output takes 9,448, and starting the sums from 32-bit values makes the layer before 3,326 cycles
  slower (four times the bytes to read, and no early loading). That is 12,774 against 14,573, 12% less, or about
  0.5% of a photo.

And the result would no longer be bit for bit TensorFlow's, because the rounding and clipping between the two layers
would be gone. Half a percent is not worth that, so the photo program is unchanged. The modes themselves are tested
above and stay available.

## With the options off, the patches do not show

Two of our patches to N-EUREKA add options: signed weights (CONFIG0 bits 27 and 28) and early input loading (bit 29).
A job that sets none of the bits must run exactly as if the patches were not there. `make check-same` shows that by
comparison, not by reading the code: it builds a second simulation (`build/ref4`) from a copy of N-EUREKA in which
both patches are taken out again, runs the same program in both, and compares everything the accelerator drives in
every cycle in which it is busy or asks for something: busy, the two event lines, and on both memory ports requests,
addresses, write enables and write data (`+ports=<file>` in the test bench writes the lines). What a port carries
while it does not ask is left out; N-EUREKA leaves the previous values there, and they differ between the builds.

Six layers (the layers of `make check` without the signed one), each with its ten or so jobs including the soft
clears in the middle of a job: 212,418 cycles compared, all alike. The other patches (the weight port of its own, the
tied test pin, the FPGA variants of gates and latches) are in both builds, because the subsystem does not fit
N-EUREKA without the first; this check says nothing about them. It is a comparison of runs, not a proof for all
inputs. It runs every night.

## Proofs for the arbiter of the activation memory

Simulation shows that the rules hold in the runs that were simulated. `make prove` (`formal/tcdm.sby`, SymbiYosys
with z3, 15 seconds) shows for the arbiter in `rtl/tcdm.sv` that they hold for every sequence of requests on its
four ports, by induction. The rules are written at the end of `tcdm.sv`:

1. a bank serves one port per cycle;
2. a grant needs a request;
3. the CPU is granted at the latest after 8 refused cycles;
4. nobody waits for ever: the accelerator at most 4 cycles, DMA port 0 at most 9, DMA port 1 at most 11. With one
   cycle less in any of the three the proof fails, so these are the true maxima.

The prover is allowed to do anything on the accelerator's port. For the other three ports it is told what a sensible
master does: the CPU does not ask again in the cycle after a grant, a DMA port that was granted a word moves on to
another pair of banks, and a DMA port that was refused asks again for the same word. `tb/checks.sv` now holds the
real CPU and the real DMAs to these three rules in every simulation, so the proof and the simulation meet.

**What it found.** Without the last two rules the accelerator can be kept waiting for ever, which is as it should
be (a master that changes its mind every cycle is not a master). But with them, rule 4 still failed for DMA port 1:
port 0 and the CPU can take turns on its banks, port 0 in one cycle and the CPU in the next, and port 1 never gets
in, although its promised slot is due. The promise only held the accelerator back, not the other two. Our DMAs
cannot do this (the fast DMA comes back to the same banks only every eighth word), so no simulation was affected,
and none could have found it. The arbiter now lets port 1 go before port 0 once port 1 has waited its limit (one
term, `dma_yield`). Cycle counts of `make check`, the tiles and the whole photo are unchanged.

Four bugs planted in a copy of the arbiter each make the proof fail at the rule they break: without `dma_yield` rule
4 for port 1, without the CPU's forced slot rule 3, without the order between the DMA ports rule 1 after two
cycles, without the DMAs' forced slots rule 4 for port 0.

Not proven: the content of the memory (the proof leaves the storage out; `make check-tcdm` compares it with a byte
array), and the owner of the MRAM's read port, which is part of `at_mram_subsystem.sv` and only checked in
simulation.

## Cycle model

`model/cycles.py` works out how many cycles the accelerator is busy with a layer from the layer's shape alone, for the
4x4 array and each of the three weight sources:

    $ model/cycles.py --kernel 3 --height 14 --width 14 --kin 96 --kout 96
      weights from MRAM, prefetch:          45494 cycles
      weights from MRAM, no prefetch:       51363 cycles
      weights from SRAM port:               46921 cycles

It walks the same three loops as N-EUREKA (groups of 32 output channels, patches of 4x4 pixels, groups of 32 input
channels) and counts what each pass has to move: rows and columns of the patch, weight words, channels. What each of
these costs in cycles is not derived from the hardware description but fitted to simulations: 422 layers of random
shape (`scripts/random_layers.py --plain --record`, kept in `results/cycle_data.txt`), costs in
`results/cycle_model.json`. So it is a description of what the hardware does, not an explanation.

How good it is, fitted on 295 of the layers and tested on the other 127, which the fit has not seen:

| weight source | jobs of 1,000 cycles or more: half within, nine of ten within, worst | shorter jobs: half, nine of ten, worst |
|---|---|---|
| SRAM port          | 0.01%, 0.2%, 0.7% | 0.04%, 0.5%, 2.3% |
| MRAM, no prefetch  | 0.5%, 2.1%, 19%   | 1.7%, 4.7%, 11%   |
| MRAM, prefetch     | 0.5%, 2.0%, 4.6%  | 2.5%, 7.1%, 31%   |

All cycles of the 127 test layers together are off by 0.1%. The six fixed layers of `make check`, which are not among
the 422, come out within 2.4% (1,161 for 1,147, 1,439 for 1,442, 5,504 for 5,526 cycles with prefetch).

With the weights in the SRAM the model is nearly exact, and for 3x3 layers the fitted costs are whole numbers one can
read: 55 cycles per input group plus 8 per output channel (one per bit of the weights), and per patch 15 cycles plus
4 per row, 1 per column and one per 4 and per 8 output channels for scaling and writing out. With the weights in the
MRAM the model is less sharp, most of all for groups of fewer than about 16 output channels: there the sums are done
before the next inputs are loaded and before the read-ahead has the next weights, and which of the three sets the
time changes from pass to pass. The model has no notion of that race, only terms that bend with the channel count.

What it is for: the cost of a layer or a network before anything is simulated, and a second opinion when a change
moves cycle counts. What it is not: it knows the default options only (stream order, early loading, read-ahead 8,
4x4), and not the photo program's flow, which keeps data in the SRAM between layers. `make check-model` (in CI)
compares it with the recorded layers. `make run QUICK=1` runs only the three plain jobs of a layer, without the
experiments; the recording uses it.

## A register on the MRAM's read data, if the clock needs it

The MRAM's read data goes straight to whoever takes it: to N-EUREKA's multipliers through the weight port, and
through the fast DMA to the write port of the activation SRAM. In a real MRAM macro the data comes late in the cycle,
so this is a likely longest path. `MRAM_REG=1` (a parameter of `at_mram_subsystem`, `make ... MRAM_REG=1`, own build
directory) puts a register between the MRAM and all of them. It takes a word whenever it is empty or its word is being
taken, so every word arrives one cycle later and the rate stays the same. It is off by default, and with it off the
hardware is the same as before.

What it costs, 4x4:

| | without | with | |
|---|---|---|---|
| 1x1 layer, 8x8, 64 to 64 channels, MRAM with prefetch | 1,147 | 1,163 | +1.4% |
| 3x3 layer, 8x8, 32 to 32 channels | 1,442 | 1,444 | +0.1% |
| depthwise layer | 432 | 432 | 0 |
| any layer with the weights in the SRAM | | | 0 |
| the whole photo | 2,739,621 | 2,765,425 | +0.9% |

The 1x1 layers pay because they read a weight word nearly every cycle and each group of words starts a cycle later;
3x3 layers spend eight cycles on every word anyway.

Tested with the register in: `make check`, `check-tiles`, `check-regs`, `check-modes`, `check-reset`, the layers and
tiles with random timing, the tiles with sleep, and the whole photo all pass. A bug planted in it (it takes a new word
although the old one was not taken yet) gives 4,018 wrong bytes in the first layer. CI runs layers and tiles with it
every night.

Not measured: what it gains. That needs a timing run with a real MRAM macro or on the FPGA, which this container
cannot do. On the Amazon F2 the MRAM is a block RAM with its own output register, so there the option probably
changes little; it is meant for a chip.

## Line coverage

`make coverage` runs the short regression (layers, tiles, registers, modes, one reset) in a build that counts which
lines of the hardware description run (`COV=1`, Verilator's line coverage, limited to `rtl/` and N-EUREKA by
`tb/coverage.vlt`; with Wally counted too the simulation is ten times slower). `scripts/coverage_report.py` then lists
every line of `rtl/` that no test reached and compares the list with `results/coverage.txt`. A line that is not
reached and not in that file fails the run, so new hardware needs a test that runs it or a deliberate entry there.
It runs every night and keeps the report and the annotated sources. Here it takes about 40 minutes.

State: every counted line of our six files is reached, and `results/coverage.txt` is empty. Of N-EUREKA, 87%
of the counted lines are reached; the rest are the 16-bit and shift-only output modes, the test wrapper of the input
buffer and the wait state of the loop counter, none of which this design uses.

**What it found.** The first report had one line of ours unreached: the one that records an error of the queued
DMA. No test had ever raised that error. The test written for it (in `sw/main.c`, wrong addresses) pushes a copy from
the MRAM onto the DMA's second channel, which has no MRAM port. The error was reported as it should be, but the
transfer was queued all the same and waited for the MRAM for ever: the channel was dead until the next reset. Now a
refused transfer is reported and not taken, and the same holds for a push into a full queue (that second case is
changed by reading only; no test fills the queue). Cycle counts are unchanged.

A caution about the number: Verilator counts blocks of statements and branches, not every line and not every
condition inside an expression. "Reached" says a block ran, not that its result was checked; `scripts/mutation.py`
is the test for that.

## The state after all of it (28 December 2026)

Run on the final sources, after the twelve steps above:

- `scripts/mutation.py`, all 37 bugs: 36 noticed (27 by the layers, 5 by the register test, 1 by the mode test,
  3 by the tiles), the one left is the guard that no run reaches. Two more were added afterwards: a
  refused transfer of the queued DMA that is queued all the same (Q1, noticed by the layers), and the arbiter without
  its `dma_yield` term (Y1). No simulation notices Y1, as expected: only `make prove` does.
- 6x6 array: `check`, `check-tiles`, `check-regs`, `check-modes`, `check-reset`, `check JITTER=7`, the whole photo
  (1,832,910 block cycles) and ten random layers pass.
- `make f2-sim` (Amazon F2 version): the photo is classified correctly, 3,014,804 cycles, 48.2 ms at 62.5 MHz with
  start-up and printing (since then set to signed weights and 125 MHz: 2,707,537 cycles, 21.7 ms). It had not started any more since the random-timing test was added, because the memory
  models look for a `+jitter` option and the F2 simulation never handed Verilator an option list. Nobody noticed,
  because nothing ran it; it is in the nightly job now.

## Changes to third-party code

- Wally: none. Only the configuration differs from rv64gc: external window at 0x90000000 marked as uncached
  I/O, 1 MiB main memory (128 KiB on an FPGA), GPIO loopback off. The Amazon version also starts from the MRAM.
- N-EUREKA (`patches/`): the default branch merges weights into the activation port. The patch brings the weights
  out on their own port and allows more outstanding reads, which the MRAM latency needs. It also adds a signal for
  the weight word width, and lets the unused d2 weight stride register set the distance between input groups
  (0 keeps the original behaviour). For 6x6 the padding masks are widened to 64 pixels, and the input buffer's output
  uses plain vectors instead of interfaces, because Verilator otherwise needs more than 15 GB of memory.
- N-EUREKA and hwpe-ctrl, for FPGAs: clock enables and flip-flops instead of gated clocks and latches, see above.
- N-EUREKA bug fix, also in the patch: input prefetch could start twice for one patch, which swapped the two input
  buffers back and hung the accelerator. It hit every depthwise layer larger than one patch, and 1x1 layers whose last
  group of output channels has 2 or 3 channels. It now starts once per patch.
- N-EUREKA bug fix, `patches/neureka-tie-test-mode-pin.patch`: the input buffer memory has a test mode, and the pin
  that switches it on (`BIST`) was left unconnected. A simulation that starts every signal at zero reads it as off.
  Started from random values (Verilator `--x-initial unique`, `+verilator+rand+reset+2`) the buffer ignored the image
  data and the first job of every run was wrong. The pin is now tied to zero; 8 of 8 random starts are correct.
- N-EUREKA addition, `patches/neureka-signed-weights.patch`: two configuration bits. Bit 27 skips the weight offset
  pass, bit 28 negates the top bit plane of the weights (the scale stage already had an unused `invert` input).
- N-EUREKA speed-up, `patches/neureka-early-input-load.patch`: configuration bit 29 lets the load of the next inputs
  start while results are scaled and written out, see "Loading the next inputs early".
- N-EUREKA speed-up, also in the patch: input prefetch starts with the weight offset phase of a patch instead of halfway
  through the accumulations.

## Limits

- The MRAM is a timing model (9-cycle read latency, half-rate array) based on the Siracusa paper. No ECC, wear,
  power states or energy (see the energy estimate for a calculation). The programming time of 16 cycles per 64-bit word is an assumption.
- Only 8-bit weights were tested. Stride 2 was only tested with 3x3 kernels, padding 1 and even input sizes.
- N-EUREKA counts right and bottom padding from the edge of its full input buffer. `sw/main.c` compensates when the
  last patch is narrower; other drivers need the same correction.
- Wally, accelerator and memories run on one clock. The only clock-domain crossing is in the Amazon version.
- N-EUREKA must be soft-cleared before each job. Otherwise a job that follows a prefetch job hangs.
