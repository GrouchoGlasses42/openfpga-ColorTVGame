// sim-rally-math: exhaustive checks of the rally modules' division-free
// arithmetic against the simulator's expressions.
//   - RTL functions (sim/rally_math_top.sv evaluates the text extracted from
//     rtl/tennis_logic.sv and rtl/rally_scene.sv): hockey_x / hockey_y for every
//     12-bit input, the 24-bit draw's % 3 and % 5, signed / 4, / 8 (16-bit) and
//     / 256 (13-bit), score digits for 0..255.
//   - Generated thresholds (localparams XLe<c> / XGe<c> / YGe<c> in
//     rtl/tennis_logic.sv and rtl/rally_opponent.sv): hockey_x(v) <= c <=> v <= XLe<c>
//     and hockey_x(v) >= c <=> v >= XGe<c> (likewise hockey_y) for every 12-bit v.
#include "Vrally_math_top.h"
#include "verilated.h"
#include "hockey_ball.h"
#include <cstdio>
#include <fstream>
#include <regex>
#include <sstream>
#include <string>

namespace {
int sext(unsigned value, int bits) { return static_cast<int>(value << (32 - bits)) >> (32 - bits); }

unsigned bad = 0;
void expect(bool ok, const char* what, long long input, long long got, long long want) {
    if (!ok && ++bad <= 10) std::printf("%s(%lld) = %lld, expected %lld\n", what, input, got, want);
}

// Returns the number of thresholds checked in the file.
unsigned check_thresholds(const char* path) {
    std::ifstream file(path);
    std::stringstream text;
    text << file.rdbuf();
    const std::string source = text.str();
    const std::regex item(R"(localparam logic signed \[11:0\] ([XY])(Le|Ge)(M?)(\d+) = (-?)12'sd(\d+);)");
    unsigned count = 0;
    for (std::sregex_iterator it(source.begin(), source.end(), item), last; it != last; ++it) {
        const bool x = (*it)[1] == "X", less = (*it)[2] == "Le";
        const int c = ((*it)[3] == "M" ? -1 : 1) * std::stoi((*it)[4]);
        const int t = ((*it)[5] == "-" ? -1 : 1) * std::stoi((*it)[6]);
        for (int v = -2048; v <= 2047; ++v) {
            const int mapped = x ? ctg::hockey_x(v) : ctg::hockey_y(v);
            const bool want = less ? mapped <= c : mapped >= c, got = less ? v <= t : v >= t;
            if (want != got && ++bad <= 10)
                std::printf("%s: %s threshold %s%s%d = %d wrong at %d\n", path, x ? "hockey_x" : "hockey_y",
                            x ? "X" : "Y", less ? "Le" : "Ge", c, t, v);
        }
        ++count;
    }
    std::printf("%s: %u thresholds checked over [-2048, 2047]\n", path, count);
    return count;
}
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vrally_math_top hw;
    for (int v = -2048; v <= 2047; ++v) {
        hw.v12 = v & 0xfff;
        hw.eval();
        expect(sext(hw.tennis_y, 12) == ctg::hockey_y(v), "tennis_logic hockey_y", v, sext(hw.tennis_y, 12), ctg::hockey_y(v));
        expect(sext(hw.scene_y, 12) == ctg::hockey_y(v), "rally_scene hockey_y", v, sext(hw.scene_y, 12), ctg::hockey_y(v));
        expect(sext(hw.scene_x, 12) == ctg::hockey_x(v), "rally_scene hockey_x", v, sext(hw.scene_x, 12), ctg::hockey_x(v));
    }
    for (unsigned v = 0; v < (1u << 24); ++v) {
        hw.v24 = v;
        hw.eval();
        expect(hw.mod3_out == v % 3, "mod3", v, hw.mod3_out, v % 3);
        expect(hw.mod5_out == v % 5, "mod5", v, hw.mod5_out, v % 5);
    }
    for (int v = -32768; v <= 32767; ++v) {
        hw.v16 = v & 0xffff;
        hw.eval();
        expect(sext(hw.div4_out, 16) == v / 4, "div4", v, sext(hw.div4_out, 16), v / 4);
        expect(sext(hw.div8_out, 16) == v / 8, "div8", v, sext(hw.div8_out, 16), v / 8);
    }
    for (int v = -4096; v <= 4095; ++v) {
        hw.v13 = v & 0x1fff;
        hw.eval();
        expect(sext(hw.div256_out, 13) == v / 256, "div256", v, sext(hw.div256_out, 13), v / 256);
    }
    for (unsigned v = 0; v < 256; ++v) {
        hw.v8 = v;
        hw.eval();
        const unsigned want = (v / 10 % 10) << 4 | v % 10;
        expect(hw.scene_digits == want, "score_digits", v, hw.scene_digits, want);
    }
    std::printf("functions: hockey_x/hockey_y 4096 inputs each, mod3/mod5 2^24, div4/div8 2^16, div256 2^13, "
                "score digits 256\n");
    const unsigned tennis = check_thresholds("/work/rtl/tennis_logic.sv");
    const unsigned opponent = check_thresholds("/work/rtl/rally_opponent.sv");
    if (tennis < 18 || opponent < 3) { std::printf("thresholds missing\n"); ++bad; }
    std::printf("%u wrong\n", bad);
    return bad ? 1 : 0;
}
