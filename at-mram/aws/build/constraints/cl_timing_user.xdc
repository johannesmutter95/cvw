# The two clocks meet only in host_bridge.sv and in the reset synchroniser. A request is held in registers while a toggle
# passes three flip-flops of the other clock, so the held values only have to arrive within two periods of that clock.
set clk_core [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *i_clk_div/O}]]
set clk_main [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *i_clk_div/I}]]
set_max_delay -datapath_only -from $clk_main -to $clk_core 12.0
set_max_delay -datapath_only -from $clk_core -to $clk_main 6.0
