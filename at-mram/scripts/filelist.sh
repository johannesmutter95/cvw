#!/bin/bash
# prints the RTL file list; needs ROOT, WALLY (this repository) and EXT (directory holding the PULP repositories)
set -e
echo "-I$ROOT/config -I$WALLY/config/shared"
echo "-I$EXT/hci/rtl/common -I$EXT/hwpe-ctrl/rtl -I$EXT/hwpe-stream/rtl"
echo "$WALLY/src/cvw.sv"
ls $WALLY/src/*/*.sv $WALLY/src/*/*/*.sv
T=$EXT/tech_cells_generic/src
echo $T/rtl/tc_clk.sv $T/deprecated/cluster_clk_cells.sv
S=$EXT/hwpe-stream/rtl
echo $S/hwpe_stream_package.sv $S/hwpe_stream_interfaces.sv
ls $S/basic/*.sv $S/fifo/*.sv
echo $S/streamer/hwpe_stream_addressgen_v3.sv
C=$EXT/hwpe-ctrl/rtl
echo $C/hwpe_ctrl_package.sv $C/hwpe_ctrl_interfaces.sv
ls $C/*.sv | grep -v -e _package -e _interfaces
H=$EXT/hci/rtl
echo $H/common/hci_package.sv $H/common/hci_interfaces.sv
for f in assign fifo mux_static r_valid_filter source sink; do echo $H/core/hci_core_$f.sv; done
N=$EXT/neureka/rtl
echo $N/neureka_package.sv
ls $N/accumulator/*.sv $N/input_buffer/*.sv $N/array/*.sv $N/ctrl/*.sv | grep -v _newer
echo $N/neureka_engine.sv $N/neureka_streamer.sv $N/neureka_top.sv $N/neureka_top_wrap.sv
echo $ROOT/tb/sim_jitter.sv $ROOT/rtl/mram_model.sv $ROOT/rtl/tcdm.sv $ROOT/rtl/weight_port_adapter.sv $ROOT/rtl/mram_dma.sv $ROOT/rtl/l2_dma.sv $ROOT/rtl/at_mram_subsystem.sv $ROOT/tb/checks.sv $ROOT/tb/tb_at_mram.sv
