# One convolution layer on N-EUREKA with weights from an MRAM model, started by Wally.
#   make deps   fetch the PULP blocks at pinned commits, apply the patches (Wally is this repository)
#   make run    build and run   (SEED=, H=, W=, KIN=, KOUT=, CPU_REF=1,
#               KERNEL=1|3|3dw, PAD=0|1, STRIDE=1|2, LAYOUT=stream|vendor)
ROOT     := $(CURDIR)
export ROOT
export EXT   ?= $(ROOT)/deps
export WALLY ?= $(abspath $(ROOT)/..)
VERILATOR ?= verilator
CROSS     ?= riscv64-unknown-elf-
PE ?= 4
# COV=1: a build that counts which lines of the hardware description run (see 'make coverage'); own build directory
COV ?=
# MRAM_REG=1: with the register on the MRAM's read data (rtl/at_mram_subsystem.sv); own build directory
MRAM_REG ?=
B := build/pe$(PE)$(if $(FPGA),_fpga)$(if $(COV),_cov)$(if $(MRAM_REG),_reg)
H ?= 8
W ?= 8
KIN ?= 64
KOUT ?= 64
SEED ?= 1
KERNEL ?= 1
PAD ?= 0
STRIDE ?= 1
LAYOUT ?= stream
CPU_REF ?= 0
# QUICK=1: only the three plain runs of the layer, without the experiments (for collecting cycle counts)
QUICK ?=
#   AHEAD=0     MRAM words the weight port reads ahead (0 to 16; 8 without this option); 0 switches it off.
#               Applies to make run and make mobilenet FLOW=fused.
AHEAD ?=
#   SIGNED=1    weights stored as two's complement, so that the accelerator skips its weight offset pass.
#               For make mobilenet (FLOW=fused) this clips a few weights of the network, see README.
SIGNED ?= 0
#   EARLY=0     switches off early input loading: with prefetch, the accelerator otherwise loads the next inputs already
#               while it scales and writes out results. Applies to make run, make net and make mobilenet FLOW=fused.
EARLY ?= 1
ADEF := $(if $(AHEAD),-DAHEAD=$(AHEAD)) $(if $(filter 1,$(EARLY)),-DEARLY_LOAD) $(if $(JITTER),-DRANDOM_TIMING) $(if $(QUICK),-DQUICK)

#   FPGA=1      the 128 KiB program RAM of rtl/fpga_top.sv instead of 1 MiB (enough for tiles and mobilenet)
FPGA ?=
STACK := $(if $(FPGA),0x80020000,0x80100000)

NOWARN := -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -Wno-UNOPTFLAT -Wno-LATCH -Wno-COMBDLY -Wno-TIMESCALEMOD -Wno-ENUMVALUE -Wno-BLKANDNBLK
CC_RV   = $(CROSS)gcc -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -O2 -Wall -Wno-unused-function -ffreestanding -nostdlib
VFLAGS := $(if $(FPGA),-DAT_MRAM_FPGA) $(if $(COV),--coverage-line $(ROOT)/tb/coverage.vlt) --binary --timing --assert -j 0 --top-module tb_at_mram -GPE=$(PE) $(if $(MRAM_REG),-GMRAM_REG=1) -DSYNTHESIS --bbox-unsup \
  $(NOWARN) \
  --MAKEFLAGS OPT_FAST=-O2 -Mdir $(B)/obj $(ROOT)/tb/dpi.cpp

#   JITTER=n    random timing (any target that simulates): the memories refuse grants and delay answers at random,
#               seeded by n. Results must not change, only cycle counts. See README "Tests of the tests".
#   SIMARGS=    further arguments for the simulation, e.g. +max_cycles=
JITTER ?=
#   SLEEP=1     Wally's clock stands still while Wally waits in wfi for the accelerator (README, "Sleep")
SLEEP ?=
SIMARGS ?=
SIM := $(if $(JITTER),+jitter=$(JITTER)) $(if $(SLEEP),+sleep) $(if $(COV),+verilator+coverage+file+$(B)/cov_$$$$.dat) $(SIMARGS)
#   PE=6        6x6 processing elements as in Siracusa instead of 4x4 (any target)
#   make net    build and run a network   (NET=small|bottleneck, SEED=, SIZE=,
#               VARIANTS=bit mask of the weight placements to run, see sw/network.c)
SIZE ?= 16
VARIANTS ?= 31
#   make tiles  run a tiled MobileNet-V2 block with the paper's memory flow
#               (STAGE=, see the list in model/gen_tiles.py; WEIGHTS=mram|dma, SEED=,
#               DMA_WAYS=1|2: 2 lets the DMA move data in and out at the same time)
STAGE ?= 14x64
WEIGHTS ?= mram
DMA_WAYS ?= 1
T = $(B)/tiles_$(STAGE)_$(WEIGHTS)_$(DMA_WAYS)
#   make mobilenet  the trained network on one image (MODEL=, IMAGE=, WEIGHTS=, DMA_WAYS=), see README
#               FLOW=fused   keeps data in L1 between layers (model/gen_fused.py, sw/fused.c; CHECK=i/n stores every
#                            n-th tensor that lives in L1, for tests)
#               FLOW=layers  moves every layer's input and output through L2 as in the paper (model/gen_mobilenet.py, sw/tiles.c)
FLOW ?= fused
CHECK ?=
MN_GEN  = $(if $(filter fused,$(FLOW)),model/gen_fused.py --signed $(SIGNED) $(if $(CHECK),--check $(CHECK)),model/gen_mobilenet.py)
MN_PROG = $(if $(filter fused,$(FLOW)),fused,tiles)
MODEL ?= deps/mobilenet_v2_1.0_224_quant.tflite
IMAGE ?=
M = $(B)/mobilenet_$(FLOW)_$(basename $(notdir $(IMAGE)))_$(WEIGHTS)_$(DMA_WAYS)$(if $(filter 1,$(SIGNED)),_signed)$(if $(filter 1,$(EARLY)),_early)$(subst /,of,$(CHECK))
NET ?= small


.PHONY: run net tiles mobilenet f2-image f2-sim deps clean check check-tiles check-tcdm check-regs check-reset check-modes check-same check-random check-model prove coverage check-photo FORCE
#   make check        the short regression that runs on every push (.github/workflows/at-mram.yml): one layer of every
#                     kind, each with weights from MRAM and from SRAM, every output byte compared. About a minute after the build.
#   make check-photo  the nightly one: the trained MobileNet-V2 on one photo (scripts/fetch_model.sh fetches model and photo)
#                     With the default settings the accelerator's cycle counts are also compared with results/check_cycles.txt,
#                     because a change that only makes the design slower leaves every output byte right. After a change
#                     that is meant to alter the speed, copy build/pe4/cycles.txt over that file.
CYCLES_FIXED := $(if $(JITTER)$(SLEEP)$(AHEAD)$(FPGA)$(MRAM_REG)$(filter-out 4,$(PE))$(filter-out 1,$(EARLY)),,yes)
check:
	@rm -f $(B)/cycles.txt
	@set -e; for a in "" "H=7 W=5 KIN=40 KOUT=24 SEED=3" "KERNEL=3 PAD=1 KIN=32 KOUT=32" "KERNEL=3dw PAD=1 KIN=32 KOUT=32" \
	    "KERNEL=3 PAD=1 STRIDE=2 KIN=32 KOUT=32" "SIGNED=1" "LAYOUT=vendor"; do \
	  $(MAKE) --no-print-directory run $$a; \
	  awk '/^==/ {h = $$0} /accelerator cycles/ {print h; print}' $(B)/run.log >> $(B)/cycles.txt; \
	  ! grep -q "no copy finished" $(B)/run.log || { echo "at-mram check: the DMA copies must end during the job"; exit 1; }; \
	done
	@echo "at-mram check: all layers matched"
ifeq ($(CYCLES_FIXED),yes)
	@scripts/check_cycles.py results/check_cycles.txt $(B)/cycles.txt
endif
#   make check-tiles  two blocks of MobileNet-V2 with the paper's memory flow, which uses the second-level memory and
#                     its DMA: weights in the MRAM and copied, one-way and two-way DMA. Under ten seconds each.
check-tiles:
	$(MAKE) --no-print-directory tiles STAGE=14x64 WEIGHTS=mram DMA_WAYS=1
	$(MAKE) --no-print-directory tiles STAGE=14x64 WEIGHTS=dma DMA_WAYS=2
	$(MAKE) --no-print-directory tiles STAGE=14x96s2 WEIGHTS=mram DMA_WAYS=2
	$(MAKE) --no-print-directory tiles STAGE=14x96s2 WEIGHTS=dma DMA_WAYS=1
	@echo "at-mram check-tiles: all tiles matched"
#   make check-tcdm   the activation memory alone (tb/tb_tcdm.sv): the slots promised to the CPU and the DMA, and random
#                     accesses on all ports against a plain byte array. A few seconds.
check-tcdm: $(B)/tcdm/Vtb_tcdm
	$(B)/tcdm/Vtb_tcdm
$(B)/tcdm/Vtb_tcdm: rtl/tcdm.sv tb/tb_tcdm.sv tb/sim_jitter.sv
	mkdir -p $(B)/tcdm
	$(VERILATOR) --binary --timing --assert -j 0 --top-module tb_tcdm $(NOWARN) -Mdir $(B)/tcdm $(addprefix $(ROOT)/,$^) \
	  > $(B)/tcdm/verilator.log 2>&1 || (grep -A6 -m20 Error $(B)/tcdm/verilator.log; false)
#   make check-regs   the registers (sw/regs.c): values after reset, read back, counters, writes while a copy runs. Seconds.
check-regs: $(B)/obj/Vtb_at_mram $(B)/regs.hex
	$(B)/obj/Vtb_at_mram +image=$(B)/regs.hex $(SIM)
#   make check-reset  a reset in the middle of a job (RESETS = accelerator busy cycles before it): the program starts
#                     again and has to pass. About 20 s per reset.
RESETS ?= 300 2000 3700 5000 6800 8200
check-reset:
	@set -e; for n in $(RESETS); do \
	  $(MAKE) --no-print-directory run KERNEL=3 PAD=1 KIN=32 KOUT=32 SIMARGS="+reset_busy=$$n $(SIMARGS)" > $(B)/reset.log 2>&1 || { cat $(B)/reset.log; exit 1; }; \
	  grep "^\[tb\] reset" $(B)/reset.log; \
	done
	@echo "at-mram check-reset: every run passed after its reset"
#   make check-modes  N-EUREKA modes MobileNet-V2 never uses (sw/modes.c): unscaled sums, a shift per channel, sums that
#                     start from values in memory. Four layers, a few seconds each.
MODES ?= "--kernel 1 --kin 64 --kout 64" "--kernel 1 --kin 32 --kout 64 --height 7 --width 5" \
         "--kernel 3 --pad 1 --kin 32 --kout 40 --height 7 --width 5 --seed 2" "--kernel 3dw --pad 1 --kin 64 --kout 64 --height 6 --width 7 --seed 4"
check-modes: $(B)/obj/Vtb_at_mram
	@set -e; for m in $(MODES); do \
	  python3 model/gen_modes.py $$m --out $(B)/modes.h; \
	  $(MAKE) --no-print-directory $(B)/modes.hex > /dev/null; \
	  $(B)/obj/Vtb_at_mram +image=$(B)/modes.hex $(SIM) > $(B)/modes.log || { cat $(B)/modes.log; exit 1; }; \
	  grep -e "^==" -e "wrong" $(B)/modes.log; \
	done
	@echo "at-mram check-modes: every mode matched"
#   make check-same   our changes to N-EUREKA must not show while their option bits are off. Builds a second simulation
#                     in which the two patches that add options (signed weights, early input loading) are taken out
#                     again, runs layers without the options in both, and compares every output of the accelerator in
#                     every cycle. About ten minutes for the second build.
REF := build/ref$(PE)
SAME ?= "" "H=7 W=5 KIN=40 KOUT=24 SEED=3" "KERNEL=3 PAD=1 KIN=32 KOUT=32" "KERNEL=3dw PAD=1 KIN=32 KOUT=32" \
        "KERNEL=3 PAD=1 STRIDE=2 KIN=32 KOUT=32" "LAYOUT=vendor"
$(REF)/ext/neureka/rtl/neureka_top.sv: patches/*.patch
	mkdir -p $(REF)/ext/neureka
	for d in hci hwpe-ctrl hwpe-stream tech_cells_generic; do ln -sfn $(EXT)/$$d $(REF)/ext/$$d; done
	cp -rT $(EXT)/neureka $(REF)/ext/neureka
	git -C $(REF)/ext/neureka apply -R $(ROOT)/patches/neureka-early-input-load.patch
	git -C $(REF)/ext/neureka apply -R $(ROOT)/patches/neureka-signed-weights.patch
	touch $@
check-same: $(REF)/ext/neureka/rtl/neureka_top.sv
	@set -e; n=0; for a in $(SAME); do n=$$((n+1)); \
	  $(MAKE) --no-print-directory run $$a EARLY=0 SIGNED=0 SIMARGS="+ports=$(B)/ports.txt $(SIMARGS)" > $(B)/same.log 2>&1 || { tail -20 $(B)/same.log; exit 1; }; \
	  $(MAKE) --no-print-directory run $$a EARLY=0 SIGNED=0 B=$(REF) EXT=$(ROOT)/$(REF)/ext SIMARGS="+ports=$(REF)/ports.txt $(SIMARGS)" > $(REF)/same.log 2>&1 || { tail -20 $(REF)/same.log; exit 1; }; \
	  cmp $(B)/ports.txt $(REF)/ports.txt || { echo "at-mram check-same: layer $$n ($$a) differs, see $(B)/ports.txt and $(REF)/ports.txt"; exit 1; }; \
	  echo "layer $$n: $$(wc -l < $(B)/ports.txt) cycles compared, all alike"; \
	done
	@echo "at-mram check-same: with the options off the patched accelerator behaves like the one without the patches"
#   make prove        proofs for the arbiter of the activation memory (formal/tcdm.sby): one port per bank, the promised
#                     slots, and the longest wait of every port, for all sequences of requests. Half a minute.
#                     Needs: pip install yowasp-yosys z3-solver
SBY ?= yowasp-sby --yosys yowasp-yosys --smtbmc yowasp-yosys-smtbmc
prove:
	cd formal && $(SBY) -f -d ../$(B)/prove tcdm.sby prove > ../$(B)/prove.log 2>&1 || { grep -e "failed assertion" -e DONE ../$(B)/prove.log; exit 1; }
	cd formal && $(SBY) -f -d ../$(B)/cover tcdm.sby cover > ../$(B)/cover.log 2>&1 || { grep -e "unreached" -e DONE ../$(B)/cover.log; exit 1; }
	@grep -h "DONE" $(B)/prove.log $(B)/cover.log
#   make check-model  the cycle model (model/cycles.py) against the 422 simulated layers in results/cycle_data.txt. A second.
#                     After a change that alters the accelerator's timing: scripts/random_layers.py --plain --count 400
#                     --record results/cycle_data.txt (into an empty file, an hour), then model/cycles.py --fit.
check-model:
	model/cycles.py --check results/cycle_data.txt --tolerance 20
#   make coverage     line coverage: the short regression in a build that counts which lines run (COV=1), then a report
#                     of the lines of rtl/ that no test reaches, compared with results/coverage.txt. Quarter of an hour.
C := build/pe$(PE)_cov
coverage:
	rm -f $(C)/cov_*.dat
	$(MAKE) --no-print-directory COV=1 check check-tiles check-regs check-modes check-reset RESETS=3700 > $(C).log 2>&1 || { tail -20 $(C).log; exit 1; }
	verilator_coverage --annotate $(C)/annotated --annotate-all --annotate-min 1 --write $(C)/all.dat $(C)/cov_*.dat > /dev/null
	scripts/coverage_report.py $(C)/annotated results/coverage.txt > $(C)/report.txt; s=$$?; cat $(C)/report.txt; exit $$s
#   make check-random  layers of random shape and options (scripts/random_layers.py): COUNT= layers from RSEED=,
#                     RJITTER=1 gives each of them random memory timing as well. About 15 seconds a layer.
COUNT ?= 20
RSEED ?= 1
RJITTER ?=
check-random: $(B)/obj/Vtb_at_mram
	scripts/random_layers.py --seed $(RSEED) --count $(COUNT) --pe $(PE) $(if $(RJITTER),--jitter)
check-photo:
	$(MAKE) --no-print-directory mobilenet IMAGE=photos/n01443537_goldfish.JPEG

run: $(B)/obj/Vtb_at_mram $(B)/prog.hex
	$(B)/obj/Vtb_at_mram +image=$(B)/prog.hex $(SIM) > $(B)/run.log; s=$$?; cat $(B)/run.log; exit $$s

net: $(B)/obj/Vtb_at_mram $(B)/net.hex
	$(B)/obj/Vtb_at_mram +image=$(B)/net.hex +max_cycles=50000000 $(SIM)

tiles: $(B)/obj/Vtb_at_mram
	python3 model/gen_tiles.py --stage $(STAGE) --weights $(WEIGHTS) --dma-ways $(DMA_WAYS) --pe $(PE) --seed $(SEED) --dir $(T)
	$(MAKE) --no-print-directory $(T)/tiles.hex
	$(B)/obj/Vtb_at_mram +image=$(T)/tiles.hex +mram=$(T)/mram.hex +l2=$(T)/l2.hex +l2_expect=$(T)/l2_expect.hex $(SIM)

mobilenet: $(B)/obj/Vtb_at_mram
	python3 $(MN_GEN) --model $(MODEL) --image $(IMAGE) --weights $(WEIGHTS) --dma-ways $(DMA_WAYS) --pe $(PE) --dir $(M)
	$(MAKE) --no-print-directory $(M)/$(MN_PROG).hex
	$(B)/obj/Vtb_at_mram +image=$(M)/$(MN_PROG).hex +mram=$(M)/mram.hex +l2=$(M)/l2.hex +l2_expect=$(M)/l2_expect.hex $(SIM) +max_cycles=50000000

#   make f2-image  the three files for aws/host/run_f2 (IMAGE=, MODEL=, WEIGHTS=, DMA_WAYS= as for mobilenet)
#   make f2-sim    simulates the Amazon version: run_f2 loads the files, runs the network and checks the result, all over
#                  Amazon's register interface (AWS= directory of aws-fpga, CLK_DIV=)
#                  The F2 version uses signed weights (SIGNED=0 switches back) and 125 MHz: Amazon's 250 MHz clock
#                  divided by CLK_DIV=2. Whether the design meets 125 MHz only the Vivado run shows; 3 = 83 MHz, 4 = 62.5 MHz.
CLK_DIV ?= 2
f2-image f2-sim: SIGNED = 1
AWS ?=
F2 = build/f2/$(FLOW)_$(basename $(notdir $(IMAGE)))_$(WEIGHTS)_$(DMA_WAYS)$(if $(filter 1,$(SIGNED)),_signed)$(if $(filter 1,$(EARLY)),_early)
S  = build/f2/sim_$(CLK_DIV)
f2-image:
	python3 $(MN_GEN) --model $(MODEL) --image $(IMAGE) --weights $(WEIGHTS) --dma-ways $(DMA_WAYS) --pe 4 --dir $(F2)
	$(CC_RV) -DPE_DIM=4 -DTWO_WAY=$(if $(filter 2,$(DMA_WAYS)),1,0) -I$(F2) -Isw -Wl,--defsym=_stack_top=0x80020000 -T sw/link.ld \
	  $(ADEF) sw/crt0.S sw/$(MN_PROG).c -o $(F2)/program.elf
	$(CC_RV) -Wl,-Ttext=0x913C0000,-e_boot sw/boot.S -o $(F2)/boot.elf
	$(CROSS)objcopy -O binary $(F2)/program.elf $(F2)/program.bin
	$(CROSS)objcopy -O binary -j .text $(F2)/boot.elf $(F2)/boot.bin
	python3 aws/pack_image.py $(F2) --boot $(F2)/boot.bin --program $(F2)/program.bin

f2-sim: $(S)/Vcl_at_mram f2-image
	$(S)/Vcl_at_mram -t 100000 -m $(F2)/mram.bin -i $(F2)/l2.bin -e $(F2)/l2_expect.bin

SDK_INC = $(abspath $(AWS))/sdk/userspace/include
SHELL_IF = $(abspath $(AWS))/hdk/common/shell_stable/design
$(S)/Vcl_at_mram: rtl/*.sv aws/design/* aws/sim/* aws/host/run_f2.c config/config.vh scripts/filelist.sh patches/*.patch
	@test -d "$(SHELL_IF)" || (echo "set AWS= to the directory of aws-fpga"; false)
	mkdir -p $(S)
	scripts/filelist.sh | sed 's/ [^ ]*checks.sv [^ ]*tb_at_mram.sv//' > $(S)/files.f
	$(CC) -std=gnu11 -O2 -Wall -I$(SDK_INC) -c aws/host/run_f2.c -o $(S)/host.o
	$(VERILATOR) --cc --exe --build --assert -j 0 --top-module cl_at_mram -GCLK_DIV=$(CLK_DIV) -DAT_MRAM_FPGA -DAT_MRAM_BOOT -DSYNTHESIS \
	  --bbox-unsup $(NOWARN) --MAKEFLAGS OPT_FAST=-O2 -Mdir $(S) -I$(SHELL_IF)/interfaces -Iaws/design -f $(S)/files.f \
	  $(ROOT)/aws/sim/bufgce_div.sv $(SHELL_IF)/sh_ddr/sh_ddr.stub.sv \
	  $(addprefix $(ROOT)/aws/design/,host_bridge.sv host_soc.sv cl_at_mram.sv) \
	  -CFLAGS -I$(SDK_INC) $(ROOT)/aws/sim/fpga_pci_sim.cpp $(ROOT)/$(S)/host.o $(ROOT)/tb/dpi.cpp > $(S)/verilator.log 2>&1 \
	  || (grep -A6 -m20 Error $(S)/verilator.log; false)

deps:
	scripts/fetch_deps.sh

$(B)/obj/Vtb_at_mram: rtl/*.sv tb/*.sv $(if $(COV),tb/coverage.vlt) tb/dpi.cpp config/config.vh scripts/filelist.sh patches/*.patch
	mkdir -p $(B)
	scripts/filelist.sh > $(B)/files.f
	$(VERILATOR) $(VFLAGS) -f $(B)/files.f > $(B)/verilator.log 2>&1 || (grep -A6 -m20 Error $(B)/verilator.log; false)

$(B)/layer.h: FORCE
	mkdir -p $(B)
	python3 model/gen_layer.py --height $(H) --width $(W) --kin $(KIN) --kout $(KOUT) --seed $(SEED) \
	  --kernel $(KERNEL) --pad $(PAD) --stride $(STRIDE) --layout $(LAYOUT) --signed $(SIGNED) --out $@
$(B)/network.h: FORCE
	mkdir -p $(B)
	python3 model/gen_network.py --net $(NET) --size $(SIZE) --seed $(SEED) --out $@
$(B)/prog.elf: sw/main.c $(B)/layer.h
$(B)/net.elf: sw/network.c $(B)/network.h
$(B)/regs.elf: sw/regs.c
$(B)/modes.elf: sw/modes.c $(B)/modes.h
$(B)/modes.h: ;
$(B)/%/tiles.elf: sw/tiles.c sw/answer.h sw/crt0.S sw/link.ld sw/driver.h $(B)/%/tiles.h
	$(CROSS)gcc -march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -O2 -Wall -Wno-unused-function -ffreestanding -nostdlib -DPE_DIM=$(PE) \
	  -DTWO_WAY=$(if $(filter 2,$(DMA_WAYS)),1,0) -I$(@D) -Isw -Wl,--defsym=_stack_top=$(STACK) -T sw/link.ld sw/crt0.S sw/tiles.c -o $@
$(B)/%/fused.elf: sw/fused.c sw/answer.h sw/crt0.S sw/link.ld sw/driver.h $(B)/%/tiles.h
	$(CROSS)gcc -march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -O2 -Wall -Wno-unused-function -ffreestanding -nostdlib -DPE_DIM=$(PE) \
	  -DTWO_WAY=$(if $(filter 2,$(DMA_WAYS)),1,0) -I$(@D) -Isw -Wl,--defsym=_stack_top=$(STACK) $(ADEF) -T sw/link.ld sw/crt0.S sw/fused.c -o $@
$(B)/%.elf: sw/crt0.S sw/link.ld sw/driver.h
	$(CROSS)gcc -march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -O2 -Wall -ffreestanding -nostdlib -DPE_DIM=$(PE) -DVARIANTS=$(VARIANTS) \
	  $(if $(filter 1,$(CPU_REF)),-DCPU_REFERENCE) $(ADEF) -I$(B) -Isw -Wl,--defsym=_stack_top=$(STACK) -T sw/link.ld sw/crt0.S $(filter %.c,$^) -o $@
$(B)/%.hex: $(B)/%.elf
	$(CROSS)objcopy -O binary $< $(B)/$*.bin
	python3 -c "d=open('$(B)/$*.bin','rb').read();d+=bytes(-len(d)%8);print('\n'.join(d[i:i+8][::-1].hex() for i in range(0,len(d),8)))" > $@
clean:
	rm -rf $(B)
