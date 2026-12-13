# Color TV-Game for Analogue Pocket

An openFPGA core for the Analogue Pocket that runs the
[Color TV-Game Simulator](https://github.com/d-cglt/color-tv-game-simulator)
on agg23's [openfpga-litex](https://github.com/agg23/openfpga-litex) RISC-V platform.

The simulator is a git submodule, compiled from a copy with the small patches in
`patches/` applied (the submodule itself stays unmodified). It is a libretro
core, so this project contains a small libretro *frontend* that drives it on the
Pocket's soft CPU. Updating to a new simulator release is a submodule bump, a
check that the patches still apply, and a rebuild.

This is a recreation of the game rules, not an emulation of the original
hardware. See the simulator's README for what is and isn't verified.

## Layout

```
pocket/src/main.cpp       libretro frontend: input, video, audio, core options
pocket/src/settings.*     Pocket Core Settings -> simulator core options
pocket/src/platform.h     hardware interface
pocket/src/hw_pocket.cpp    ...on the Pocket (SoC registers)
pocket/src/hw_host.cpp      ...on a desktop, headless, for testing
pocket/src/start.S        RISC-V entry point
pocket/src/syscalls.c     newlib stubs (heap, UART, clock, entropy)
pocket/linker.ld          memory layout
patches/                  local patches to the simulator (applied in order)
pkg/                      Pocket core files: JSON, groucho icon, platform image
tools/platform-image/     script that builds the platform image (+ preview.png)
third_party/              simulator and openfpga-litex (submodules)
```

## Build

Clone with submodules (`git clone --recursive`, or `git submodule update --init`).
openfpga-litex's own nested submodules are only needed to rebuild the FPGA side.

**Desktop test build** (any C++17 compiler):

```sh
make test     # runs 900 frames with scripted input, writes build/frames/*.bmp
```

The test binary's options (`--frames`, `--dump`, `--press`, `--set`) are
documented at the top of `pocket/src/hw_host.cpp`.

**Pocket build** needs a bare-metal RISC-V GCC with an `rv32imafdc`/`ilp32d`
multilib. The Makefile uses an xPack `riscv-none-elf-gcc` unpacked into
`.toolchain/` if present, otherwise `riscv-none-elf-gcc` from `PATH`
(override with `CROSS=...`).

```sh
make pocket   # build/pocket/boot.bin
make package  # build/sdcard/ and "build/groucho.1977. Color TV-Game_0.1.0.zip"
```

`make bitstream` builds the FPGA side from `third_party/openfpga-litex`
(master, which includes the registered video output fix c21570d) with Quartus
Prime Lite 21.1.1 in Docker, the same pinned `ghcr.io/drizzt/quartus` image as
the NES core. `make package` uses that bitstream; `BITSTREAM=release` uses
agg23's prebuilt 0.1.0 instead, which garbles fine horizontal detail on the
Pocket screen (screenshots look clean, because they are taken before that
point). The core installs as `Cores/groucho.1977. Color TV-Game` (override with
`AUTHOR=...`).

Copy the contents of `build/sdcard/` to the root of the Pocket's SD card.

## Pocket specifics

- **Video.** The SoC's default framebuffer is 266x240. The frontend reprograms
  the LiteX video timing generator at startup (350x272 total at the fixed
  5.712 MHz pixel clock, exactly 60 Hz) for a 318x240 framebuffer; with the
  SoC's black column on each side the Pocket receives 320x240, which it scales
  by an integer 5x to 1600x1200. The simulator's outermost columns (0 and 319,
  border only) are not shown. `VIDEO_MODE=266` keeps the default timing and
  resamples horizontally instead.
- **Controls.** A confirm/fire, B back, Y fire/serve, Start pause, L/R the
  Racing gear lever (the core's L2/R2). Port 1 and 2 are controllers 1 and 2
  when docked. Dock analog sticks are off by default (Core Settings).
- **Core Settings.** Most simulator options are in the Pocket menu. Fixed on the
  Pocket: RF filter off (too slow for the soft CPU), vibration off (no rumble).
- **No saves yet.** The simulator remembers menu choices and the last game in
  files; openfpga-litex reports Pocket file writes as unreliable, so the
  frontend reports no save directory and those choices reset at power-off.
- **Display modes.** CRT (Trinitron) and PC Engine LT only, as in the NES core.
- **Platform image.** Built by `tools/platform-image/make_image.swift` from a
  CC BY 2.0 photo of a Color TV-Game 6 and the public-domain wordmark; credits
  are in `pkg/THIRD_PARTY_NOTICES.md`.
- **Frame skipping.** Game logic and sound always advance at 60 steps per
  second. When drawing a frame takes longer than one frame, the frontend runs
  the missed steps without drawing (patches/0001), so the game keeps its speed
  and the picture updates less often.
- **Diagnostics** (last Core Settings entry):
  - *Load bar*: bar along the top edge = share of the frame time used (green
    < 75%, yellow < 100%, red = late), plus three numbers: drawn-frame time and
    picture-conversion time (in % of a 60 Hz frame), and the share of frames
    drawn (cyan, 100% = 60 fps).
  - *Test pattern*: pauses the game and shows a fixed pattern (1-px lines
    every 8 columns, every 32nd red; colour bars; a fine-detail strip of
    alternating columns, checkerboard and 1x digits) with the CPU idle.
  - *Pattern + mem load*: the same pattern while the CPU saturates SDRAM.
  - *Pattern + game*: the pattern while the game runs, its picture discarded.
  - *Pattern redraw*: the pattern rewritten continuously, identical content.
  - *Freeze frame*: one game frame, then the core stops and the CPU idles.
  - *Memory benchmark*: CPU cycles per memory access (x10) for eight access
    patterns, listed in `run_memory_benchmark()` in `pocket/src/main.cpp`.
  Status is also printed on the UART every 600 frames.

## Known risks (untested on hardware)

- CPU budget: ~952,000 cycles per frame at 57.12 MHz. The simulator renders a
  full 320x240 32-bit frame and copies it once per frame; with SDRAM behind a
  4 KiB data cache this may not fit. Check with Diagnostics -> Load bar.
- The runtime 320x240 timing has not been confirmed on a Pocket.
