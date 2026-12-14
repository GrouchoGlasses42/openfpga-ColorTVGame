// Runs rtl/racing_logic.sv + rtl/racing_render.sv (through sim/racing_test_top.sv)
// against a C++ model of a libretro session made of the simulator's real
// objects: ctg::Racing for the game (core.cpp `racing`), ctg::Demo for the
// preview (demo.racing), ctg::Audio, and core.cpp's glue copied from core.cpp
// (retro_init / retro_load_game / select_game(15), start_racing_match, the
// racing gameplay branch, the pause and result branches, step_demo, the
// top-of-frame demo.reset()). The hardware gets the same command sequence a
// session FSM issues (init, game_start, game_reset, game_step, demo_step), the
// same options, seeds and buttons; each side is coupled to its own ctg::Audio
// exactly as core.cpp does. After every frame it compares the displayed
// object's complete state (private members included), both objects'
// configurations and all four mt19937 positions, the game's outputs (finished,
// score digits, speed, engine_x, events, rumble, sound triggers), both Audio
// objects (timers and rendered samples) and the pixels of Renderer::render's
// racing picture (render_racing / render_racing_score).
//
// Phase 1 ("races", the former sim-racing coverage): one session per race:
// init, a few menu frames (or none: START on the first frame reads the preview's
// constructor state), START, the race to its end (or an early restart). The
// first 12 races compare every pixel of every frame and cover every feature;
// then 3 seeds that hit uniform_int_distribution's retry, all 192 option
// combinations, then random options.
// Phase 2 ("sessions"): long random sessions as core.cpp can produce them:
// menu frames with the preview and option changes (one per frame like the
// menu, or several at once like the Pocket's Core Settings, at any time, also
// in play, pause and result screens), START (also on the first frame), play
// with random steering / gears, pause and resume, pause Restart / Exit, races
// to the end with result frames running the preview, result Restart / Exit.
//
// Test-only access to private state; the class layouts are unchanged. <random>
// is included first so mt19937's position (_M_p) is visible too.
#define private public
#include <random>
#include "racing.h"
#include "audio.h"
#include "demo.h"
#undef private
#include "renderer.h"
#include "Vracing_test_top.h"
#include "verilated.h"
#include <algorithm>
#include <bitset>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <string>
#include <vector>

namespace {
struct Options {
    unsigned mode, speed;
    bool more, wall, zig, bad;
};
unsigned combo_index(const Options& o) {
    return o.mode + 3 * (o.speed + 4 * (o.more + 2 * (o.wall + 2 * (o.zig + 2 * o.bad))));
}
Options combo_options(unsigned c) {
    return {c % 3, (c / 3) % 4, ((c / 12) & 1) != 0, ((c / 24) & 1) != 0, ((c / 48) & 1) != 0, ((c / 96) & 1) != 0};
}
unsigned demo_combo(const Options& o) { return o.mode + 3 * (o.more + 2 * (o.zig + 2 * o.bad)); }

int sext(unsigned value, int bits) { return static_cast<int>(value << (32 - bits)) >> (32 - bits); }

struct Coverage {
    // phase 1 counters (and gameplay counters of both phases)
    unsigned long races = 0, frames = 0, preview_frames = 0, pixel_frames = 0, finished = 0, restarts = 0;
    unsigned long car_crashes = 0, wall_crashes = 0, wall_pushes = 0, wiggles = 0, dirt_frames = 0, passes = 0;
    unsigned long bonuses = 0, both_bonus = 0, shifts_high = 0, shifts_low = 0, gear_cancels = 0, double_crash = 0;
    unsigned long grace_hits = 0, recover_frames = 0, blink_hidden = 0;
    unsigned long dirt_negative = 0, dirt_positive = 0, wiggle_offsets = 0, collided_frames = 0;
    unsigned long mode_races[3] = {0, 0, 0}, retry_races = 0;
    // session counters
    unsigned long sessions = 0, session_frames = 0, menu_frames = 0, play_frames = 0, pause_frames = 0, result_frames = 0;
    unsigned long first_frame_starts = 0, menu_starts = 0, result_restarts = 0, result_exits = 0;
    unsigned long pause_restarts = 0, pause_exits = 0, pauses = 0, mismatched_starts = 0;
    unsigned long demo_new = 0, demo_steps = 0, demo_bad = 0, demo_zig = 0, demo_mode = 0, demo_more = 0;
    unsigned long demo_more_wiggle = 0, demo_more_on = 0, demo_more_off = 0, demo_multi = 0, demo_result_changes = 0;
    unsigned long mode_change[3][3] = {}, zero_car_frames = 0, zero_car_hits = 0, demo_dirt_frames = 0;
    unsigned long option_changes = 0, pocket_changes = 0, swept_frames = 0;
    unsigned long demo_path_clamp = 0, demo_more_paired = 0, demo_narrow_more = 0, demo_narrow_zig = 0;
    unsigned long restart_config_changed = 0, restart_zig[2][2] = {}, restart_bad[2][2] = {};
    std::bitset<192> start_combos, demo_step_combos;
    std::bitset<24> demo_combos;
    unsigned long max_command = 0, max_frame = 0, init_clocks = 0;
    unsigned long max_cmd[5] = {0, 0, 0, 0, 0};
};
Coverage cov;

void tick(Vracing_test_top& hw) {
    hw.clk = 0; hw.eval();
    hw.clk = 1; hw.eval();
}

std::string where;

enum Command { CmdInit, CmdStart, CmdReset, CmdStep, CmdDemo };
const char* command_names[5] = {"init", "game_start", "game_reset", "game_step", "demo_step"};

// The hardware and its own Audio, driven only by its trigger outputs (applied
// at the end of every frame in which a game command ran, after all the frame's
// commands, which checks that demo commands keep them) and read for its inputs
// before each frame.
struct HardwareSide {
    Vracing_test_top& hw;
    ctg::Audio audio;
    unsigned triggers_start = 0, triggers_collision = 0, triggers_bonus = 0;
    unsigned long frame_clocks = 0;
    bool error = false;

    void set_options(const Options& o) {
        hw.mode = o.mode; hw.speed_switch = o.speed; hw.more_cars = o.more; hw.wall_crash = o.wall;
        hw.zigzag = o.zig; hw.bad_road = o.bad;
    }
    void command(Command c, bool flag = false, std::uint32_t game_seed = 0, std::uint32_t demo_seed = 0) {
        if (hw.busy) { std::printf("%s: busy before %s\n", where.c_str(), command_names[c]); error = true; }
        hw.from_preview = flag; hw.demo_new = flag;
        hw.game_seed = game_seed; hw.demo_seed = demo_seed;
        hw.cmd_init = c == CmdInit; hw.cmd_game_start = c == CmdStart; hw.cmd_game_reset = c == CmdReset;
        hw.cmd_game_step = c == CmdStep; hw.cmd_demo_step = c == CmdDemo;
        tick(hw);
        hw.cmd_init = hw.cmd_game_start = hw.cmd_game_reset = hw.cmd_game_step = hw.cmd_demo_step = 0;
        if (c != CmdDemo && (hw.start_racing || hw.collision || hw.bonus || hw.events || hw.rumble0 || hw.rumble1)) {
            std::printf("%s: game outputs not cleared by %s\n", where.c_str(), command_names[c]); error = true;
        }
        unsigned long clocks = 1;
        while (hw.busy && clocks < 1000000) { tick(hw); ++clocks; }
        hw.from_preview = !flag; hw.demo_new = !flag;   // only sampled at the pulse
        hw.game_seed = ~game_seed; hw.demo_seed = ~demo_seed;
        frame_clocks += clocks;
        cov.max_cmd[c] = std::max(cov.max_cmd[c], clocks);
        if (c == CmdInit) cov.init_clocks = std::max(cov.init_clocks, clocks);
        else cov.max_command = std::max(cov.max_command, clocks);
    }
    // core.cpp order after the step: bonus(), collision() (they commute).
    void apply_triggers() {
        triggers_start = hw.start_racing;
        triggers_bonus = hw.bonus;
        triggers_collision = hw.collision;
        if (hw.start_racing) audio.start_racing();
        if (hw.bonus) audio.bonus(hw.bonus_x);
        if (hw.collision) audio.collision(hw.collision_x);
    }
    void flags_from_audio() {
        hw.racing_starting = audio.racing_starting();
        hw.racing_recovering = audio.racing_recovering();
        hw.racing_player_visible = audio.racing_player_visible();
    }
};

bool blink_visible(unsigned remaining) {
    return !remaining || ((ctg::racing_blink_total_samples - remaining) / ctg::racing_blink_segment_samples) % 2 == 0;
}

// core.cpp's session: the objects and the glue, verbatim where it matters.
struct Reference {
    int sens = 100;   // core.cpp's D-pad sensitivity (both players)
    std::unique_ptr<ctg::Racing> racing;
    std::unique_ptr<ctg::Demo> demo;
    ctg::Audio audio;
    Options o{0, 2, false, false, false, false};   // core.cpp globals racing_mode, racing_speed, ...

    void init(std::uint32_t game_seed, std::uint32_t demo_seed) {
        racing = std::make_unique<ctg::Racing>();   // static construction
        demo = std::make_unique<ctg::Demo>();
        audio = ctg::Audio{};
        racing->set_random_seed(game_seed);         // retro_init
        demo->racing.set_random_seed(demo_seed);
        demo->reset();                              // reset_demo()
        racing->reset();                            // retro_load_game
        racing->reset();                            // select_game(15)
    }
    void start_racing_match(bool from_preview = true) {
        const auto layout = from_preview ? demo->racing.state() : racing->state();
        racing->set_two_players(o.mode == 2);
        racing->set_narrow(o.mode == 1);
        racing->set_speed_switch(o.speed);
        racing->set_more_cars(o.more);
        racing->set_wall_crash(o.wall);
        racing->set_zigzag(o.zig);
        racing->set_bad_road(o.bad);
        racing->reset();
        auto centered_layout = layout;
        if (!from_preview && o.zig) {
            centered_layout.path_position = racing->state().path_position;
            centered_layout.path_direction = racing->state().path_direction;
            centered_layout.extra_path_position = racing->state().extra_path_position;
            centered_layout.extra_path_direction = racing->state().extra_path_direction;
        }
        centered_layout.player = racing->state().player;
        centered_layout.player2 = racing->state().player2;
        racing->reset_from_layout(centered_layout);
        audio.start_racing();
    }
    void step_demo() {
        ctg::DemoOptions options{};
        options.racing_mode = o.mode;
        options.racing_more_cars = o.more;
        options.racing_zigzag = o.zig;
        options.racing_bad_road = o.bad;
        demo->step(15, false, true, options);
    }
    // core.cpp's content_id == 15 gameplay branch for one frame; returns the step events.
    unsigned game_step(std::uint8_t b0, std::uint8_t b1, std::uint8_t pressed, bool& rumble0, bool& rumble1) {
        ctg::RacingInput steering{};
        steering.recovering = audio.racing_recovering();
        steering.left = b0 & 4; steering.right = b0 & 8;
        steering.select_high_speed = b0 & 64; steering.select_low_speed = b0 & 32;
        const bool both_gears = steering.select_high_speed && steering.select_low_speed;
        steering.select_high_speed = !both_gears && steering.select_high_speed && (pressed & 64);
        steering.select_low_speed = !both_gears && steering.select_low_speed && (pressed & 32);
        ctg::RacingInput steering2{};
        steering2.left = b1 & 4; steering2.right = b1 & 8;
        steering.digital_sensitivity = steering2.digital_sensitivity = sens;
        auto& r = *racing;
        const unsigned previous_score = r.state().score;
        const unsigned previous_score2 = r.state().score2;
        const unsigned previous_collisions = r.state().collisions;
        const unsigned previous_collisions2 = r.state().collisions2;
        unsigned events = ctg::racing_none;
        if (audio.racing_starting()) { r.step_preview(steering, steering2); ++cov.preview_frames; }
        else events = r.step(steering, steering2);
        if ((previous_score < 50 && r.state().score >= 50) ||
            (r.state().two_players && previous_score2 < 50 && r.state().score2 >= 50)) {
            const bool first = previous_score < 50 && r.state().score >= 50;
            const bool second = r.state().two_players && previous_score2 < 50 && r.state().score2 >= 50;
            const auto& s = r.state();
            const int x1 = s.player.x + s.player.width / 2, x2 = s.player2.x + s.player2.width / 2;
            audio.bonus(first && second ? (x1 + x2) / 2 : first ? x1 : x2);
            ++cov.bonuses;
            if (first && second) ++cov.both_bonus;
        }
        rumble0 = (events & ctg::racing_wiggle_player1) || r.state().collisions != previous_collisions;
        rumble1 = (events & ctg::racing_wiggle_player2) || r.state().collisions2 != previous_collisions2;
        if (events & ctg::racing_collision) {
            const auto& s = r.state();
            const bool first = s.collisions != previous_collisions, second = s.collisions2 != previous_collisions2;
            const int x1 = s.player.x + s.player.width / 2, x2 = s.player2.x + s.player2.width / 2;
            audio.collision(first && second ? (x1 + x2) / 2 : second ? x2 : x1);
            if (first && second) ++cov.double_crash;
        }
        return events;
    }
};

struct Field { const char* name; long long hw, ref; };
bool check(const std::vector<Field>& f) {
    for (const auto& field : f)
        if (field.hw != field.ref) {
            std::printf("%s: %s hw %lld expected %lld\n", where.c_str(), field.name, field.hw, field.ref);
            return false;
        }
    return true;
}
long long mt_position(unsigned hw_index) { return hw_index == 0 ? 624 : hw_index; }

// The displayed object's complete state and private members.
bool same_state(const Vracing_test_top& hw, const ctg::Racing& r, bool demo) {
    const auto& s = r.state_;
    const unsigned cfg = demo ? hw.demo_cfg : hw.game_cfg;
    const unsigned car_x[4] = {hw.car0_x, hw.car1_x, hw.car2_x, hw.car3_x};
    const int car_y[4] = {sext(hw.car0_y, 11), sext(hw.car1_y, 11), sext(hw.car2_y, 11), sext(hw.car3_y, 11)};
    const ctg::RacingTraffic* cars[4] = {&s.traffic[0], &s.traffic[1], &s.traffic2[0], &s.traffic2[1]};
    std::vector<Field> f = {
        {"demo_live", hw.demo_live, demo},
        {"road", 0, (s.road.x != 54) + (s.road.y != 0) + (s.road.width != 212) + (s.road.height != 240)},
        {"player.x", hw.player_x, s.player.x},
        {"player.geometry", 0, (s.player.y != 194) + (s.player.width != 24) + (s.player.height != 30)},
        {"player2.x", hw.player2_x, s.player2.x},
        {"player2.geometry", 0, (s.player2.y != 194) + (s.player2.width != 24) + (s.player2.height != 30)},
        {"frame", hw.frame, std::min<unsigned>(s.frame, 0xffff)},
        {"speed", hw.live_speed, s.speed},
        {"selected_speed", hw.selected_speed, s.selected_speed},
        {"movement_remainder", hw.movement_remainder, s.movement_remainder},
        {"road_scroll", hw.road_scroll, s.road_scroll},
        {"frames_remaining", hw.frames_remaining, s.frames_remaining},
        {"score", hw.score, s.score},
        {"collisions", hw.collisions, s.collisions},
        {"section_collided", hw.section_collided, s.section_collided},
        {"finished", hw.live_finished, s.finished},
        {"narrow", hw.st_narrow, s.narrow},
        {"two_players", hw.st_two_players, s.two_players},
        {"wall_crash", hw.st_wall_crash, s.wall_crash},
        {"zigzag", hw.st_zigzag, s.zigzag},
        {"bad_road", hw.st_bad_road, s.bad_road},
        {"more_cars", hw.st_more_cars, s.more_cars},
        {"road_position", sext(hw.road_position, 24), s.road_position},
        {"road_seed", hw.road_seed, s.road_seed},
        {"path_position", hw.path_position, s.path_position},
        {"path_direction", hw.path_direction ? -1 : 1, s.path_direction},
        {"extra_path_position", hw.extra_path_position, s.extra_path_position},
        {"extra_path_direction", hw.extra_path_direction ? -1 : 1, s.extra_path_direction},
        {"score2", hw.score2, s.score2},
        {"collisions2", hw.collisions2, s.collisions2},
        {"section_collided2", hw.section_collided2, s.section_collided2},
        {"blink_samples", hw.blink_samples, s.blink_samples},
        {"blink_samples2", hw.blink_samples2, s.blink_samples2},
        // private members
        {"endless_", 0, r.endless_},
        {"car_collision_", 1, r.car_collision_},
        {"two_players_", cfg & 1, r.two_players_},
        {"narrow_", (cfg >> 1) & 1, r.narrow_},
        {"more_cars_", (cfg >> 2) & 1, r.more_cars_},
        {"zigzag_", (cfg >> 3) & 1, r.zigzag_},
        {"bad_road_", (cfg >> 4) & 1, r.bad_road_},
        {"state_.wall_crash", (cfg >> 5) & 1, s.wall_crash},
        {"high_gear_speed_", demo ? 233 : hw.high_gear_speed, r.high_gear_speed_},
        {"random_._M_p", mt_position(demo ? hw.mt_demo : hw.mt_game), r.random_._M_p},
        {"road_random_._M_p", mt_position(demo ? hw.mt_demo_road : hw.mt_game_road), r.road_random_._M_p},
        {"wiggle_offset_", -static_cast<int>(hw.wiggle_offset), r.wiggle_offset_},
        {"wiggle_offset2_", -static_cast<int>(hw.wiggle_offset2), r.wiggle_offset2_},
        {"wiggle_frame_", hw.wiggle_frame, r.wiggle_frame_},
        {"wiggle_frame2_", hw.wiggle_frame2, r.wiggle_frame2_},
        {"steering remainders", 0, r.steering_remainder_ | r.steering_remainder2_},
        // the module keeps the game's digital remainders; the preview's stay 0 (no input)
        {"digital_remainder_", demo ? 0 : static_cast<std::int8_t>(hw.digital_rem1), r.digital_remainder_},
        {"digital_remainder2_", demo ? 0 : static_cast<std::int8_t>(hw.digital_rem2), r.digital_remainder2_},
    };
    static const char* names[4][5] = {
        {"traffic[0].x", "traffic[0].y", "traffic[0].w", "traffic[0].h", "traffic[0].collided"},
        {"traffic[1].x", "traffic[1].y", "traffic[1].w", "traffic[1].h", "traffic[1].collided"},
        {"traffic2[0].x", "traffic2[0].y", "traffic2[0].w", "traffic2[0].h", "traffic2[0].collided"},
        {"traffic2[1].x", "traffic2[1].y", "traffic2[1].w", "traffic2[1].h", "traffic2[1].collided"}};
    for (int i = 0; i < 4; ++i) {
        const bool zero = (hw.car_zero >> i) & 1;
        f.push_back({names[i][0], car_x[i], cars[i]->rect.x});
        f.push_back({names[i][1], car_y[i], cars[i]->rect.y});
        f.push_back({names[i][2], zero ? 0 : 24, cars[i]->rect.width});
        f.push_back({names[i][3], zero ? 0 : 30, cars[i]->rect.height});
        f.push_back({names[i][4], (hw.collided >> i) & 1, cars[i]->collided});
    }
    // racing_dirt_at for every row
    for (int y = 0; y < 240; ++y) {
        const bool hw_dirt = static_cast<unsigned>(y) < hw.dirt_split ? hw.dirt_top : hw.dirt_bottom;
        if (hw_dirt != ctg::racing_dirt_at(s, y)) {
            f.push_back({"dirt row", y, -1});
            break;
        }
    }
    return check(f);
}

// Both objects' configuration and engines, and the game's latched outputs.
bool same_objects(const Vracing_test_top& hw, const ctg::Racing& game, const ctg::Racing& preview) {
    const auto& g = game.state_;
    return check({
        {"game two_players_", hw.game_cfg & 1, game.two_players_},
        {"game narrow_", (hw.game_cfg >> 1) & 1, game.narrow_},
        {"game more_cars_", (hw.game_cfg >> 2) & 1, game.more_cars_},
        {"game zigzag_", (hw.game_cfg >> 3) & 1, game.zigzag_},
        {"game bad_road_", (hw.game_cfg >> 4) & 1, game.bad_road_},
        {"game wall_crash", (hw.game_cfg >> 5) & 1, g.wall_crash},
        {"game high_gear_speed_", hw.high_gear_speed, game.high_gear_speed_},
        {"game random_._M_p", mt_position(hw.mt_game), game.random_._M_p},
        {"game road_random_._M_p", mt_position(hw.mt_game_road), game.road_random_._M_p},
        {"demo two_players_", hw.demo_cfg & 1, preview.two_players_},
        {"demo narrow_", (hw.demo_cfg >> 1) & 1, preview.narrow_},
        {"demo more_cars_", (hw.demo_cfg >> 2) & 1, preview.more_cars_},
        {"demo zigzag_", (hw.demo_cfg >> 3) & 1, preview.zigzag_},
        {"demo bad_road_", (hw.demo_cfg >> 4) & 1, preview.bad_road_},
        {"demo wall_crash", (hw.demo_cfg >> 5) & 1, preview.state_.wall_crash},
        {"demo high_gear_speed_", 233, preview.high_gear_speed_},
        {"demo random_._M_p", mt_position(hw.mt_demo), preview.random_._M_p},
        {"demo road_random_._M_p", mt_position(hw.mt_demo_road), preview.road_random_._M_p},
        {"game endless_ / car_collision_", 1, !game.endless_ && game.car_collision_ && !preview.endless_ && preview.car_collision_},
        // the game's outputs, valid in every frame
        {"game finished", hw.finished, g.finished},
        {"game score digits", hw.score_tens * 10 + hw.score_ones, g.score % 100},
        {"game score2 digits", hw.score2_tens * 10 + hw.score2_ones, g.score2 % 100},
        {"game two_players (score)", hw.score_two_players, g.two_players},
        {"game speed", hw.speed, g.speed},
        {"game engine_x", hw.engine_x, g.two_players ? 160 : g.player.x + g.player.width / 2},
    });
}

bool same_audio(const ctg::Audio& a, const ctg::Audio& b, const ctg::Audio::Samples& sa, const ctg::Audio::Samples& sb) {
    if (!check({
        {"audio crash_sample", a.crash_sample_, b.crash_sample_},
        {"audio crash_phase", a.crash_phase_, b.crash_phase_},
        {"audio crash_x", a.crash_x_, b.crash_x_},
        {"audio bonus_sample", a.bonus_sample_, b.bonus_sample_},
        {"audio bonus_phase", a.bonus_phase_, b.bonus_phase_},
        {"audio bonus_x", a.bonus_x_, b.bonus_x_},
        {"audio start_sample", a.start_sample_, b.start_sample_},
        {"audio start_phase", a.start_phase_, b.start_phase_},
        {"audio engine_phase", a.engine_phase_, b.engine_phase_}}))
        return false;
    for (unsigned i = 0; i < sa.size(); ++i)
        if (sa[i] != sb[i]) {
            std::printf("%s: audio sample %u hw %d expected %d\n", where.c_str(), i, sa[i], sb[i]);
            return false;
        }
    return true;
}

unsigned compare_pixels(Vracing_test_top& hw, const ctg::Renderer& reference) {
    unsigned mismatches = 0;
    for (unsigned y = 0; y < 240; ++y) {
        hw.y = y;
        for (unsigned x = 0; x < 320; ++x) {
            hw.x = x;
            hw.eval();
            const unsigned expected = reference.pixels[y * 320 + x] & 0xffffff;
            if (hw.rgb != expected) {
                if (mismatches < 5)
                    std::printf("%s: pixel %u,%u hw %06x expected %06x\n", where.c_str(), x, y, hw.rgb, expected);
                ++mismatches;
            }
        }
    }
    ++cov.pixel_frames;
    return mismatches;
}

// ---------------------------------------------------------------- drivers
std::mt19937 rng(112);
int pick(int lo, int hi) { return std::uniform_int_distribution<int>(lo, hi)(rng); }
bool chance(int per_mille) { return pick(0, 999) < per_mille; }

enum Style { Random, Chase, Avoid, Wall, Still, StyleCount };

struct Driver {
    Style style = Random;
    bool clean = false;          // keeps to Avoid: long collision-free runs, bonuses
    int lo = 58, hi = 238;       // lane range clear of the walls
    int bias = 0;                // resting position offset from the lane centre
    int hold = 0, held = 0, wall_side = 1;
    // Steering direction (-1, 0, +1) for a player whose car is at px, with the
    // given lane cars.
    int steer(int px, const ctg::RacingTraffic* cars, int count) {
        if (!clean && chance(4)) { style = static_cast<Style>(pick(0, StyleCount - 1)); wall_side = pick(0, 1) ? 1 : -1; }
        switch (style) {
        case Random:
            if (hold <= 0) { hold = pick(1, 40); held = pick(-1, 1); }
            --hold;
            return held;
        case Chase: {
            int best = -1, best_y = -1000;
            for (int i = 0; i < count; ++i)
                if (cars[i].rect.y < 224 && cars[i].rect.y > best_y && !cars[i].collided) { best = i; best_y = cars[i].rect.y; }
            if (best < 0 || chance(80)) return pick(-1, 1);
            const int d = cars[best].rect.x - px;
            return (d > 3) - (d < -3);
        }
        case Avoid: {
            // Dodge the nearest threatening car to whichever side is reachable.
            int threat = -1;
            for (int i = 0; i < count; ++i) {
                const auto& c = cars[i].rect;
                if (c.height && c.y > 20 && c.y < 226 && std::abs(c.x - px) < 30 && (threat < 0 || c.y > cars[threat].rect.y)) threat = i;
            }
            int target = (lo + hi) / 2 + bias;
            if (threat >= 0) {
                const int cx = cars[threat].rect.x;
                const int left = cx - 22, right = cx + 22;
                const bool left_ok = left >= lo, right_ok = right <= hi;
                target = left_ok && (!right_ok || std::abs(left - px) <= std::abs(right - px)) ? left : right_ok ? right : px;
            } else if (!clean && chance(20)) return pick(-1, 1);
            const int d = target - px;
            return (d > 2) - (d < -2);
        }
        case Wall:
            return chance(900) ? wall_side : -wall_side;
        default:
            return 0;
        }
    }
};

std::uint8_t buttons_for(int direction, bool extra_noise) {
    std::uint8_t b = 0;
    if (direction < 0) b |= 4;
    if (direction > 0) b |= 8;
    if (extra_noise && chance(5)) b |= 4 | 8;               // both directions cancel
    if (extra_noise && chance(20)) b |= 1u << pick(0, 1);   // up/down ignored
    if (extra_noise && chance(20)) b |= 16;                 // fire ignored
    return b;
}

// Steering and gears for one race (play frames).
struct Play {
    Driver d0, d1;
    bool clean = false;
    int gear_style = 0;          // 0 random, 1 hold high early, 2 shifty, 3 none
    bool high_held = false, low_held = false;
    unsigned frame = 0;

    void begin(unsigned style_seed, bool clean_race, const Options& o) {
        d0 = Driver{}; d1 = Driver{};
        d0.style = static_cast<Style>(style_seed % StyleCount);
        d1.style = static_cast<Style>((style_seed / 5) % StyleCount);
        clean = clean_race;
        if (clean) {
            d0.clean = d1.clean = true;
            d0.style = d1.style = Avoid;
            // Dirt wiggle moves a car up to 8 pixels left: keep clear of the left wall.
            const int margin = o.bad ? 10 : 0;
            if (o.mode == 0) { d0.lo = 58 + margin; d0.hi = 238; } else { d0.lo = 58 + margin; d0.hi = 134; }
            d1.lo = 162 + margin; d1.hi = 238;
            d1.bias = 12;   // the two players do not mirror each other
        }
        gear_style = clean ? 1 : pick(0, 3);
        high_held = low_held = false;
        frame = 0;
    }
    void buttons(const ctg::RacingState& s, std::uint8_t& b0, std::uint8_t& b1) {
        ++frame;
        const int dir0 = d0.steer(s.player.x, s.traffic.data(), s.more_cars ? 2 : 1);
        const int dir1 = d1.steer(s.player2.x, s.traffic2.data(), s.more_cars ? 2 : 1);
        b0 = buttons_for(dir0, !clean);
        b1 = buttons_for(dir1, !clean);
        switch (gear_style) {
        case 0:
            if (chance(30)) high_held = !high_held;
            if (chance(15)) low_held = !low_held;
            break;
        case 1:
            high_held = frame > 250 && frame % 900 > 3; low_held = frame % 900 == 600 || frame % 1300 < 2;
            break;
        case 2:
            if (chance(80)) high_held = !high_held;
            if (chance(80)) low_held = !low_held;
            break;
        default:
            high_held = low_held = false;
        }
        if (high_held) b0 |= 64;
        if (low_held) b0 |= 32;
        if (chance(30)) b1 |= static_cast<std::uint8_t>(pick(0, 3) << 5);   // P2 gears are ignored
    }
};

enum Action { None, Start, Pause, Resume, Restart, Exit };

// One session: core.cpp's retro_run for a direct-launched, locked Racing 112,
// as far as Racing, the preview and the audio coupling are concerned.
struct Session {
    Vracing_test_top& hw;
    HardwareSide side{hw};
    Reference ref;
    bool detail = false, paused = false;
    std::uint8_t previous0 = 0;
    unsigned long frame_no = 0;
    std::string label;
    unsigned pixel_every = 16;

    explicit Session(Vracing_test_top& h) : hw(h) {}

    bool result() const { return detail && ref.racing->state().finished; }
    bool in_menu() const { return !detail; }
    bool playing() const { return detail && !paused && !result(); }

    bool init(std::uint32_t game_seed, std::uint32_t demo_seed, const Options& o) {
        ref.o = o;
        ref.init(game_seed, demo_seed);
        side.audio = ctg::Audio{};
        side.set_options(o);
        side.error = false;
        hw.reset = 1; tick(hw); hw.reset = 0;
        where = label + " init";
        side.command(CmdInit, false, game_seed, demo_seed);
        detail = paused = false;
        previous0 = 0;
        frame_no = 0;
        ++cov.sessions;
        ref.sens = chance(350) ? 100 : 25 + 5 * pick(0, 75);   // D-pad sensitivity of this session
        // the preview's constructor state is displayed
        return !side.error && same_state(hw, ref.demo->racing, true) && same_objects(hw, *ref.racing, ref.demo->racing);
    }

    // One frame; returns false on a mismatch.
    bool frame(Action action, const Options& o, std::uint8_t b0, std::uint8_t b1, bool pixels) {
        ++frame_no;
        ++cov.session_frames;
        char buffer[200];
        std::snprintf(buffer, sizeof buffer, "%s frame %lu (mode %u speed %u more %d wall %d zigzag %d bad %d)",
                      label.c_str(), frame_no, o.mode, o.speed, o.more, o.wall, o.zig, o.bad);
        where = buffer;
        // Options (menu or Core Settings), sampled by the commands of this frame.
        const unsigned before = combo_index(ref.o);
        if (combo_index(o) != before) ++cov.option_changes;
        ref.o = o;
        side.set_options(o);
        const std::uint8_t pressed0 = b0 & ~previous0;
        previous0 = b0;                                     // updated every frame
        if (chance(1)) ref.sens = chance(300) ? 100 : 25 + 5 * pick(0, 75);   // the slider moved
        if (ref.sens > 100) ++cov.swept_frames;
        hw.buttons0 = b0; hw.buttons1 = b1; hw.pressed0 = pressed0; hw.sensitivity = static_cast<unsigned>(ref.sens);
        side.flags_from_audio();
        hw.eval();                                          // combinational outputs follow the inputs
        side.frame_clocks = 0;
        side.error = false;

        auto& racing = *ref.racing;
        auto& demo = *ref.demo;
        const auto demo_before = demo.racing;               // for coverage of the change handling
        const bool demo_before_valid = demo.current_id() == 15;
        bool game_op = false, stepped = false, started = false;
        unsigned events = 0;
        bool rumble0 = false, rumble1 = false;
        const bool starting = ref.audio.racing_starting();
        const unsigned selected_before = racing.state().selected_speed;
        const unsigned score_sum = racing.state().score + racing.state().score2;
        const int x_before = racing.state().player.x;
        const unsigned collisions_before = racing.state().collisions + racing.state().collisions2;
        const bool grace_before = racing.state().frames_remaining > ctg::Racing::duration_frames - ctg::Racing::frames_per_second;
        const unsigned start_mismatch = demo.racing.two_players_ != (o.mode == 2) || demo.racing.narrow_ != (o.mode == 1) ||
                                        demo.racing.more_cars_ != o.more || demo.racing.zigzag_ != o.zig || demo.racing.bad_road_ != o.bad;

        // top of retro_run: !preview_menu && !(content_id == 15 && result()) -> demo.reset()
        if (detail && !result()) demo.reset();
        if (result()) {
            ++cov.result_frames;
            if (action == Restart) {
                ref.start_racing_match(true); side.command(CmdStart, true); game_op = started = true; ++cov.result_restarts;
            } else if (action == Exit) {
                racing.reset(); detail = false; side.command(CmdReset); game_op = true; ++cov.result_exits;
            }
        } else if (paused) {
            ++cov.pause_frames;
            if (action == Resume) paused = false;
            else if (action == Restart) {
                const auto& g = racing;
                if (g.two_players_ != (o.mode == 2) || g.narrow_ != (o.mode == 1) || g.more_cars_ != o.more ||
                    g.zigzag_ != o.zig || g.bad_road_ != o.bad || g.state_.wall_crash != o.wall ||
                    g.high_gear_speed_ != (o.speed == 0 ? 136u : o.speed == 1 ? 166u : 233u)) ++cov.restart_config_changed;
                ++cov.restart_zig[g.zigzag_][o.zig];
                ++cov.restart_bad[g.bad_road_][o.bad];
                paused = false; ref.start_racing_match(false); side.command(CmdStart, false); game_op = started = true; ++cov.pause_restarts;
            } else if (action == Exit) {
                paused = false; detail = false; racing.reset(); side.command(CmdReset); game_op = true; ++cov.pause_exits;
            }
        } else if (detail) {
            if (action == Pause) { paused = true; ++cov.pauses; }
            else {
                ++cov.play_frames;
                ++cov.frames;
                events = ref.game_step(b0, b1, pressed0, rumble0, rumble1);
                side.command(CmdStep);
                game_op = stepped = true;
                const unsigned pressed = pressed0;
                if ((b0 & 96) == 96 && (pressed & 96)) ++cov.gear_cancels;
            }
        } else {
            ++cov.menu_frames;
            if (action == Start) {
                detail = true; ref.start_racing_match(true); side.command(CmdStart, true); game_op = started = true;
                if (frame_no == 1) ++cov.first_frame_starts; else ++cov.menu_starts;
            }
        }
        if (started) {
            cov.start_combos.set(combo_index(o));
            if (start_mismatch && action != Restart) ++cov.mismatched_starts;              // menu START
            if (start_mismatch && action == Restart && demo_before_valid) ++cov.mismatched_starts;   // result Restart
        }
        const bool preview = !detail;
        const bool res = result();
        bool demo_stepped = false, fresh = false;
        if (preview || res) {
            fresh = demo.current_id() != 15;
            ref.step_demo();
            side.command(CmdDemo, fresh);
            demo_stepped = true;
            ++cov.demo_steps;
            cov.demo_step_combos.set(combo_index(o));
            cov.demo_combos.set(demo_combo(o));
            if (fresh) ++cov.demo_new;
            else if (demo_before_valid) {
                const auto& p = demo_before;
                const bool chg_bad = p.bad_road_ != o.bad, chg_zig = p.zigzag_ != o.zig;
                const unsigned old_mode = p.two_players_ ? 2 : p.narrow_ ? 1 : 0;
                const bool chg_mode = old_mode != o.mode, chg_more = p.more_cars_ != o.more;
                cov.demo_bad += chg_bad; cov.demo_zig += chg_zig; cov.demo_mode += chg_mode; cov.demo_more += chg_more;
                if (chg_mode) ++cov.mode_change[old_mode][o.mode];
                if (chg_more && (p.wiggle_offset_ || p.wiggle_offset2_)) ++cov.demo_more_wiggle;
                // more cars on with zigzag from a spacious single path: the layout path is clamped
                if (chg_more && o.more && o.zig && p.zigzag_ && o.mode == 0 && !p.two_players_ && !p.narrow_ &&
                    (p.state_.path_position > 4800 || p.state_.extra_path_position > 4800)) ++cov.demo_path_clamp;
                if (chg_more && o.more && o.mode != 0) ++cov.demo_more_paired;   // traffic[1] half a period above
                // set_narrow's arrange_extra_traffic / randomize_paths on the preview
                if (chg_mode && o.mode != 2 && (old_mode == 1) != (o.mode == 1)) {
                    if (o.more && !chg_more) ++cov.demo_narrow_more;
                    if (o.zig && !chg_zig) ++cov.demo_narrow_zig;
                }
                if (chg_more) ++(o.more ? cov.demo_more_on : cov.demo_more_off);
                if (chg_bad + chg_zig + chg_mode + chg_more > 1) ++cov.demo_multi;
                if (res && (chg_bad || chg_zig || chg_mode || chg_more)) ++cov.demo_result_changes;
            }
            if (ctg::racing_dirt_at(demo.racing.state(), 209)) ++cov.demo_dirt_frames;
        }
        if (game_op) side.apply_triggers();
        if (side.error) return false;
        if (side.frame_clocks > 100000) {
            std::printf("%s: the frame's commands took %lu clocks\n", where.c_str(), side.frame_clocks);
            return false;
        }
        cov.max_frame = std::max(cov.max_frame, side.frame_clocks);

        // ---- compare
        const bool show_demo = preview || res;
        const ctg::Racing& shown = show_demo ? demo.racing : racing;
        if (!same_state(hw, shown, show_demo) || !same_objects(hw, racing, demo.racing)) return false;
        if (!check({{"show_score", hw.show_score, detail}})) return false;
        if (stepped) {
            if (!check({{"events", hw.events, events}, {"rumble0", hw.rumble0, rumble0}, {"rumble1", hw.rumble1, rumble1}}))
                return false;
        }
        if (game_op && (side.triggers_collision != (stepped && (events & ctg::racing_collision) ? 1u : 0u) ||
                        side.triggers_start != (started ? 1u : 0u))) {
            std::printf("%s: collision %u start %u triggers\n", where.c_str(), side.triggers_collision, side.triggers_start);
            return false;
        }
        const bool visible = ref.audio.racing_player_visible();
        {
            const auto& s = racing.state_;
            const bool p1 = show_demo || (s.two_players ? blink_visible(s.blink_samples) : visible);
            const bool p2 = show_demo || blink_visible(s.blink_samples2);
            if (!check({{"player_visible", hw.player_visible, p1}, {"player2_visible", hw.player2_visible, p2}})) {
                std::printf("  action %d detail %d paused %d 2p %d blink %u/%u visible %d inputs: visible %d start %d collision %d\n",
                            action, detail, paused, s.two_players, s.blink_samples, s.blink_samples2, visible,
                            hw.racing_player_visible, hw.start_racing, hw.collision);
                return false;
            }
        }
        const bool interesting = started || (game_op && !stepped) || fresh || frame_no < 3 ||
                                 (stepped && ((events & (ctg::racing_collision | ctg::racing_finished)) || side.triggers_bonus ||
                                              (starting && !ref.audio.racing_starting()))) ||
                                 combo_index(o) != before;
        if (pixels || interesting || frame_no % pixel_every == 0) {
            static ctg::Renderer reference;
            // core.cpp: render_racing(game, true, visible) while playing, else
            // Renderer::render: the preview (or the paused game) and, on the
            // result screen, the game's score.
            if (detail && !paused && !res) reference.render_racing(racing, true, visible);
            else {
                reference.render_racing(show_demo ? demo.racing : racing, !show_demo, visible);
                if (res) reference.render_racing_score(racing.state());
            }
            if (compare_pixels(hw, reference)) return false;
        }
        {   // the frame's audio render
            const auto& s = racing.state_;
            const auto ref_samples = ref.audio.render(preview, res, paused, 15, s.speed, true,
                                                      s.two_players ? 160 : s.player.x + s.player.width / 2);
            const auto hw_samples = side.audio.render(preview, detail && hw.finished, paused, 15, hw.speed, true,
                                                      static_cast<int>(hw.engine_x));
            if (!same_audio(side.audio, ref.audio, hw_samples, ref_samples)) return false;
        }

        // ---- gameplay coverage
        const auto& s = racing.state_;
        if (stepped) {
            if (s.selected_speed != selected_before) ++(s.selected_speed == ctg::Racing::low_speed ? cov.shifts_low : cov.shifts_high);
            if (events & ctg::racing_collision) {
                if (s.collisions + s.collisions2 != collisions_before) {
                    bool car = false;
                    for (const auto* list : {&s.traffic, &s.traffic2}) for (const auto& c : *list) car |= c.collided;
                    if (car) ++cov.car_crashes; else ++cov.wall_crashes;
                }
            }
            if (s.wall_crash && !starting && std::abs(s.player.x - x_before) == 1) ++cov.wall_pushes;
            if (events & (ctg::racing_wiggle_player1 | ctg::racing_wiggle_player2)) ++cov.wiggles;
            if (ctg::racing_dirt_at(s, s.player.y + s.player.height / 2)) ++cov.dirt_frames;
            if (s.bad_road && s.road_position < -300) ++cov.dirt_positive;
            if (s.bad_road && s.road_position > 20000) ++cov.dirt_negative;
            if (racing.wiggle_offset_ || racing.wiggle_offset2_) ++cov.wiggle_offsets;
            if (events & ctg::racing_pass) cov.passes += s.score + s.score2 - score_sum;
            if (grace_before && !starting && (events & ctg::racing_collision)) ++cov.grace_hits;
            if (ref.audio.racing_recovering()) ++cov.recover_frames;
            if (!visible || !hw.player2_visible) ++cov.blink_hidden;
            for (const auto* list : {&s.traffic, &s.traffic2}) for (const auto& c : *list) if (c.collided) { ++cov.collided_frames; break; }
            if (events & ctg::racing_finished) ++cov.finished;
            const unsigned count = s.more_cars ? 2 : 1;
            bool zero = false;
            for (unsigned i = 0; i < count; ++i) {
                zero |= s.traffic[i].rect.width == 0;
                if (s.two_players) zero |= s.traffic2[i].rect.width == 0;
            }
            if (zero) {
                ++cov.zero_car_frames;
                for (const auto* list : {&s.traffic, &s.traffic2})
                    for (const auto& c : *list) if (c.collided && c.rect.width == 0) ++cov.zero_car_hits;
            }
        }
        (void)demo_stepped;
        return true;
    }
};

Options random_options() {
    return {static_cast<unsigned>(pick(0, 2)), static_cast<unsigned>(pick(0, 3)), chance(500), chance(500), chance(500), chance(500)};
}

// One option changed the way the launch menu does (left/right on a row).
Options menu_change(Options o) {
    switch (pick(0, 5)) {
    case 0: o.mode = (o.mode + (pick(0, 1) ? 1 : 2)) % 3; break;
    case 1: o.speed = (o.speed + (pick(0, 1) ? 1 : 2)) % 3; break;
    case 2: o.bad = !o.bad; break;
    case 3: o.wall = !o.wall; break;
    case 4: o.more = !o.more; break;
    default: o.zig = !o.zig; break;
    }
    return o;
}
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vracing_test_top hw;
    Session session(hw);

    // Arguments: races (default 250), pixel sampling period after the
    // full-pixel races (default 32), sessions (default 40).
    unsigned races = 250, sample = 32, sessions = 40;
    if (argc > 1 && argv[1][0] != '+') races = static_cast<unsigned>(std::atoi(argv[1]));
    if (argc > 2 && argv[2][0] != '+') sample = std::max(1, std::atoi(argv[2]));
    if (argc > 3 && argv[3][0] != '+') sessions = static_cast<unsigned>(std::atoi(argv[3]));
    unsigned failures = 0;

    // ------------------------------------------------------------ phase 1: races
    const Options full_pixel[] = {
        {0, 2, false, false, false, false}, {1, 1, true, false, true, true}, {2, 2, true, true, true, true},
        {0, 2, true, true, false, true}, {2, 0, false, true, false, true}, {1, 2, false, true, true, false},
        {0, 1, true, false, true, true}, {2, 3, true, false, true, false}, {0, 0, false, true, true, true},
        {1, 2, true, true, false, true}, {2, 1, false, false, true, true}, {1, 0, false, false, false, false}};
    constexpr unsigned full_races = sizeof full_pixel / sizeof full_pixel[0];
    // Game seeds whose mt19937 stream makes uniform_int_distribution retry a
    // draw in this start sequence (found by tools/gen_racing_reject_seeds.cpp;
    // random seeds hit it with probability ~1e-8 per draw).
    struct Special { Options options; std::uint32_t seed; unsigned range; std::vector<unsigned> positions; };
    std::vector<unsigned> early;
    for (unsigned i = 0; i < 24; ++i) early.push_back(i);
    const Special retry_seeds[] = {
        {{0, 2, false, false, false, false}, 0x0041fef7u, 181, early},
        {{0, 2, false, false, true, false}, 0x0290af19u, 189, {3, 5, 7}},
        {{1, 2, false, false, true, false}, 0x01f8f9efu, 81, {3, 5, 7}}};
    constexpr unsigned special_races = sizeof retry_seeds / sizeof retry_seeds[0];
    const unsigned first_combo = full_races + special_races;
    std::vector<unsigned> combos(192);
    for (unsigned i = 0; i < combos.size(); ++i) combos[i] = i;
    std::shuffle(combos.begin(), combos.end(), std::mt19937(7));
    for (unsigned race = 0; race < races && failures == 0; ++race) {
        Options o;
        std::uint32_t seed = race == 0 ? 0u : race == 1 ? 0xffffffffu : static_cast<std::uint32_t>(rng());
        const std::uint32_t demo_seed = race == 0 ? 0xffffffffu : race == 1 ? 0u : static_cast<std::uint32_t>(rng());
        if (race < full_races) o = full_pixel[race];
        else if (race < first_combo) {
            const auto& special = retry_seeds[race - full_races];
            o = special.options;
            seed = special.seed;
            std::mt19937 stream(seed);
            std::uint32_t raw[24];
            for (auto& r : raw) r = stream();
            for (unsigned position : special.positions)
                if (static_cast<std::uint32_t>(static_cast<std::uint64_t>(raw[position]) * special.range) <
                    static_cast<std::uint32_t>((1ull << 32) % special.range)) {
                    std::printf("retry seed %08x: draw %u (range %u) is rejected\n", seed, position, special.range);
                    ++cov.retry_races;
                    break;
                }
        } else if (race < first_combo + 192) o = combo_options(combos[race - first_combo]);
        else o = random_options();
        session.pixel_every = race < full_races ? 1 : sample;
        const bool restart_early = race >= first_combo && chance(100);
        const unsigned restart_at = restart_early ? static_cast<unsigned>(pick(1, 4000)) : ~0u;
        // Menu frames before START (none: START on the first frame, with the
        // preview's constructor state as the layout).
        const unsigned menu = race % 3 == 0 ? 0 : static_cast<unsigned>(pick(1, 120));
        char label[160];
        std::snprintf(label, sizeof label, "race %u (seed %08x demo %08x)", race, seed, demo_seed);
        session.label = label;
        if (!session.init(seed, demo_seed, o)) { ++failures; break; }
        ++cov.races;
        ++cov.mode_races[o.mode];
        bool ok = true;
        for (unsigned f = 0; f < menu && ok; ++f)
            ok = session.frame(None, o, chance(300) ? static_cast<std::uint8_t>(pick(0, 255) & 0x7f) : 0, 0, race < full_races);
        const std::uint8_t start_buttons = chance(300) ? static_cast<std::uint8_t>(pick(0, 255) & 0x7f) : 0;
        if (ok) ok = session.frame(Start, o, start_buttons, 0, true);
        Play play;
        const bool clean_race = race == 0 || race == 2 || race == 3 || (race >= full_races && chance(250));
        play.begin(race, clean_race, o);
        unsigned after_finish = 0;
        for (unsigned frame = 1; ok; ++frame) {
            if (frame == restart_at) { ++cov.restarts; break; }
            std::uint8_t b0, b1;
            play.buttons(session.ref.racing->state(), b0, b1);
            ok = session.frame(None, o, b0, b1, race < full_races);
            if (session.result() && ++after_finish > 8) break;
        }
        if (!ok) { ++failures; break; }
        if (getenv("RACING_DEBUG")) {
            const auto& s = session.ref.racing->state();
            std::printf("race %u mode %u clean %d score %u/%u collisions %u/%u\n", race, o.mode, clean_race,
                        s.score, s.score2, s.collisions, s.collisions2);
        }
    }

    // ------------------------------------------------------------ phase 2: sessions
    for (unsigned n = 0; n < sessions && failures == 0; ++n) {
        const std::uint32_t seed = static_cast<std::uint32_t>(rng()), demo_seed = static_cast<std::uint32_t>(rng());
        Options o = n == 0 ? Options{0, 2, false, false, false, false} : random_options();
        char label[160];
        std::snprintf(label, sizeof label, "session %u (seed %08x demo %08x)", n, seed, demo_seed);
        session.label = label;
        session.pixel_every = n < 2 ? 1 : 16;
        if (!session.init(seed, demo_seed, o)) { ++failures; break; }
        // Per-session behaviour (per mille per frame).
        const int menu_change_rate = pick(5, 60), start_rate = pick(2, 12), pocket_rate = pick(0, 6);
        const int pause_rate = pick(0, 1), quit_rate = pick(1, 8);
        const bool sweep = n % 4 == 1;   // menu sweeps every option combination, several options per frame
        unsigned sweep_index = static_cast<unsigned>(pick(0, 191));
        const unsigned target_frames = n < 2 ? 9000 : static_cast<unsigned>(pick(8000, 24000));
        Play play;
        unsigned races_in_session = 0;
        bool ok = true;
        for (unsigned f = 0; f < target_frames && ok; ++f) {
            Action action = None;
            std::uint8_t b0 = chance(100) ? static_cast<std::uint8_t>(pick(0, 255) & 0x7f) : 0, b1 = 0;
            if (chance(pocket_rate)) { o = random_options(); ++cov.pocket_changes; }   // Core Settings, any time
            if (session.in_menu()) {
                if (f == 0 && chance(250)) action = Start;
                else if (sweep && chance(300)) o = combo_options(combos[sweep_index++ % 192]);
                else if (chance(menu_change_rate)) o = menu_change(o);
                else if (chance(start_rate)) action = Start;
                // Core Settings changed in the frame of START: the layout is the
                // preview stepped with the previous options.
                if (action == Start && chance(150)) { o = random_options(); ++cov.pocket_changes; }
            } else if (session.result()) {
                if (chance(quit_rate * 2)) {
                    action = pick(0, 1) ? Restart : Exit;
                    if (action == Restart && chance(150)) { o = random_options(); ++cov.pocket_changes; }
                } else if (chance(menu_change_rate / 4)) o = menu_change(o);   // Core Settings during the result
            } else if (session.paused) {
                if (chance(40)) action = pick(0, 1) ? Resume : static_cast<Action>(pick(Restart, Exit));
                else if (chance(20)) { o = menu_change(o); ++cov.pocket_changes; }   // Core Settings in the pause
            } else {
                play.buttons(session.ref.racing->state(), b0, b1);
                if (chance(pause_rate)) action = Pause;
            }
            if (action == Start || action == Restart) {
                play.begin(static_cast<unsigned>(pick(0, 1000)), chance(200), o);
                ++races_in_session;
            }
            ok = session.frame(action, o, b0, b1, false);
        }
        if (!ok) { ++failures; break; }
        if (getenv("RACING_DEBUG")) std::printf("session %u: %u races\n", n, races_in_session);
    }

    std::printf("%lu races (%lu spacious, %lu narrow, %lu two-player), %lu play frames (%lu countdown), %lu frames pixel-compared, %u failed\n",
                cov.races, cov.mode_races[0], cov.mode_races[1], cov.mode_races[2], cov.frames, cov.preview_frames,
                cov.pixel_frames, failures);
    std::printf("coverage: %lu finished, %lu early restarts, %lu car crashes, %lu wall crashes, %lu wall push frames, %lu double crashes,\n"
                "          %lu wiggle events, %lu wiggle-offset frames, %lu dirt frames, %lu bad-road frames at road_position < -300 / %lu at > 20000,\n"
                "          %lu sections scored, %lu bonuses (%lu both players), %lu shifts high, %lu shifts low, %lu gear cancels,\n"
                "          %lu recovering frames, %lu blink-hidden frames, %lu frames with a collided car, %lu collisions in the start grace (0 expected)\n"
                "          %lu races with a uniform_int_distribution retry\n",
                cov.finished, cov.restarts, cov.car_crashes, cov.wall_crashes, cov.wall_pushes, cov.double_crash,
                cov.wiggles, cov.wiggle_offsets, cov.dirt_frames, cov.dirt_positive, cov.dirt_negative,
                cov.passes, cov.bonuses, cov.both_bonus, cov.shifts_high, cov.shifts_low, cov.gear_cancels,
                cov.recover_frames, cov.blink_hidden, cov.collided_frames, cov.grace_hits, cov.retry_races);
    std::printf("sessions: %lu sessions, %lu frames (%lu menu, %lu play, %lu pause, %lu result)\n"
                "          starts: %lu first-frame, %lu menu, %lu result restarts, %lu pause restarts, %lu with options != the preview's;\n"
                "          %lu result exits, %lu pause exits, %lu pauses; %lu option changes (%lu Core Settings style)\n"
                "          demo: %lu steps, %lu new, changes mid-preview: %lu bad road, %lu zigzag, %lu mode, %lu more cars (%lu on, %lu off,\n"
                "          %lu with a wiggle offset, %lu with a clamped path, %lu paired), %lu with several options, %lu on the result screen;\n"
                "          set_narrow changes with more cars %lu, with zigzag %lu; %lu preview dirt frames\n"
                "          mode changes 0->1 %lu 0->2 %lu 1->0 %lu 1->2 %lu 2->0 %lu 2->1 %lu; %lu play frames with a 0x0 car (%lu hit)\n"
                "          option combinations: %zu/192 at game starts, %zu/192 at demo steps, %zu/24 preview configurations\n"
                "          pause restarts: %lu with a changed configuration, zigzag 0->0 %lu 0->1 %lu 1->0 %lu 1->1 %lu, bad road 0->0 %lu 0->1 %lu 1->0 %lu 1->1 %lu\n"
                "          clocks: max %lu per command (init %lu, start %lu, reset %lu, step %lu, demo %lu), max %lu per frame\n",
                cov.sessions, cov.session_frames, cov.menu_frames, cov.play_frames, cov.pause_frames, cov.result_frames,
                cov.first_frame_starts, cov.menu_starts, cov.result_restarts, cov.pause_restarts, cov.mismatched_starts,
                cov.result_exits, cov.pause_exits, cov.pauses, cov.option_changes, cov.pocket_changes,
                cov.demo_steps, cov.demo_new, cov.demo_bad, cov.demo_zig, cov.demo_mode, cov.demo_more, cov.demo_more_on,
                cov.demo_more_off, cov.demo_more_wiggle, cov.demo_path_clamp, cov.demo_more_paired, cov.demo_multi,
                cov.demo_result_changes, cov.demo_narrow_more, cov.demo_narrow_zig, cov.demo_dirt_frames,
                cov.mode_change[0][1], cov.mode_change[0][2], cov.mode_change[1][0], cov.mode_change[1][2], cov.mode_change[2][0],
                cov.mode_change[2][1], cov.zero_car_frames, cov.zero_car_hits,
                cov.start_combos.count(), cov.demo_step_combos.count(), cov.demo_combos.count(),
                cov.restart_config_changed, cov.restart_zig[0][0], cov.restart_zig[0][1], cov.restart_zig[1][0], cov.restart_zig[1][1],
                cov.restart_bad[0][0], cov.restart_bad[0][1], cov.restart_bad[1][0], cov.restart_bad[1][1],
                cov.max_command, cov.max_cmd[CmdInit], cov.max_cmd[CmdStart], cov.max_cmd[CmdReset], cov.max_cmd[CmdStep],
                cov.max_cmd[CmdDemo], cov.max_frame);
    std::printf("D-pad sensitivity above 100%% (swept player) in %lu session frames\n", cov.swept_frames);
    return failures ? 1 : 0;
}
