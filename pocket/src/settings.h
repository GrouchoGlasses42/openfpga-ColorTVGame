#pragma once
// Pocket "Core Settings" (interact.json) and their mapping to the simulator's
// libretro core options. Keep this table in sync with pkg/Cores/.../interact.json:
// entry i is a list at bridge address 0x10000100 + 4*i, and value 0 is always the
// default, because the register reads 0 until the Pocket writes a saved value.
namespace settings {
enum Index : unsigned {
    color = 0,
    shooting_fire_sound = 1,
    demo_sounds = 2,
    stereo = 3,
    original_features = 4,
    rebound = 5,
    anti_stalemate = 6,
    start_game = 7,
    demo_rotation = 8,
    dpad_sensitivity = 9,
    analog_sensitivity = 10,
    analog_sticks = 11,     // Pocket only: use Dock controller sticks
    diagnostics = 12,       // Pocket only: see Diagnostics below
};

// Values of the Diagnostics setting.
enum Diagnostics : unsigned {
    diagnostics_off = 0,
    diagnostics_load = 1,         // load bar + core/convert percentages
    diagnostics_pattern = 2,      // static test pattern, core stopped, CPU idle
    diagnostics_pattern_load = 3, // test pattern while the CPU saturates SDRAM
    diagnostics_pattern_game = 4, // test pattern while the core runs (its picture discarded)
    diagnostics_pattern_redraw = 5, // test pattern rewritten continuously (identical content)
    diagnostics_freeze = 6,         // one game frame, then the core stops (CPU idle)
    diagnostics_benchmark = 7,      // memory access timings, core stopped
};

// Value for a libretro core option key, or nullptr if the key is unknown.
const char* core_option(const char* key);
bool enabled(Index index); // for Pocket-only on/off settings (value 1 = on)
}
