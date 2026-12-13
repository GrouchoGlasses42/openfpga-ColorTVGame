// Headless desktop backend: runs the Pocket frontend with scripted input and
// writes selected frames as BMP files. Usage:
//   ctvg-host [--frames N] [--dump F[,F...]] [--out DIR]
//             [--press FRAME:BUTTON[:LENGTH]]... [--set INDEX=VALUE]...
//             [--step N]   advance N frames per wait (simulates a slow device,
//                          exercising the frontend's frame skipping)
// Buttons: up down left right a b x y l1 r1 l2 r2 select start (prefix "p2." for port 2).
#include "platform.h"
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <set>
#include <string>
#include <vector>

namespace {
struct Press { unsigned frame, length, port; std::uint32_t key; };
unsigned total_frames = 600, frame = 0, step = 1;
std::set<unsigned> dumps;
std::string out_dir = ".";
std::vector<Press> presses;
std::uint32_t settings[platform::interact_count] = {};
std::uint16_t fb[platform::fb_width * platform::fb_height];
long long queued = 0;         // simulated audio FIFO level
unsigned underflows = 0, overflows = 0;
unsigned long long samples_total = 0;

std::uint32_t key_by_name(const std::string& name) {
    static const std::pair<const char*, std::uint32_t> keys[] = {
        {"up", platform::key_up}, {"down", platform::key_down}, {"left", platform::key_left},
        {"right", platform::key_right}, {"a", platform::key_a}, {"b", platform::key_b},
        {"x", platform::key_x}, {"y", platform::key_y}, {"l1", platform::key_l1}, {"r1", platform::key_r1},
        {"l2", platform::key_l2}, {"r2", platform::key_r2}, {"select", platform::key_select},
        {"start", platform::key_start}};
    for (const auto& [n, k] : keys) if (name == n) return k;
    std::fprintf(stderr, "unknown button: %s\n", name.c_str());
    std::exit(2);
}

void write_bmp(const std::string& path) {
    const unsigned w = platform::fb_width, h = platform::fb_height, row = (w * 3 + 3) & ~3u, size = 54 + row * h;
    std::vector<unsigned char> data(size, 0);
    auto put32 = [&](unsigned at, unsigned v) { for (int i = 0; i < 4; ++i) data[at + i] = (v >> (8 * i)) & 255; };
    data[0] = 'B'; data[1] = 'M'; put32(2, size); put32(10, 54); put32(14, 40);
    put32(18, w); put32(22, h); data[26] = 1; data[28] = 24; put32(34, row * h);
    for (unsigned y = 0; y < h; ++y)
        for (unsigned x = 0; x < w; ++x) {
            const std::uint16_t p = fb[y * w + x];
            unsigned char* out = &data[54 + (h - 1 - y) * row + 3 * x];
            out[2] = static_cast<unsigned char>(((p >> 11) & 31) * 255 / 31);
            out[1] = static_cast<unsigned char>(((p >> 5) & 63) * 255 / 63);
            out[0] = static_cast<unsigned char>((p & 31) * 255 / 31);
        }
    if (FILE* f = std::fopen(path.c_str(), "wb")) { std::fwrite(data.data(), 1, data.size(), f); std::fclose(f); }
    else std::fprintf(stderr, "cannot write %s\n", path.c_str());
}
}

namespace platform {
void init(int argc, char** argv) {
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        const char* value = i + 1 < argc ? argv[i + 1] : nullptr;
        if (!value) { std::fprintf(stderr, "missing value for %s\n", arg.c_str()); std::exit(2); }
        ++i;
        if (arg == "--step") step = std::max(1, std::atoi(value));
        else if (arg == "--frames") total_frames = static_cast<unsigned>(std::atoi(value));
        else if (arg == "--out") out_dir = value;
        else if (arg == "--dump") {
            for (const char* p = value; *p;) { dumps.insert(static_cast<unsigned>(std::strtoul(p, const_cast<char**>(&p), 10))); if (*p == ',') ++p; }
        } else if (arg == "--set") {
            unsigned index = 0, setting_value = 0;
            if (std::sscanf(value, "%u=%u", &index, &setting_value) != 2 || index >= interact_count) { std::fprintf(stderr, "bad --set %s\n", value); std::exit(2); }
            settings[index] = setting_value;
        } else if (arg == "--press") {
            unsigned at = 0, length = 1; char name[32] = {};
            const int n = std::sscanf(value, "%u:%31[^:]:%u", &at, name, &length);
            if (n < 2) { std::fprintf(stderr, "bad --press %s\n", value); std::exit(2); }
            std::string button = name; unsigned port = 0;
            if (button.rfind("p2.", 0) == 0) { port = 1; button = button.substr(3); }
            presses.push_back({at, length, port, key_by_name(button)});
        } else { std::fprintf(stderr, "unknown option %s\n", arg.c_str()); std::exit(2); }
    }
}
bool running() {
    if (frame < total_frames) return true;
    std::printf("frames=%u audio_samples=%llu (expected %u) underflows=%u overflows=%u\n",
                frame, samples_total, frame * 800, underflows, overflows);
    return false;
}
void wait_frame() {
    frame += step;
    // The Pocket drains 800 samples per 60 Hz frame from a 4095-entry FIFO.
    queued -= 800 * static_cast<long long>(step);
    if (queued < 0) { if (samples_total) ++underflows; queued = 0; }
}
std::uint32_t frame_counter() { return frame; }
std::uint32_t buttons(unsigned port) {
    std::uint32_t keys = 0;
    for (const auto& p : presses)
        if (p.port == port && frame >= p.frame && frame < p.frame + p.length) keys |= p.key;
    return keys;
}
std::uint32_t joystick(unsigned) { return 0x8080'8080u; }
std::uint32_t setting(unsigned index) { return index < interact_count ? settings[index] : 0; }
std::uint16_t* framebuffer() { return fb; }
void present() {
    if (dumps.count(frame)) {
        char name[64];
        std::snprintf(name, sizeof name, "/frame-%05u.bmp", frame);
        write_bmp(out_dir + name);
    }
}
unsigned audio_fill() { return static_cast<unsigned>(queued); }
void audio_push(const std::int16_t*, std::size_t frames) {
    samples_total += frames;
    queued += static_cast<long long>(frames);
    if (queued > 4095) { ++overflows; queued = 4095; }
}
std::uint64_t cycles() {
    using namespace std::chrono;
    return static_cast<std::uint64_t>(duration_cast<nanoseconds>(steady_clock::now().time_since_epoch()).count());
}
void log(const char* text) { std::fputs(text, stderr); }
}
