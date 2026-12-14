// Runs rtl/block_logic.sv + rtl/block_render.sv (through sim/block_test_top.sv)
// and the simulator's BlockKuzushi (Block Kuzushi, content ID 16) side by side
// with the same buttons and options, as core.cpp drives it:
//
//   block.prepare(block_balls()) / block.reset(block_balls()) at match start;
//   block.step(direction, pressed & (A | Y), false, 0, 100, 100) per frame;
//   sound events from the state before and after the step.
//
// The serve is core.cpp's pressed & (A | Y) (A and Y edge-detected separately,
// `previous` updated every frame), driven on pressed0. Menu previews
// (ctg::Demo::step(16), demo.cpp) run on the same instance between matches, with
// the session saving the real match's previous_score at Exit and restoring it
// at START (previous_mode 3), as the core will.
//
// After every frame it compares the complete state, including private members,
// and every pixel of Renderer::render_block. Then synthetic scenes check the
// renderer alone.
#include "Vblock_test_top.h"
#include "verilated.h"
#include <algorithm>
#include <cstdlib>
#include <cstdio>
#include <random>

// Test-only access to BlockKuzushi's private state; the class layout is unchanged.
#define private public
#include "block_kuzushi.h"
#include "demo.h"
#undef private
#include "renderer.h"
#include "tennis_b.h"

namespace {
constexpr unsigned button_left = 1u << 2, button_right = 1u << 3, button_fire = 1u << 4;

void tick(Vblock_test_top& hw) {
    hw.clk = 0; hw.eval();
    hw.clk = 1; hw.eval();
}

int sext(unsigned value, int bits) { return static_cast<int>(value << (32 - bits)) >> (32 - bits); }
bool bit84(const VlWide<3>& v, int i) { return (v[i / 32] >> (i % 32)) & 1; }
void set84(VlWide<3>& v, int i, bool on) {
    if (on) v[i / 32] |= 1u << (i % 32); else v[i / 32] &= ~(1u << (i % 32));
}
unsigned bcd(unsigned value) { value %= 1000; return (value / 100) << 8 | (value / 10 % 10) << 4 | (value % 10); }

unsigned sound_events(const ctg::BlockKuzushiState& before, const ctg::BlockKuzushiState& after) {
    unsigned events = 0;
    if (after.score != before.score) events |= ctg::sound_paddle;
    else if ((!before.serving && after.serving) || (!before.finished && after.finished)) events |= ctg::sound_point;
    else if (!before.serving && (after.ball_vx != before.ball_vx || after.ball_vy != before.ball_vy)) events |= ctg::sound_wall;
    if (after.finished) events |= ctg::sound_win;
    return events;
}

// Compares everything; prints the first difference.
bool same_state(const Vblock_test_top& hw, const ctg::BlockKuzushi& c, unsigned events, bool hit,
                unsigned game, unsigned frame, bool check_previous = true) {
    const auto& s = c.state_;
    for (int i = 0; i < ctg::block_columns * ctg::block_rows; ++i)
        if (bit84(hw.bricks, i) != s.bricks[i]) {
            std::printf("game %u frame %u: brick %d hw %d expected %d\n", game, frame, i, bit84(hw.bricks, i), s.bricks[i]);
            return false;
        }
    struct Field { const char* name; long long hw, ref; };
    const Field fields[] = {
        {"paddle_x", sext(hw.paddle_x, 11), s.paddle_x},
        {"ball_x", sext(hw.ball_x, 11), s.ball_x},
        {"ball_y", sext(hw.ball_y, 11), s.ball_y},
        {"paddle_width", hw.paddle_width, s.paddle_width},
        {"ball_vx", sext(hw.ball_vx, 4), s.ball_vx},
        {"ball_vy", sext(hw.ball_vy, 4), s.ball_vy},
        {"score", hw.score, s.score},
        {"previous_score", check_previous ? hw.previous_score : 0, check_previous ? s.previous_score : 0},
        {"score_bcd", hw.score_bcd, bcd(s.score)},
        {"previous_bcd", check_previous ? hw.previous_bcd : 0, check_previous ? bcd(s.previous_score) : 0},
        {"balls_remaining", hw.balls_remaining, s.balls_remaining},
        {"banks_cleared", hw.banks_cleared, s.banks_cleared},
        {"serving", hw.serving, s.serving},
        {"finished", hw.finished, s.finished},
        {"cleared", hw.cleared, s.cleared},
        {"rebuild_pending", hw.rebuild_pending, s.rebuild_pending},
        {"events", hw.events, events},
        {"paddle_hit", hw.paddle_hit, hit},
        {"first_serve_pending", hw.first_serve_pending, c.first_serve_pending_},
        {"first_flight", hw.first_flight, c.first_flight_},
        {"passing_bank", hw.passing_bank, c.passing_bank_},
        {"infinite_wait", 0, c.infinite_wait_},
        {"feint_active", hw.feint_active, c.feint_active_},
        {"feint_eligible", hw.feint_eligible, c.feint_eligible_},
        {"speed_level", hw.speed_level, c.speed_level_},
        {"speed_x_fraction", hw.speed_x_fraction, c.speed_x_fraction_},
        {"speed_y_fraction", hw.speed_y_fraction, c.speed_y_fraction_},
        {"feint_x_fraction", hw.feint_x_fraction, c.feint_x_fraction_},
        {"feint_y_fraction", hw.feint_y_fraction, c.feint_y_fraction_},
        {"first_flight_fraction", hw.first_flight_fraction, c.first_flight_fraction_},
        {"analog_remainder", 0, c.analog_remainder_},
        {"digital_remainder", static_cast<int>(static_cast<std::int8_t>(hw.digital_remainder)), c.digital_remainder_},
    };
    for (const auto& f : fields)
        if (f.hw != f.ref) {
            std::printf("game %u frame %u: %s hw %lld expected %lld (ball %d,%d v %d,%d paddle %d)\n", game, frame,
                        f.name, f.hw, f.ref, s.ball_x, s.ball_y, s.ball_vx, s.ball_vy, s.paddle_x);
            return false;
        }
    return true;
}

// Every pixel of the hardware renderer against Renderer::render_block.
unsigned long long pixels_compared = 0;
bool same_pixels(Vblock_test_top& hw, const ctg::BlockKuzushi& c, bool show_score, const char* what, unsigned index) {
    static ctg::Renderer reference;
    reference.render_block(c, show_score);
    hw.show_score = show_score;
    unsigned mismatches = 0;
    for (unsigned y = 0; y < 240; ++y)
        for (unsigned x = 0; x < 320; ++x) {
            hw.x = x;
            hw.y = y;
            hw.eval();
            const unsigned expected = reference.pixels[y * 320 + x] & 0xffffff;
            if (hw.rgb != expected && mismatches++ < 5)
                std::printf("%s %u: pixel (%u,%u) hw %06x expected %06x\n", what, index, x, y, hw.rgb, expected);
        }
    pixels_compared += 76800;
    return mismatches == 0;
}
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vblock_test_top hw;
    std::mt19937 rng(1977);
    const auto chance = [&](int percent) { return std::uniform_int_distribution<int>(0, 99)(rng) < percent; };
    const auto pick = [&](int lo, int hi) { return std::uniform_int_distribution<int>(lo, hi)(rng); };

    // Coverage counters.
    unsigned games = 0, frames = 0, failures = 0, game_overs = 0, aborted = 0;
    unsigned games_per_option[4] = {}, mode_count[4] = {};
    unsigned serves = 0, first_serves = 0, paddle_hits = 0, first_flight_returns = 0, feints = 0, feint_frames = 0;
    unsigned bricks_by_value[9] = {}, first_clears = 0, rebuilds = 0, second_clears = 0, second_bank_hits = 0;
    unsigned shrinks = 0, losses = 0, x_bounces = 0, speed_frames[3] = {};
    unsigned events_seen[16] = {}, multi_brick_frames = 0, renders = 0, max_cycles = 0, held_through_reset = 0;
    unsigned previews = 0, preview_frames = 0, preview_restarts = 0, preview_finishes = 0, preview_serves = 0;
    unsigned preview_hits = 0, preview_losses = 0, preview_renders = 0, preview_bricks = 0, preview_max_cycles = 0;
    unsigned restores = 0, restored_nonzero = 0, preview_clears = 0, y_serves = 0;

    hw.scene_override = 0;
    hw.buttons0 = 0;
    hw.pressed0 = 0;
    hw.step = 0;
    hw.demo_mode = 0;
    hw.demo_new = 0;
    hw.sensitivity = 100;
    unsigned sens_frames[3] = {};   // frames below / at / above 100%
    ctg::BlockKuzushi ref;
    ctg::Demo demo;
    // core.cpp `previous` for A and Y, updated every frame (matches, previews, result frames).
    bool previous_a = false, previous_y = false;
    const auto frame_buttons = [&](unsigned held, bool use_y) {
        // Fire is A, or Y now and then; pressed = newly pressed A | newly pressed Y.
        const bool fire = held & button_fire;
        const bool a = fire && !use_y, y = fire && use_y;
        const bool pressed = (a && !previous_a) || (y && !previous_y);
        if (pressed && y) ++y_serves;
        previous_a = a;
        previous_y = y;
        hw.buttons0 = held;
        hw.pressed0 = (pressed ? button_fire : 0) | (chance(3) ? held & ~button_fire : 0);
        return pressed;
    };
    // A menu preview on the shared instance: Demo::step(16) for `count` frames.
    // first_new = false continues the Demo without changed_game (used to reach
    // its "finished -> block.reset()" branch, which Demo's own play never does:
    // its paddle never misses).
    const auto run_preview = [&](unsigned count, unsigned game, bool first_new = true) {
        ++previews;
        // demo.block's previous_score is its own (not shown in previews): compared
        // once both have snapshotted the same score.
        bool previous_valid = !first_new;
        hw.demo_mode = 1;
        for (unsigned frame = 0; frame < count && failures == 0; ++frame) {
            const bool demo_new = (frame == 0 && first_new) || (count > 100 && count <= 20000 && pick(0, 1999) == 0);
            if (demo_new && frame) ++preview_restarts;
            // Buttons are read by the session (menus), not by the preview.
            frame_buttons((chance(30) ? button_fire : 0) | (chance(30) ? button_left : 0) | (chance(30) ? button_right : 0), chance(20));
            // Expected events / paddle hit from a copy stepped the same way.
            ctg::BlockKuzushi copy = demo.block;
            const bool restart = demo_new || copy.state_.finished;
            if (restart) { copy.reset(); if (!demo_new) { ++preview_finishes; previous_valid = true; } else previous_valid = false; }
            const auto before = copy.state_;
            const int delta = before.ball_x + ctg::block_ball_width / 2 - (before.paddle_x + before.paddle_width / 2);
            const bool hit = copy.step((delta > 2) - (delta < -2), before.serving);
            const unsigned events = sound_events(before, copy.state_);
            if (demo_new) demo.reset();
            demo.step(16, false, true, ctg::DemoOptions{});
            if (copy.state_.ball_x != demo.block.state_.ball_x || copy.state_.score != demo.block.state_.score ||
                copy.state_.paddle_x != demo.block.state_.paddle_x) { std::printf("preview copy diverged\n"); ++failures; break; }
            hw.demo_new = demo_new;
            hw.step = 1; tick(hw); hw.step = 0;
            hw.demo_new = 0;
            unsigned cycles = 1;
            for (; hw.busy && cycles < 100000; ++cycles) tick(hw);
            preview_max_cycles = std::max(preview_max_cycles, cycles);
            if (!same_state(hw, demo.block, events, hit, 100000 + game, frame, previous_valid)) {
                std::printf("  (preview frame %u, demo_new %d)\n", frame, demo_new);
                ++failures; break;
            }
            const auto& s = demo.block.state_;
            ++preview_frames;
            if (before.serving && !s.serving) ++preview_serves;
            if (hit) ++preview_hits;
            if (!before.serving && s.serving) ++preview_losses;
            if (s.score != before.score) ++preview_bricks;
            if (s.banks_cleared > before.banks_cleared) ++preview_clears;
            if (frame < 8 || frame % 64 == 0 || events || demo_new) {
                ++preview_renders;
                if (!same_pixels(hw, demo.block, false, "preview frame", frame)) { ++failures; break; }
            }
        }
        hw.demo_mode = 0;
    };
    const unsigned total_games = argc > 1 ? std::atoi(argv[1]) : 80;
    bool force_fresh = false;
    for (unsigned game = 0; game < total_games && failures == 0; ++game) {
        // Options: BALLS index (3 checks the hardware fallback; C++ prepare(9) -> 3)
        // and how the previous score carries over.
        // Start modes: 0 fresh (select_game), 1 keep (prepare), 2 retry (reset),
        // 3 a menu preview in between: Exit (reset(balls), or select_game at
        // power-on), preview frames on the same instance, START (prepare(balls))
        // restoring the saved previous_score.
        const unsigned option = game % 4;
        const unsigned mode = game == 0 || force_fresh ? 0 : game == 1 ? 3 : pick(0, 3);
        force_fresh = false;
        const unsigned balls = 3 + 2 * option;
        const auto hw_reset = [&](unsigned m) {
            hw.balls_option = option;
            hw.previous_mode = m;
            hw.reset = 1; tick(hw); hw.reset = 0;
            if (hw.busy) { std::printf("busy after reset\n"); ++failures; }
            tick(hw);
        };
        if (mode == 0) { ref = ctg::BlockKuzushi{}; ref.prepare(balls); hw_reset(0); }
        else if (mode == 1) { ref.prepare(balls); hw_reset(1); }
        else if (mode == 2) { ref.reset(balls); hw_reset(2); }
        else {
            const bool power_on = chance(20);
            if (power_on) { ref = ctg::BlockKuzushi{}; ref.prepare(balls); hw_reset(0); }
            else { ref.reset(balls); hw_reset(2); }
            if (!same_state(hw, ref, 0, false, game, 0)) { ++failures; break; }
            // The session saves previous_score / previous_bcd; the preview runs.
            const unsigned saved = hw.previous_score, saved_bcd = hw.previous_bcd;
            run_preview(game % 7 == 1 ? 30000 : chance(30) ? pick(1, 10) : pick(10, 3000), game);
            if (failures) break;
            ref.prepare(balls);
            hw.previous_in = saved;
            hw.previous_bcd_in = saved_bcd;
            hw_reset(3);
            ++restores;
            if (saved) ++restored_nonzero;
        }
        if (failures) break;
        ++games_per_option[option];
        ++mode_count[mode];

        // Fire held through the reset was pressed before: no serve until released.
        unsigned buttons = chance(15) ? button_fire : 0;
        if (buttons && (previous_a || previous_y)) ++held_through_reset;
        const bool game_use_y = chance(20);
        // D-pad sensitivity (the preview always uses 100): 100 in the first games, then random
        const unsigned sens_choices[] = {100, 25, 40, 55, 75, 95, 105, 135, 200, 285, 400};
        unsigned sens = game < 10 || chance(30) ? 100 : sens_choices[pick(1, 10)];
        hw.sensitivity = sens;
        frame_buttons(buttons, game_use_y);
        if (!same_state(hw, ref, 0, false, game, 0)) { ++failures; break; }

        // Player style for this game. Skilled players track the ball closely
        // (long games, bank clears); others miss now and then.
        const int style = game % 5;
        const int track = style == 0 ? 100 : style == 1 ? 99 : style == 2 ? 95 : style == 3 ? 85 : 60;
        const int give_up = style <= 1 ? 0 : 1;      // per-mille chance per frame to stop tracking for a while
        // A third of the players never feint; the rest feint now and then.
        const int feint_chance = game % 3 == 2 ? 0 : pick(0, 30);
        const int stray_fire = game % 3 == 2 ? 0 : 1;
        const unsigned limit = style <= 1 ? 30000 : 12000;
        // Full-screen comparison on every frame for the first 4000 frames of
        // every eighth game; otherwise on every frame with a sound event (wall,
        // paddle, brick, lost ball, game over) and every 64th frame.
        const bool render_all = game % 8 == 0;
        int aim = 0, hold = 0, held = 0, idle = 0, fire_frames = 0;
        unsigned frame = 1;
        for (; frame <= limit; ++frame) {
            const auto& s = ref.state_;
            // ---- choose buttons
            int direction = 0;
            if (s.cleared && !s.serving) direction = 0;   // both banks gone: let the balls go
            else if (hold > 0) { --hold; direction = held; }
            else if (idle > 0) { --idle; direction = 0; }
            else if (pick(0, 999) < give_up) { idle = pick(30, 200); }
            else if (chance(style >= 3 ? 3 : 0)) { hold = pick(1, 20); held = pick(-1, 1); direction = held; }
            else {
                const int target = s.serving ? pick(-40, 40) : s.ball_x + 3 - aim - (s.paddle_x + s.paddle_width / 2);
                direction = chance(track) ? (target > 1) - (target < -1) : pick(-1, 1);
            }
            bool fire;
            if (fire_frames > 0) { --fire_frames; fire = true; }
            else if (s.serving) fire = chance(4);
            else fire = (ref.feint_eligible_ && chance(feint_chance)) || chance(stray_fire);
            if (fire && fire_frames == 0 && !(buttons & button_fire)) fire_frames = pick(0, 3);
            buttons = (direction < 0 ? button_left : 0) | (direction > 0 ? button_right : 0) | (fire ? button_fire : 0);
            if (chance(2)) buttons |= button_left | button_right;   // both: direction 0
            const int c_direction = int((buttons & button_right) != 0) - int((buttons & button_left) != 0);
            const bool serve = frame_buttons(buttons, game_use_y != chance(2));

            // ---- reference step (core.cpp does not step a finished game)
            const auto before = s;
            const unsigned score_before = s.score;
            const bool eligible_before = ref.feint_eligible_;
            bool hit = false;
            unsigned events = 0;
            if (!before.finished) {
                if (chance(1) && chance(20)) hw.sensitivity = sens = 25 + 5 * pick(0, 75);   // changed mid-game
                ++sens_frames[sens < 100 ? 0 : sens == 100 ? 1 : 2];
                hit = ref.step(c_direction, serve, false, 0, 100, static_cast<int>(sens));
                events = sound_events(before, s);
            }
            // ---- coverage
            if (before.serving && !s.serving) ++serves;
            if (before.serving && serve && !s.serving && before.ball_y == ctg::block_paddle_y - ctg::block_ball_height) ++first_serves;
            if (hit) ++paddle_hits;
            if (hit && before.ball_vy == 1) ++first_flight_returns;
            if (eligible_before && !ref.feint_eligible_ && ref.feint_active_) ++feints;
            if (ref.feint_active_) ++feint_frames;
            if (s.score != score_before) {
                unsigned removed = 0;
                for (int i = 0; i < 84; ++i) removed += before.bricks[i] && !s.bricks[i];
                if (removed > 1) ++multi_brick_frames;
                if (removed == 1) ++bricks_by_value[std::min(8u, s.score - score_before)];
                if (s.banks_cleared == 1 && before.banks_cleared == 1) ++second_bank_hits;
            }
            if (s.banks_cleared == 1 && before.banks_cleared == 0) ++first_clears;
            if (s.banks_cleared == 2 && before.banks_cleared == 1) ++second_clears;
            if (before.rebuild_pending && !s.rebuild_pending) ++rebuilds;
            if (before.paddle_width == 24 && s.paddle_width == 12) ++shrinks;
            if (!before.serving && s.serving) ++losses;
            if (!before.serving && !s.serving && before.ball_vx != s.ball_vx && !hit) ++x_bounces;
            if (!s.serving) ++speed_frames[ref.speed_level_];
            ++events_seen[events];

            // ---- hardware step
            hw.step = 1; tick(hw); hw.step = 0;
            unsigned cycles = 1;
            for (; hw.busy && cycles < 100000; ++cycles) tick(hw);
            max_cycles = std::max(max_cycles, cycles);
            if (!same_state(hw, ref, events, hit, game, frame)) { ++failures; break; }
            if ((render_all && frame <= 4000) || frame % 64 == 0 || events) {
                ++renders;
                if (!same_pixels(hw, ref, true, "game frame", frame)) { ++failures; break; }
            }
            if (s.finished) {
                ++game_overs;
                // A few more frames: nothing may change, no events.
                for (int extra = 0; extra < 4 && failures == 0; ++extra) {
                    frame_buttons(extra & 1 ? button_fire | button_left : button_right, false);
                    hw.step = 1; tick(hw); hw.step = 0;
                    for (int guard = 0; hw.busy && guard < 100000; ++guard) tick(hw);
                    if (!same_state(hw, ref, 0, false, game, frame)) ++failures;
                }
                if (failures == 0 && !same_pixels(hw, ref, false, "no-score frame", frame)) ++failures;
                // Now and then a preview step without changed_game on the finished
                // instance (Demo's finished -> reset branch), Demo given the same block.
                if (failures == 0 && chance(30)) {
                    demo.block = ref;
                    demo.id_ = 16;
                    run_preview(pick(1, 400), game, false);
                    force_fresh = true;   // the real match's state is gone: select_game next
                }
                break;
            }
        }
        if (frame > limit) ++aborted;
        frames += frame;
        ++games;
        if (game % 10 == 9 || failures)
            std::printf("  ... %u games, %u frames, %u renders, score %u banks %u\n", games, frames, renders,
                        ref.state_.score, ref.state_.banks_cleared), std::fflush(stdout);
    }

    // ---- synthetic scenes for the renderer alone
    unsigned scenes = 0;
    for (unsigned i = 0; i < 400 && failures == 0; ++i) {
        ctg::BlockKuzushi c;
        auto& s = c.state_;
        hw.scene_override = 1;
        const int density = pick(0, 100);
        for (int b = 0; b < 84; ++b) { s.bricks[b] = chance(density); set84(hw.o_bricks, b, s.bricks[b]); }
        s.score = pick(0, 999) + (chance(20) ? 1000u * pick(1, 50) : 0u);
        s.previous_score = pick(0, 999) + (chance(20) ? 1000u * pick(1, 50) : 0u);
        s.balls_remaining = pick(0, 7);
        s.paddle_width = chance(50) ? 24 : 12;
        s.paddle_x = i < 50 ? (i % 2 ? 11 : 309 - s.paddle_width + 24) : pick(-30, 330);
        s.ball_x = pick(-10, 330);
        s.ball_y = pick(-10, 250);
        s.serving = chance(30);
        hw.o_score_bcd = bcd(s.score);
        hw.o_previous_bcd = bcd(s.previous_score);
        hw.o_balls_remaining = s.balls_remaining;
        hw.o_paddle_width = s.paddle_width;
        hw.o_paddle_x = s.paddle_x & 0x7ff;
        hw.o_ball_x = s.ball_x & 0x7ff;
        hw.o_ball_y = s.ball_y & 0x7ff;
        hw.o_serving = s.serving;
        if (!same_pixels(hw, c, chance(80), "scene", i)) {
            ++failures;
            std::printf("  paddle %d w %d ball %d,%d serving %d\n", s.paddle_x, s.paddle_width, s.ball_x, s.ball_y, s.serving);
        }
        ++scenes;
    }

    std::printf("%u games (%u/%u/%u/%u with BALLS option 0/1/2/3), %u frames, %u game overs, %u stopped at the frame limit, %u failed\n",
                games, games_per_option[0], games_per_option[1], games_per_option[2], games_per_option[3], frames,
                game_overs, aborted, failures);
    std::printf("start modes fresh/keep/retry/preview+restore: %u/%u/%u/%u (%u restores, %u non-zero); fire held through reset: %u; %u Y serves\n",
                mode_count[0], mode_count[1], mode_count[2], mode_count[3], restores, restored_nonzero, held_through_reset, y_serves);
    std::printf("previews: %u (%u frames, %u changed_game restarts mid-preview, %u finished-and-reset), %u serves, %u paddle hits,\n"
                "          %u bricks, %u bank clears, %u balls lost, %u renders; longest preview step %u clocks\n",
                previews, preview_frames, preview_restarts, preview_finishes, preview_serves, preview_hits, preview_bricks,
                preview_clears, preview_losses, preview_renders, preview_max_cycles);
    std::printf("coverage: %u serves (%u first serves), %u paddle hits (%u first-flight returns),\n"
                "          %u feints (%u feint frames), bricks worth 2/4/8: %u/%u/%u, %u multi-brick frames,\n"
                "          %u first-bank clears, %u rebuilds, %u second-bank hits, %u second-bank clears,\n"
                "          %u ceiling shrinks, %u side bounces, %u balls lost, frames at speed level 0/1/2: %u/%u/%u\n",
                serves, first_serves, paddle_hits, first_flight_returns, feints, feint_frames,
                bricks_by_value[2], bricks_by_value[4], bricks_by_value[8], multi_brick_frames,
                first_clears, rebuilds, second_bank_hits, second_clears, shrinks, x_bounces, losses,
                speed_frames[0], speed_frames[1], speed_frames[2]);
    std::printf("D-pad sensitivity frames below/at/above 100%%: %u/%u/%u\n", sens_frames[0], sens_frames[1], sens_frames[2]);
    std::printf("events (wall/paddle/point/win bits):");
    for (unsigned e = 1; e < 16; ++e) if (events_seen[e]) std::printf(" %x:%u", e, events_seen[e]);
    std::printf("\nrenders: %u game frames + %u synthetic scenes, %llu pixels; longest step %u clocks\n",
                renders, scenes, pixels_compared, max_cycles);
    return failures ? 1 : 0;
}
