// Runs the two rtl/shooting_logic.sv instances of the core (the real match,
// DEMO = 0, and the menu preview, DEMO = 1) + rtl/shooting_render.sv (through
// sim/shooting_test_top.sv) side by side with the simulator:
//   - the real match: class Shooting plus the core.cpp glue around it (copied
//     below: shooting_random seeded once per session, resolve_shooting_settings,
//     start_shooting_match, apply_options, the gameplay step, Original features
//     toggles, pause/result restarts);
//   - the preview: ctg::Demo::step(14, ...) itself (demo.cpp), with core.cpp's
//     DemoOptions (effective_target() etc.).
// A session runs menus (preview frames, option changes, Original toggles,
// restarted previews) and matches (with toggles, restarts, results) in a row
// on one generator seed, as core.cpp's retro_run would. After every command it
// compares the complete state of the instance (including private members, the
// resolved random settings and the number of generator outputs consumed), the
// events, and every pixel of Renderer::render_shooting.
#include "Vshooting_test_top.h"
#include "verilated.h"
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <vector>

// Test-only access to private state; the class layouts are unchanged.
#define private public
#include "demo.h"
#include "shooting.h"
#undef private
#include "renderer.h"
#include "tennis_b.h"

namespace {
constexpr unsigned button_up = 1, button_down = 2, button_fire = 16;
constexpr unsigned sound_mask = ctg::sound_wall | ctg::sound_paddle | ctg::sound_point | ctg::sound_win | ctg::sound_shot;

// std::mt19937 that counts the outputs drawn from it (same min/max, so
// uniform_int_distribution takes the same path as with the bare engine).
struct CountingRandom {
    using result_type = std::mt19937::result_type;
    static constexpr result_type min() { return std::mt19937::min(); }
    static constexpr result_type max() { return std::mt19937::max(); }
    std::mt19937 engine;
    unsigned count = 0;
    result_type operator()() { ++count; return engine(); }
};

// The Shooting glue of core.cpp, copied (the libretro core itself cannot be
// linked here). Names kept as in core.cpp.
struct Glue {
    int digital_sensitivity = 100;   // core.cpp's D-pad sensitivity
    ctg::Shooting shooting;
    CountingRandom shooting_random;
    bool original_features = false;
    unsigned shooting_target = 2, shooting_direction = 0, shooting_size = 0, shooting_speed = 0;
    unsigned shot_limit = ctg::Shooting::default_shot_limit;
    bool shooting_fire_sound = true, test_fixed_score = false;
    bool shooting_resolved_small = false, shooting_resolved_high_speed = false;

    unsigned effective_target() const { return original_features && shooting_target != 0 && shooting_target != 2 ? 2 : shooting_target; }
    unsigned effective_direction() const { return original_features ? 0 : shooting_direction; }
    unsigned effective_size() const { return original_features && shooting_size > 1 ? 0 : shooting_size; }
    unsigned effective_speed() const { return original_features && shooting_speed > 1 ? 0 : shooting_speed; }
    unsigned effective_limit() const { return original_features ? 15 : shot_limit; }
    bool fire_sound() const { return !original_features && shooting_fire_sound; }
    // apply_options() (the Shooting part).
    void apply_options() { shooting.set_options(shooting_resolved_high_speed, {original_features ? shooting_resolved_small : !shooting_resolved_high_speed, shooting_resolved_small}); shooting.set_shot_limit(effective_limit()); }
    // Static init (shooting_random{seed}) + retro_init (original off, nothing resolved).
    void init(std::uint32_t seed) {
        shooting_random = CountingRandom{std::mt19937(seed), 0};
        shooting = ctg::Shooting{};
        const bool original = original_features;
        original_features = false;
        shooting_resolved_small = shooting_resolved_high_speed = false;
        apply_options();
        original_features = original;
        shooting.set_shot_limit(effective_limit());
        shooting.reset();
    }
    void resolve_shooting_settings() {
        const unsigned selected_target = effective_target(), selected_direction = effective_direction();
        const unsigned size = effective_size(), speed = effective_speed();
        const unsigned target = selected_target == 4 ? std::uniform_int_distribution<unsigned>(1, 3)(shooting_random) : selected_target;
        const unsigned direction = selected_target != 0 && selected_direction == 2 ? std::uniform_int_distribution<unsigned>(0, 1)(shooting_random) : selected_direction;

        shooting_resolved_small = size == 2 ? std::uniform_int_distribution<unsigned>(0, 1)(shooting_random) != 0 : size == 1;
        shooting_resolved_high_speed = speed == 2 ? std::uniform_int_distribution<unsigned>(0, 1)(shooting_random) != 0 : speed == 1;
        shooting.set_options(shooting_resolved_high_speed, {original_features ? shooting_resolved_small : !shooting_resolved_high_speed, shooting_resolved_small});
        const unsigned speeds[] = {11, 6, 11, 16};
        shooting.set_target_behavior(speeds[target], direction == 1 ? -1 : 1, true, direction == 3);
    }
    void start_shooting_match() {
        resolve_shooting_settings();
        shooting.reset();
    }
    // retro_run's gameplay branch for content 14; returns the events passed to
    // Audio::trigger_game (after the paddle-event re-resolve).
    unsigned step(int direction, bool fire, int target_direction, unsigned& raw) {
        shooting.set_endless(test_fixed_score);
        unsigned events = shooting.step(direction, fire, target_direction, effective_target() != 0, true,
                                        {0, 0}, 100, digital_sensitivity);
        raw = events;
        if (events & ctg::sound_paddle) resolve_shooting_settings();
        events &= sound_mask;
        if (!fire_sound()) events &= ~ctg::sound_shot;
        return events;
    }
    // Original features toggled (retro_run's first block).
    void toggle_original(bool in_match) {
        original_features = !original_features;
        resolve_shooting_settings();
        apply_options();
        if (in_match) shooting.reset();
    }
};

// ctg::Demo with a shadow generator that counts shooting_random_'s outputs.
struct DemoRef {
    ctg::Demo demo;
    std::mt19937 shadow{1};
    unsigned draws = 0;
    bool ok = true;
    unsigned step(bool demo_new, const ctg::DemoOptions& options) {
        if (demo_new) { demo.reset(); shadow.seed(1); draws = 0; }
        const unsigned events = demo.step(14, false, true, options);
        for (int guard = 0; !(shadow == demo.shooting_random_); ++guard) {
            if (guard > 1000) { ok = false; break; }
            shadow();
            ++draws;
        }
        return events;
    }
};

void tick(Vshooting_test_top& hw) {
    hw.clk = 0; hw.eval();
    hw.clk = 1; hw.eval();
}

int sext(unsigned value, int bits) { return static_cast<int>(value << (32 - bits)) >> (32 - bits); }

struct Counters {
    unsigned matches = 0, frames = 0, rendered = 0, shots = 0, hits = 0, misses = 0, finishes = 0, endless_matches = 0;
    unsigned refire_ignored = 0, held_fire = 0, wraps = 0, bounces = 0, manual_moves = 0, resolves = 0, draws = 0;
    unsigned shooter_clamped = 0, target_clamped = 0, size_changes = 0, speed_changes = 0, finished_steps = 0;
    unsigned scores_ge10 = 0, scores_ge20 = 0, scores_ge100 = 0, endless_toggles = 0, max_step_cycles = 0;
    unsigned max_command_cycles = 0, max_seed_cycles = 0, max_demo_cycles = 0, max_demo_new_cycles = 0;
    unsigned shooter_top = 0, shooter_bottom = 0, hidden_target_frames = 0, hit_frames = 0, forced_cases = 0;
    unsigned options_target[5]{}, options_direction[4]{}, options_size[4]{}, options_speed[4]{};
    unsigned no_fire_sound = 0, original_matches = 0, y_presses = 0, swept_frames = 0;
    // session
    unsigned seeds = 0, menus = 0, toggles_menu = 0, toggles_match = 0, toggles_result = 0, toggle_start = 0;
    unsigned pause_retries = 0, pause_exits = 0, result_retries = 0, result_exits = 0, toggle_draws = 0;
    // preview
    unsigned demo_frames = 0, demo_news = 0, demo_restarts_mid = 0, demo_option_changes = 0, demo_finishes = 0;
    unsigned demo_hits = 0, demo_shots = 0, demo_original_frames = 0, demo_rendered = 0, demo_wide_target = 0;
    unsigned demo_target[8]{}, demo_direction[4]{}, demo_size[4]{}, demo_speed[4]{}, demo_bounces = 0, demo_manual = 0;
};

// Compares everything of the viewed instance; prints the first difference.
bool same(const Vshooting_test_top& hw, const ctg::Shooting& c, bool check_events, unsigned raw, unsigned audio,
          unsigned draws, bool demo, const Glue* g, const ctg::Demo* d, const char* what, unsigned a, unsigned b) {
    const auto& s = c.state_;
    struct Field { const char* name; long long hw, ref; };
    std::vector<Field> fields = {
        {"shooter_y", sext(hw.shooter_y, 12), s.shooter_y},
        {"target_y", sext(hw.target_y, 12), s.target_y},
        {"shot_x", hw.shot_x, s.shot_x},
        {"shot_y", sext(hw.shot_y, 12), s.shot_y},
        {"shots", hw.shots, s.shots},
        {"hits", hw.hits, s.hits},
        {"frame", hw.frame, s.frame},
        {"flying", hw.flying, s.flying},
        {"hit", hw.hit, s.hit},
        {"finished", hw.finished, s.finished},
        {"target_visible", hw.target_visible, c.target_visible()},
        {"shot_visible", hw.shot_visible, c.shot_visible()},
        {"shots_tens", hw.shots_tens, s.shots / 10 % 10},
        {"shots_ones", hw.shots_ones, s.shots % 10},
        {"shots_ge10", hw.shots_ge10, s.shots >= 10},
        {"shots_ge20", hw.shots_ge20, s.shots >= 20},
        {"hits_tens", hw.hits_tens, s.hits / 10 % 10},
        {"hits_ones", hw.hits_ones, s.hits % 10},
        {"hits_ge10", hw.hits_ge10, s.hits >= 10},
        {"hits_ge20", hw.hits_ge20, s.hits >= 20},
        {"high_speed", hw.high_speed, c.high_speed_},
        {"small_shooter", hw.small_shooter, c.small_paddle_[0]},
        {"small_target", hw.small_target, c.small_paddle_[1]},
        {"target_speed", hw.target_speed, c.target_speed_},
        {"target_direction", hw.target_up ? -1 : 1, c.target_direction_},
        {"target_start_direction", hw.start_up ? -1 : 1, c.target_start_direction_},
        {"target_bounce", hw.target_bounce, c.target_bounce_},
        {"target_blinking", 1, c.target_blinking_},
        {"target_position", sext(hw.target_position, 12), c.target_position_},
        {"shot_position", hw.shot_position, c.shot_position_},
        {"target_blink_phase", hw.target_blink_phase, c.target_blink_phase_},
        {"shot_blink_phase", hw.shot_blink_phase, c.shot_blink_phase_},
        {"analog_remainder", 0, c.analog_remainder_[0] | c.analog_remainder_[1]},
        {"digital_remainder[0]", static_cast<std::int8_t>(hw.digital_rem0), c.digital_remainder_[0]},
        {"digital_remainder[1]", static_cast<std::int8_t>(hw.digital_rem1), c.digital_remainder_[1]},
        {"rng_draws", hw.rng_draws, draws & 0xffff},
    };
    if (check_events) {
        fields.push_back({"events", hw.events, raw & 0x1f});
        fields.push_back({"audio_events", hw.audio_events, audio});
        if (!demo) fields.push_back({"player1_shot", hw.player1_shot, (raw & ctg::event_player1_shot) != 0});
    }
    if (g) {
        fields.push_back({"resolved_high_speed", hw.high_speed, g->shooting_resolved_high_speed});
        fields.push_back({"resolved_small", hw.small_target, g->shooting_resolved_small});
        fields.push_back({"shot_limit", g->effective_limit(), c.shot_limit_});
        if (check_events) fields.push_back({"endless", hw.endless, c.endless_});
    }
    if (d) {
        fields.push_back({"demo_fire_phase", hw.demo_fire_phase, d->frame_ % 45});
        fields.push_back({"demo_dir_phase", hw.demo_dir_phase, d->frame_ % 120});
        fields.push_back({"shot_limit", 15, c.shot_limit_});
        fields.push_back({"endless", 0, c.endless_});
    }
    for (const auto& f : fields)
        if (f.hw != f.ref) {
            std::printf("%s %u/%u: %s hw %lld expected %lld\n", what, a, b, f.name, f.hw, f.ref);
            return false;
        }
    return true;
}

// Every pixel of Renderer::render_shooting against the hardware renderer.
bool same_pixels(Vshooting_test_top& hw, const ctg::Shooting& game, bool show_score, const char* what, unsigned a, unsigned b) {
    static ctg::Renderer reference;
    reference.render_shooting(game, show_score);
    hw.show_score = show_score;
    unsigned mismatches = 0;
    for (unsigned y = 0; y < 240; ++y) {
        hw.y = y;
        for (unsigned x = 0; x < 320; ++x) {
            hw.x = x;
            hw.eval();
            const unsigned expected = reference.pixels[y * 320 + x] & 0xffffff;
            if (hw.rgb != expected) {
                if (mismatches < 5)
                    std::printf("%s %u/%u: pixel %u,%u hw %06x expected %06x\n", what, a, b, x, y, hw.rgb, expected);
                ++mismatches;
            }
        }
    }
    return mismatches == 0;
}

// Would firing now (and then standing still) hit the target?
bool fire_would_hit(const Glue& g) {
    ctg::Shooting copy = g.shooting;
    const bool automatic = g.effective_target() != 0;
    unsigned events = copy.step(0, true, 0, automatic, true);
    for (int i = 0; i < 200 && copy.state_.flying && !(events & ctg::sound_paddle); ++i)
        events |= copy.step(0, false, 0, automatic, true);
    return (events & ctg::sound_paddle) != 0;
}

// Target centre when a shot fired now would reach the target column.
int predicted_target_centre(const Glue& g) {
    ctg::Shooting copy = g.shooting;
    const bool automatic = g.effective_target() != 0;
    const int frames = copy.high_speed_ ? 36 : 71;
    for (int i = 0; i < frames; ++i) copy.step(0, false, 0, automatic, true);
    return copy.target_top() + copy.paddle_height(1) / 2;
}

void set_forced(Vshooting_test_top& hw, const ctg::Shooting& game) {
    const auto& s = game.state_;
    hw.force_scene = 1;
    hw.f_hit = s.hit;
    hw.f_small_shooter = game.small_paddle_[0];
    hw.f_small_target = game.small_paddle_[1];
    hw.f_target_visible = game.target_visible();
    hw.f_shot_visible = game.shot_visible();
    hw.f_shooter_y = s.shooter_y & 0xfff;
    hw.f_target_y = s.target_y & 0xfff;
    hw.f_shot_y = s.shot_y & 0xfff;
    hw.f_shot_x = s.shot_x & 0xfff;
    hw.f_shots_tens = s.shots / 10 % 10;
    hw.f_shots_ones = s.shots % 10;
    hw.f_shots_ge10 = s.shots >= 10;
    hw.f_shots_ge20 = s.shots >= 20;
    hw.f_hits_tens = s.hits / 10 % 10;
    hw.f_hits_ones = s.hits % 10;
    hw.f_hits_ge10 = s.hits >= 10;
}
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vshooting_test_top hw;
    std::mt19937 rng(14);
    const auto chance = [&](int percent) { return std::uniform_int_distribution<int>(0, 99)(rng) < percent; };
    const auto permille = [&](int value) { return std::uniform_int_distribution<int>(0, 999)(rng) < value; };
    const auto pick = [&](int lo, int hi) { return std::uniform_int_distribution<int>(lo, hi)(rng); };
    Counters n;
    unsigned failures = 0;
    const unsigned total_episodes = argc > 1 ? std::atoi(argv[1]) : 400;

    const auto started = std::chrono::steady_clock::now();
    const auto elapsed = [&] { return std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count(); };
    // ---------------------------------------------------------------- forced render states
    {
        const unsigned big[] = {0, 9, 10, 19, 20, 21, 99, 100, 101, 109, 110, 119, 120, 199, 999, 4294967295u};
        for (unsigned i = 0; i < 1500 && failures == 0; ++i) {
            ctg::Shooting game;
            auto& s = game.state_;
            game.small_paddle_ = {chance(50), chance(50)};
            s.shooter_y = i < 4 ? (i % 2 ? 232 : 8) : pick(-20, 260);
            s.target_y = i < 4 ? (i / 2 ? 216 : -8) : pick(-30, 250);
            s.shot_x = pick(0, 330);
            s.shot_y = pick(-6, 246);
            s.flying = chance(80);
            s.hit = chance(40);
            s.shots = chance(50) ? big[pick(0, 15)] : (chance(50) ? pick(0, 40) : static_cast<unsigned>(rng()));
            s.hits = chance(50) ? big[pick(0, 15)] : (chance(50) ? pick(0, 40) : static_cast<unsigned>(rng()));
            game.target_blink_phase_ = 2 * pick(0, 29);
            game.shot_blink_phase_ = pick(0, 38);
            set_forced(hw, game);
            if (!same_pixels(hw, game, i % 5 != 4, "forced case", i, 0)) ++failures;
            ++n.forced_cases;
        }
        hw.force_scene = 0;
        std::printf("forced render states: %.1f s\n", elapsed());
        std::fflush(stdout);
    }

    // ---------------------------------------------------------------- session
    Glue g;
    DemoRef d;
    bool pA = false, pY = false;              // core.cpp `previous` for A and Y
    unsigned buttons0 = 0, buttons1 = 0, pressed0 = 0;
    unsigned demo_target_override = 8;        // 5..7: out-of-range target for a preview (8 = none)

    // Shared option inputs: core.cpp's effective values.
    const auto drive_options = [&] {
        hw.original = g.original_features;
        hw.target_mode = demo_target_override < 8 ? demo_target_override : g.effective_target();
        hw.target_dir_mode = g.effective_direction();
        hw.target_size = g.effective_size();
        hw.shot_speed = g.effective_speed();
        hw.shot_limit = g.effective_limit();
        hw.endless = g.test_fixed_score;
        hw.fire_sound = g.fire_sound();
        hw.buttons0 = buttons0;
        hw.buttons1 = buttons1;
        hw.pressed0 = pressed0;
        hw.sensitivity = static_cast<unsigned>(g.digital_sensitivity);
    };
    // One frame's buttons: A and Y edge-detected separately, previous updated every frame.
    const auto set_buttons = [&](int d0, bool a, bool y, int d1) {
        buttons0 = (d0 < 0 ? button_up : 0) | (d0 > 0 ? button_down : 0) | (a || y ? button_fire : 0);
        buttons1 = (d1 < 0 ? button_up : 0) | (d1 > 0 ? button_down : 0) | (chance(20) ? button_fire : 0);
        if (chance(1)) buttons0 |= button_up | button_down;
        if (chance(1)) buttons1 |= button_up | button_down;
        if (chance(3)) buttons0 |= 4u << pick(0, 3);   // left/right/gears: unused
        pressed0 = ((a && !pA) || (y && !pY)) ? button_fire : 0;
        if (chance(3)) pressed0 |= buttons0 & ~button_fire;  // other pressed bits: unused
        pA = a;
        pY = y;
    };
    // Runs one command pulse on the game (or preview) instance; returns clocks
    // until busy fell, and the number of step_done pulses.
    unsigned done_pulses = 0;
    enum Pulse { SeedLoad, Reset, Resolve, Restart, Step, DemoStep };
    const auto command = [&](Pulse pulse, bool demo, bool demo_new = false) {
        drive_options();
        hw.view_demo = demo;
        hw.d_demo_new = demo_new;
        const auto set = [&](int v) {
            switch (pulse) {
            case SeedLoad: hw.seed_load = v; break;
            case Reset: hw.reset = v; break;
            case Resolve: hw.resolve = v; break;
            case Restart: hw.restart = v; break;
            case Step: hw.step = v; break;
            default: hw.d_step = v; break;
            }
        };
        set(1); tick(hw); set(0);
        hw.d_demo_new = 0;
        done_pulses = hw.step_done;
        unsigned cycles = 1;
        while (hw.busy && cycles < 100000) { tick(hw); ++cycles; done_pulses += hw.step_done; if (hw.other_busy) failures += 1000; }
        if (hw.pair_error) { std::printf("shooting_pair outputs differ from the instances'\n"); ++failures; }
        return cycles;
    };
    const auto check_game = [&](const char* what, unsigned a, unsigned b, bool events = false, unsigned raw = 0, unsigned audio = 0) {
        hw.view_demo = 0;
        hw.eval();
        if (!same(hw, g.shooting, events, raw, audio, g.shooting_random.count, false, &g, nullptr, what, a, b)) { ++failures; return false; }
        return true;
    };
    const auto demo_options = [&] {
        ctg::DemoOptions o{};
        o.shooting_target = demo_target_override < 8 ? demo_target_override : g.effective_target();
        o.shooting_direction = g.effective_direction();
        o.shooting_size = g.effective_size();
        o.shooting_speed = g.effective_speed();
        o.original_features = g.original_features;
        return o;
    };
    const auto seed_session = [&](std::uint32_t seed) {
        g.init(seed);
        hw.seed = seed;
        const unsigned cycles = command(SeedLoad, false);
        if (cycles > n.max_seed_cycles) n.max_seed_cycles = cycles;
        ++n.seeds;
        return check_game("seed", seed, 0);
    };
    const auto game_resolve = [&](const char* what, unsigned a, unsigned b) {
        const unsigned cycles = command(Resolve, false);
        if (cycles > n.max_command_cycles) n.max_command_cycles = cycles;
        return check_game(what, a, b);
    };
    const auto game_restart = [&](const char* what, unsigned a, unsigned b) {
        g.shooting.reset();
        const unsigned cycles = command(Restart, false);
        if (cycles != 1) { std::printf("%s: restart busy %u clocks\n", what, cycles); ++failures; return false; }
        return check_game(what, a, b);
    };
    const auto game_start = [&](const char* what, unsigned a, unsigned b) {
        g.start_shooting_match();
        const unsigned cycles = command(Reset, false);
        if (cycles > n.max_command_cycles) n.max_command_cycles = cycles;
        return check_game(what, a, b);
    };

    if (!seed_session(0x5eed0014u)) std::printf("initial seeding failed\n");

    for (unsigned episode = 0; episode < total_episodes && failures == 0; ++episode) {
        // ============================================================ menu with the preview
        // Options for the next match: every combination (5 x 4 x 3 x 3 = 180) with
        // Original off, then on; the menu changes some of them on the way.
        const unsigned combo = episode % 180;
        g.shooting_target = combo % 5;
        g.shooting_direction = combo / 5 % 4;
        g.shooting_size = combo / 20 % 3;
        g.shooting_speed = combo / 60 % 3;
        if (chance(3)) g.shooting_size = 3;
        if (chance(3)) g.shooting_speed = 3;
        const bool want_original = (episode / 180) % 2 == 1;
        if (episode == 0) { g.shooting_target = 2; g.shooting_direction = 0; g.shooting_size = 0; g.shooting_speed = 0; }
        const unsigned limits[] = {5, 10, 15, 20, 25, 30};
        g.shot_limit = limits[pick(0, 5)];
        if (chance(4)) g.shot_limit = pick(0, 3);
        g.shooting_fire_sound = !chance(25);
        g.test_fixed_score = false;
        g.shooting.set_shot_limit(g.effective_limit());
        // A new session seed now and then (power cycle).
        if (episode > 0 && episode % 97 == 0) {
            const std::uint32_t seed = episode == 97 ? 0u : episode == 194 ? 0xffffffffu : static_cast<std::uint32_t>(rng());
            if (!seed_session(seed)) break;
        }
        ++n.menus;
        const unsigned menu_frames = episode < 3 ? 4000 : chance(10) ? pick(3000, 9000) : chance(30) ? pick(1, 20) : pick(20, 2500);
        const bool render_menu = episode < 3;
        for (unsigned frame = 0; frame < menu_frames && failures == 0; ++frame) {
            set_buttons(pick(-1, 1), chance(20), chance(10), pick(-1, 1));   // ignored by the preview
            bool changed = false;
            // Menu navigation / Core Settings changes.
            if (permille(4)) { g.shooting_target = pick(0, 4); changed = true; }
            if (permille(4)) { g.shooting_direction = pick(0, 3); changed = true; }
            if (permille(4)) { g.shooting_size = pick(0, chance(10) ? 3 : 2); changed = true; }
            if (permille(4)) { g.shooting_speed = pick(0, chance(10) ? 3 : 2); changed = true; }
            if (permille(3)) { g.shot_limit = limits[pick(0, 5)]; g.shooting.set_shot_limit(g.effective_limit()); }
            if (permille(3)) g.shooting_fire_sound = !g.shooting_fire_sound;
            if (demo_target_override < 8 ? permille(8) : permille(1)) { demo_target_override = demo_target_override < 8 ? 8 : pick(5, 7); changed = true; }
            // Original features toggled: the game object re-resolves (no match running).
            const bool toggle = demo_target_override == 8 &&
                                (permille(3) || (frame + 1 == menu_frames && g.original_features != want_original));
            if (toggle) {
                const unsigned before = g.shooting_random.count;
                g.toggle_original(false);
                n.toggle_draws += g.shooting_random.count - before;
                ++n.toggles_menu;
                if (!game_resolve("menu toggle", episode, frame)) break;
                changed = true;
            }
            if (changed) ++n.demo_option_changes;
            // Preview step: changed_game on the first menu frame, and now and then.
            const bool demo_new = frame == 0 || permille(1);
            if (demo_new && frame > 0) { ++n.demo_restarts_mid; }
            if (demo_new) ++n.demo_news;
            const ctg::DemoOptions options = demo_options();
            const bool was_finished = !demo_new && d.demo.shooting.state_.finished;
            const unsigned events = d.step(demo_new, options);
            const unsigned audio = g.fire_sound() ? events : events & ~ctg::sound_shot;
            const unsigned cycles = command(DemoStep, true, demo_new);
            if (demo_new) { if (cycles > n.max_demo_new_cycles) n.max_demo_new_cycles = cycles; }
            else if (cycles > n.max_demo_cycles) n.max_demo_cycles = cycles;
            if (done_pulses != 1) { std::printf("preview %u/%u: %u step_done pulses\n", episode, frame, done_pulses); ++failures; break; }
            if (!d.ok) { std::printf("preview generator lost\n"); ++failures; break; }
            if (!same(hw, d.demo.shooting, true, events, audio, d.draws, true, nullptr, &d.demo, "preview", episode, frame)) {
                std::printf("  options target %u dir %u size %u speed %u original %d\n", options.shooting_target,
                            options.shooting_direction, options.shooting_size, options.shooting_speed, options.original_features);
                ++failures; break;
            }
            if (render_menu || frame < 8 || frame % 64 == 0 || events || changed || demo_new) {
                ++n.demo_rendered;
                if (!same_pixels(hw, d.demo.shooting, chance(90) ? false : true, "preview", episode, frame)) { ++failures; break; }
            }
            ++n.demo_frames;
            if (was_finished) ++n.demo_finishes;
            if (events & ctg::sound_paddle) ++n.demo_hits;
            if (events & ctg::sound_shot) ++n.demo_shots;
            if (options.original_features) ++n.demo_original_frames;
            if (options.shooting_target >= 5) ++n.demo_wide_target;
            ++n.demo_target[options.shooting_target];
            ++n.demo_direction[options.shooting_direction];
            ++n.demo_size[options.shooting_size];
            ++n.demo_speed[options.shooting_speed];
            if (d.demo.shooting.target_bounce_ && options.shooting_target) ++n.demo_bounces;
            if (!options.shooting_target) ++n.demo_manual;
        }
        if (failures) break;
        demo_target_override = 8;

        // ============================================================ START (menu_choice 1)
        // Sometimes Original features is toggled in the same frame, before START.
        if (chance(10)) {
            g.toggle_original(false);
            ++n.toggles_menu;
            ++n.toggle_start;
            if (!game_resolve("start toggle", episode, 0)) break;
        }
        bool back_to_menu = false;
        unsigned match_in_episode = 0;
        if (!game_start("start", episode, 0)) break;

        // ============================================================ matches
        while (!back_to_menu && failures == 0) {
            const unsigned match = n.matches;
            const bool long_endless = episode % 50 == 49 && match_in_episode == 0;
            g.test_fixed_score = long_endless || chance(4);
            const bool toggle_endless = !long_endless && chance(5);
            const bool show_score = !chance(5);
            // Player 1: 0 sharpshooter, 1 sloppy, 2 random, 3 holds fire, 4 hugs an edge.
            const int p1_mode = long_endless ? (match % 2 ? 0 : 4) : pick(0, 4);
            // Player 2 (manual target): 0 still, 1 random, 2 dodges, 3 chases the shot.
            const int p2_mode = pick(0, 3);
            const bool full_render = match < 12;
            // At most one session event per match: 0 none, 1 Original toggle, 2 pause Retry, 3 pause Exit.
            const int session_event = chance(55) ? 0 : chance(50) ? 1 : chance(50) ? 2 : 3;
            const unsigned event_frame = chance(20) ? pick(1, 20) : pick(1, 1500);

            ++n.options_target[g.effective_target()];
            ++n.options_direction[g.effective_direction()];
            ++n.options_size[g.effective_size()];
            ++n.options_speed[g.effective_speed()];
            if (g.original_features) ++n.original_matches;
            if (g.test_fixed_score) ++n.endless_matches;
            if (!g.fire_sound()) ++n.no_fire_sound;
            if (!same_pixels(hw, g.shooting, show_score, "match start", match, 0)) { ++failures; break; }

            // D-pad sensitivity: 100 in the first matches and a third of the rest, else random
            {
                const int choices[] = {100, 25, 40, 55, 75, 95, 105, 135, 200, 285, 400};
                g.digital_sensitivity = match < 10 || chance(33) ? 100 : choices[pick(1, 10)];
            }
            const unsigned limit = long_endless ? 12000 : g.test_fixed_score ? 2500 : 6000;
            int hold[2] = {0, 0}, held[2] = {0, 0}, aim = 0, desired = 120, edge = chance(50) ? -1 : 1;
            unsigned extra = 0;
            bool fire_level = false;
            enum { Playing, Restarted, Exited } outcome = Playing;
            for (unsigned frame = 1; frame <= limit && failures == 0; ++frame) {
                const auto& s = g.shooting.state_;
                // ---- player 1
                int d0 = 0;
                bool fire_button = fire_level;
                const int centre = s.shooter_y;
                switch (p1_mode) {
                case 0: case 1: {
                    if (frame % 4 == 1 || chance(5)) desired = predicted_target_centre(g) + aim;
                    if (chance(3)) aim = pick(-10, 10);
                    d0 = (desired > centre + 3) - (desired < centre - 3);
                    if (p1_mode == 1 && hold[0] > 0) { --hold[0]; d0 = held[0]; }
                    else if (p1_mode == 1 && chance(4)) { hold[0] = pick(1, 40); held[0] = pick(-1, 1); }
                    const bool good = !s.flying && fire_would_hit(g);
                    fire_button = p1_mode == 0 ? (good ? !fire_button || chance(10) : (fire_button && chance(50)))
                                               : (good ? chance(60) : chance(8));
                    break;
                }
                case 2:
                    if (hold[0] > 0) --hold[0]; else { hold[0] = pick(1, 50); held[0] = pick(-1, 1); }
                    d0 = held[0];
                    if (chance(20)) fire_button = !fire_button;
                    break;
                case 3:
                    if (hold[0] > 0) --hold[0]; else { hold[0] = pick(1, 50); held[0] = pick(-1, 1); }
                    d0 = held[0];
                    fire_button = !chance(3);
                    break;
                default:
                    if (chance(1)) edge = -edge;
                    d0 = chance(85) ? edge : pick(-1, 1);
                    fire_button = s.flying ? chance(50) : (fire_would_hit(g) ? true : chance(5));
                    break;
                }
                fire_level = fire_button;
                // ---- player 2
                int d1 = 0;
                const int target_centre = g.shooting.target_top() + g.shooting.paddle_height(1) / 2;
                switch (p2_mode) {
                case 0: d1 = chance(2) ? pick(-1, 1) : 0; break;
                case 1:
                    if (hold[1] > 0) --hold[1]; else { hold[1] = pick(1, 60); held[1] = pick(-1, 1); }
                    d1 = held[1];
                    break;
                case 2: d1 = s.flying ? (target_centre >= s.shot_y ? 1 : -1) : (chance(10) ? pick(-1, 1) : 0); break;
                default: d1 = s.flying ? (target_centre < s.shot_y - 3) - (target_centre > s.shot_y + 3) : pick(-1, 1); break;
                }
                // Fire is A, or Y (sometimes both, or Y alone).
                const bool use_y = chance(15);
                const bool a = fire_button && !(use_y && chance(50)), y = (fire_button && use_y) || (pY && chance(30));
                if (y && !pY) ++n.y_presses;
                const bool held_before = pA || pY;
                set_buttons(d0, a, y, d1);
                if (toggle_endless && frame % 400 == 0) { g.test_fixed_score = !g.test_fixed_score; ++n.endless_toggles; }

                // ---- session events this frame
                if (session_event == 1 && (frame == event_frame || (s.finished && extra == 2 && chance(30)))) {
                    // Original features toggled during the match (or on the result screen):
                    // resolve + apply_options + shooting.reset(), then this frame's step.
                    const unsigned before = g.shooting_random.count;
                    if (s.finished) ++n.toggles_result; else ++n.toggles_match;
                    g.toggle_original(false);   // + shooting.reset() in game_restart
                    n.toggle_draws += g.shooting_random.count - before;
                    if (!game_resolve("match toggle resolve", match, frame)) break;
                    if (!game_restart("match toggle restart", match, frame)) break;
                    extra = 0;
                } else if (session_event >= 2 && frame == event_frame && !s.finished) {
                    // Pause menu: Retry (start_shooting_match) or Exit (shooting.reset(), menu).
                    if (session_event == 2) {
                        ++n.pause_retries;
                        if (!game_start("pause retry", match, frame)) break;
                        outcome = Restarted;
                    } else {
                        ++n.pause_exits;
                        if (!game_restart("pause exit", match, frame)) break;
                        outcome = Exited;
                    }
                    break;
                }

                // ---- reference step: controls.shooting_direction and pressed & (A | Y)
                const auto direction = [](unsigned b) { return int((b & button_down) != 0) - int((b & button_up) != 0); };
                const bool fire_now = pressed0 & button_fire;
                if ((buttons0 & button_fire) && held_before && !s.finished) ++n.held_fire;
                if (fire_now && s.flying && !s.finished) ++n.refire_ignored;
                const ctg::ShootingState before = s;
                const int position_before = g.shooting.target_position_, direction_before = g.shooting.target_direction_;
                const bool high_before = g.shooting.high_speed_, small_before = g.shooting.small_paddle_[1];
                const unsigned draws_before = g.shooting_random.count;
                ctg::Shooting unresolved = g.shooting;  // the same step without the glue's re-resolve
                unresolved.set_endless(g.test_fixed_score);
                if (chance(1) && chance(20)) { g.digital_sensitivity = 25 + 5 * pick(0, 75); drive_options(); }   // changed mid-match
                if (g.digital_sensitivity > 100 && g.effective_target() == 0 && s.flying) ++n.swept_frames;
                unresolved.step(direction(buttons0), fire_now, direction(buttons1), g.effective_target() != 0, true,
                                {0, 0}, 100, g.digital_sensitivity);
                unsigned raw = 0;
                const unsigned audio = g.step(direction(buttons0), fire_now, direction(buttons1), raw);

                // ---- hardware step
                const unsigned step_cycles = command(Step, false);
                if (step_cycles > n.max_step_cycles) n.max_step_cycles = step_cycles;
                if (done_pulses != 1) { std::printf("match %u frame %u: %u step_done pulses\n", match, frame, done_pulses); ++failures; break; }
                if (!check_game("match/frame", match, frame, true, raw, audio)) break;
                const bool render_now = full_render || frame < 16 || frame % 64 == 0 || raw ||
                                        before.hit != s.hit || before.flying != s.flying;
                if (render_now) {
                    ++n.rendered;
                    if (!same_pixels(hw, g.shooting, show_score, "match/frame", match, frame)) { ++failures; break; }
                }

                // ---- coverage
                ++n.frames;
                if (before.finished) ++n.finished_steps;
                if (raw & ctg::sound_shot) ++n.shots;
                if (raw & ctg::sound_paddle) {
                    ++n.hits; ++n.resolves;
                    n.draws += g.shooting_random.count - draws_before;
                    if (g.shooting.high_speed_ != high_before) ++n.speed_changes;
                    if (g.shooting.small_paddle_[1] != small_before) ++n.size_changes;
                    if (unresolved.state_.shooter_y != s.shooter_y) ++n.shooter_clamped;
                    if (unresolved.target_position_ != g.shooting.target_position_) ++n.target_clamped;
                }
                if ((raw & ctg::sound_point) && !before.hit) ++n.misses;
                if (raw & ctg::sound_win) ++n.finishes;
                if (!before.finished && !g.shooting.target_bounce_ && g.effective_target() != 0) {
                    const int moved = g.shooting.target_position_ - position_before;
                    if (moved > 24 || moved < -24) ++n.wraps;
                }
                if (g.effective_target() == 0 && !before.finished) {
                    const int moved = g.shooting.target_position_ - position_before;
                    if (moved > 24 || moved < -24) ++n.wraps;
                    else if (moved) ++n.manual_moves;
                }
                if (g.shooting.target_bounce_ && g.effective_target() != 0 && !(raw & ctg::sound_paddle) &&
                    g.shooting.target_direction_ != direction_before) ++n.bounces;
                if (s.hit) ++n.hit_frames;
                if (!g.shooting.target_visible()) ++n.hidden_target_frames;
                if (s.shooter_y == 8 || s.shooter_y == 16) ++n.shooter_top;
                if (s.shooter_y == 232 || s.shooter_y == 224) ++n.shooter_bottom;

                if (s.finished) {
                    // core.cpp no longer steps a finished match; the hardware still
                    // handles the step like Shooting::step (returns at once): a few here.
                    if (++extra > 3) break;
                    if (extra == 2 && chance(50)) g.test_fixed_score = true;
                }
            }
            if (failures) break;
            const auto& s = g.shooting.state_;
            if (s.shots >= 10 || s.hits >= 10) ++n.scores_ge10;
            if (s.shots >= 20 || s.hits >= 20) ++n.scores_ge20;
            if (s.shots >= 100 || s.hits >= 100) ++n.scores_ge100;
            ++n.matches;
            ++match_in_episode;
            if (n.matches % 40 == 0) {
                std::printf("  %u matches, %u frames, %u rendered; %u preview frames, %u rendered; %.0f s\n", n.matches,
                            n.frames, n.rendered, n.demo_frames, n.demo_rendered, elapsed());
                std::fflush(stdout);
            }
            if (outcome == Exited) { back_to_menu = true; break; }
            if (outcome == Restarted) continue;
            // Result screen (finished, or the frame limit): A on Retry or Menu.
            if (match_in_episode < 3 && chance(50)) {
                ++n.result_retries;
                if (!game_start("result retry", match, 0)) break;
            } else {
                ++n.result_exits;
                if (!game_restart("result exit", match, 0)) break;
                back_to_menu = true;
            }
        }
    }

    std::printf("%u forced render states, %u menus, %u matches, %u frames (%u rendered), %u preview frames (%u rendered), %u failed\n",
                n.forced_cases, n.menus, n.matches, n.frames, n.rendered, n.demo_frames, n.demo_rendered, failures);
    std::printf("session:  %u seeds, Original toggles %u in menus (%u just before START), %u in matches, %u on results (%u draws);\n"
                "          pause retry/exit %u/%u, result retry/exit %u/%u; %u matches with Original on\n",
                n.seeds, n.toggles_menu, n.toggle_start, n.toggles_match, n.toggles_result, n.toggle_draws,
                n.pause_retries, n.pause_exits, n.result_retries, n.result_exits, n.original_matches);
    std::printf("matches:  %u shots, %u hits, %u misses, %u finished by limit, %u endless matches (%u toggles), %u steps after the end\n",
                n.shots, n.hits, n.misses, n.finishes, n.endless_matches, n.endless_toggles, n.finished_steps);
    std::printf("          %u fire presses while flying, %u frames fire held, %u Y presses, %u target wraps, %u bounces, %u manual moves\n",
                n.refire_ignored, n.held_fire, n.y_presses, n.wraps, n.bounces, n.manual_moves);
    std::printf("          %u frames with a shot flying past a manual target above 100%% D-pad sensitivity (swept)\n", n.swept_frames);
    std::printf("          %u re-resolves after hits (%u draws, %u speed changes, %u size changes, %u shooter clamps, %u target clamps)\n",
                n.resolves, n.draws, n.speed_changes, n.size_changes, n.shooter_clamped, n.target_clamped);
    std::printf("          %u frames shooter at top limit, %u at bottom, %u hit frames, %u target-hidden frames\n",
                n.shooter_top, n.shooter_bottom, n.hit_frames, n.hidden_target_frames);
    std::printf("          matches with a score >= 10: %u, >= 20: %u, >= 100: %u; %u with fire sound off\n",
                n.scores_ge10, n.scores_ge20, n.scores_ge100, n.no_fire_sound);
    std::printf("          effective options: target %u/%u/%u/%u/%u direction %u/%u/%u/%u size %u/%u/%u/%u speed %u/%u/%u/%u\n",
                n.options_target[0], n.options_target[1], n.options_target[2], n.options_target[3], n.options_target[4],
                n.options_direction[0], n.options_direction[1], n.options_direction[2], n.options_direction[3],
                n.options_size[0], n.options_size[1], n.options_size[2], n.options_size[3],
                n.options_speed[0], n.options_speed[1], n.options_speed[2], n.options_speed[3]);
    std::printf("preview:  %u frames, %u changed_game (%u mid-menu), %u frames with option changes, %u finished-and-restart,\n"
                "          %u shots, %u hits, %u Original frames, %u bounce frames, %u manual-target frames, %u target>=5 frames\n",
                n.demo_frames, n.demo_news, n.demo_restarts_mid, n.demo_option_changes, n.demo_finishes, n.demo_shots,
                n.demo_hits, n.demo_original_frames, n.demo_bounces, n.demo_manual, n.demo_wide_target);
    std::printf("          frames per target %u/%u/%u/%u/%u/%u/%u/%u direction %u/%u/%u/%u size %u/%u/%u/%u speed %u/%u/%u/%u\n",
                n.demo_target[0], n.demo_target[1], n.demo_target[2], n.demo_target[3], n.demo_target[4],
                n.demo_target[5], n.demo_target[6], n.demo_target[7],
                n.demo_direction[0], n.demo_direction[1], n.demo_direction[2], n.demo_direction[3],
                n.demo_size[0], n.demo_size[1], n.demo_size[2], n.demo_size[3],
                n.demo_speed[0], n.demo_speed[1], n.demo_speed[2], n.demo_speed[3]);
    std::printf("timing:   longest game step %u clocks, resolve/reset %u, seed_load %u; preview step %u, with changed_game %u\n",
                n.max_step_cycles, n.max_command_cycles, n.max_seed_cycles, n.max_demo_cycles, n.max_demo_new_cycles);
    return failures ? 1 : 0;
}
