/* Program layout for the openfpga-litex SoC. boot.bin is loaded to the start of
   SDRAM (0x40000000) and executed in place. The SoC's default framebuffer DMA
   base is 0x40C00000, so code, data and heap must stay below it. The stack grows
   down from the top of the 64 MiB SDRAM, far above the framebuffer. */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY {
    main_ram : ORIGIN = 0x40000000, LENGTH = 0x04000000
}

__heap_limit = 0x40C00000;

SECTIONS
{
    .text : {
        KEEP(*(.text.start))
        *(.text .text.* .gnu.linkonce.t.*)
    } > main_ram

    .rodata : ALIGN(8) {
        *(.rodata .rodata.* .gnu.linkonce.r.*)
        *(.srodata .srodata.*)
    } > main_ram

    .preinit_array : ALIGN(4) {
        PROVIDE_HIDDEN(__preinit_array_start = .);
        KEEP(*(.preinit_array))
        PROVIDE_HIDDEN(__preinit_array_end = .);
    } > main_ram
    .init_array : ALIGN(4) {
        PROVIDE_HIDDEN(__init_array_start = .);
        KEEP(*(SORT_BY_INIT_PRIORITY(.init_array.*) SORT_BY_INIT_PRIORITY(.ctors.*)))
        KEEP(*(.init_array .ctors))
        PROVIDE_HIDDEN(__init_array_end = .);
    } > main_ram
    .fini_array : ALIGN(4) {
        PROVIDE_HIDDEN(__fini_array_start = .);
        KEEP(*(SORT_BY_INIT_PRIORITY(.fini_array.*) SORT_BY_INIT_PRIORITY(.dtors.*)))
        KEEP(*(.fini_array .dtors))
        PROVIDE_HIDDEN(__fini_array_end = .);
    } > main_ram

    /* C++ exception tables (the core uses try/catch). */
    .eh_frame : ALIGN(4) { KEEP(*(.eh_frame)) } > main_ram
    .gcc_except_table : { *(.gcc_except_table .gcc_except_table.*) } > main_ram

    .data : ALIGN(8) {
        *(.data .data.* .gnu.linkonce.d.*)
        . = ALIGN(8);
        PROVIDE(__global_pointer$ = . + 0x800);
        *(.sdata .sdata.* .gnu.linkonce.s.*)
    } > main_ram

    .bss (NOLOAD) : ALIGN(8) {
        _fbss = .;
        *(.sbss .sbss.* .gnu.linkonce.sb.*)
        *(.bss .bss.* .gnu.linkonce.b.*)
        *(COMMON)
        . = ALIGN(8);
        _ebss = .;
    } > main_ram

    _end = .;
    PROVIDE(end = .);
    _fstack = ORIGIN(main_ram) + LENGTH(main_ram);

    ASSERT(_end <= __heap_limit, "program overlaps the framebuffer at 0x40C00000")
}
