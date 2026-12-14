# Color TV-Game for Analogue Pocket (native FPGA core)

A Verilog recreation of the Color TV-Game games for the Analogue Pocket. The
[Color TV-Game Simulator](https://github.com/d-cglt/color-tv-game-simulator)
(submodule) is the reference: its C++ classes are compiled into Verilator
testbenches, and the hardware must match them frame for frame and pixel for
pixel.

This is a recreation of the simulator's game rules, not an emulation of the
original hardware; see the simulator's README for what is and isn't verified.

The earlier soft-CPU version (the simulator running on the openfpga-litex
RISC-V SoC, ~28 fps) is on the `main` branch.

## Status

All 17 games of the simulator are ported with the simulator's own session
around them: the per-game launch menu over the animated preview, the 10-second
idle attract mode, the pause menu, the result screen and Original features
mode. Everything is verified frame by frame (and pixel by pixel, sample by
sample) against the simulator:

| Part | Test |
|---|---|
| Rally games (Tennis, Hockey incl. ice hockey, Volleyball, Ping-Pong; content IDs 0-13), computer opponent, menu previews | `make sim-tennis sim-rally sim-render sim-rally-demo sim-rally-math` |
| Shooting Game (14), match and preview | `make sim-shooting` |
| Racing 112 (15), match and preview | `make sim-racing` |
| Block Kuzushi (16), match and preview | `make sim-block` |
| Sound (game and preview tones, Racing timers), I2S output | `make sim-audio sim-i2s` |
| `.ctg` loading | `make sim-loader` |
| Whole core vs the real libretro core (core.cpp), scripted sessions, save states | `make sim-core` |
| Save states, Pocket side (APF handshake, blob buffer) | `make sim-savestate-apf` |

`sim-core` compiles the simulator's libretro core (with `patches/` applied to a
copy in `build/sim-upstream`) into the testbench and drives it as a frontend:
`retro_load_game` with the `.ctg` bytes, `retro_run` per frame, core options
through `GET_VARIABLE` (direct-launch lock on, demo rotation off, the Core
Settings below), and compares every video frame and audio sample with the
hardware's under the same controller input.

Out of scope: the simulator's game selector and its demo rotation (the
Pocket's file browser replaces it), the hidden diagnostic test menu
(Start+L2+R2), RF filter, analog sticks, rumble, game file generation and
preference files (menu choices persist for the session, as in the simulator
without a save directory).

## Playing

Open the core and pick a game in the Pocket's file browser
(`Assets/colortvgame/common/`): Tennis, Hockey, Volleyball, Ping-Pong,
Shooting Game, Racing 112, Block Kuzushi. Choosing another file from the
core's menu reloads the core with that game.

The launch menu works as in the simulator with "Lock direct-launched game" on
(no Return row; B does nothing), except that it has no START row: Up/Down
select a row, Left/Right change it, Start (or A) begins from any row (a patch
in `patches/` makes the reference do the same). The rally games have two more rows at the top,
VERSION (ORIGINAL / VARIANT; not on Ping-Pong) and PLAYERS (SINGLES /
DOUBLES), which switch between the four games of the sport (the simulator's
content IDs; a patch in `patches/` adds the same rows to the reference). Start
pauses a match (Resume / Restart / Exit); the result screen offers Restart /
Exit (A). After 10 s without input the menu hides and the preview plays as a
demo; any button brings the menu back.

- Rally games: player 1 D-pad; player 2 D-pad on controller 2, or X (up) /
  B (down) on the handheld, unless MODE is a computer opponent.
- Shooting: D-pad aims, A or Y fires; with TARGET MOVE manual player 2 moves
  the target (controller 2, or X/B).
- Racing: D-pad left/right steers, L low gear, R high gear; in 2-player mode
  player 2 steers with controller 2, or Y (left) / A (right) on the handheld.
- Block Kuzushi: D-pad left/right, A or Y serves.

Memories (save states) and sleep work in every screen. Opening the Pocket
menu pauses the game, so a Memory holds the moment the menu was opened; a
Memory loads only into the game file it was made with.

Core Settings, the simulator's frontend options that apply on the Pocket
(`tools/gen_interact.py`, decoded in `rtl/ctvg_core.sv`; a list's value 0 is
the simulator's default): Color (off = grayscale), Demo Sounds, Stereo,
Shooting Fire Sound, Original Features Mode, Rebound Behavior, Anti-Stalemate,
and D-Pad Sensitivity, a slider from 25% to 400% in steps of 5 (default 100%)
that scales the paddles', the shooter's, a manual target's and the cars'
D-pad movement as the simulator's "D-pad sensitivity" does (above 100% a
fast paddle, target or car is swept along its path for the collisions).

## Layout

```
rtl/ctvg_core.sv       video timing, settings, module wiring, video pipeline
rtl/session.sv         core.cpp's session: menus, previews, pause/result, attract
rtl/menu_overlay.sv    menu text, highlight, arrows, grayscale (Color off)
rtl/menu_rom.sv        menu strings and the simulator's 5x7 font (tools/gen_menu_rom.py)
rtl/ctg_loader.sv      .ctg file from data slot 0 -> game ID
rtl/settings_regs.sv   Core Settings registers (bridge 0x100000xx)
rtl/rally_*.sv, tennis_logic.sv    rally games, opponent, scene, renderer
rtl/shooting_*.sv      Shooting Game
rtl/racing_*.sv        Racing 112
rtl/block_*.sv         Block Kuzushi
rtl/audio_engine.sv    ctg::Audio; rtl/i2s_out.sv the Pocket's audio interface
rtl/savestate_*.sv     save states: state streaming (ctrl) and the Pocket side (apf)
rtl/CONVENTIONS.md     interfaces and rules every game module follows
sim/                   Verilator testbenches against the simulator's C++
fpga/                  Quartus project: Analogue core template (apf/, core/)
pkg/                   Pocket core files: JSON, groucho icon, platform image
patches/               reference patch: rally VERSION/PLAYERS menu rows (tests only)
tools/                 settings menu, menu ROM, save-state chains, table and bitstream converters, platform image
```

## Build

Everything runs in pinned Docker images:

```sh
make sim        # Verilator tests vs the simulator (verilator/verilator, arm64); sim-core's
                # sessions at a quarter of their length with one save each; logs in build/sim-out/
make sim-full   # the same with sim-core at full length and two saves each (~2 h): before a release
make bitstream  # Quartus Prime Lite 21.1.1 (ghcr.io/drizzt/quartus, as the NES core)
make package    # build/sdcard/ and build/groucho.ColorTVGame_0.2.0.zip
```

Copy the contents of `build/sdcard/` to the root of the Pocket's SD card. The
core installs as `Cores/groucho.ColorTVGame`.

## Notes

- Video uses the core template's timing: 12.288 MHz, 400x512 clocks per frame
  (60.000 Hz), 320x240 active, single-cycle VS/HS pulses. The Pocket receives
  exactly 320 pixels per line and scales them 5x to 1600x1200 at 4:3. Lesson
  from the soft-CPU version: other widths (322) garbled fine detail on the
  screen even though screenshots looked clean.
- Display modes: CRT Trinitron and PC Engine LT, as in the NES core.

## Save states

The simulator itself has none ("by design"), so they are the core's own; the
APF protocol is the one of groucho's NintendoArcade core (0x00A0 / 0x00A4,
blob at bridge address 0x40000000).

- What is saved: every register of the session, the games and the sound
  engine, plus the Shooting and Racing random-number RAMs (15,580 bytes). Not
  saved: video timing and the audio sample counters, which are locked to the
  frame, and the Core Settings, which stay as set on the Pocket (loading a
  Memory made with other settings behaves as if they were changed right after
  it).
- When: the game state only changes right after each frame's last line (the
  session and the games finish within ~3,300 clocks); the sound engine renders
  a frame's 800 samples from line 10 and is done 244 clocks before the next
  frame's line 10. `rtl/savestate_ctrl.sv` streams the game state at line 300
  and the sound state at line 9, x = 200, for saving and loading alike, so a
  loaded state continues exactly as the saved one did.
- How: `tools/gen_savestate.py` (run by `make savestate`) chains each state
  module's registers, found in the elaborated design (Verilator
  `--json-only`), and writes the load paths into the RTL between
  `BEGIN/END save state` markers. The controller rotates the chains 32 bits
  per clock (saving) or shifts the blob in (loading). `make sim` fails if the
  generated code is stale, so a register added to a module is never left out:
  run `make savestate` after changing a module's registers.
- The blob starts with a magic word, a signature of the register layout and
  the game file's ID; a Memory from another core version or another game file
  is refused.
- `sim-core` saves twice per session while comparing with the simulator (the
  save changes nothing), then checks that fresh hardware loading the save
  (wake from sleep), and hardware that played other input first and loads it
  while paused, repeat the next 120 frames picture for picture and sample for
  sample; that hardware then saves while paused and rewinds to it.
