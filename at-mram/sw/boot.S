# First instructions after reset when the program is stored in the MRAM (AT_MRAM_BOOT): copies it to the program RAM and
# starts it there. aws/pack_image.py puts this code at MRAM offset 0x3C0000, the program's size in bytes at +0x38 and the
# program at +0x40.
.section .text
.globl _boot
_boot:
  auipc t0, 0               # address of _boot
  ld    t1, 0x38(t0)        # size, a multiple of 8
  addi  t0, t0, 0x40
  add   t1, t1, t0
  li    t2, 1
  slli  t2, t2, 31          # 0x80000000, program RAM
  mv    t3, t2
1:ld    t4, 0(t0)
  sd    t4, 0(t3)
  addi  t0, t0, 8
  addi  t3, t3, 8
  bltu  t0, t1, 1b
  fence.i
  jr    t2
