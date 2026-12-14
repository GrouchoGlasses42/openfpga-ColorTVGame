# Color TV-Game for Analogue Pocket (native FPGA core)

This core is a Verilog recreation of the Color TV-Game games for the Analogue
Pocket. The [Color TV-Game Simulator](https://github.com/d-cglt/color-tv-game-simulator)
is the reference for the core. It is a submodule of this repository.

The test benches compile the C++ classes of the simulator. The hardware must
give the same result as the simulator in each frame and in each pixel.

The core recreates the game rules of the simulator. It is not an emulation of
the original hardware. The README of the simulator tells which parts are
verified.

## Status

The core has all 17 games of the simulator. It also has the session of the
simulator around the games:

- The launch menu of each game, over the animated preview
- The attract mode after 10 seconds without input
- The pause menu
- The result screen
- The Original Features mode

The tests compare the core with the simulator in each frame, pixel and audio
sample:

| Part | Test |
|---|---|
| Rally games (Tennis, Hockey with ice hockey, Volleyball, Ping-Pong; content IDs 0-13), computer opponent, menu previews | `make sim-tennis sim-rally sim-render sim-rally-demo sim-rally-math` |
| Shooting Game (14), match and preview | `make sim-shooting` |
| Racing 112 (15), match and preview | `make sim-racing` |
| Block Kuzushi (16), match and preview | `make sim-block` |
| Sound (game and preview tones, Racing timers), I2S output | `make sim-audio sim-i2s` |
| `.ctg` file load | `make sim-loader` |
| Full core against the libretro core of the simulator (core.cpp): scripted sessions, pause | `make sim-core` |

The `sim-core` test bench operates as a libretro frontend:

1. It applies the patches in `patches/` to a copy of the simulator in
   `build/sim-upstream`.
2. It compiles the libretro core of the simulator into the test bench.
3. It loads the game with `retro_load_game` and the `.ctg` bytes.
4. It sets the core options through `GET_VARIABLE`. The direct-launch lock is
   on. The demo rotation is off. The Core Settings are as given below.
5. It calls `retro_run` one time for each frame.
6. It sends the same controller input to the simulator and to the hardware.
   Then it compares each video frame and each audio sample.

These parts of the simulator are not in the core:

- The game selector and the demo rotation. The file browser of the Pocket
  replaces them.
- The hidden diagnostic test menu (Start+L2+R2)
- The RF filter, the analog sticks and the rumble
- The generation of game files
- The preference files. The core keeps the menu choices only until you close
  the game. The simulator does the same when it has no save directory.

## Playing

1. Start the core.
2. Select a game in the file browser of the Pocket
   (`Assets/colortvgame/common/`). The games are Tennis, Hockey, Volleyball,
   Ping-Pong, Shooting Game, Racing 112 and Block Kuzushi.

To change the game, select a different file in the menu of the core. The core
then starts again with that game.

### Launch menu

The launch menu operates as in the simulator with "Lock direct-launched game"
on. Thus, the menu has no Return row, and B has no function. The menu also has
no START row. A patch in `patches/` removes this row from the reference.

- Push Up or Down to select a row.
- Push Left or Right to change the value of the row.
- Push Start (or A) to start the game. You can do this from each row.

The rally games have two more rows at the top of the menu:

- VERSION: ORIGINAL or VARIANT. Ping-Pong does not have this row.
- PLAYERS: SINGLES or DOUBLES.

These two rows select one of the four games of the sport. Each of the four
games has a content ID in the simulator. A patch in `patches/` adds the same
rows to the reference.

During a match, push Start to pause. The pause menu has Resume, Restart and
Exit. The result screen has Restart and Exit (A).

After 10 seconds without input, the menu goes away and the preview plays as a
demo. Push a button to show the menu again.

### Controls

- Rally games: Player 1 uses the D-pad. Player 2 uses the D-pad of controller
  2. On the handheld, player 2 can also use X (up) and B (down). When MODE is
  a computer opponent, player 2 has no control.
- Shooting Game: The D-pad aims. A or Y fires. When TARGET MOVE is manual,
  player 2 moves the target with controller 2, or with X and B.
- Racing 112: D-pad left and right steer. L selects low gear. R selects high
  gear. In 2-player mode, player 2 steers with controller 2. On the handheld,
  player 2 can also use Y (left) and A (right).
- Block Kuzushi: D-pad left and right move the paddle. A or Y serves.

The game pauses when you open the menu of the Pocket. The core has no save
states (Memories) and no sleep mode.

### Core Settings

The Core Settings are the frontend options of the simulator that apply to the
Pocket. `tools/gen_interact.py` makes the menu, and `rtl/ctvg_core.sv` decodes
the values. In each list, value 0 is the default of the simulator.

- Color: Off gives a grayscale picture.
- Demo Sounds
- Stereo
- Shooting Fire Sound
- Original Features Mode
- Rebound Behavior
- Anti-Stalemate
- D-Pad Sensitivity: a slider from 25% to 400%, in steps of 5%. The default
  is 100%.

D-Pad Sensitivity sets the D-pad speed of the paddles, the shooter, a manual
target and the cars. It operates as the "D-pad sensitivity" option of the
simulator. Above 100%, a fast object can move more than its width in one
frame. Thus, the core checks for collisions along the full path of the object.

## Layout

```
rtl/ctvg_core.sv       video timing, settings, module connections, video pipeline
rtl/session.sv         session of core.cpp: menus, previews, pause and result, attract
rtl/menu_overlay.sv    menu text, highlight, arrows, grayscale (Color off)
rtl/menu_rom.sv        menu text and the 5x7 font of the simulator (tools/gen_menu_rom.py)
rtl/ctg_loader.sv      .ctg file from data slot 0 to game ID
rtl/settings_regs.sv   Core Settings registers (bridge 0x100000xx)
rtl/rally_*.sv, tennis_logic.sv    rally games, opponent, scene, renderer
rtl/shooting_*.sv      Shooting Game
rtl/racing_*.sv        Racing 112
rtl/block_*.sv         Block Kuzushi
rtl/audio_engine.sv    ctg::Audio; rtl/i2s_out.sv is the audio interface of the Pocket
rtl/CONVENTIONS.md     interfaces and rules for all game modules
sim/                   Verilator test benches against the C++ of the simulator
fpga/                  Quartus project: Analogue core template (apf/, core/)
pkg/                   Pocket core files: JSON, groucho icon, platform image
patches/               patches to the reference: menu rows, launch title (tests only)
tools/                 generators for the settings menu, menu ROM and tables; bitstream converter; platform image
```

## Build

All tools operate in pinned Docker images:

```sh
make sim        # Verilator tests against the simulator (verilator/verilator, arm64).
                # The sim-core sessions are a quarter of their full length.
                # The logs are in build/sim-out/.
make sim-full   # The same tests with sim-core at full length. Do this before a release.
make bitstream  # Quartus Prime Lite 21.1.1 (ghcr.io/drizzt/quartus, as the NES core)
make package    # build/sdcard/ and build/groucho.ColorTVGame_0.2.0.zip
```

Copy the contents of `build/sdcard/` to the root of the SD card of the Pocket.
The core installs as `Cores/groucho.ColorTVGame`.

## Notes

- The video uses the timing of the core template: 12.288 MHz, 400x512 clocks
  for each frame (60.000 Hz), 320x240 active pixels, VS and HS pulses of one
  clock. The Pocket receives exactly 320 pixels on each line. It scales them
  5x to 1600x1200 at 4:3.
- Do not use a different line width (for example, 322). Tests on the Pocket
  showed damaged fine details on the screen, but the screenshots were clean.
- Display modes: CRT Trinitron and PC Engine LT, as in the NES core.

## License

The core has the MIT license. See [LICENSE](LICENSE).

Third-party parts keep their own terms. See
[pkg/THIRD_PARTY_NOTICES.md](pkg/THIRD_PARTY_NOTICES.md):

- The game rules come from the [Color TV-Game Simulator](https://github.com/d-cglt/color-tv-game-simulator)
  (MIT license).
- The top level in `fpga/` and the APF files come from the openFPGA core
  template of Analogue.
- The platform image comes from a photo with the CC BY 2.0 license.

This core is not affiliated with, endorsed by, or sponsored by Nintendo or
Analogue.
