// End-to-end test of rtl/ctvg_core.sv against the real libretro core.
//
// The simulator's core.cpp (with patches/0001: the rally VERSION/PLAYERS rows)
// is compiled into this test and driven as a frontend drives it: environment,
// video, audio and input callbacks, retro_init, retro_load_game with the .ctg
// bytes of the game, retro_run once per frame, core options through
// GET_VARIABLE ("Lock direct-launched game" On, demo rotation Off, the Pocket's
// Core Settings; no save or system directory). The hardware runs clock by clock
// with the same controller keys and settings; every video frame is compared
// pixel for pixel and every audio sample exactly, frame by frame.
//
// Randomness: core.cpp seeds shooting_random (static init) and both Racing
// objects (retro_init) from std::random_device. The hardware latches a seed
// when its session starts (session_seed); after retro_init the test reseeds the
// reference's generators with the values the hardware derives from it, which is
// what retro_init would have done with those random_device values.
//
// Each scripted session runs in its own process (fork), so the core's static
// state is fresh for every session, as on the Pocket where loading a file
// reloads the core.
//
// Save states: twice per session the hardware saves its state (Pocket Memory)
// while the comparison goes on, which shows that saving changes nothing. The
// next SaveWindow frames' pictures and sound (hashed) and the inputs are
// recorded, then second hardware instances must reproduce them from the save:
//   A  a freshly booted core loads it at once (wake from sleep);
//   B  a core that first ran a few hundred frames of random input loads it
//      while paused (Pocket menu open), resumes later, then saves again while
//      paused, plays on, and loads that save back (rewind): the replay must
//      repeat what it did.
#define CORE_VERSION "pocket-test"
#include "core.cpp"
#include "Vctvg_core.h"
#include "verilated.h"
#include <cstdio>
#include <cstring>
#include <map>
#include <string>
#include <sys/wait.h>
#include <unistd.h>
#include <vector>

namespace test {
bool no_saves = false;   // third argument "nosave": skip the save events (debugging aid)
unsigned save_count = 2; // save events per session: 2 at full length, 1 when shortened
// APF controller keys
constexpr unsigned k_up = 1u << 0, k_down = 1u << 1, k_left = 1u << 2, k_right = 1u << 3, k_a = 1u << 4,
                   k_b = 1u << 5, k_x = 1u << 6, k_y = 1u << 7, k_l1 = 1u << 8, k_r1 = 1u << 9, k_l2 = 1u << 10,
                   k_r2 = 1u << 11, k_l3 = 1u << 12, k_r3 = 1u << 13, k_select = 1u << 14, k_start = 1u << 15;
constexpr unsigned frame_clocks = 400 * 512, audio_pulse_clock = 10 * 400;
constexpr unsigned reset_clocks = 4;

// ---------------------------------------------------------------- frontend
struct Settings {
    unsigned color = 0, demo_sounds = 0, stereo = 0, fire_sound = 0, original = 0, rebound = 0, anti = 0;
    unsigned sensitivity = 100;   // the D-pad slider's raw value (core.cpp reads an invalid one as 100)
};
Settings settings;
unsigned keys[2] = {0, 0};
unsigned content = 0;
std::vector<std::uint32_t> frame_out;
std::vector<std::int16_t> audio_out;

const char* option(const char* key) {
    const std::map<std::string, const char*> fixed = {
        {"colortvgame_direct_launch_lock", "On"}, {"colortvgame_demo_rotation", "Off"},
        {"colortvgame_rf_filter", "Off"}, {"colortvgame_rf_quality", "100%"}, {"colortvgame_vibration", "Off"},
        {"colortvgame_generate_files", "Ready"}, {"colortvgame_start_game", "First"},
        {"colortvgame_analog_sensitivity", "100%"}};
    const std::string k = key;
    if (fixed.count(k)) return fixed.at(k);
    if (k == "colortvgame_dpad_sensitivity") {
        static char text[16];
        std::snprintf(text, sizeof text, "%u%%", settings.sensitivity);
        return text;
    }
    if (k == "colortvgame_color") return settings.color ? "Off" : "On";
    if (k == "colortvgame_demo_sounds") return settings.demo_sounds ? "Off" : "On";
    if (k == "colortvgame_stereo") return settings.stereo ? "Yes" : "No";
    if (k == "colortvgame_shooting_fire_sound") return settings.fire_sound ? "Off" : "On";
    if (k == "colortvgame_original_features") return settings.original ? "On" : "Off";
    if (k == "colortvgame_rebound") return settings.rebound ? "Paddle movement" : "Hit position";
    if (k == "colortvgame_anti_stalemate") return settings.anti ? "Off" : "On";
    return nullptr;
}

bool environment_cb(unsigned cmd, void* data) {
    switch (cmd & ~RETRO_ENVIRONMENT_EXPERIMENTAL) {
    case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME:
    case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2:
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS:
    case RETRO_ENVIRONMENT_SET_VARIABLES:
    case RETRO_ENVIRONMENT_SET_MESSAGE:
        return true;
    case RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION:
        *static_cast<unsigned*>(data) = 2;
        return true;
    case RETRO_ENVIRONMENT_GET_VARIABLE: {
        auto* variable = static_cast<retro_variable*>(data);
        variable->value = option(variable->key);
        return variable->value != nullptr;
    }
    case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT:
        return *static_cast<const retro_pixel_format*>(data) == RETRO_PIXEL_FORMAT_XRGB8888;
    default:   // no save/system directory, no rumble, no SET_VARIABLE
        return false;
    }
}
void video_cb(const void* data, unsigned width, unsigned height, std::size_t pitch) {
    frame_out.assign(width * height, 0);
    for (unsigned y = 0; y < height; ++y)
        std::memcpy(&frame_out[y * width], static_cast<const std::uint8_t*>(data) + y * pitch, width * 4);
}
std::size_t audio_batch_cb(const std::int16_t* data, std::size_t frames) {
    audio_out.assign(data, data + 2 * frames);
    return frames;
}
void audio_sample_cb(std::int16_t l, std::int16_t r) { audio_out.push_back(l); audio_out.push_back(r); }
void input_poll_cb() {}
// The Pocket's buttons as a RetroPad (as the soft-CPU frontend on branch main):
// L1/L2 -> L2 and R1/R2 -> R2 (the Racing gear lever). Port 1 is controller 2;
// the core also lets player 2 use X (up) / B (down) on controller 1, and in
// Racing Y (left) / A (right).
unsigned retropad(unsigned k) {
    unsigned r = 0;
    const auto map = [&](unsigned key, unsigned id) { if (k & key) r |= 1u << id; };
    map(k_up, RETRO_DEVICE_ID_JOYPAD_UP); map(k_down, RETRO_DEVICE_ID_JOYPAD_DOWN);
    map(k_left, RETRO_DEVICE_ID_JOYPAD_LEFT); map(k_right, RETRO_DEVICE_ID_JOYPAD_RIGHT);
    map(k_a, RETRO_DEVICE_ID_JOYPAD_A); map(k_b, RETRO_DEVICE_ID_JOYPAD_B);
    map(k_x, RETRO_DEVICE_ID_JOYPAD_X); map(k_y, RETRO_DEVICE_ID_JOYPAD_Y);
    map(k_l1, RETRO_DEVICE_ID_JOYPAD_L2); map(k_r1, RETRO_DEVICE_ID_JOYPAD_R2);
    map(k_l2, RETRO_DEVICE_ID_JOYPAD_L2); map(k_r2, RETRO_DEVICE_ID_JOYPAD_R2);
    map(k_l3, RETRO_DEVICE_ID_JOYPAD_L3); map(k_r3, RETRO_DEVICE_ID_JOYPAD_R3);
    map(k_select, RETRO_DEVICE_ID_JOYPAD_SELECT); map(k_start, RETRO_DEVICE_ID_JOYPAD_START);
    return r;
}
std::int16_t input_state_cb(unsigned port, unsigned device, unsigned, unsigned id) {
    if (port > 1 || device != RETRO_DEVICE_JOYPAD || id > 15) return 0;
    unsigned pad = retropad(keys[port]);
    if (port == 1) {
        if (keys[0] & k_x) pad |= 1u << RETRO_DEVICE_ID_JOYPAD_UP;
        if (keys[0] & k_b) pad |= 1u << RETRO_DEVICE_ID_JOYPAD_DOWN;
        if (content == 15 && (keys[0] & k_y)) pad |= 1u << RETRO_DEVICE_ID_JOYPAD_LEFT;
        if (content == 15 && (keys[0] & k_a)) pad |= 1u << RETRO_DEVICE_ID_JOYPAD_RIGHT;
    }
    return (pad >> id) & 1;
}

// ---------------------------------------------------------------- coverage
std::map<std::string, unsigned> coverage;
void cover(const std::string& what) { ++coverage[what]; }

// ---------------------------------------------------------------- scripted sessions
struct Session {
    const char* name;
    unsigned id;
    unsigned frames;
    unsigned seed;
    Settings initial;
    bool start_first_frame = false;
    bool quiet = false;   // results-focused: short matches, Core Settings change only outside matches
};

struct Driver {
    std::mt19937 rng;
    bool quiet = false;
    unsigned hold_keys = 0, hold_frames = 0;   // a held key combination
    unsigned idle_frames = 0;
    unsigned fire_cooldown = 0;
    int chance(int percent) { return std::uniform_int_distribution<int>(0, 999)(rng) < percent * 10; }
    int permille(int p) { return std::uniform_int_distribution<int>(0, 999)(rng) < p; }

    // Gameplay input for the current reference state.
    void gameplay(unsigned& k1, unsigned& k2) {
        if (content < 14) {
            const auto& s = tennis.state();
            const auto follow = [&](int paddle, int skill) {
                return chance(skill) ? (s.ball_y > paddle + 4) - (s.ball_y < paddle - 4) : int(rng() % 3) - 1;
            };
            const int d0 = follow(s.paddle_y[0], quiet ? 97 : 92), d1 = follow(s.paddle_y[1], quiet ? 25 : 60);
            k1 |= (d0 < 0 ? k_up : 0) | (d0 > 0 ? k_down : 0);
            if ((frame / 500) % 2) k2 |= (d1 < 0 ? k_up : 0) | (d1 > 0 ? k_down : 0);
            else k1 |= (d1 < 0 ? k_x : 0) | (d1 > 0 ? k_b : 0);
        } else if (content == 14) {
            const auto& s = shooting.state();
            const int d0 = chance(85) ? (s.target_y > s.shooter_y + 3) - (s.target_y < s.shooter_y - 3) : int(rng() % 3) - 1;
            const int d1 = int(rng() % 3) - 1;
            k1 |= (d0 < 0 ? k_up : 0) | (d0 > 0 ? k_down : 0);
            if (fire_cooldown) --fire_cooldown;
            else if (chance(10)) { k1 |= chance(50) ? k_a : k_y; fire_cooldown = 2; }
            if ((frame / 400) % 2) k2 |= (d1 < 0 ? k_up : 0) | (d1 > 0 ? k_down : 0);
            else k1 |= (d1 < 0 ? k_x : 0) | (d1 > 0 ? k_b : 0);
        } else if (content == 15) {
            const int d0 = int(rng() % 3) - 1, d1 = int(rng() % 3) - 1;
            k1 |= (d0 < 0 ? k_left : 0) | (d0 > 0 ? k_right : 0);
            if (chance(3)) k1 |= chance(50) ? k_l1 : k_l2;
            if (chance(4)) k1 |= chance(50) ? k_r1 : k_r2;
            if ((frame / 400) % 2) k2 |= (d1 < 0 ? k_left : 0) | (d1 > 0 ? k_right : 0);
            else k1 |= (d1 < 0 ? k_y : 0) | (d1 > 0 ? k_a : 0);
        } else {
            const auto& s = block.state();
            const int centre = s.paddle_x + s.paddle_width / 2;
            const int d0 = chance(60) ? (s.ball_x > centre + 3) - (s.ball_x < centre - 3) : int(rng() % 3) - 1;
            k1 |= (d0 < 0 ? k_left : 0) | (d0 > 0 ? k_right : 0);
            if (s.serving && chance(4)) k1 |= chance(50) ? k_a : k_y;
        }
    }

    unsigned frame = 0;
    // Menu plan: some free browsing, then set a short match length, then START.
    unsigned free_frames = 300, wait_frames = 0;
    int pause_goal = -1, result_goal = -1;
    unsigned results_seen = 0;
    bool toggle = false;                        // presses on every other frame (new presses)
    unsigned press(unsigned key) { toggle = !toggle; return toggle ? key : 0; }

    // A short match: rally SCORE 5/10, Shooting SHOTS 5/10, Block 3 balls.
    bool short_match_set() const {
        if (content < 14) return winning_score <= 10 || original_features;
        if (content == 14) return shot_limit <= 10 || original_features;
        if (content == 16) return block_balls_index == 0;
        return true;
    }
    unsigned goal_row() const { return content < 14 ? 6u : content == 14 ? 6u : 2u; }

    unsigned menu_keys() {
        if (free_frames) {
            --free_frames;
            const int r = std::uniform_int_distribution<int>(0, 999)(rng);
            if (r < 3) { idle_frames = 600 + rng() % 400; cover("long idle"); return 0; }
            if (r < 300) return 0;
            if (r < 500) return chance(50) ? k_up : k_down;
            if (r < 520) { hold_keys = chance(50) ? k_up : k_down; hold_frames = 20 + rng() % 60; cover("held navigation"); return hold_keys; }
            if (r < 850) return chance(95) ? (chance(50) ? k_left : k_right) : k_left | k_right;
            if (r < 880) return k_b;
            if (r < 890) return k_a | k_y;
            if (r < 900 && menu_choice != 1) return chance(50) ? k_a : k_start;   // confirm on an option row: no effect
            return 0;
        }
        if (!short_match_set() && (quiet || chance(70))) {
            if (menu_choice != goal_row()) return press(k_down);
            return press(k_left);
        }
        if (menu_choice != 1) return press(chance(50) ? k_up : k_down);
        return press(chance(50) ? k_a : k_start);
    }

    // Keys for the next retro_run, from the reference's state after the last one.
    void next(unsigned& k1, unsigned& k2) {
        k1 = k2 = 0;
        ++frame;
        if (hold_frames) { --hold_frames; k1 = hold_keys; return; }
        if (idle_frames) { --idle_frames; return; }
        const bool menu = !detail, hidden = menu_hidden;
        if (menu && hidden) {
            cover("attract");
            // wake with a random key on either controller
            static constexpr unsigned wake[] = {k_a, k_b, k_x, k_y, k_up, k_l1, k_r2, k_select, k_l3, k_start};
            if (chance(30)) { if (chance(80)) k1 = wake[rng() % 10]; else k2 = wake[rng() % 10]; cover("wake"); }
            return;
        }
        if (menu) {
            pause_goal = result_goal = -1;
            k1 = menu_keys();
            if (!free_frames && chance(1) && chance(30)) free_frames = 100 + rng() % 600;
            return;
        }
        if (paused) {
            if (pause_goal < 0) { pause_goal = chance(70) ? 0 : chance(60) ? 1 : 2; wait_frames = rng() % 40; }
            if (wait_frames) { --wait_frames; if (chance(20)) k1 = chance(50) ? k_up : k_down; return; }
            if (pause_goal == 0 && chance(50)) { k1 = press(k_start); return; }
            if (static_cast<int>(pause_choice) != pause_goal) { k1 = press(chance(50) ? k_up : k_down); return; }
            k1 = press(k_a);
            return;
        }
        pause_goal = -1;
        if (result()) {
            if (result_goal < 0) { result_goal = quiet ? static_cast<int>(results_seen++ % 2) : chance(50) ? 0 : 1; wait_frames = 20 + rng() % 150; }
            if (wait_frames) { --wait_frames; if (chance(5)) k1 = chance(50) ? k_up : k_start; return; }
            if (static_cast<int>(result_choice) != result_goal) { k1 = press(k_down); return; }
            k1 = press(k_a);
            if (k1) free_frames = 100 + rng() % 500;
            return;
        }
        result_goal = -1;
        if (permille(quiet ? 0 : 1) || (quiet && permille(1) && chance(30))) { k1 = k_start; return; }   // pause
        gameplay(k1, k2);
    }
};

// The blob buffer of savestate_apf.sv as the core sees it: registered read.
struct Blob {
    std::vector<std::uint32_t> mem = std::vector<std::uint32_t>(4096, 0);
};
void tick(Vctvg_core& hw, Blob& blob) {
    hw.clk = 0;
    hw.eval();
    const unsigned addr = hw.ss_buf_addr & 4095;
    const bool we = hw.ss_buf_we;
    const std::uint32_t wdata = hw.ss_buf_wdata;
    hw.clk = 1;
    hw.eval();
    if (we) blob.mem[addr] = wdata;
    hw.ss_buf_rdata = blob.mem[addr];
}

std::uint64_t fnv(std::uint64_t h, std::uint32_t v) {
    for (int i = 0; i < 4; ++i) { h ^= (v >> (8 * i)) & 0xff; h *= 0x100000001b3ull; }
    return h;
}
constexpr std::uint64_t fnv_basis = 0xcbf29ce484222325ull;

// ---------------------------------------------------------------- save states
constexpr unsigned SaveWindow = 120;              // frames replayed after a load
constexpr unsigned request_clock = 280 * 400;     // save / load requests at line 280

struct FrameInput { unsigned k1 = 0, k2 = 0; Settings settings; };

// What the main hardware did after saving the state after step `frame`:
// [i] (1..SaveWindow) = frame frame + i (picture, sound) and the inputs of its step.
struct Recording {
    unsigned frame = 0;
    Blob blob;
    std::vector<FrameInput> input = std::vector<FrameInput>(SaveWindow + 1);
    std::vector<std::uint64_t> video = std::vector<std::uint64_t>(SaveWindow + 1, 0);
    std::vector<std::uint64_t> audio = std::vector<std::uint64_t>(SaveWindow + 1, 0);
    unsigned videos = 0, audios = 0;
    bool saved = false;
};

void apply_settings(Vctvg_core& hw, const Settings& s);

// A second hardware instance, run frame by frame.
struct Second {
    Vctvg_core hw;
    Blob blob;
    unsigned long long cycle = 0;
    std::map<unsigned, std::uint64_t> video, audio;   // frame -> hash
    unsigned pixels = 0, audio_index = 0;
    std::uint64_t video_hash = fnv_basis;
    std::vector<std::int16_t> samples;
    int done_frame = -1;
    bool failed_request = false;

    void boot(unsigned id, const Settings& s) {
        hw.game_id = id;
        hw.game_valid = 1;
        apply_settings(hw, s);
        hw.buttons1 = hw.buttons2 = 0;
        hw.pause = 0;
        hw.ss_save = hw.ss_load = 0;
        hw.reset_n = 0;
        for (unsigned i = 0; i < reset_clocks; ++i) tick(hw, blob);
        hw.reset_n = 1;
    }
    // Frame m: pause for this frame, keys / settings for its step, and an
    // optional save or load request at line 280.
    void frame(unsigned m, bool pause, const FrameInput& in, bool save = false, bool load = false) {
        hw.pause = pause;
        const unsigned long long start = static_cast<unsigned long long>(m) * frame_clocks;
        while (cycle < start + frame_clocks) {
            const unsigned long long t = cycle - start;
            if (t == 240 * 400) { hw.buttons1 = in.k1; hw.buttons2 = in.k2; apply_settings(hw, in.settings); }
            hw.ss_save = save && t == request_clock;
            hw.ss_load = load && t == request_clock;
            tick(hw, blob);
            if (hw.ss_done) { done_frame = static_cast<int>(m); failed_request = hw.ss_fail; }
            if (hw.video_de) {
                video_hash = fnv(video_hash, hw.video_rgb & 0xffffff);
                if (++pixels == 320 * 240) { video[m] = video_hash; video_hash = fnv_basis; pixels = 0; }
            }
            if (t == audio_pulse_clock) { samples.clear(); audio_index = m; }
            if (hw.audio_strobe && samples.size() < 1600) {
                samples.push_back(static_cast<std::int16_t>(hw.audio_l));
                samples.push_back(static_cast<std::int16_t>(hw.audio_r));
                if (samples.size() == 1600) {
                    std::uint64_t h = fnv_basis;
                    for (auto v : samples) h = fnv(h, static_cast<std::uint16_t>(v));
                    audio[audio_index] = h;
                }
            }
            ++cycle;
        }
    }
};

// Frames first .. first + SaveWindow - 1 of `second` must repeat frames 1.. of `rec`.
unsigned compare_replay(const char* name, const char* what, Second& second, unsigned first, const Recording& rec) {
    unsigned bad = 0;
    for (unsigned i = 1; i <= SaveWindow; ++i) {
        const unsigned m = first + i - 1;
        const bool v = second.video.count(m) && second.video[m] == rec.video[i];
        const bool a = second.audio.count(m) && second.audio[m] == rec.audio[i];
        if ((!v || !a) && bad++ < 3)
            std::printf("%s save at %u, %s: frame %u after the load differs (%s%s)\n", name, rec.frame, what, i,
                        v ? "" : "picture ", a ? "" : "sound");
    }
    return bad ? 1 : 0;
}

// Variant A and B for one recording; returns the number of failed checks.
unsigned check_loads(const Session& session, const Recording& rec, std::mt19937& rng) {
    unsigned failures = 0;
    {   // A: boot, load in frame 0 (completes in frame 1), replay from frame 1
        Second a;
        a.boot(session.id, session.initial);
        a.blob = rec.blob;   // the Pocket writes the blob, then asks for the load
        a.frame(0, false, rec.input[1], false, true);
        for (unsigned i = 1; i <= SaveWindow + 1; ++i) a.frame(i, false, i <= SaveWindow ? rec.input[i] : rec.input[SaveWindow]);
        if (a.done_frame != 1 || a.failed_request) {
            std::printf("%s save at %u, A: load done in frame %d, fail %d\n", session.name, rec.frame, a.done_frame, a.failed_request);
            ++failures;
        } else failures += compare_replay(session.name, "A (fresh core)", a, 1, rec);
    }
    {   // B: random play, paused load, resume, then save paused / play / load back
        Second b;
        b.boot(session.id, session.initial);
        const unsigned d = 30 + rng() % 300, p = rng() % 5;
        FrameInput in;
        in.settings = session.initial;
        unsigned m = 0;
        for (; m < d; ++m) {
            in.k1 = rng() % 4 == 0 ? (1u << (rng() % 16)) : 0;
            in.k2 = rng() % 8 == 0 ? (1u << (rng() % 16)) : 0;
            if (rng() % 200 == 0) in.settings.original ^= 1;
            b.frame(m, m + 1 >= d, in);
        }
        b.blob = rec.blob;
        b.frame(m++, true, in, false, true);          // load requested in a paused frame
        for (unsigned i = 0; i <= p; ++i) b.frame(m++, true, in);
        const unsigned first = m;                     // first frame that runs again
        for (unsigned i = 1; i <= SaveWindow; ++i) b.frame(m++, false, rec.input[i]);
        b.frame(m++, false, rec.input[SaveWindow]);
        if (b.done_frame != static_cast<int>(d + 1) || b.failed_request) {
            std::printf("%s save at %u, B: load done in frame %d (expected %u), fail %d\n", session.name, rec.frame,
                        b.done_frame, d + 1, b.failed_request);
            return failures + 1;
        }
        failures += compare_replay(session.name, "B (paused load)", b, first, rec);

        // save while paused, play SaveWindow frames, load it back and replay
        Recording r2;
        b.frame(m++, true, rec.input[SaveWindow]);
        b.frame(m++, true, rec.input[SaveWindow], true);
        b.frame(m++, true, rec.input[SaveWindow]);
        if (b.done_frame != static_cast<int>(m - 1) || b.failed_request) {
            std::printf("%s B: paused save done in frame %d, fail %d\n", session.name, b.done_frame, b.failed_request);
            return failures + 1;
        }
        r2.frame = m;
        r2.blob = b.blob;
        const unsigned first2 = m;
        for (unsigned i = 1; i <= SaveWindow; ++i) {
            FrameInput x = rec.input[i];
            x.k1 = rng() % 3 == 0 ? (1u << (rng() % 16)) : x.k1;
            r2.input[i] = x;
            b.frame(m++, false, x);
        }
        b.frame(m++, false, r2.input[SaveWindow]);
        for (unsigned i = 1; i <= SaveWindow; ++i) { r2.video[i] = b.video[first2 + i - 1]; r2.audio[i] = b.audio[first2 + i - 1]; }
        b.frame(m++, false, r2.input[1], false, true);   // load (rewind) while running
        const unsigned first3 = m;
        for (unsigned i = 1; i <= SaveWindow; ++i) b.frame(m++, false, r2.input[i]);
        b.frame(m++, false, r2.input[SaveWindow]);
        if (b.done_frame != static_cast<int>(first3) || b.failed_request) {
            std::printf("%s B: rewind load done in frame %d, fail %d\n", session.name, b.done_frame, b.failed_request);
            return failures + 1;
        }
        failures += compare_replay(session.name, "B (rewind)", b, first3, r2);
    }
    return failures;
}

void apply_settings(Vctvg_core& hw, const Settings& s) {
    for (int i = 0; i < 8; ++i) hw.settings[i] = 0;
    const unsigned v[8] = {s.color, s.demo_sounds, s.stereo, s.fire_sound, s.original, s.rebound, s.anti, s.sensitivity};
    for (unsigned i = 0; i < 8; ++i) hw.settings[i / 2] |= (v[i] & 0xffff) << (16 * (i % 2));
}
void apply_settings(Vctvg_core& hw) { apply_settings(hw, settings); }

std::string state_name() {
    if (!detail) return menu_hidden ? "attract" : "launch menu";
    if (paused) return "pause menu";
    if (result()) return "result";
    return "play";
}

int run(const Session& session) {
    Vctvg_core hw;
    Blob blob;
    hw.pause = 0;
    hw.ss_save = hw.ss_load = 0;
    content = session.id;
    settings = session.initial;
    // the D-pad sensitivity: 100 in a third of the sessions, else from the session seed
    {
        const unsigned choices[] = {100, 25, 100, 75, 135, 100, 200, 285, 400};
        if (session.initial.sensitivity == 100) settings.sensitivity = choices[(session.seed * 4) % 9];
    }
    hw.game_id = session.id;
    hw.game_valid = 1;
    apply_settings(hw);
    hw.buttons1 = hw.buttons2 = 0;
    hw.reset_n = 0;
    for (unsigned i = 0; i < reset_clocks; ++i) tick(hw, blob);
    hw.reset_n = 1;

    Driver driver{std::mt19937(session.seed), session.quiet};
    if (session.quiet) driver.free_frames = 60;
    unsigned long long cycle = 0;
    // Run up to the first frame_end + its load: the session seed is latched.
    unsigned frame0_pixels = 0;   // frame 0 (before the session starts) is counted, not compared
    const auto run_clocks = [&](unsigned long long n) {
        for (unsigned long long i = 0; i < n; ++i) { tick(hw, blob); ++cycle; frame0_pixels += hw.video_de; }
    };

    // Keys for retro_run #1 are latched at frame 0's frame_end.
    unsigned k1 = session.start_first_frame ? k_start : 0, k2 = 0;
    hw.buttons1 = k1; hw.buttons2 = k2;
    run_clocks(250 * 400 + 8);
    const std::uint32_t seed = hw.session_seed;

    // ---- the reference, as a frontend starts it
    retro_set_environment(environment_cb);
    retro_set_video_refresh(video_cb);
    retro_set_audio_sample(audio_sample_cb);
    retro_set_audio_sample_batch(audio_batch_cb);
    retro_set_input_poll(input_poll_cb);
    retro_set_input_state(input_state_cb);
    retro_init();
    shooting_random.seed(seed);
    racing.set_random_seed(seed ^ 0x9e3779b9u);
    demo.racing.set_random_seed(seed ^ 0x7f4a7c15u);
    const unsigned char ctg[5] = {'C', 'T', 'G', '1', static_cast<unsigned char>(session.id)};
    retro_game_info info{"game.ctg", ctg, sizeof ctg, nullptr};
    if (!retro_load_game(&info)) { std::printf("%s: retro_load_game failed\n", session.name); return 1; }

    std::vector<std::uint32_t> frame(320 * 240);
    std::vector<std::int16_t> samples;
    unsigned pixels = frame0_pixels % (320 * 240), frames_seen = frame0_pixels / (320 * 240), failures = 0, sync_errors = 0, audio_frames = 0, sound_frames = 0;
    bool previous_vs = false, previous_de = false;
    unsigned de_run = 0, since_vs = 1000, since_hs = 1000, audio_frame_index = 0;
    std::vector<std::vector<std::uint32_t>> expected_video;   // index = frame number
    std::vector<std::vector<std::int16_t>> expected_audio;
    expected_video.resize(1);
    expected_audio.resize(1);
    std::map<std::string, unsigned> states;
    Settings previous_settings = settings;

    // retro_run #1 with the keys the hardware latched
    keys[0] = k1; keys[1] = k2;
    retro_run();
    expected_video.push_back(frame_out);
    expected_audio.push_back(audio_out);
    unsigned run_count = 1;
    bool next_set = false;

    // Save events: the state after step save_frames[j] is saved and checked.
    std::mt19937 ss_rng(session.seed * 7919u + 17u);
    std::vector<unsigned> save_frames;
    for (unsigned j = 1; j <= test::save_count; ++j) {
        // one save: at 35% (+ up to 199 frames); two: also at 75%
        const unsigned f = session.frames * (j == 1 ? 35 : 75) / 100 + ss_rng() % 200;
        if (f + SaveWindow + 4 < session.frames && !no_saves) save_frames.push_back(f);
    }
    std::vector<Recording> recordings;   // one in progress at a time
    unsigned save_checks = 0;

    while (frames_seen <= session.frames && failures < 3) {
        // Before frame `run_count`'s frame_end, set the keys and settings for the next retro_run.
        const unsigned long long frame_end_cycle = static_cast<unsigned long long>(run_count) * frame_clocks + 250 * 400;
        if (!next_set && cycle + 16 >= frame_end_cycle) {
            driver.next(k1, k2);
            // Core Settings changes now and then (the Pocket menu can change them at any time).
            if (driver.permille(4) && (!session.quiet || !detail)) {
                switch (driver.rng() % 8) {
                case 7: {
                    // the slider: mostly valid values (25..400 in steps of 5), sometimes invalid ones
                    const unsigned r = driver.rng() % 10;
                    settings.sensitivity = r == 0 ? (driver.rng() % 3 == 0 ? 0 : driver.rng() % 2 ? 401 : 102)
                                         : r < 4 ? 100 : 25 + 5 * (driver.rng() % 76);
                    break;
                }
                case 0: settings.color ^= 1; break;
                case 1: settings.demo_sounds ^= 1; break;
                case 2: settings.stereo ^= 1; break;
                case 3: settings.fire_sound ^= 1; break;
                case 4: settings.original ^= 1; break;
                case 5: settings.rebound ^= 1; break;
                default: settings.anti ^= 1; break;
                }
            }
            hw.buttons1 = k1; hw.buttons2 = k2;
            apply_settings(hw);
            keys[0] = k1; keys[1] = k2;
            // these keys are for the step at frame run_count's frame_end
            for (auto& r : recordings)
                if (run_count > r.frame && run_count <= r.frame + SaveWindow)
                    r.input[run_count - r.frame] = FrameInput{k1, k2, settings};
            const unsigned old_content = content_id;
            const bool was_detail = detail, was_paused = paused, was_result = result(), was_hidden = menu_hidden;
            const unsigned old_choice = menu_choice;
            const bool old_original = original_features;
            retro_run();
            content = content_id;
            ++run_count;
            expected_video.push_back(frame_out);
            expected_audio.push_back(audio_out);
            next_set = true;
            // coverage
            states[state_name()]++;
            if (content_id != old_content) cover("content switch " + std::to_string(old_content) + "->" + std::to_string(content_id));
            if (!was_detail && detail) cover("START");
            if (was_detail && !detail) cover(was_paused ? "pause exit" : "result exit");
            if (was_paused && !paused && detail) cover("resume/restart");
            if (!was_result && result()) cover("result reached");
            if (was_result && !result() && detail) cover("result restart");
            if (!was_hidden && menu_hidden) cover("attract entered");
            if (old_original != original_features) cover(std::string("original ") + (original_features ? "on" : "off") + (detail ? " in match" : " in menu"));
            if (!detail && !menu_hidden) cover("menu row " + std::to_string(menu_choice));
            if (old_choice != menu_choice) cover("menu moved");
            if (settings.color != previous_settings.color) cover("color toggled");
            if (detail && !menu_hidden) cover(settings.sensitivity == 100 || settings.sensitivity % 5 || settings.sensitivity < 25 ||
                                              settings.sensitivity > 400 ? "dpad 100% play frames" :
                                              settings.sensitivity > 100 ? "dpad >100% play frames" : "dpad <100% play frames");
            if (settings.sensitivity != previous_settings.sensitivity) cover("dpad sensitivity changed");
            if (settings.stereo) cover("stereo frames");
            if (settings.demo_sounds) cover("demo sounds off frames");
            previous_settings = settings;
            // option values (core.cpp globals)
            if (!detail) {
                if (content_id < 14) {
                    cover("mode " + std::to_string(opponent_modes[content_id]));
                    cover(std::string("speed ") + (high_speed ? "high" : "low"));
                    cover("sizes " + std::to_string(small_paddle[0] * 2 + small_paddle[1]));
                    cover("score " + std::to_string(winning_score));
                    if (content_id >= 4 && content_id <= 7) cover(std::string("ice ") + (ice_hockey ? "on" : "off"));
                } else if (content_id == 14) {
                    cover("target " + std::to_string(shooting_target));
                    cover("direction " + std::to_string(shooting_direction));
                    cover("size " + std::to_string(shooting_size));
                    cover("shot speed " + std::to_string(shooting_speed));
                    cover("shots " + std::to_string(shot_limit));
                } else if (content_id == 15) {
                    cover("racing mode " + std::to_string(racing_mode));
                    cover("racing speed " + std::to_string(racing_speed));
                    cover("racing flags " + std::to_string(racing_more_cars + 2 * racing_wall_crash + 4 * racing_zigzag + 8 * racing_bad_road));
                } else cover("balls " + std::to_string(block_balls()));
            }
        }

        hw.ss_save = 0;
        for (unsigned f : save_frames)
            if (cycle == static_cast<unsigned long long>(f) * frame_clocks + request_clock) {
                hw.ss_save = 1;
                recordings.emplace_back();
                recordings.back().frame = f;
            }
        tick(hw, blob);
        if (hw.ss_done && !recordings.empty() && !recordings.back().saved) {
            Recording& r = recordings.back();
            const unsigned f = static_cast<unsigned>(cycle / frame_clocks);
            if (hw.ss_fail || f != r.frame + 1) {
                std::printf("%s: save after step %u done in frame %u, fail %d\n", session.name, r.frame, f, hw.ss_fail);
                ++failures;
            }
            r.blob = blob;
            r.saved = true;
        }
        // APF sync rules
        if (hw.video_vs && previous_vs) ++sync_errors;
        if (hw.video_vs) since_vs = 0; else ++since_vs;
        if (hw.video_hs) { if (since_vs < 3) ++sync_errors; since_hs = 0; } else ++since_hs;
        if (hw.video_de && !previous_de && since_hs < 1) ++sync_errors;
        if (hw.video_de) ++de_run;
        if (!hw.video_de && previous_de) { if (de_run != 320) ++sync_errors; de_run = 0; }
        previous_vs = hw.video_vs;
        previous_de = hw.video_de;

        // Audio frame n starts at its pulse (frame n's line VStart); frame 0 has none (not loaded).
        const unsigned long long in_frame = cycle % frame_clocks;
        if (cycle >= frame_clocks && in_frame == audio_pulse_clock) { samples.clear(); audio_frame_index = static_cast<unsigned>(cycle / frame_clocks); }
        if (cycle >= frame_clocks && hw.audio_strobe && samples.size() < 1600) {
            samples.push_back(static_cast<std::int16_t>(hw.audio_l));
            samples.push_back(static_cast<std::int16_t>(hw.audio_r));
            if (samples.size() == 1600) {
                const unsigned n = audio_frame_index;
                const auto& want = expected_audio.at(n);
                unsigned bad = 0;
                for (unsigned i = 0; i < 1600; i += 2)
                    if ((want.size() != 1600 || samples[i] != want[i] || samples[i + 1] != want[i + 1]) && bad++ < 3)
                        std::printf("%s audio frame %u sample %u: hw L %d R %d, expected L %d R %d (%s)\n", session.name, n,
                                    i / 2, samples[i], samples[i + 1], want.size() == 1600 ? want[i] : 0,
                                    want.size() == 1600 ? want[i + 1] : 0, state_name().c_str());
                for (auto v : want) if (v) { ++sound_frames; break; }
                if (bad) ++failures;
                ++audio_frames;
                for (auto& r : recordings)
                    if (n > r.frame && n <= r.frame + SaveWindow) {
                        std::uint64_t h = fnv_basis;
                        for (auto v : samples) h = fnv(h, static_cast<std::uint16_t>(v));
                        r.audio[n - r.frame] = h;
                        ++r.audios;
                    }
            }
        }
        ++cycle;
        if (cycle % frame_clocks == 0) next_set = false;
        // a finished recording: check the loads (the main run waits meanwhile)
        if (!recordings.empty() && recordings.front().saved && recordings.front().videos == SaveWindow &&
            recordings.front().audios == SaveWindow) {
            failures += check_loads(session, recordings.front(), ss_rng);
            ++save_checks;
            recordings.erase(recordings.begin());
        }

        if (!hw.video_de) continue;
        frame[pixels++] = hw.video_rgb;
        if (pixels < frame.size()) continue;
        pixels = 0;
        const unsigned n = frames_seen++;
        if (n == 0) continue;   // before the session started
        for (auto& r : recordings)
            if (n > r.frame && n <= r.frame + SaveWindow) {
                std::uint64_t h = fnv_basis;
                for (auto v : frame) h = fnv(h, v & 0xffffff);
                r.video[n - r.frame] = h;
                ++r.videos;
            }
        const auto& want = expected_video.at(n);
        unsigned bad = 0;
        for (unsigned i = 0; i < frame.size(); ++i)
            if (frame[i] != (want[i] & 0xffffff) && bad++ < 4)
                std::printf("%s frame %u pixel %u,%u: hw %06x expected %06x (%s)\n", session.name, n, i % 320, i / 320,
                            frame[i], want[i] & 0xffffff, state_name().c_str());
        if (bad) {
            ++failures;
            std::printf("%s frame %u: %u pixels differ\n", session.name, n, bad);
            // Both pictures for inspection (build/sim-out on the host).
            for (int which = 0; which < 2; ++which) {
                const std::string path = std::string("/out/") + (which ? "expected" : "hw") + ".ppm";
                if (FILE* f = std::fopen(path.c_str(), "wb")) {
                    std::fprintf(f, "P6 320 240 255\n");
                    for (unsigned i = 0; i < frame.size(); ++i) {
                        const std::uint32_t p = which ? want[i] : frame[i];
                        const unsigned char rgb[3] = {static_cast<unsigned char>(p >> 16), static_cast<unsigned char>(p >> 8), static_cast<unsigned char>(p)};
                        std::fwrite(rgb, 1, 3, f);
                    }
                    std::fclose(f);
                }
            }
        }
        expected_video[n].clear();
        expected_video[n].shrink_to_fit();
    }
    retro_unload_game();
    retro_deinit();
    std::printf("%-34s %6u frames, %6u audio frames (%u with sound), %u sync errors, %u save states, %s\n", session.name,
                frames_seen - 1, audio_frames, sound_frames, sync_errors, save_checks, failures ? "FAILED" : "ok");
    std::printf("  states:");
    for (const auto& [k, v] : states) std::printf(" %s %u;", k.c_str(), v);
    std::printf("\n  coverage:");
    for (const auto& [k, v] : coverage) std::printf(" [%s] %u", k.c_str(), v);
    std::printf("\n");
    return failures || sync_errors;
}
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    test::no_saves = argc > 3 && std::strcmp(argv[3], "nosave") == 0;   // debugging aid
    using test::Session;
    using test::Settings;
    const unsigned percent = argc > 2 ? static_cast<unsigned>(std::atoi(argv[2])) : 100;
    test::save_count = percent >= 100 ? 2 : 1;
    std::vector<Session> sessions = {
        {"Tennis (2)", 2, 9000, 1, {}},
        {"Tennis (2) original, mono", 2, 6000, 2, {1, 0, 0, 0, 1, 0, 0}},
        {"Hockey (6)", 6, 9000, 3, {}},
        {"Hockey (6) stereo, rebound", 6, 6000, 4, {0, 0, 1, 0, 0, 1, 1}},
        {"Volleyball (10)", 10, 9000, 5, {}},
        {"Volleyball (10) no demo sounds", 10, 6000, 6, {0, 1, 1, 0, 0, 0, 0}},
        {"Ping-Pong (12)", 12, 9000, 7, {}},
        {"Tennis Variant Doubles (1)", 1, 5000, 8, {0, 0, 0, 0, 0, 1, 0}},
        {"Shooting (14)", 14, 9000, 9, {}},
        {"Shooting (14) original, silent", 14, 6000, 10, {0, 0, 1, 1, 1, 0, 0}},
        {"Racing 112 (15)", 15, 12000, 11, {}},
        {"Racing 112 (15) start at once", 15, 6000, 12, {0, 0, 1, 0, 0, 0, 0}, true},
        {"Block Kuzushi (16)", 16, 9000, 13, {}},
        {"Block Kuzushi (16) mono, stereo", 16, 6000, 14, {1, 0, 1, 0, 0, 0, 0}},
        // Results-focused sessions: short matches played to the end, result menu choices.
        {"Tennis (2) results", 2, 12000, 21, {}, false, true},
        {"Hockey (6) results", 6, 12000, 22, {}, false, true},
        {"Volleyball (10) results", 10, 12000, 23, {0, 0, 1, 0, 0, 0, 0}, false, true},
        {"Ping-Pong (12) results", 12, 12000, 24, {}, false, true},
        {"Shooting (14) results", 14, 9000, 25, {}, false, true},
        {"Racing 112 (15) results", 15, 16000, 26, {}, true, true},
        {"Block Kuzushi (16) results", 16, 9000, 27, {}, false, true},
    };
    int failed = 0, ran = 0;
    for (auto s : sessions) {
        if (argc > 1 && std::strcmp(argv[1], "all") != 0 && !std::strstr(s.name, argv[1])) continue;
        s.frames = s.frames * percent / 100;
        ++ran;
        std::fflush(stdout);
        const pid_t pid = fork();
        if (pid == 0) std::exit(test::run(s));
    }
    // The sessions run in parallel, one process each.
    for (int i = 0; i < ran; ++i) {
        int status = 0;
        wait(&status);
        if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) ++failed;
    }
    std::printf("%d of %zu sessions run\n%d failed\n", ran, sessions.size(), failed);
    return failed ? 1 : 0;
}
