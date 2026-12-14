// rtl/savestate_apf.sv: the APF save / load handshake (as core_bridge_cmd drives
// it) and the dual-clock blob buffer, with the two real clocks (74.25 MHz
// bridge, 12.288 MHz core) and a model of savestate_ctrl on the core side.
//   save: start -> ack, busy; the core writes a pattern into the buffer and
//         reports done -> ok; the bridge reads back exactly that pattern.
//   load: the bridge writes a blob, load -> ack, busy; the core reads the blob
//         -> ok; a refused load (fail) -> err.
//   requests while busy are ignored.
#include "Vsavestate_apf.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <vector>

namespace {
Vsavestate_apf m;
// time in picoseconds; bridge 74.25 MHz (13468 ps), core 12.288 MHz (81380 ps)
constexpr std::uint64_t bridge_period = 13468, core_period = 81380;
std::uint64_t now = 0, next_bridge = 0, next_core = 0;
int failures = 0;

// core-side model state
enum class Core { Idle, Saving, Loading } core = Core::Idle;
unsigned core_k = 0, core_words = 0;
bool core_fail = false;
std::vector<std::uint32_t> core_seen;
std::uint32_t pattern(unsigned i) { return 0x9e3779b9u * (i + 1) ^ (i << 7); }

void core_edge() {
    // outputs for this edge from the model state
    m.done = 0;
    m.fail = 0;
    m.buf_we = 0;
    if (core == Core::Saving) {
        if (core_k < core_words) { m.buf_addr = core_k; m.buf_we = 1; m.buf_wdata = pattern(core_k); ++core_k; }
        else { m.done = 1; core = Core::Idle; }
    } else if (core == Core::Loading) {
        // registered read: the word for address k-1 is on buf_rdata now
        if (core_k > 0) core_seen.push_back(m.buf_rdata);
        if (core_k < core_words) { m.buf_addr = core_k; ++core_k; }
        else { m.done = 1; m.fail = core_fail; core = Core::Idle; }
    }
    m.clk_core = 1;
    m.eval();
    if (m.save_req) { core = Core::Saving; core_k = 0; }
    if (m.load_req) { core = Core::Loading; core_k = 0; core_seen.clear(); }
}

void step() {
    if (next_bridge <= next_core) {
        now = next_bridge;
        m.clk_74a = 1; m.eval();
        next_bridge += bridge_period;
        m.clk_74a = 0; m.eval();
    } else {
        now = next_core;
        core_edge();
        next_core += core_period;
        m.clk_core = 0; m.eval();
    }
}
void bridge_cycles(unsigned n) {
    const std::uint64_t until = next_bridge + n * bridge_period;
    while (next_bridge < until) step();
}

void bridge_write(std::uint32_t addr, std::uint32_t data) {
    m.bridge_addr = addr; m.bridge_wr_data = data; m.bridge_wr = 1;
    bridge_cycles(1);
    m.bridge_wr = 0;
}
std::uint32_t bridge_read(std::uint32_t addr) {
    m.bridge_addr = addr;
    bridge_cycles(2);   // registered read, then core_top's combinational mux
    return m.bridge_rd_data;
}

// core_bridge_cmd: hold the request until ack, then poll the result code
// (0 none, 1 busy, 2 ok, 3 err) like the host does.
int command(bool load) {
    (load ? m.savestate_load : m.savestate_start) = 1;
    unsigned guard = 0;
    while (!(load ? m.savestate_load_ack : m.savestate_start_ack)) { bridge_cycles(1); if (++guard > 1000) return -1; }
    bridge_cycles(1);
    (load ? m.savestate_load : m.savestate_start) = 0;
    // a second request while busy must be ignored
    m.savestate_start = 1; bridge_cycles(3); m.savestate_start = 0; bridge_cycles(3);
    for (guard = 0; guard < 2000000; ++guard) {
        bridge_cycles(1);
        const bool busy = load ? m.savestate_load_busy : m.savestate_start_busy;
        const bool ok = load ? m.savestate_load_ok : m.savestate_start_ok;
        const bool err = load ? m.savestate_load_err : m.savestate_start_err;
        if (!busy && (ok || err)) return ok ? 2 : 3;
    }
    return -1;
}

void check(bool c, const char* what) {
    if (!c) { std::printf("FAILED: %s\n", what); ++failures; }
}
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    constexpr unsigned words = 3889;
    m.size = words * 4;
    m.eval();
    bridge_cycles(10);
    check(m.savestate_addr == 0x40000000u && m.savestate_size == words * 4 && m.savestate_maxloadsize == words * 4,
          "address / size");

    // ---- save
    core_words = words;
    check(command(false) == 2, "save result ok");
    unsigned bad = 0;
    for (unsigned i = 0; i < words; ++i)
        if (bridge_read(0x40000000u + 4 * i) != pattern(i) && bad++ < 3) std::printf("  word %u differs\n", i);
    check(bad == 0, "blob read back over the bridge");
    check(core == Core::Idle, "one save only");

    // ---- load
    for (unsigned i = 0; i < words; ++i) bridge_write(0x40000000u + 4 * i, ~pattern(i) * 3u);
    core_fail = false;
    check(command(true) == 2, "load result ok");
    bad = 0;
    for (unsigned i = 0; i < words; ++i)
        if ((i >= core_seen.size() || core_seen[i] != ~pattern(i) * 3u) && bad++ < 3) std::printf("  word %u differs\n", i);
    check(core_seen.size() == words && bad == 0, "core read the blob the bridge wrote");

    // ---- refused load
    core_fail = true;
    check(command(true) == 3, "refused load gives err");
    core_fail = false;
    check(command(false) == 2, "save after a refused load");

    std::printf("savestate_apf: %s\n", failures ? "FAILED" : "ok");
    return failures ? 1 : 0;
}
