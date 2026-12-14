// Runs the hardware rally logic and the simulator's TennisB side by side for
// every rally game (content IDs 0-13), every option and every opponent mode,
// with the same inputs, and compares the complete game state, including private
// members, after every frame.
//
// Built two ways:
//   sim-tennis (Makefile): top rtl/tennis_logic.sv. Player 2's direction for the
//     computer opponent comes from the C++ Opponent, fed to the hardware with
//     human1 = 0, so this checks TennisB::step on its own.
//   sim-rally (sim/rally.mk, -DRALLY_GAME): top rtl/rally_game.sv, i.e.
//     rally_opponent + tennis_logic, against the core.cpp glue (Opponent,
//     RallyDifficulty, TennisInput human flags); also compares the opponent's
//     private state.
#ifdef RALLY_GAME
#include "Vrally_game.h"
using Top = Vrally_game;
#else
#include "Vtennis_logic.h"
using Top = Vtennis_logic;
#endif
#include "verilated.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <map>
#include <random>
#include <regex>
#include <sstream>
#include <string>

// Test-only access to private state; the class layouts are unchanged.
#define private public
#include "tennis_b.h"
#include "opponent.h"
#undef private
#include "game_catalog.h"
#include "hockey_ball.h"
#include "tennis_a_blocks.h"
// The Makefile's sim-tennis target compiles only tennis_b.cpp; Opponent comes from here.
#include "opponent.cpp"

namespace {
constexpr unsigned sound_mask = ctg::sound_wall | ctg::sound_paddle | ctg::sound_point | ctg::sound_win | ctg::sound_shot;

struct Options {
    unsigned id, mode;
    bool high_speed, small0, small1, anti_stalemate, movement_rebound, endless, ice;
    unsigned winning_score;
};

void tick(Top& hw) {
    hw.clk = 0; hw.eval();
    hw.clk = 1; hw.eval();
}

int sign(int value) { return (value > 0) - (value < 0); }
int sext(unsigned value, int bits) { return static_cast<int>(value << (32 - bits)) >> (32 - bits); }

// Compares everything; prints the first difference.
bool same(const Top& hw, const ctg::TennisB& c, const ctg::Opponent& opp, const ctg::RallyDifficulty& diff,
          unsigned sounds, unsigned game, unsigned frame) {
    const auto& s = c.state_;
    struct Field { const char* name; long long hw, ref; };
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
        {"sounds", hw.sounds, sounds & 0xf},
        {"hits", hw.hits, (sounds >> 16) & 3},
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
        {"ice_velocity0", sext(hw.ice_velocity0, 15), c.ice_velocity_[0]},
        {"ice_velocity1", sext(hw.ice_velocity1, 15), c.ice_velocity_[1]},
        {"ice_remainder0", sext(hw.ice_remainder0, 9), c.ice_remainder_[0]},
        {"ice_remainder1", sext(hw.ice_remainder1, 9), c.ice_remainder_[1]},
        {"scoring_side", hw.scoring_side, c.hockey_scoring_side_},
        {"last_block", hw.last_block_set ? hw.last_block : -1, c.last_block_},
        {"block_collision_speed", sext(hw.block_collision_speed, 8), c.block_collision_speed_},
        {"block_bounces", hw.block_bounces, std::min(c.volleyball_block_bounces_, 10u)},
#ifdef RALLY_GAME
        {"opponent_countdown", hw.opponent_countdown, opp.countdown_},
        {"opponent_difficulty", hw.opponent_difficulty, opp.difficulty_},
        {"opponent_hockey_easy", hw.opponent_hockey_easy, opp.hockey_easy_},
        {"opponent_random", hw.opponent_random, opp.random_},
        {"opponent_target", sext(hw.opponent_target, 12), opp.target_},
        {"active_frames", hw.active_frames, diff.active_frames_},
        {"hard_cycle_frames", hw.hard_cycle_frames, diff.hard_cycle_frames_},
#endif
    };
    (void)opp; (void)diff;
    for (const auto& f : fields)
        if (f.hw != f.ref) {
            std::printf("game %u frame %u: %s hw %lld expected %lld (ball %d,%d v %d,%d)\n", game, frame, f.name,
                        f.hw, f.ref, s.ball_x, s.ball_y, s.ball_vx, s.ball_vy);
            return false;
        }
    return true;
}

// The Volleyball Variant slope table in rtl/tennis_logic.sv (block_slope) must
// equal the simulator's expression for every input: parse the case items.
bool check_slope_table() {
    std::ifstream file("/work/rtl/tennis_logic.sv");
    std::stringstream text;
    text << file.rdbuf();
    const std::string source = text.str();
    const auto begin = source.find("function automatic logic signed [7:0] block_slope");
    const auto end = source.find("endfunction", begin);
    if (begin == std::string::npos || end == std::string::npos) { std::printf("block_slope not found\n"); return false; }
    const std::string body = source.substr(begin, end - begin);
    std::map<int, int> table;
    const std::regex item(R"(((?:7'd\d+,\s*)*7'd\d+)\s*:\s*return\s*(-?)8'sd(\d+);)");
    for (std::sregex_iterator it(body.begin(), body.end(), item), last; it != last; ++it) {
        const int value = ((*it)[2] == "-" ? -1 : 1) * std::stoi((*it)[3]);
        const std::string list = (*it)[1];
        const std::regex number(R"(7'd(\d+))");
        for (std::sregex_iterator n(list.begin(), list.end(), number); n != last; ++n) table[std::stoi((*n)[1])] = value;
    }
    unsigned bad = 0;
    for (int speed = 0; speed < 16; ++speed)
        for (int row = 0; row < 8; ++row) {
            // tennis_b.cpp, directed Volleyball Variant bounce, with d = hockey_y(ball_y) - block.y = row - 2.
            const int block_y = ctg::tennis_a_block(0, 2, 0).y, y = block_y + row - 2;
            const double offset = std::clamp((4.0 * y - (4.0 * block_y + 12.5)) / 65.0, -1.0, 1.0);
            const int expected = static_cast<int>(std::lround(std::abs(speed) * std::tan(offset * 50.0 * 3.14159265358979323846 / 180.0)));
            const auto found = table.find(speed * 8 + row);
            const int got = found == table.end() ? 0 : found->second;
            if (got != expected) { std::printf("block_slope(%d, %d) = %d, expected %d\n", speed, row, got, expected); ++bad; }
        }
    std::printf("block_slope table: %zu non-zero entries, %u wrong of 128\n", table.size(), bad);
    return bad == 0;
}

struct Coverage {
    std::map<std::string, unsigned> count;
    void add(const std::string& name, unsigned n = 1) { count[name] += n; }
};
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    if (!check_slope_table()) return 1;
    Top hw;
    std::mt19937 rng(2026);
    const auto chance = [&](int percent) { return std::uniform_int_distribution<int>(0, 99)(rng) < percent; };
    const auto pick = [&](int lo, int hi) { return std::uniform_int_distribution<int>(lo, hi)(rng); };

    Coverage cov;
    unsigned vb_combo[16][8] = {};
    unsigned games = 0, frames = 0, failures = 0, points = 0, wins = 0;
    const unsigned total_games = argc > 1 && argv[1][0] != '+' ? std::atoi(argv[1]) : 1400;
    for (unsigned game = 0; game < total_games && failures == 0; ++game) {
        // The first 14 games: each ID with the defaults; then every option and opponent mode mixed.
        Options o;
        o.id = game % 14;
        if (game < 14) o = {o.id, 0, false, false, false, true, false, false, false, 15};
        else o = {o.id, static_cast<unsigned>(chance(50) ? pick(1, 3) : 0), chance(40), chance(30), chance(30), chance(70),
                  chance(40), chance(8), chance(50), static_cast<unsigned>(chance(50) ? pick(1, 6) * 5 : pick(1, 30))};
        const bool hockey = o.id >= 4 && o.id <= 7;
#ifndef RALLY_GAME
        // Volleyball Variant's random block bounce needs 10 block bounces without a
        // paddle hit, which play never reaches (at most 1). In some games, force the
        // counter to 10 in both models before every step (block_bounces is a
        // top-level output register here) so that branch is checked too.
        const bool force_random = (o.id == 8 || o.id == 9) && game >= 14 && game % 3 == 0;
#else
        const bool force_random = false;
#endif
        ctg::TennisB ref = ctg::make_rally_game(o.id);
        ref.set_ice_hockey(o.ice);
        ref.set_options(o.high_speed, {o.small0, o.small1});
        ref.set_anti_stalemate(o.anti_stalemate);
        ref.set_rebound_mode(o.movement_rebound);
        ref.set_endless(o.endless);
        ref.set_winning_score(o.winning_score);
        ref.reset();
        ctg::Opponent opponent;
        ctg::RallyDifficulty difficulty;
        opponent.reset();
        difficulty.reset();

        hw.game_id = o.id;
        hw.high_speed = o.high_speed;
        hw.small_paddle0 = o.small0;
        hw.small_paddle1 = o.small1;
        hw.anti_stalemate = o.anti_stalemate;
        hw.movement_rebound = o.movement_rebound;
        hw.endless = o.endless;
        hw.winning_score = o.winning_score;
        hw.ice_hockey = o.ice;
        // D-pad sensitivity: 100 in the first games, then random (changed now and then during a game)
        const unsigned sens_choices[] = {100, 25, 40, 55, 75, 95, 105, 135, 200, 285, 400};
        unsigned sens = game < 14 || chance(30) ? 100 : sens_choices[pick(1, 10)];
        hw.sensitivity = sens;
#ifdef RALLY_GAME
        hw.opponent_mode = o.mode;
#else
        hw.human0 = 1;
        hw.human1 = o.mode == 0;
#endif
        hw.step = 0;
        hw.reset = 1; tick(hw); hw.reset = 0; tick(hw);

        // Each human player either follows the ball (with an aim offset and some
        // sloppiness, so rallies, misses and every rebound angle happen) or
        // holds a random direction for a while.
        int hold[2] = {0, 0}, held[2] = {0, 0}, aim[2] = {0, 0};
        const bool skilled = game % 3 == 1;
        const int track = skilled ? 99 : 85, spread = skilled ? 3 : 20, wander = skilled ? 0 : 3;
        const unsigned limit = o.endless ? 6000 : 30000;
        if (force_random) cov.add("volleyball_a games with forced random bounces");
        unsigned frame = 0, max_clocks = 0;
        for (; frame < limit; ++frame) {
            const auto& s = ref.state_;
            int direction[2];
            for (int p = 0; p < 2; ++p) {
                if (hold[p] > 0) { --hold[p]; direction[p] = held[p]; continue; }
                if (chance(wander)) { hold[p] = pick(1, 30); held[p] = pick(-1, 1); direction[p] = held[p]; continue; }
                if (chance(2)) aim[p] = pick(-spread, spread);
                const int target = s.ball_y + aim[p] - s.paddle_y[p];
                direction[p] = chance(track) ? (target > 4) - (target < -4) : pick(-1, 1);
            }
            const int buttons1_direction = direction[1];

            // core.cpp glue
            unsigned effective = 0;
            if (o.mode) {
                effective = difficulty.effective(o.mode);
                const unsigned countdown_before = opponent.countdown_;
                const bool changed = effective != opponent.difficulty_ || (s.hockey && effective == 1) != opponent.hockey_easy_;
                direction[1] = opponent.step(ref.state(), effective, effective == 1);
                if (s.winner == -1) {
                    cov.add("ai frames d" + std::to_string(effective));
                    if (effective != o.mode) cov.add("ai difficulty fallback " + std::to_string(o.mode) + "->" + std::to_string(effective));
                    if (opponent.hockey_easy_) cov.add("ai hockey easy frames");
                    if (countdown_before == 0 || changed) {
                        cov.add("ai replans");
                        if (!s.serve_wait && s.ball_vx > 0 && s.ping_pong) cov.add("ai ping-pong predictions");
                        if (!s.serve_wait && s.doubles) cov.add("ai doubles replans");
                    }
                }
            }
#ifndef RALLY_GAME
            if (force_random) {
                ref.volleyball_block_bounces_ = 10;
                hw.block_bounces = 10;
            }
            // Hockey's check at the start of a step (ball already outside vertically)
            // cannot happen in play: the previous step's final check scores first.
            // Occasionally move the ball there in both models.
            if (hockey && s.serve_wait == 0 && s.winner == -1 && chance(1) && chance(10)) {
                ref.state_.ball_y = chance(50) ? pick(-80, -31) : pick(279, 330);
                hw.ball_y = ref.state_.ball_y & 0xfff;
                cov.add("hockey forced vertical escapes");
            }
#endif
            const ctg::TennisState before = ref.state();
            const auto ice_before = ref.ice_velocity_;
            const unsigned bounces_before = ref.volleyball_block_bounces_;
            const int last_block_before = ref.last_block_, collision_speed_before = ref.block_collision_speed_;
            const bool scoring_side_before = ref.hockey_scoring_side_;
            const std::uint32_t random_before = ref.random_state_;
            if (game >= 14 && chance(1) && chance(20)) {
                sens = 25 + 5 * pick(0, 75);
                hw.sensitivity = sens;
                cov.add("sensitivity changes in a game");
            }
            ctg::TennisInput input;
            input.left = direction[0];
            input.right = direction[1];
            input.human = {true, o.mode == 0};
            input.digital_sensitivity = static_cast<int>(sens);
            if (sens > 100) cov.add("frames above 100% (swept paddles)");
            else if (sens < 100) cov.add("frames below 100%");
            const unsigned sounds = ref.step(input);
            difficulty.advance(before, sounds & sound_mask);

            // ---- coverage, from the reference's state changes
            if (sounds & ctg::sound_paddle) cov.add("paddle sounds");
            if (sounds & ctg::sound_wall) cov.add("wall sounds");
            if (sounds & ctg::sound_win) ++wins;
            if (s.score[0] + s.score[1] != before.score[0] + before.score[1]) {
                ++points;
                if (hockey) {
                    const int moved_y = ctg::hockey_y(s.ball_y);
                    (void)moved_y;
                    const int before_y = 21 + before.ball_y * 188 / 240;
                    if (before_y + 3 <= 0 || before_y - 2 >= 240) cov.add("hockey vertical escape (early)");
                    cov.add("hockey goals");
                }
            }
            if (before.serve_wait == 0 && s.winner == -1) {
                const bool vx_flip = before.ball_vx != 0 && s.ball_vx == -before.ball_vx;
                if (before.tennis_a && (ref.last_block_ != last_block_before || ref.block_collision_speed_ != collision_speed_before)) {
                    cov.add("tennis_a block contacts");
                    if (sign(before.ball_vy) == -sign(s.ball_vy) && before.ball_vy) cov.add("tennis_a block bounces");
                }
                if (before.volleyball_a && ref.volleyball_block_bounces_ != bounces_before && (sounds & ctg::sound_paddle) &&
                    ref.volleyball_block_bounces_ > bounces_before) {
                    if (bounces_before < 10) {
                        cov.add("volleyball_a directed block hits");
                        const int hy = ctg::hockey_y(before.ball_y);
                        for (int row = 0; row < 6; ++row) {
                            const int d = hy - ctg::tennis_a_block(before.ball_vx < 0 ? 0 : 1, row, 0).y;
                            if (d >= -2 && d <= 5) ++vb_combo[std::abs(before.ball_vx) & 15][d + 2];
                        }
                    } else cov.add("volleyball_a random block hits");
                }
                if (before.volleyball && !before.volleyball_a && ref.random_state_ != random_before) {
                    cov.add("volleyball net contacts");
                    if (before.ball_vy != 0 && sign(s.ball_vy) == -sign(before.ball_vy)) cov.add("volleyball net deflections");
                }
                if (before.ping_pong && (sounds & ctg::sound_wall)) {
                    if (vx_flip && !(sounds & ctg::sound_paddle)) cov.add("ping-pong lower net reflections");
                    else if (before.ball_vy < 0 && s.ball_vy > 0) cov.add("ping-pong upper net/wall turns");
                }
                if (before.hockey_a) {
                    if (before.hockey_barrier_closed && !s.hockey_barrier_closed) cov.add("hockey_a barrier bounces (closed)");
                    else if (vx_flip && (sounds & ctg::sound_wall) && std::abs(ctg::hockey_x(s.ball_x) - 160) < 30) cov.add("hockey_a barrier bounces (open)");
                    if (!before.hockey_barrier_closed && s.hockey_barrier_closed) cov.add("hockey_a barrier closings");
                }
                if (hockey && vx_flip && (sounds & ctg::sound_wall) && (s.ball_x < 40 || s.ball_x > 280)) cov.add("hockey side wall bounces");
                if (hockey && !scoring_side_before && ref.hockey_scoring_side_) cov.add("hockey scoring side entries");
                if (before.doubles && (sounds & ctg::sound_paddle)) {
                    const int x = before.ball_x;
                    if (x > 60 && x < 260) {
                        if (hockey && !vx_flip) cov.add("hockey inner back hits");
                        else cov.add(hockey ? "hockey inner front hits" : "inner paddle hits");
                    }
                }
                if (o.mode && (sounds & ctg::event_player2_hit)) cov.add("ai paddle hits");
            }
            if (before.ice_hockey) {
                for (int p = 0; p < 2; ++p) {
                    if (ref.ice_velocity_[p] != 0) cov.add("ice moving frames");
                    if (ice_before[p] != 0 && ref.ice_velocity_[p] == 0 && ref.ice_remainder_[p] == 0 &&
                        (s.paddle_y[p] == ref.paddle_min(p) || s.paddle_y[p] == ref.paddle_max(p))) cov.add("ice limit stops");
                    if (std::abs(s.paddle_y[p] - before.paddle_y[p]) > 8 || std::abs(ref.ice_velocity_[p]) > 2048)
                        cov.add("fast ice frames (swept paddles)");
                }
                if (o.mode) cov.add("ice ai frames");
            }

            // ---- hardware
#ifdef RALLY_GAME
            hw.buttons0 = (direction[0] < 0 ? 1 : 0) | (direction[0] > 0 ? 2 : 0);
            // Player 2's buttons; the hardware must ignore them when the computer plays.
            hw.buttons1 = (buttons1_direction < 0 ? 1 : 0) | (buttons1_direction > 0 ? 2 : 0) | (pick(0, 3) << 2);
#else
            (void)buttons1_direction;
            hw.up0 = direction[0] < 0; hw.down0 = direction[0] > 0;
            hw.up1 = direction[1] < 0; hw.down1 = direction[1] > 0;
#endif
            hw.step = 1; tick(hw); hw.step = 0;
            unsigned clocks = 1;
            for (; hw.busy && clocks < 100000; ++clocks) tick(hw);
            if (clocks > max_clocks) max_clocks = clocks;
            if (hw.busy) { std::printf("game %u frame %u: step did not finish in 100000 clocks\n", game, frame); ++failures; }
            if (!same(hw, ref, opponent, difficulty, sounds, game, frame)) { ++failures; break; }
            if (s.winner != -1 && hw.winner_set) {
                // A few frames after the win, to check that nothing moves.
                for (int extra = 0; extra < 5 && failures == 0; ++extra) {
                    if (o.mode) direction[1] = opponent.step(ref.state(), difficulty.effective(o.mode), difficulty.effective(o.mode) == 1);
                    const ctg::TennisState quiet_before = ref.state();
                    const unsigned quiet = ref.step(input);
                    difficulty.advance(quiet_before, quiet & sound_mask);
                    hw.step = 1; tick(hw); hw.step = 0;
                    for (int guard = 0; hw.busy && guard < 100000; ++guard) tick(hw);
                    if (!same(hw, ref, opponent, difficulty, quiet, game, frame)) ++failures;
                }
                break;
            }
        }
        if (failures)
            std::printf("  options: id %u mode %u high_speed %d small %d/%d anti_stalemate %d movement %d endless %d ice %d win %u sensitivity %u\n",
                        o.id, o.mode, o.high_speed, o.small0, o.small1, o.anti_stalemate, o.movement_rebound, o.endless,
                        o.ice, o.winning_score, sens);
        cov.add("max clocks per step", 0);
        if (max_clocks > cov.count["max clocks per step"]) cov.count["max clocks per step"] = max_clocks;
        cov.add("games id " + std::to_string(o.id) + (o.mode ? " ai" : " human"));
        frames += frame;
        ++games;
    }
    unsigned combos = 0;
    for (int speed : {4, 8})
        for (int d = 0; d < 8; ++d) combos += vb_combo[speed][d] != 0;
    cov.add("volleyball_a (|vx|, d) table inputs covered (of 16)", combos);
#ifdef RALLY_GAME
    std::printf("rally_game (rally_opponent + tennis_logic) vs core.cpp glue + Opponent + TennisB\n");
#else
    std::printf("tennis_logic vs TennisB (player 2 directions from the C++ Opponent in AI games)\n");
#endif
    std::printf("%u games, %u frames, %u points, %u wins, %u failed\n", games, frames, points, wins, failures);
    std::printf("coverage:\n");
    for (const auto& [name, n] : cov.count) std::printf("  %-48s %u\n", name.c_str(), n);
    return failures ? 1 : 0;
}
