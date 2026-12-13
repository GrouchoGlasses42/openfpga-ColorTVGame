#include "settings.h"
#include "platform.h"
#include <cstring>

namespace settings {
namespace {
struct Mapping {
    const char* key;
    int index; // interact index, or -1 for a value fixed on the Pocket
    const char* const* values;
    unsigned count;
};

#define VALUES(name, ...) constexpr const char* name[] = {__VA_ARGS__}
VALUES(on_off, "On", "Off");
VALUES(off_on, "Off", "On");
VALUES(no_yes, "No", "Yes");
VALUES(rebound_values, "Hit position", "Paddle movement");
// "Last used" needs a writable save directory; Pocket file writes are not used yet.
VALUES(start_values, "First", "Random");
VALUES(rotation_values, "Random every 15 seconds", "Every 15 seconds", "Off");
VALUES(sensitivity_values, "100%", "50%", "75%", "125%", "150%", "200%");
// Fixed on the Pocket: RF filter is too slow for the soft CPU, there is no rumble,
// no direct .ctg launch and no system directory for generated game files.
VALUES(rf_quality_values, "100%");
VALUES(ready_values, "Ready");
#undef VALUES

#define MAP(key, index, values) {key, index, values, sizeof(values) / sizeof(values[0])}
constexpr Mapping mappings[] = {
    MAP("colortvgame_color", color, on_off),
    MAP("colortvgame_shooting_fire_sound", shooting_fire_sound, on_off),
    MAP("colortvgame_demo_sounds", demo_sounds, on_off),
    MAP("colortvgame_stereo", stereo, no_yes),
    MAP("colortvgame_original_features", original_features, off_on),
    MAP("colortvgame_rebound", rebound, rebound_values),
    MAP("colortvgame_anti_stalemate", anti_stalemate, on_off),
    MAP("colortvgame_start_game", start_game, start_values),
    MAP("colortvgame_demo_rotation", demo_rotation, rotation_values),
    MAP("colortvgame_dpad_sensitivity", dpad_sensitivity, sensitivity_values),
    MAP("colortvgame_analog_sensitivity", analog_sensitivity, sensitivity_values),
    MAP("colortvgame_rf_filter", -1, off_on),
    MAP("colortvgame_rf_quality", -1, rf_quality_values),
    MAP("colortvgame_vibration", -1, off_on),
    MAP("colortvgame_direct_launch_lock", -1, off_on),
    MAP("colortvgame_generate_files", -1, ready_values),
};
#undef MAP
}

const char* core_option(const char* key) {
    for (const auto& m : mappings) {
        if (std::strcmp(m.key, key) != 0) continue;
        const unsigned value = m.index < 0 ? 0 : platform::setting(static_cast<unsigned>(m.index));
        return m.values[value < m.count ? value : 0];
    }
    return nullptr;
}

bool enabled(Index index) { return platform::setting(index) == 1; }
}
