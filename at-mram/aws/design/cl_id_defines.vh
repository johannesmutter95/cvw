// PCIe identity of the FPGA image. Amazon's build script reads these two lines.
`ifndef CL_ID_DEFINES
`define CL_ID_DEFINES
  // device ID (0xF000 to 0xF0FF is free to use with Amazon's vendor ID), vendor ID
  `define CL_SH_ID0       32'hF010_1D0F
  // subsystem ID, subsystem vendor ID
  `define CL_SH_ID1       32'h1D51_FEDC
`endif
