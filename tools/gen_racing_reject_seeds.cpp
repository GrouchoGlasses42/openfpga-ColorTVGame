// Finds Racing seeds whose std::mt19937 stream makes libstdc++'s
// uniform_int_distribution reject a draw (Lemire: retry while
// (raw * range) mod 2^32 < 2^32 % range), so sim/racing_test.cpp can cover the
// retry path of rtl/racing_logic.sv, which random seeds essentially never reach
// (probability ~1e-8 per draw). Prints one seed per case; the test hardcodes them.
//
//   g++ -std=c++17 -O2 -pthread tools/gen_racing_reject_seeds.cpp && ./a.out
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <random>
#include <thread>
#include <vector>

namespace {
struct Case {
    const char* name;
    unsigned range;                  // uniform_int_distribution value count
    std::vector<unsigned> positions; // stream positions drawn with that range (no earlier retry)
};

bool rejects(std::uint32_t raw, unsigned range) {
    const std::uint32_t threshold = static_cast<std::uint32_t>((1ull << 32) % range);
    return static_cast<std::uint32_t>(static_cast<std::uint64_t>(raw) * range) < threshold;
}
}

int main() {
    // Game seed (cmd_init), then start_racing_match(true) with the options below
    // from the default configuration. The game's random_ stream: positions 0, 1
    // are the two default reset() calls of retro_load_game / select_game(15)
    // (opponent_x, 181 values); then
    //  - spacious 1P, straight, one car: opponent_x (181 values) at every draw;
    //  - spacious 1P, zigzag, one car: set_zigzag's, start_racing_match's and
    //    reset_from_layout's reset(): opponent_x then randomize_path (189);
    //  - narrow 1P, zigzag, one car: the same with opponent_x (85) and
    //    randomize_path (81) (set_narrow draws nothing before zigzag_ is set).
    std::vector<unsigned> early;
    for (unsigned i = 0; i < 24; ++i) early.push_back(i);
    const std::vector<Case> cases = {
        {"spacious straight (181)", 181, early},
        {"spacious zigzag (189)", 189, {3, 5, 7}},
        {"narrow zigzag (81)", 81, {3, 5, 7}},
    };
    for (const auto& c : cases) {
        std::atomic<std::uint32_t> found{0};
        std::atomic<bool> done{false};
        std::vector<std::thread> threads;
        const unsigned count = 8;
        for (unsigned t = 0; t < count; ++t)
            threads.emplace_back([&, t] {
                for (std::uint64_t seed = t + 1; seed < (1ull << 32) && !done; seed += count) {
                    std::mt19937 engine(static_cast<std::uint32_t>(seed));
                    std::uint32_t raw[32];
                    for (unsigned i = 0; i <= c.positions.back(); ++i) raw[i] = engine();
                    for (unsigned p : c.positions)
                        if (rejects(raw[p], c.range)) {
                            if (!done.exchange(true)) found = static_cast<std::uint32_t>(seed);
                            break;
                        }
                }
            });
        for (auto& thread : threads) thread.join();
        std::printf("%s: seed 0x%08x\n", c.name, found.load());
    }
}
