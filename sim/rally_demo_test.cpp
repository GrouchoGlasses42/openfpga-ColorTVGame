// rtl/rally_game.sv (one tennis_logic + one two-bank rally_opponent) against the
// simulator's launch-menu preview ctg::Demo (demo.cpp) for the rally games, and
// against the real match glue of core.cpp (TennisB + Opponent + RallyDifficulty)
// on the same instance: sessions alternate previews and matches, for all 14 IDs.
//
//   previews: long and short, restarted (demo_new), with option changes between
//     frames (high speed, small paddles, ice hockey, rebound model,
//     anti-stalemate); every frame compares the full TennisState, TennisB's
//     private members, both Opponents, frame_ % 360, the paddle smoothing, the
//     returned events and core.cpp step_demo's trigger_demo x;
//   matches: reset + gameplay frames with random input and every opponent mode
//     (as sim-rally), compared with the game TennisB / Opponent / RallyDifficulty.
#include "Vrally_game.h"
#include "verilated.h"
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <optional>
#include <random>
#include <string>
#include <utility>

// Test-only access to private state; the class layouts are unchanged.
#define private public
#include "demo.h"
#include "opponent.h"
#include "tennis_b.h"
#undef private
#include "game_catalog.h"

namespace {
constexpr unsigned sound_mask = ctg::sound_wall | ctg::sound_paddle | ctg::sound_point | ctg::sound_win | ctg::sound_shot;

using Top = Vrally_game;

void tick(Top& hw) {
    hw.clk = 0; hw.eval();
    hw.clk = 1; hw.eval();
}

int sign(int value) { return (value > 0) - (value < 0); }
int sext(unsigned value, int bits) { return static_cast<int>(value << (32 - bits)) >> (32 - bits); }

struct Field { const char* name; long long hw, ref; };

bool report(const Field* begin, const Field* end, const char* what, unsigned segment, unsigned frame, const ctg::TennisState& s) {
    for (const Field* f = begin; f != end; ++f)
        if (f->hw != f->ref) {
            std::printf("%s segment %u frame %u: %s hw %lld expected %lld (ball %d,%d v %d,%d)\n", what, segment, frame,
                        f->name, f->hw, f->ref, s.ball_x, s.ball_y, s.ball_vx, s.ball_vy);
            return false;
        }
    return true;
}

// TennisState and TennisB's private members.
bool same_tennis(const Top& hw, const ctg::TennisB& c, const char* what, unsigned segment, unsigned frame) {
    const auto& s = c.state_;
    const Field fields[] = {
        {"paddle0_y", sext(hw.paddle0_y, 12), s.paddle_y[0]},
        {"paddle1_y", sext(hw.paddle1_y, 12), s.paddle_y[1]},
        {"ball_x", sext(hw.ball_x, 12), s.ball_x},
        {"ball_y", sext(hw.ball_y, 12), s.ball_y},
        {"ball_vx", sext(hw.ball_vx, 8), s.ball_vx},
        {"ball_vy", sext(hw.ball_vy, 8), s.ball_vy},
        {"score0", hw.score0, std::min<unsigned>(s.score[0], 255)},
        {"score1", hw.score1, std::min<unsigned>(s.score[1], 255)},
        {"winner", hw.winner_set ? hw.winner : -1, s.winner},
        {"serve_wait", hw.serve_wait, s.serve_wait},
        {"barrier_closed", hw.hockey_barrier_closed, s.hockey_barrier_closed},
        {"random_state", hw.random_state, c.random_state_},
        {"horizontal_rebounds", hw.horizontal_rebounds, c.horizontal_rebounds_},
        {"missed0", hw.missed0, c.paddle_missed_[0]},
        {"missed1", hw.missed1, c.paddle_missed_[1]},
        {"spawning", hw.spawning, c.tennis_spawning_},
        {"serving_side", hw.serving_side, c.serving_side_},
        {"serve_vx", sext(hw.serve_vx, 8), c.serve_vx_},
        {"serve_vy", sext(hw.serve_vy, 8), c.serve_vy_},
        {"previous_trajectory", hw.previous_trajectory, c.previous_trajectory_},
        {"displacement0", hw.displacement0 == 2 ? -1 : hw.displacement0, sign(c.paddle_displacement_[0])},
        {"displacement1", hw.displacement1 == 2 ? -1 : hw.displacement1, sign(c.paddle_displacement_[1])},
        {"ice_velocity0", sext(hw.ice_velocity0, 13), c.ice_velocity_[0]},
        {"ice_velocity1", sext(hw.ice_velocity1, 13), c.ice_velocity_[1]},
        {"ice_remainder0", sext(hw.ice_remainder0, 9), c.ice_remainder_[0]},
        {"ice_remainder1", sext(hw.ice_remainder1, 9), c.ice_remainder_[1]},
        {"scoring_side", hw.scoring_side, c.hockey_scoring_side_},
        {"last_block", hw.last_block_set ? hw.last_block : -1, c.last_block_},
        {"block_collision_speed", sext(hw.block_collision_speed, 8), c.block_collision_speed_},
        {"block_bounces", hw.block_bounces, std::min(c.volleyball_block_bounces_, 10u)},
    };
    return report(std::begin(fields), std::end(fields), what, segment, frame, s);
}

bool same_opponent(const Top& hw, bool left, const ctg::Opponent& o, const char* what, unsigned segment, unsigned frame,
                   const ctg::TennisState& s) {
    const Field fields[] = {
        {left ? "left_countdown" : "opponent_countdown", left ? hw.left_countdown : hw.opponent_countdown, o.countdown_},
        {left ? "left_difficulty" : "opponent_difficulty", left ? hw.left_difficulty : hw.opponent_difficulty, o.difficulty_},
        {left ? "left_hockey_easy" : "opponent_hockey_easy", left ? hw.left_hockey_easy : hw.opponent_hockey_easy, o.hockey_easy_},
        {left ? "left_random" : "opponent_random", left ? hw.left_random : hw.opponent_random, o.random_},
        {left ? "left_target" : "opponent_target", sext(left ? hw.left_target : hw.opponent_target, 12), o.target_},
    };
    return report(std::begin(fields), std::end(fields), what, segment, frame, s);
}

struct Coverage {
    std::map<std::string, unsigned long long> count;
    void add(const std::string& name, unsigned long long n = 1) { count[name] += n; }
    void max(const std::string& name, unsigned long long n) { count[name] = std::max(count[name], n); }
};

struct Options {
    bool high_speed = false, small0 = false, small1 = false, anti = true, rebound = false, ice = false;
    unsigned winning_score = 15, mode = 0;
};
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    const unsigned total_segments = argc > 1 && argv[1][0] != '+' ? std::atoi(argv[1]) : 1200;
    std::mt19937 rng(77);
    const auto chance = [&](double percent) { return std::uniform_real_distribution<double>(0, 100)(rng) < percent; };
    const auto pick = [&](int lo, int hi) { return std::uniform_int_distribution<int>(lo, hi)(rng); };

    Top hw;
    Coverage cov;
    unsigned failures = 0;

    // Reference objects, as core.cpp holds them.
    ctg::Demo demo;
    ctg::TennisB game = ctg::make_rally_game(0);
    ctg::Opponent opponent;
    ctg::RallyDifficulty difficulty;
    Options o;
    unsigned id = 0;
    bool previewing = false;   // the previous segment was a preview of `id` (no demo.reset() in between)

    const auto drive_options = [&]() {
        hw.game_id = id;
        hw.opponent_mode = o.mode;
        hw.high_speed = o.high_speed;
        hw.small_paddle0 = o.small0;
        hw.small_paddle1 = o.small1;
        hw.anti_stalemate = o.anti;
        hw.movement_rebound = o.rebound;
        hw.endless = 0;
        hw.winning_score = o.winning_score;
        hw.ice_hockey = o.ice;
        hw.sensitivity = 100;   // the match's D-pad sensitivity (the preview always uses 100)
    };
    // One command; returns the clocks until busy fell.
    const auto run = [&](bool demo_step, bool demo_new) {
        drive_options();
        hw.step = !demo_step;
        hw.demo_step = demo_step;
        hw.demo_new = demo_new;
        tick(hw);
        hw.step = hw.demo_step = hw.demo_new = 0;
        // Garbage on the sampled-only inputs while busy must not matter for demo_new.
        unsigned clocks = 1;
        for (; hw.busy && clocks < 100000; ++clocks) tick(hw);
        if (hw.busy) { std::printf("command did not finish in 100000 clocks\n"); ++failures; }
        return clocks;
    };
    // Settings changed by core.cpp's retro_run at any time.
    const auto set_anti = [&](bool on) { o.anti = on; game.set_anti_stalemate(on); demo.tennis.set_anti_stalemate(on); };
    const auto set_rebound = [&](bool on) { o.rebound = on; game.set_rebound_mode(on); demo.tennis.set_rebound_mode(on); };

    hw.reset = 1; tick(hw); hw.reset = 0; tick(hw);

    unsigned long long preview_frames = 0, match_frames = 0;
    for (unsigned segment = 0; segment < total_segments && failures == 0; ++segment) {
        // The menu's VERSION / PLAYERS rows (or the selector) switch the content ID.
        const bool first_round = segment < 28;
        const unsigned new_id = first_round ? segment / 2 : (chance(30) ? pick(0, 13) : id);
        if (new_id != id) {
            id = new_id;
            previewing = false;
            // select_game(id): the game TennisB is rebuilt with the current options.
            game = ctg::make_rally_game(id);
            game.set_ice_hockey(o.ice);
            game.set_anti_stalemate(o.anti);
            game.set_rebound_mode(o.rebound);
            game.set_options(o.high_speed, {o.small0, o.small1});
            game.set_winning_score(o.winning_score);
            opponent.reset();
            difficulty.reset();
        }
        const bool hockey = id >= 4 && id <= 7;
        const bool preview = first_round ? segment % 2 == 0 : chance(60);

        if (preview) {
            // ---------------------------------------------------------------- preview
            // A restarted preview (back from a match, or the menu re-entered) starts with
            // demo.reset() in core.cpp, so Demo::step sees changed_game.
            if (!previewing || chance(15)) {
                demo.reset();
                cov.add("preview starts (demo_new)");
            } else cov.add("preview continuations across segments");
            const unsigned length = first_round ? 6000 : chance(10) ? pick(10000, 40000) : pick(30, 3000);
            const unsigned max_frames = length;
            unsigned frame = 0;
            for (; frame < max_frames && failures == 0; ++frame) {
                // Option changes between preview frames (menu navigation / Core Settings).
                if (frame > 0 && chance(0.4)) { o.high_speed = !o.high_speed; cov.add("preview high_speed toggles");
                    if (demo.paddle_direction_[0] || demo.paddle_direction_[1] || demo.reversal_frames_[0] || demo.reversal_frames_[1])
                        cov.add("preview high_speed toggles resetting smoothing state"); }
                if (frame > 0 && chance(0.2)) { o.small0 = !o.small0; cov.add("preview small paddle toggles"); }
                if (frame > 0 && chance(0.2)) { o.small1 = !o.small1; cov.add("preview small paddle toggles"); }
                if (frame > 0 && chance(hockey ? 0.4 : 0.1)) {
                    o.ice = !o.ice;
                    cov.add(hockey ? "preview ice toggles (hockey)" : "preview ice toggles (other games)");
                    if (demo.tennis.ice_velocity_[0] || demo.tennis.ice_velocity_[1] || demo.tennis.ice_remainder_[0] ||
                        demo.tennis.ice_remainder_[1]) cov.add("preview ice toggles clearing ice motion");
                }
                if (frame > 0 && chance(0.15)) { set_rebound(!o.rebound); cov.add("preview rebound toggles"); }
                if (frame > 0 && chance(0.15)) {
                    if (o.anti && demo.tennis.horizontal_rebounds_) cov.add("preview anti-stalemate disabled with a count");
                    set_anti(!o.anti);
                    cov.add("preview anti-stalemate toggles");
                }
                // The menu may also change the winning score / opponent mode: not used by the preview.
                if (chance(0.3)) o.winning_score = static_cast<unsigned>(pick(1, 30));
                if (chance(0.3)) o.mode = static_cast<unsigned>(pick(0, 3));

                // core.cpp step_demo
                ctg::DemoOptions options;
                options.high_speed = o.high_speed;
                options.small_paddle = {o.small0, o.small1};
                options.ice_hockey = o.ice;
                const int previous_ball_x = demo.tennis.state().ball_x;
                const bool same_demo = demo.current_id() == id;
                const unsigned difficulty_now = (demo.frame_ / 180) % 2 == 0 ? 3 : 1;
                const auto before_state = demo.tennis.state();
                const auto smoothing_before = demo.reversal_frames_;
                const unsigned events = demo.step(id, o.rebound, o.anti, options);
                const int x = (same_demo && (events & (ctg::sound_point | ctg::sound_win))) ? previous_ball_x
                                                                                            : demo.tennis.state().ball_x;
                const unsigned clocks = run(true, !same_demo);
                cov.max("max clocks per preview step", clocks);
                ++preview_frames;
                cov.add("preview frames id " + std::to_string(id));
                cov.add(difficulty_now == 3 ? "preview frames at difficulty 3" : "preview frames at difficulty 1");
                if (events & ctg::sound_point) cov.add("preview points (reset)");
                if (events & ctg::sound_paddle) cov.add("preview paddle sounds");
                if (events & ctg::sound_wall) cov.add("preview wall sounds");
                if ((events & ctg::sound_point) && x != demo.tennis.state().ball_x) cov.add("preview x = previous_ball_x");
                if (o.high_speed && (demo.reversal_frames_[0] > smoothing_before[0] || demo.reversal_frames_[1] > smoothing_before[1]))
                    cov.add("preview smoothing held reversals");
                if (!before_state.serve_wait && before_state.ping_pong) cov.add("preview ping-pong rally frames");
                if (demo.tennis.state().ice_hockey) cov.add("preview ice frames");
                if (o.small0 || o.small1) cov.add("preview small paddle frames");
                if (o.high_speed) cov.add("preview high speed frames");

                const auto& s = demo.tennis.state_;
                const Field fields[] = {
                    {"demo_events", hw.demo_events, events},
                    {"demo_x", sext(hw.demo_x, 12), x},
                    {"demo_frame", hw.demo_frame, demo.frame_ % 360},
                    {"smooth_direction0", sext(hw.smooth_direction0, 2), demo.paddle_direction_[0]},
                    {"smooth_direction1", sext(hw.smooth_direction1, 2), demo.paddle_direction_[1]},
                    {"smooth_reversals0", hw.smooth_reversals0, demo.reversal_frames_[0]},
                    {"smooth_reversals1", hw.smooth_reversals1, demo.reversal_frames_[1]},
                    // TennisState fields the hardware takes from its inputs.
                    {"high_speed", o.high_speed, s.high_speed},
                    {"small_paddle0", o.small0, s.small_paddle[0]},
                    {"small_paddle1", o.small1, s.small_paddle[1]},
                    {"ice_hockey", hockey && o.ice, s.ice_hockey},
                    {"winning_score_ (demo)", 15, demo.tennis.winning_score_},
                    {"endless_ (demo)", 0, demo.tennis.endless_},
                    {"anti_stalemate_", o.anti, demo.tennis.anti_stalemate_},
                    {"movement_rebound_", o.rebound, demo.tennis.movement_rebound_},
                };
                if (!report(std::begin(fields), std::end(fields), "preview", segment, frame, s) ||
                    !same_tennis(hw, demo.tennis, "preview", segment, frame) ||
                    !same_opponent(hw, true, demo.opponents_[0], "preview", segment, frame, s) ||
                    !same_opponent(hw, false, demo.opponents_[1], "preview", segment, frame, s)) {
                    std::printf("  preview: id %u high_speed %d small %d/%d ice %d rebound %d anti %d\n", id, o.high_speed,
                                o.small0, o.small1, o.ice, o.rebound, o.anti);
                    ++failures;
                }
            }
            previewing = true;
            cov.add("preview segments id " + std::to_string(id));
        } else {
            // ---------------------------------------------------------------- match
            previewing = false;
            // Menu changes before START are applied to the game TennisB at once (apply_options,
            // set_ice_hockey); START: opponent.reset(); rally_difficulty.reset(); tennis.reset().
            if (!first_round) {
                o.high_speed = chance(40);
                o.small0 = chance(25);
                o.small1 = chance(25);
                o.ice = chance(50);
                o.mode = chance(50) ? static_cast<unsigned>(pick(1, 3)) : 0;
                o.winning_score = chance(60) ? static_cast<unsigned>(pick(1, 6) * 5) : static_cast<unsigned>(pick(1, 30));
            } else {
                o.mode = segment % 4 == 1 ? 0 : (segment / 2) % 3 + 1;
            }
            game.set_ice_hockey(o.ice);
            game.set_options(o.high_speed, {o.small0, o.small1});
            game.set_winning_score(o.winning_score);
            opponent.reset();
            difficulty.reset();
            game.reset();
            drive_options();
            hw.reset = 1; tick(hw); hw.reset = 0;

            int hold[2] = {0, 0}, held[2] = {0, 0}, aim[2] = {0, 0};
            const bool skilled = chance(40);
            const int track = skilled ? 99 : 85, spread = skilled ? 3 : 20, wander = skilled ? 0 : 3;
            const unsigned length = first_round ? 8000 : chance(15) ? 30000 : pick(50, 4000);
            unsigned frame = 0, after_win = 0;
            for (; frame < length && failures == 0 && after_win < 4; ++frame) {
                // Core Settings may change at any time.
                if (chance(0.05)) { set_anti(!o.anti); cov.add("match anti-stalemate toggles"); }
                if (chance(0.05)) { set_rebound(!o.rebound); cov.add("match rebound toggles"); }
                const auto& s = game.state_;
                int direction[2];
                for (int p = 0; p < 2; ++p) {
                    if (hold[p] > 0) { --hold[p]; direction[p] = held[p]; continue; }
                    if (chance(wander)) { hold[p] = pick(1, 30); held[p] = pick(-1, 1); direction[p] = held[p]; continue; }
                    if (chance(2)) aim[p] = pick(-spread, spread);
                    const int target = s.ball_y + aim[p] - s.paddle_y[p];
                    direction[p] = chance(track) ? (target > 4) - (target < -4) : pick(-1, 1);
                }
                const int buttons1_direction = direction[1];
                // core.cpp rally branch
                if (o.mode) {
                    const unsigned effective = difficulty.effective(o.mode);
                    direction[1] = opponent.step(game.state(), effective, effective == 1);
                    cov.add("match ai frames d" + std::to_string(effective));
                    if (opponent.hockey_easy_) cov.add("match ai hockey easy frames");
                }
                const ctg::TennisState before = game.state();
                ctg::TennisInput input;
                input.left = direction[0];
                input.right = direction[1];
                input.human = {true, o.mode == 0};
                const unsigned events = game.step(input);
                difficulty.advance(before, events & sound_mask);
                if (events & ctg::sound_point) cov.add("match points");
                if (events & ctg::sound_win) cov.add("match wins");
                if (s.winner != -1) ++after_win;

                hw.buttons0 = (direction[0] < 0 ? 1 : 0) | (direction[0] > 0 ? 2 : 0) | (pick(0, 31) << 2);
                hw.buttons1 = (buttons1_direction < 0 ? 1 : 0) | (buttons1_direction > 0 ? 2 : 0) | (pick(0, 31) << 2);
                const unsigned clocks = run(false, false);
                cov.max("max clocks per match step", clocks);
                ++match_frames;
                const Field fields[] = {
                    {"sounds", hw.sounds, events & 0xf},
                    {"hits", hw.hits, (events >> 16) & 3},
                    {"active_frames", hw.active_frames, difficulty.active_frames_},
                    {"hard_cycle_frames", hw.hard_cycle_frames, difficulty.hard_cycle_frames_},
                };
                if (!report(std::begin(fields), std::end(fields), "match", segment, frame, s) ||
                    !same_tennis(hw, game, "match", segment, frame) ||
                    (o.mode && !same_opponent(hw, false, opponent, "match", segment, frame, s))) {
                    std::printf("  match: id %u mode %u high_speed %d small %d/%d ice %d rebound %d anti %d win %u\n", id,
                                o.mode, o.high_speed, o.small0, o.small1, o.ice, o.rebound, o.anti, o.winning_score);
                    ++failures;
                }
            }
            cov.add("match segments id " + std::to_string(id) + (o.mode ? " ai" : " human"));
        }
    }
    std::printf("rally_game previews vs ctg::Demo and matches vs core.cpp glue, on one instance\n");
    std::printf("%u segments, %llu preview frames, %llu match frames, %u failed\n", total_segments, preview_frames,
                match_frames, failures);
    std::printf("coverage:\n");
    for (const auto& [name, n] : cov.count) std::printf("  %-56s %llu\n", name.c_str(), n);
    return failures ? 1 : 0;
}
