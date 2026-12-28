# Synthesis of cl_at_mram, called by Amazon's build_all.tcl
source ${HDK_SHELL_DIR}/build/scripts/synth_cl_header.tcl

print "Reading the design"
# files.txt lists the sources in compile order, packages first
set f [open ${src_post_enc_dir}/files.txt]
foreach name [split [string trim [read $f]] "\n"] { read_verilog -sv ${src_post_enc_dir}/$name }
close $f

read_xdc [list ${constraints_dir}/cl_synth_user.xdc ${constraints_dir}/cl_timing_user.xdc]
set_property PROCESSING_ORDER LATE [get_files cl_synth_user.xdc]
set_property PROCESSING_ORDER LATE [get_files cl_timing_user.xdc]

# The design runs at 125 MHz (divider 2). CLK_DIV=3 in the environment makes it 83 MHz, 4 62.5 MHz, and so on up to 8
set clk_div [expr {[info exists ::env(CLK_DIV)] ? $::env(CLK_DIV) : 2}]
print "Synthesising ${CL}, clock 250 MHz / $clk_div"
synth_design -mode out_of_context \
             -top ${CL} \
             -generic CLK_DIV=$clk_div \
             -include_dirs [list ${src_post_enc_dir} ${HDK_SHELL_DESIGN_DIR}/interfaces] \
             -verilog_define XSDB_SLV_DIS -verilog_define SYNTHESIS \
             -verilog_define AT_MRAM_FPGA -verilog_define AT_MRAM_BOOT \
             -part ${DEVICE_TYPE}

report_utilization -hierarchical -hierarchical_depth 6 -file ${reports_dir}/${CL}.${TAG}.post_synth_utilization.rpt
report_ram_utilization -file ${reports_dir}/${CL}.${TAG}.post_synth_memories.rpt

source ${HDK_SHELL_DIR}/build/scripts/synth_cl_footer.tcl
