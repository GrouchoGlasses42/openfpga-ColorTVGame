// Entry point. The SoC BIOS loads boot.bin to 0x40000000 and jumps to its first
// instruction in machine mode, so _start must be the first thing in .text.
    .section .text.start, "ax"
    .global _start
_start:
    .option push
    .option norelax
    la gp, __global_pointer$
    .option pop
    la sp, _fstack

    // Enable the FPU (mstatus.FS = dirty); the program is built for ilp32d.
    li t0, 0x6000
    csrs mstatus, t0
    fscsr zero

    // Zero .bss (.data is already in place: the image is loaded where it runs).
    la a0, _fbss
    la a1, _ebss
1:  bgeu a0, a1, 2f
    sw zero, 0(a0)
    addi a0, a0, 4
    j 1b
2:
    call __libc_init_array   // C++ static constructors
    li a0, 0                 // argc
    li a1, 0                 // argv
    call main
3:  j 3b
