# On the F2 instance: source sdk_setup.sh in aws-fpga first, it sets SDK_DIR and builds Amazon's library.
ifndef SDK_DIR
  $(error SDK_DIR is not set, run "source sdk_setup.sh" in the aws-fpga directory)
endif
run_f2: run_f2.c
	$(CC) -std=gnu11 -O2 -Wall -I$(SDK_DIR)/userspace/include $< -o $@ -L$(SDK_DIR)/userspace/lib/so -lfpga_mgmt
