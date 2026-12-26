OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS {
  . = 0x80000000;
  .text   : { *(.text.init) *(.text*) }
  .rodata : ALIGN(32) { *(.rodata*) *(.srodata*) }
  .data   : ALIGN(8) { *(.data*) *(.sdata*) }
  .bss    : ALIGN(8) { _bss_start = .; *(.bss*) *(.sbss*) *(COMMON) . = ALIGN(8); _bss_end = .; }
}
