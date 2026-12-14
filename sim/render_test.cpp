// Compares the hardware rally renderer (rtl/rally_scene.sv + rtl/rally_render.sv)
// pixel for pixel with the simulator's Renderer::render_tennis, for every rally
// game (content IDs 0-13, ice hockey on and off, barrier open and closed):
// edge cases, random states, and states sampled from real play.
#include "Vrender_test_top.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <random>
#include <utility>
#include <algorithm>
#include <vector>

// Test-only access to TennisB's private state; the class layout is unchanged.
#define private public
#include "tennis_b.h"
#undef private
#include "game_catalog.h"
#include "renderer.h"
#include "hockey_ball.h"

namespace {
struct Case {
    ctg::TennisB game;
    bool show_score;
    const char* source;
};

void tick(Vrender_test_top& hw) {
    hw.clk = 0; hw.eval();
    hw.clk = 1; hw.eval();
}

unsigned compare(Vrender_test_top& hw, const Case& c, unsigned index) {
    const auto& s = c.game.state_;
    ctg::Renderer reference;
    reference.render_tennis(c.game, c.show_score);

    unsigned id = 0;
    for (; id < 14; ++id) {
        const auto g = ctg::make_rally_game(id).state_;
        if (g.doubles == s.doubles && g.hockey == s.hockey && g.volleyball == s.volleyball && g.tennis_a == s.tennis_a &&
            g.hockey_a == s.hockey_a && g.volleyball_a == s.volleyball_a && g.ping_pong == s.ping_pong) break;
    }
    hw.game_id = id;
    hw.ice_hockey = s.ice_hockey;
    hw.hockey_barrier_closed = s.hockey_barrier_closed;
    hw.paddle0_y = s.paddle_y[0] & 0xfff;
    hw.paddle1_y = s.paddle_y[1] & 0xfff;
    hw.ball_x = s.ball_x & 0xfff;
    hw.ball_y = s.ball_y & 0xfff;
    hw.small_paddle0 = s.small_paddle[0];
    hw.small_paddle1 = s.small_paddle[1];
    hw.serve_wait = s.serve_wait != 0;
    hw.winner_set = s.winner != -1;
    hw.show_score = c.show_score;
    hw.score0 = std::min(s.score[0], 255u);
    hw.score1 = std::min(s.score[1], 255u);
    tick(hw);
    unsigned mismatches = 0;
    for (unsigned y = 0; y < 240; ++y)
        for (unsigned x = 0; x < 320; ++x) {
            hw.x = x;
            hw.y = y;
            hw.eval();
            const unsigned expected = reference.pixels[y * 320 + x] & 0xffffff;
            if (hw.rgb != expected) {
                if (mismatches < 5)
                    std::printf("case %u (%s, id %u ice %d barrier %d paddles %d %d ball %d,%d serve %u winner %d "
                                "score %u-%u show %d): pixel %u,%u hw %06x expected %06x\n",
                                index, c.source, id, s.ice_hockey, s.hockey_barrier_closed, s.paddle_y[0], s.paddle_y[1],
                                s.ball_x, s.ball_y, s.serve_wait, s.winner, s.score[0], s.score[1], c.show_score, x, y,
                                hw.rgb, expected);
                ++mismatches;
            }
        }
    return mismatches ? 1 : 0;
}

ctg::TennisB game_with(unsigned id, bool ice, bool closed, int paddle0, int paddle1, int ball_x, int ball_y,
                       bool small0, bool small1, unsigned serve_wait, int winner, unsigned score0, unsigned score1) {
    ctg::TennisB game = ctg::make_rally_game(id);
    game.set_ice_hockey(ice);
    auto& s = game.state_;
    s.hockey_barrier_closed = closed;
    s.paddle_y = {paddle0, paddle1};
    s.small_paddle = {small0, small1};
    s.ball_x = ball_x;
    s.ball_y = ball_y;
    s.serve_wait = serve_wait;
    s.winner = winner;
    s.score = {score0, score1};
    return game;
}
}

// rally_scene's hockey_x / hockey_y (reciprocal multiplies), paddle rows and
// score digits for every input value: 12-bit positions, scores 0..255.
unsigned check_arithmetic(Vrender_test_top& hw) {
    unsigned bad = 0;
    const auto rows = [](int centre, bool small) {
        int top = ctg::hockey_y(centre) - (small ? 8 : 16), bottom = top + (small ? 16 : 32);
        top = std::max(top, 20);
        bottom = std::min(bottom, 220);
        if (bottom <= top) top = bottom = 0;
        return std::make_pair(top & 0xff, bottom & 0xff);
    };
    hw.game_id = 0;
    hw.small_paddle0 = 0;
    hw.small_paddle1 = 1;
    for (int v = -2048; v <= 2047; ++v) {
        const unsigned score = static_cast<unsigned>(v) & 0xff;
        hw.ball_x = hw.ball_y = hw.paddle0_y = hw.paddle1_y = v & 0xfff;
        hw.score0 = score;
        hw.score1 = 255 - score;
        tick(hw);
        const auto sext = [](unsigned value) { return static_cast<int>(value << 20) >> 20; };
        const auto r0 = rows(v, false), r1 = rows(v, true);
        const bool ok = sext(hw.ball_left) == ctg::hockey_x(v) - 3 && sext(hw.ball_top) == ctg::hockey_y(v) - 2 &&
                        hw.paddle0_top == unsigned(r0.first) && hw.paddle0_bottom == unsigned(r0.second) &&
                        hw.paddle1_top == unsigned(r1.first) && hw.paddle1_bottom == unsigned(r1.second) &&
                        hw.score0_ones == score % 10 && hw.score0_tens == score / 10 % 10 &&
                        hw.score1_ones == (255 - score) % 10 && hw.score1_tens == (255 - score) / 10 % 10;
        if (!ok && ++bad <= 5)
            std::printf("arithmetic: input %d: ball %d,%d paddles %u-%u %u-%u scores %u%u %u%u\n", v, sext(hw.ball_left),
                        sext(hw.ball_top), hw.paddle0_top, hw.paddle0_bottom, hw.paddle1_top, hw.paddle1_bottom,
                        hw.score0_tens, hw.score0_ones, hw.score1_tens, hw.score1_ones);
    }
    std::printf("scene arithmetic: 4096 positions, 256 scores, %u wrong\n", bad);
    return bad;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vrender_test_top hw;
    if (check_arithmetic(hw)) return 1;
    std::mt19937 rng(12345);
    const auto pick = [&](int lo, int hi) { return std::uniform_int_distribution<int>(lo, hi)(rng); };
    const int min_paddle = ctg::TennisB::paddle_min_for_size(false), max_paddle = ctg::TennisB::paddle_max_for_size(false);
    std::vector<Case> cases;
    for (unsigned id = 0; id < 14; ++id)
        for (int variant = 0; variant < 4; ++variant) {
            const bool ice = variant & 1, closed = variant & 2;
            if ((ice || closed) && !(id >= 4 && id <= 7) && variant != 0) continue;
            // Edge cases: paddle limits, small paddles, every score layout, ball at and beyond the edges
            // (the hockey puck changes colour at x 35 and 285).
            const struct { int p0, p1, bx, by; bool s0, s1; unsigned wait; int winner; unsigned sc0, sc1; bool show; } edges[] = {
                {min_paddle, max_paddle, 160, 120, false, false, 0, -1, 0, 0, true},
                {max_paddle, min_paddle, 0, 0, true, true, 0, -1, 0, 0, true},
                {120, 120, 160, 120, false, false, 130, -1, 9, 10, true},
                {120, 120, 160, 120, false, false, 130, -1, 19, 20, true},
                {120, 120, 160, 120, false, false, 0, 1, 15, 99, true},
                {120, 120, 160, 120, false, false, 1, -1, 100, 255, true},
                {120, 120, 160, 120, false, false, 0, 0, 15, 3, false},
                {-300, 600, -20, -20, false, true, 0, -1, 0, 0, true},
                {120, 120, 319, 239, false, false, 0, -1, 0, 0, true},
                {120, 120, 340, 260, false, false, 0, -1, 0, 0, true},
                {120, 120, -3, 100, false, false, 0, -1, 0, 0, true},
                {120, 120, -2, 100, false, false, 0, -1, 0, 0, true},
                {120, 120, 323, 100, false, false, 0, -1, 0, 0, true},
                {120, 120, 324, 100, false, false, 0, -1, 0, 0, true},
                {100, 140, 160, 300, true, false, 0, -1, 0, 0, true},
            };
            for (const auto& e : edges)
                cases.push_back({game_with(id, ice, closed, e.p0, e.p1, e.bx, e.by, e.s0, e.s1, e.wait, e.winner, e.sc0, e.sc1),
                                 e.show, "edge"});
            for (int i = 0; i < 40; ++i)
                cases.push_back({game_with(id, ice, closed, pick(min_paddle - 20, max_paddle + 20), pick(min_paddle - 20, max_paddle + 20),
                                           pick(-60, 380), pick(-40, 280), pick(0, 1) == 1, pick(0, 1) == 1,
                                           static_cast<unsigned>(pick(0, 1) ? pick(1, 130) : 0), pick(-1, 1),
                                           static_cast<unsigned>(pick(0, 3) ? pick(0, 30) : pick(0, 255)),
                                           static_cast<unsigned>(pick(0, 3) ? pick(0, 30) : pick(0, 255))),
                                 pick(0, 3) != 0, "random"});
        }
    // States from real play: each game with random options and following players, sampled.
    for (unsigned id = 0; id < 14; ++id)
        for (int round = 0; round < 3; ++round) {
            ctg::TennisB game = ctg::make_rally_game(id);
            game.set_ice_hockey(pick(0, 1));
            game.set_options(pick(0, 1), {pick(0, 3) == 0, pick(0, 3) == 0});
            game.set_winning_score(pick(3, 15));
            game.reset();
            unsigned samples = 0;
            for (int frame = 0; frame < 20000 && game.state_.winner == -1 && samples < 60; ++frame) {
                ctg::TennisInput input;
                const auto& s = game.state_;
                const int t0 = s.ball_y + pick(-20, 20) - s.paddle_y[0], t1 = s.ball_y + pick(-20, 20) - s.paddle_y[1];
                input.left = pick(0, 9) ? (t0 > 4) - (t0 < -4) : pick(-1, 1);
                input.right = pick(0, 9) ? (t1 > 4) - (t1 < -4) : pick(-1, 1);
                const unsigned sounds = game.step(input);
                if ((sounds && pick(0, 9) == 0) || pick(0, 400) == 0) {
                    cases.push_back({game, pick(0, 7) != 0, "play"});
                    ++samples;
                }
            }
            cases.push_back({game, true, "play"});
        }
    unsigned failed = 0;
    for (unsigned i = 0; i < cases.size(); ++i) failed += compare(hw, cases[i], i);
    std::printf("%zu cases, %u failed\n", cases.size(), failed);
    return failed ? 1 : 0;
}
