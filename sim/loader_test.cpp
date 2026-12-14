// Feeds .ctg files through rtl/ctg_loader.sv the way the Pocket bridge writes
// them (big-endian 32-bit words from address 0) and checks the decoded game ID:
// the simulator's 17 shipped files, plus invalid and replaced files.
#include "Vctg_loader.h"
#include "verilated.h"
#include <cstdio>
#include <dirent.h>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

namespace {
void tick(Vctg_loader& hw) { hw.clk = 0; hw.eval(); hw.clk = 1; hw.eval(); }

void load(Vctg_loader& hw, const std::vector<unsigned char>& bytes) {
    for (std::size_t offset = 0; offset < bytes.size(); offset += 4) {
        unsigned word = 0;
        for (int i = 0; i < 4; ++i)
            word |= (offset + i < bytes.size() ? bytes[offset + i] : 0u) << (24 - 8 * i);
        hw.bridge_addr = static_cast<unsigned>(offset);
        hw.bridge_wr_data = word;
        hw.bridge_wr = 1; tick(hw); hw.bridge_wr = 0; tick(hw);
    }
}

// The simulator's own rule: exactly "CTG1" + one ID byte 0..16.
int expected(const std::vector<unsigned char>& b) {
    return b.size() == 5 && b[0] == 'C' && b[1] == 'T' && b[2] == 'G' && b[3] == '1' && b[4] <= 16 ? b[4] : -1;
}
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vctg_loader hw;
    hw.bridge_wr = 0; tick(hw);
    unsigned checked = 0, failed = 0;
    const auto check = [&](const std::string& name, const std::vector<unsigned char>& bytes) {
        load(hw, bytes);
        const int want = expected(bytes), got = hw.game_valid ? hw.game_id : -1;
        ++checked;
        if (want != got) { ++failed; std::printf("%s: got %d expected %d\n", name.c_str(), got, want); }
    };
    const std::string dir = "third_party/color-tv-game-simulator/content";
    DIR* d = opendir(dir.c_str());
    unsigned files = 0;
    for (dirent* e; d && (e = readdir(d));) {
        const std::string name = e->d_name;
        if (name.size() < 4 || name.substr(name.size() - 4) != ".ctg") continue;
        std::ifstream in(dir + "/" + name, std::ios::binary);
        check(name, std::vector<unsigned char>(std::istreambuf_iterator<char>(in), {}));
        ++files;
    }
    if (d) closedir(d);
    check("bad magic", {'C', 'T', 'G', '2', 3});
    check("id 17", {'C', 'T', 'G', '1', 17});
    check("id 255", {'C', 'T', 'G', '1', 255});
    check("valid after invalid", {'C', 'T', 'G', '1', 16});
    check("bad magic after valid", {'X', 'T', 'G', '1', 4});
    check("id 0", {'C', 'T', 'G', '1', 0});
    std::printf("%u shipped .ctg files, %u loads checked, %u failed\n", files, checked, failed);
    return failed || files != 17 ? 1 : 0;
}
