# Collects the sources for Vivado. Named and called as Amazon's build_all.tcl expects. The design is open source, so this
# version does not encrypt anything.
if {[llength [glob -nocomplain -dir ${src_post_enc_dir} *]] != 0} {
  eval file delete -force [glob ${src_post_enc_dir}/*]
}
foreach f [glob -directory ${HDK_SHELL_DESIGN_DIR}/interfaces *.inc] { file copy -force $f ${src_post_enc_dir}/ }
foreach f [glob -directory ${design_dir} *.{v,sv,vh,svh,txt}]        { file copy -force $f ${src_post_enc_dir}/ }
