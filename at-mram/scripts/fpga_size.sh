#!/bin/bash
# Synthesises one part of the design with Yosys for an AMD UltraScale+ FPGA and prints the primitives it needs.
#   scripts/fpga_size.sh wally | memories
#   scripts/fpga_size.sh pe | accumulator | rest [4|6]
# The accelerator is too large to synthesise in one piece on a small computer. Its size is n x n times "pe" plus n x n
# times "accumulator" plus "rest", with n = 4 or 6. "rest" needs about 6 GB of memory.
# Needs Yosys 0.72 or newer with the slang front end (conda-forge's yosys package has it); YOSYS= names the program,
# OUT= the directory for scripts and logs (default build/fpga).
set -euo pipefail
export ROOT=$(cd "$(dirname "$0")/.." && pwd); export EXT=${EXT:-$ROOT/deps}; export WALLY=${WALLY:-$(cd "$ROOT/.." && pwd)}
PART=${1:?wally, memories, pe, accumulator or rest}; PE=${2:-4}; OUT=${OUT:-$ROOT/build/fpga}; mkdir -p "$OUT"
ENGINE=neureka_top_wrap.i_neureka_top.i_engine
ACC="--keep-hierarchy --top neureka_top_wrap -G PE_H=$PE -G PE_W=$PE"
# Yosys does not know the parameters of a black box
UNSET="setparam $(printf -- '-unset %s ' TP_IN TP_OUT CNT BW MP ID N_CORES N_CONTEXT PE_H PE_W REGFILE_N_EVT)"
case $PART in
  wally)       READ="--top fpga_top --blackboxed-module at_mram_subsystem";         TOP=fpga_top;          PRE="$UNSET t:at_mram_subsystem" ;;
  memories)    READ="--top at_mram_subsystem --blackboxed-module neureka_top_wrap"; TOP=at_mram_subsystem; PRE="$UNSET t:neureka_top_wrap" ;;
  pe)          READ=$ACC; TOP="\\neureka_binconv_pe\$$ENGINE.i_binconv_array.column_gen[0].i_pe";          PRE= ;;
  accumulator) READ=$ACC; TOP="\\neureka_accumulator_normquant\$$ENGINE.accumulator_gen[0].i_accumulator"; PRE= ;;
  rest)        READ=$ACC; TOP=neureka_top_wrap; PRE="blackbox neureka_binconv_pe* neureka_accumulator_normquant*" ;;
  *) echo "unknown part $PART" >&2; exit 1 ;;
esac
LIST=$("$ROOT/scripts/filelist.sh")
INC=$(grep '^-I' <<<"$LIST" | tr ' ' '\n' | sed 's/^-I/-I /' | tr '\n' ' ')
FILES=$(grep -v '^-I' <<<"$LIST" | tr ' ' '\n' | grep -v -e tb_at_mram -e sim_jitter -e checks.sv | tr '\n' ' ')
# synth_xilinx without its resource sharing step, which takes very long on the accelerator
SYNTH="synth_xilinx -family xcup -uram -noiopad -noclkbuf -flatten -top part"
RUN=$OUT/$PART$PE.ys; LOG=$OUT/$PART$PE.log
cat > "$RUN" <<EOF
read_slang -j 1 $READ -DSYNTHESIS -DAT_MRAM_FPGA $INC $FILES $ROOT/rtl/fpga_top.sv
$PRE
hierarchy -top $TOP
rename -top part
setattr -set fsm_encoding "none" w:*
$SYNTH -run begin:coarse
techmap -map +/cmp2lut.v -map +/cmp2lcu.v -D LUT_WIDTH=6
alumacc
opt
memory -nomap
opt_clean
$SYNTH -run map_memory:check
stat
EOF
${YOSYS:-yosys} -Q "$RUN" > "$LOG" 2>&1 || { grep -m5 ERROR "$LOG"; exit 1; }
# the last statistics block of the log (the log of the accelerator at 6x6 has more than 20 MB)
LAST=$(grep -n 'Printing statistics' "$LOG" | tail -n 1 | cut -d: -f1)
STAT=$(tail -n +"$LAST" "$LOG" | grep -E '^ +[0-9]+ +[A-Z$]' | awk '!seen[$2]++')
if grep -qE ' (LDCE|LDPE|\$_DLATCH)' <<<"$STAT"; then echo "latches found, see $LOG"; exit 1; fi
awk '{print} $2 ~ /^LUT[1-6]$/ {n += $1} $2 ~ /^RAM(32M16|64M8)$/ {n += 8 * $1} END {print "LUTs in total, memories included: " n}' <<<"$STAT"
