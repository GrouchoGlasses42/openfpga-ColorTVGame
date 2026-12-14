# RTL conventions for game modules

Every game is a pair of modules plus a Verilator test that proves it matches the
Color TV-Game Simulator (`third_party/color-tv-game-simulator/src`, the reference).
`rtl/tennis_logic.sv`, `rtl/rally_render.sv`, `rtl/rally_scene.sv` and
`sim/tennis_test.cpp`, `sim/render_test.cpp`, `sim/core_test.cpp` are the worked
example; read them first.

## Clock, reset, timing

- One clock: 12.288 MHz pixel clock (`clk`). Synchronous, active-high `reset`.
- `reset` = start a new match, i.e. what the simulator does when a match starts
  (`tennis.reset()`, `start_shooting_match()`, `start_racing_match()`,
  `block.prepare(...)` in core.cpp). Option inputs are held steady across it.
- `step`: one-cycle pulse once per 60 Hz frame = one call of the C++ class's
  per-frame step. Raise `busy` while working. The step must finish within
  100,000 clocks (it runs between the last active line and the next frame's
  first active line). Sequential multi-stage FSMs are encouraged: keep each
  constant division or long chain in its own registered stage.
- Frame N on screen shows the state after N steps (frame 0 = reset state).

## Inputs

Per player, held (not edge) button state, sampled at `step`:

    input logic [7:0] buttons0, buttons1   // player 1, player 2
    bit 0 up, 1 down, 2 left, 3 right, 4 fire (Pocket A or Y),
    5 gear low (L), 6 gear high (R), 7 unused

Do your own edge detection where the simulator uses `pressed` (newly pressed
this frame). Analog sticks are not used; model the simulator's digital paths at
100% D-pad sensitivity unless your brief says otherwise. Game options are plain
named inputs with the simulator's defaults documented in a comment; the core
maps them to Pocket menu settings later.

Randomness: where the simulator seeds from `std::random_device`, take a
`input logic [31:0] seed` (latched at reset) and seed the C++ reference with the
same value in the test.

## Renderer

`<game>_render`: purely combinational pixel colour, `x` 0..319, `y` 0..239,
`rgb[23:0]` as 0xRRGGBB exactly as the simulator's `pixels` (& 0xffffff). Scene
inputs come from the logic module; precompute anything expensive once per frame
in the logic module (or a scene module), not per pixel. It must close timing at
12.288 MHz (81 ns), so keep per-pixel logic to comparisons, small adds and small
ROMs.

## Verification (required)

- `sim/<name>_test.cpp`: drive the hardware and the C++ class side by side with
  the same inputs/options/seed; after every step compare the complete state
  (use `#define private public` around the class header in the test only) and
  render the frame through `ctg::Renderer` and compare every pixel. Cover every
  option and branch; print coverage counters; random play plus edge cases.
- `sim/<name>.mk`: a `sim-<name>` target in the same style as the existing ones
  in the Makefile (Verilator in Docker, built in /tmp/obj, run in the same
  container), and `SIM_TARGETS += sim-<name>`. Use `$(VERILATOR_IMAGE)`,
  `$(VERILATOR_FLAGS)`, `$(UPSTREAM_SRC)` from the Makefile.
- Run it until it passes with zero differences.

## Quartus compatibility (lessons learned)

- These are reserved words and fail to parse: `small`, `cell`, `before`,
  `after`, `config`, `design`, `library`, `strong`, `weak`, `table`, `type`,
  `event`, `force`, `release`, `wait`, `soft`, `checker`, `property`,
  `sequence`, `bins`, `cover`... Check names against the SystemVerilog keyword
  list.
- Don't index a function's return value (`f(x)[3]`); assign it first.
- No unary minus directly before a size cast (`-16'(x)` fails to parse);
  write `16'sd0 - 16'(x)` or `-(16'(x))`.
- Wrap conditional generate blocks in `generate ... endgenerate` (a bare
  module-level `if (PARAM) begin : name` fails to parse).
- A comment beginning with the word "verilator" is read as a Verilator pragma.
- Synchronous resets only (`always_ff @(posedge clk)` + `if (reset)`).
- No floating point. If the C++ uses floating point (e.g. `std::tan`), find the
  finite set of inputs and generate an exact integer table with a small C++
  program that uses the simulator's own expression, and check it in the test.
- Avoid division by a non-constant in combinational paths; use a sequential
  divider in the FSM. Division/modulo by constants is fine but give each its
  own stage when chained.
- Signed arithmetic: C++ int division truncates toward zero; so does Verilog
  signed `/`. Be explicit with widths and `signed`.
- Never let a variable bit select go out of range (`bits[4 - col]` with
  col = 5): Verilator reads 0, Quartus reads some other bit, so the simulation
  passes and the hardware differs (the menu font's gap column showed a bar).
  Guard the index explicitly.
- Give function arguments and locals names that no signal of the module uses
  (Verilator's VARHIDDEN warning): a shadowed name once gave the save-state
  generator a register's wrong width.

## Session (menus and previews)

`rtl/session.sv` replicates core.cpp's retro_run for a locked direct launch and
drives the game modules with one-cycle commands, one at a time, each waiting for
`busy` low, in core.cpp's order within a frame (Core Settings, menu or gameplay
branch, step_demo, audio calls). Game modules model the C++ objects: the match
(`racing`, `shooting`, `tennis`, ...) and the preview (`demo.*`), with
`demo_step` + `demo_new` (Demo's changed_game) for the preview and `pressed0`
(core.cpp's `pressed`, previous updated every frame) for edge-triggered inputs.
Each module's header documents its commands.

## Save states

Every register a module assigns in an `always_ff` block is saved and loaded
through a chain that `tools/gen_savestate.py` writes into the module (code
between `BEGIN/END save state` markers; don't edit it by hand). After adding,
removing or resizing a register, run `make savestate`; `make sim` fails until
the generated code is up to date. Rules:

- Between frame_end (+ the session's commands) and line 300, and from then to
  the next frame_end, the module must be idle: no register may change while it
  waits for a command (the controller streams the state in that gap).
- Give enum types a `typedef` (the load path casts to it).
- A block RAM (unpacked array larger than 4096 bits) is not chained: list it in
  `EXCLUDE` in the tool and stream it through a port of `savestate_ctrl.sv`, as
  the Shooting and Racing generator RAMs are. Give the controller's port
  priority over the module's own (`ss_mem_sel ? ss_mem_* : own`): the
  controller holds the select high while the chain rotates, when the chained
  registers hold other modules' bits, so the module's own write enable, which
  is computed from them, can't reach the RAM.
- A new module with state must be reachable from an instance listed in the
  tool's `CHAINS` (sub-modules are found automatically).

## Ownership

Only create/edit the files your brief lists. Do not edit `Makefile`,
`rtl/ctvg_core.sv`, `fpga/`, `pkg/`, or another game's files. Do not run
Quartus (memory is limited; integration builds are done centrally).
