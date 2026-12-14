// audio_engine -> i2s_out, clock by clock. Decodes the I2S stream the way the
// Pocket does (SCLK = MCLK / 4 re-created edge-synchronous with MCLK, data
// latched on SCLK rising edges, LRCK low = left, one-bit I2S delay, 16 data
// bits then 16 spacer bits) and checks:
//   - MCLK is the core clock, LRCK is exactly 128 + 128 MCLK, LRCK and DAC
//     change only at bit-slot boundaries (every 4 MCLK, aligned to LRCK);
//   - the delay bit and the 15 spacer bits of every slot are 0;
//   - the decoded sample sequence is exactly the engine's sample sequence:
//     every sample sent once, in order, none dropped or repeated.
// Repeated for all 256 phases between the I2S counter and the frame pulse.
#include "Vaudio_i2s_top.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <random>
#include <vector>

namespace {
constexpr unsigned frame_clocks = 204800;

struct Sample { unsigned long long time; int left, right; };
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vaudio_i2s_top hw;
    std::mt19937 rng(48000);
    const auto pick = [&](int lo, int hi) { return std::uniform_int_distribution<int>(lo, hi)(rng); };

    unsigned long long decoded_total = 0, nonzero = 0, differing_channels = 0, errors = 0, mclk_errors = 0;
    unsigned max_latency = 0, min_latency = ~0u;
    for (unsigned phase = 0; phase < 256 && errors == 0; ++phase) {
        unsigned long long cycle = 0;
        std::vector<Sample> engine, decoded;
        unsigned long long first_frame = ~0ull;  // the strobe phase is set by the first frame pulse
        // Receiver state.
        long long edge = -1;         // tick at which the current LRCK level began
        bool lrck = false, dac = false, have_previous = false;
        unsigned bits = 0;
        int left = 0;
        bool left_valid = false;
        unsigned long long left_time = 0;

        auto tick = [&]() {
            hw.clk = 0; hw.eval();
            if (hw.audio_mclk != 0) ++mclk_errors;
            hw.clk = 1; hw.eval();
            if (hw.audio_mclk != 1) ++mclk_errors;
            ++cycle;
            if (hw.sample_strobe && cycle > first_frame)
                engine.push_back({cycle, static_cast<std::int16_t>(hw.sample_l), static_cast<std::int16_t>(hw.sample_r)});
            const bool new_lrck = hw.audio_lrck, new_dac = hw.audio_dac;
            if (have_previous && new_lrck != lrck) {
                if (edge >= 0 && cycle - edge != 128) {
                    std::printf("phase %u: LRCK level lasted %llu MCLK\n", phase, cycle - edge);
                    ++errors;
                }
                if (edge >= 0 && bits != 32) { std::printf("phase %u: %u bits in slot\n", phase, bits); ++errors; }
                edge = static_cast<long long>(cycle);
                bits = 0;
                if (!new_lrck) { left = 0; left_valid = false; left_time = cycle; }
            }
            if (edge >= 0) {
                const unsigned offset = static_cast<unsigned>(cycle - edge);
                if (have_previous && new_dac != dac && offset % 4 != 0) {
                    std::printf("phase %u: DAC changed mid-bit (offset %u)\n", phase, offset);
                    ++errors;
                }
                if (hw.audio_sclk != (offset % 4 >= 2)) { std::printf("phase %u: SCLK phase\n", phase); ++errors; }
                if (offset % 4 == 2) {               // SCLK rising edge: latch
                    const unsigned k = offset / 4;
                    ++bits;
                    static int word = 0;
                    if (k == 0) word = 0;
                    if (k >= 1 && k <= 16) word = (word << 1) | new_dac;
                    else if (new_dac) { std::printf("phase %u: spacer bit %u set\n", phase, k); ++errors; }
                    if (k == 16) {
                        const int value = static_cast<std::int16_t>(word);
                        if (!new_lrck) { left = value; left_valid = true; }
                        else if (left_valid) decoded.push_back({left_time, left, value});
                    }
                }
            }
            lrck = new_lrck; dac = new_dac; have_previous = true;
        };

        hw.frame = 0;
        hw.reset = 1; tick(); tick(); hw.reset = 0;
        for (unsigned i = 0; i < 1000 + phase; ++i) tick();
        hw.stereo = 1;
        for (unsigned f = 0; f < 6 && errors == 0; ++f) {
            hw.content_id = f < 3 ? 15 : pick(0, 16);
            hw.racing_start = f == 0;
            hw.racing_collision = f == 4;
            hw.racing_collision_x = pick(0, 320);
            hw.racing_bonus = f == 2;
            hw.racing_bonus_x = pick(0, 320);
            hw.game_events = static_cast<unsigned>(pick(0, 31));
            hw.game_shooting = hw.content_id == 14;
            hw.game_x = pick(0, 320);
            hw.racing_speed = pick(30, 233);
            hw.engine_x = pick(0, 320);
            hw.render_paused = 0;
            hw.render_preview = f == 3 || f == 5;   // menu preview frames play the demo tone
            hw.clear_demo = f == 5;
            hw.demo_events = f == 3 ? static_cast<unsigned>(pick(1, 31)) : 0;
            hw.demo_shooting = pick(0, 1);
            hw.demo_x = pick(0, 320);
            if (f == 0) first_frame = cycle + 1;
            hw.frame = 1; tick(); hw.frame = 0;
            for (unsigned c = 1; c < frame_clocks; ++c) tick();
        }
        // Match every decoded pair with the engine sample captured at its LRCK
        // falling edge: the last strobe before that edge.
        size_t e = 0;
        long long previous_index = -1;
        for (const auto& d : decoded) {
            while (e + 1 < engine.size() && engine[e + 1].time < d.time) ++e;
            if (engine.empty() || engine[e].time >= d.time) continue;   // before the first strobe: silence
            const auto& s = engine[e];
            if (previous_index >= 0 && static_cast<long long>(e) != previous_index + 1) {
                std::printf("phase %u: sample %zu sent after %lld (dropped or repeated)\n", phase, e, previous_index);
                ++errors;
                break;
            }
            previous_index = static_cast<long long>(e);
            if (s.left != d.left || s.right != d.right) {
                std::printf("phase %u: decoded %d,%d expected %d,%d\n", phase, d.left, d.right, s.left, s.right);
                ++errors;
                break;
            }
            const unsigned latency = static_cast<unsigned>(d.time - s.time);
            if (latency > max_latency) max_latency = latency;
            if (latency < min_latency) min_latency = latency;
            ++decoded_total;
            if (d.left || d.right) ++nonzero;
            if (d.left != d.right) ++differing_channels;
        }
        if (previous_index < static_cast<long long>(engine.size()) - 3) {
            std::printf("phase %u: only %lld of %zu engine samples sent\n", phase, previous_index + 1, engine.size());
            ++errors;
        }
    }
    if (mclk_errors) { std::printf("MCLK differs from clk %llu times\n", mclk_errors); ++errors; }
    std::printf("256 phases: %llu stereo samples decoded and matched (%llu nonzero, %llu with L != R), "
                "strobe-to-LRCK latency %u..%u MCLK, %llu errors\n",
                decoded_total, nonzero, differing_channels, min_latency, max_latency, errors);
    return errors ? 1 : 0;
}
