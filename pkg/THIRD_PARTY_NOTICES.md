# Third-party components

## Color TV-Game Simulator

The game logic, rendering and sound are the unmodified source of the Color
TV-Game Simulator libretro core: https://github.com/d-cglt/color-tv-game-simulator

MIT License, Copyright (c) 2026 Color TV-Game Core contributors.
See LICENSE-color-tv-game-simulator.txt. Its vendored `libretro.h` header
carries its own MIT notice.

## openfpga-litex

The FPGA bitstream (`colortvgame.rev`) is the openfpga-litex RISC-V SoC by
Adam Gastineau (agg23), https://github.com/agg23/openfpga-litex, built from
commit c21570d (0.1.0 plus the registered video output fix) with Quartus
Prime Lite 21.1.1, SignalTap disabled.

MIT License. See LICENSE-openfpga-litex.txt.

## Platform image

`Platforms/_images/colortvgame.bin` is derived from "Nintendo Color TV game 6"
by Chapuisat (Flickr), https://commons.wikimedia.org/wiki/File:Nintendo_Color_TV_game_6.jpg,
licensed CC BY 2.0 (https://creativecommons.org/licenses/by/2.0/). Changes:
cropped, scaled, converted to grayscale, tone-adjusted, darkened at the bottom
left, and overlaid with the logo below.

The "COLOR TV-GAME" wordmark is from
https://commons.wikimedia.org/wiki/File:Color_TV_Game_logo.svg, marked public
domain there (simple text, below the threshold of originality). It remains a
Nintendo trademark and is used only to identify the platform.

## Toolchain runtime

boot.bin links newlib (BSD-style licenses) and the GCC runtime libraries
(libstdc++, libgcc), which are covered by the GCC Runtime Library Exception.
