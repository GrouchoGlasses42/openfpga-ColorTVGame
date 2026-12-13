// Minimal libretro frontend that runs the Color TV-Game Simulator core
// (third_party/color-tv-game-simulator, plus patches/) on the Pocket's RISC-V SoC.
#include "libretro.h"
#include "platform.h"
#include "settings.h"
#include <algorithm>
#include <array>
#include <cstdio>

// From patches/0001: when set, retro_run advances logic and audio without drawing.
extern bool ctvg_skip_video;

namespace {
// Frame skipping: game logic always advances once per displayed 60 Hz frame; when
// a drawn frame takes longer than one frame, the missed frames are caught up with
// logic-only steps (at most this many per loop, so a slow patch cannot snowball).
constexpr unsigned max_catch_up = 4;

constexpr unsigned core_width = 320, core_height = 240;
constexpr unsigned players = 2;

std::array<std::uint32_t, players> pad{};             // RetroPad bitmask per port
std::array<std::array<std::int16_t, 2>, players> stick{}; // left stick x, y
std::array<std::array<bool, 2>, players> stick_live{};    // axis seen near center once
bool logged_unknown[128] = {};

std::uint32_t retropad_from_apf(std::uint32_t keys) {
    std::uint32_t r = 0;
    const auto map = [&](std::uint32_t key, unsigned id) { if (keys & key) r |= 1u << id; };
    map(platform::key_up, RETRO_DEVICE_ID_JOYPAD_UP);
    map(platform::key_down, RETRO_DEVICE_ID_JOYPAD_DOWN);
    map(platform::key_left, RETRO_DEVICE_ID_JOYPAD_LEFT);
    map(platform::key_right, RETRO_DEVICE_ID_JOYPAD_RIGHT);
    map(platform::key_a, RETRO_DEVICE_ID_JOYPAD_A);
    map(platform::key_b, RETRO_DEVICE_ID_JOYPAD_B);
    map(platform::key_x, RETRO_DEVICE_ID_JOYPAD_X);
    map(platform::key_y, RETRO_DEVICE_ID_JOYPAD_Y);
    // The core uses L2/R2 for the Racing gear lever; the handheld only has L1/R1.
    map(platform::key_l1, RETRO_DEVICE_ID_JOYPAD_L2);
    map(platform::key_r1, RETRO_DEVICE_ID_JOYPAD_R2);
    map(platform::key_l2, RETRO_DEVICE_ID_JOYPAD_L2);
    map(platform::key_r2, RETRO_DEVICE_ID_JOYPAD_R2);
    map(platform::key_l3, RETRO_DEVICE_ID_JOYPAD_L3);
    map(platform::key_r3, RETRO_DEVICE_ID_JOYPAD_R3);
    map(platform::key_select, RETRO_DEVICE_ID_JOYPAD_SELECT);
    map(platform::key_start, RETRO_DEVICE_ID_JOYPAD_START);
    return r;
}

// APF stick axes are unsigned bytes centred on 0x80. An axis is ignored until it
// has been seen near centre once, so a controller without sticks (which may report
// 0x00 or 0xFF) never produces phantom movement.
std::int16_t axis(std::uint32_t joy, unsigned shift, bool& live) {
    const int value = static_cast<int>((joy >> shift) & 0xFF) - 0x80;
    if (!live) {
        if (value > -16 && value < 16) live = true;
        else return 0;
    }
    return static_cast<std::int16_t>(std::clamp(value * 256, -32768, 32767));
}

void input_poll() {
    const bool sticks = settings::enabled(settings::analog_sticks);
    for (unsigned port = 0; port < players; ++port) {
        pad[port] = retropad_from_apf(platform::buttons(port));
        const std::uint32_t joy = platform::joystick(port);
        stick[port][0] = sticks ? axis(joy, 0, stick_live[port][0]) : 0;
        stick[port][1] = sticks ? axis(joy, 8, stick_live[port][1]) : 0;
    }
}

std::int16_t input_state(unsigned port, unsigned device, unsigned index, unsigned id) {
    if (port >= players) return 0;
    switch (device) {
    case RETRO_DEVICE_JOYPAD:
        if (id == RETRO_DEVICE_ID_JOYPAD_MASK) return static_cast<std::int16_t>(pad[port] & 0xFFFF);
        return id < 16 ? static_cast<std::int16_t>((pad[port] >> id) & 1) : 0;
    case RETRO_DEVICE_ANALOG:
        if (index == RETRO_DEVICE_INDEX_ANALOG_LEFT && id <= RETRO_DEVICE_ID_ANALOG_Y) return stick[port][id];
        return 0;
    default:
        return 0; // no keyboard on the Pocket
    }
}

inline std::uint16_t rgb565(std::uint32_t p) {
    return static_cast<std::uint16_t>(((p >> 8) & 0xF800) | ((p >> 5) & 0x07E0) | ((p >> 3) & 0x001F));
}

std::uint64_t convert_cycles = 0; // time spent in video_refresh during the last frame
bool discard_video = false;       // Diagnostics "Pattern + game": run the core, drop its picture

void video_refresh(const void* data, unsigned width, unsigned height, std::size_t pitch) {
    if (!data || width != core_width || height != core_height || discard_video) return;
    const std::uint64_t start = platform::cycles();
    // Measured on the Pocket, every loop iteration costs ~10 cycles whatever the
    // memory, so the work per pixel is what matters. Pixels go in pairs, one
    // 32-bit store each, and the game's large single-colour areas make most pairs
    // repeat the previous one: then the converted value is reused (one compare).
    // Rows are 4-byte aligned: fb_width is even, the framebuffer base is aligned.
    static_assert(platform::fb_width % 2 == 0, "pairs of pixels per word");
    constexpr unsigned pairs = platform::fb_width / 2;
    auto* out = reinterpret_cast<std::uint32_t*>(platform::framebuffer());
    const auto* src = static_cast<const std::uint8_t*>(data);
    for (unsigned y = 0; y < core_height; ++y) {
        const auto* row = reinterpret_cast<const std::uint32_t*>(src + y * pitch);
        std::uint32_t* dst = out + y * pairs;
        std::uint32_t previous_a = ~row[1], previous_b = 0, value = 0; // forces the first conversion
        for (unsigned i = 0; i < pairs; ++i) {
#if CTVG_FB_WIDTH == 320
            // Framebuffer column x shows core column x + 1 (core columns 0 and 319 dropped).
            const std::uint32_t a = row[2 * i + 1], b = row[2 * i + 2];
#else
            // Nearest-neighbour resample to the SoC's default width.
            const std::uint32_t a = row[2 * i * core_width / platform::fb_width],
                                b = row[(2 * i + 1) * core_width / platform::fb_width];
#endif
            if ((a ^ previous_a) | (b ^ previous_b)) {
                previous_a = a;
                previous_b = b;
                // Little-endian: the left pixel is the low half-word.
                value = rgb565(a) | static_cast<std::uint32_t>(rgb565(b)) << 16;
            }
            dst[i] = value;
        }
    }
    convert_cycles = platform::cycles() - start;
}

void audio_batch_push(const std::int16_t* data, std::size_t frames) {
    // Keep roughly two frames queued; drop samples rather than overflow the FIFO.
    constexpr unsigned capacity = 4095;
    const unsigned fill = platform::audio_fill();
    const std::size_t room = fill < capacity ? capacity - fill : 0;
    platform::audio_push(data, std::min(frames, room));
}
std::size_t audio_batch(const std::int16_t* data, std::size_t frames) {
    audio_batch_push(data, frames);
    return frames;
}
void audio_sample(std::int16_t left, std::int16_t right) {
    const std::int16_t frame[2] = {left, right};
    audio_batch_push(frame, 1);
}

bool environment(unsigned cmd, void* data) {
    switch (cmd & ~RETRO_ENVIRONMENT_EXPERIMENTAL) {
    case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME:
    case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2:
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS:
    case RETRO_ENVIRONMENT_SET_VARIABLES:
        return true;
    case RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION:
        *static_cast<unsigned*>(data) = 2;
        return true;
    case RETRO_ENVIRONMENT_GET_VARIABLE: {
        auto* variable = static_cast<retro_variable*>(data);
        variable->value = settings::core_option(variable->key);
        return variable->value != nullptr;
    }
    case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT:
        return *static_cast<const retro_pixel_format*>(data) == RETRO_PIXEL_FORMAT_XRGB8888;
    case RETRO_ENVIRONMENT_SET_MESSAGE: {
        const auto* message = static_cast<const retro_message*>(data);
        platform::log("[core] ");
        platform::log(message->msg);
        platform::log("\n");
        return true;
    }
    case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:     // no persistence yet (see README)
    case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
    case RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE:
    case RETRO_ENVIRONMENT_SET_VARIABLE:
        return false;
    default: {
        const unsigned plain = cmd & ~RETRO_ENVIRONMENT_EXPERIMENTAL;
        if (plain < sizeof logged_unknown && !logged_unknown[plain]) {
            logged_unknown[plain] = true;
            char text[64];
            std::snprintf(text, sizeof text, "[frontend] unhandled environment %u\n", cmd);
            platform::log(text);
        }
        return false;
    }
    }
}

constexpr std::uint16_t white = 0xFFFF, black = 0x0000, red = 0xF800, green = 0x07E0, blue = 0x001F, yellow = 0xFFE0;

// 3x5 digits plus '%' (index 10), drawn at `scale` (default 2x).
void draw_glyph(unsigned index, unsigned x0, unsigned y0, std::uint16_t color, unsigned scale = 2,
                std::uint16_t background = black) {
    static constexpr std::uint16_t glyphs[11] = {
        0x7B6F, 0x2C97, 0x73E7, 0x73CF, 0x5BC9, 0x79CF, 0x79EF, 0x7249, 0x7BEF, 0x7BCF, 0x52A5};
    std::uint16_t* fb = platform::framebuffer();
    for (unsigned row = 0; row < 5; ++row)
        for (unsigned col = 0; col < 3; ++col) {
            const bool on = glyphs[index] >> (14 - row * 3 - col) & 1;
            for (unsigned dy = 0; dy < scale; ++dy)
                for (unsigned dx = 0; dx < scale; ++dx)
                    fb[(y0 + row * scale + dy) * platform::fb_width + x0 + col * scale + dx] = on ? color : background;
        }
}
// Draws "NNN%" with a black background; returns the x after it.
unsigned draw_percent(unsigned value, unsigned x, unsigned y, std::uint16_t color) {
    value = std::min(value, 999u);
    const unsigned digits[3] = {value / 100, value / 10 % 10, value % 10};
    for (unsigned i = 0; i < 3; ++i, x += 8)
        if (i == 2 || digits[i] || (i == 1 && digits[0])) draw_glyph(digits[i], x, y, color);
        else draw_glyph(8, x, y, black); // blank
    draw_glyph(10, x, y, color);
    return x + 12;
}

// Draws an unsigned number right-aligned in `digits` 2x glyph cells.
void draw_number(unsigned value, unsigned digits, unsigned x, unsigned y, std::uint16_t color,
                 std::uint16_t background = black) {
    for (unsigned i = 0; i < digits; ++i) {
        const unsigned cell = digits - 1 - i;
        if (i == 0 || value) draw_glyph(value % 10, x + cell * 8, y, color, 2, background);
        else draw_glyph(8, x + cell * 8, y, background, 2, background);
        value /= 10;
    }
}

// Load bar along the top edge: width = share of the 60 Hz frame budget used by
// the previous frame (full width = 100%); green < 75%, yellow < 100%, red beyond.
// Below it: drawn-frame time, picture-conversion time (both in % of a frame),
// and the share of frames that were drawn (100% = 60 fps).
void draw_load(std::uint64_t used, std::uint64_t convert, unsigned drawn_percent) {
    std::uint16_t* fb = platform::framebuffer();
    const std::uint64_t budget = platform::cycles_per_frame;
    const unsigned w = platform::fb_width;
    const unsigned filled = static_cast<unsigned>(std::min<std::uint64_t>(w, used * w / budget));
    const std::uint16_t color = used < budget * 3 / 4 ? green : used < budget ? yellow : red;
    for (unsigned y = 0; y < 3; ++y)
        for (unsigned x = 0; x < w; ++x) fb[y * w + x] = x < filled ? color : (x % 32 == 0 ? white : black);
    unsigned x = draw_percent(static_cast<unsigned>(used * 100 / budget), 2, 5, color);
    x = draw_percent(static_cast<unsigned>(convert * 100 / budget), x + 6, 5, white);
    draw_percent(drawn_percent, x + 6, 5, 0x07FF);
}

// Static pattern for checking the video path: border, a 1-px vertical line every
// 8 columns (every 32nd red), a horizontal line every 16 rows, colour bars, and
// markers on the first and last column. Any horizontal shift, doubled or missing
// column shows up as uneven line spacing.
void draw_test_pattern() {
    std::uint16_t* fb = platform::framebuffer();
    const unsigned w = platform::fb_width, h = platform::fb_height;
    constexpr std::uint16_t bars[8] = {white, yellow, 0x07FF, green, 0xF81F, red, blue, black};
    for (unsigned y = 0; y < h; ++y)
        for (unsigned x = 0; x < w; ++x) {
            std::uint16_t c = 0x2104; // dark gray
            if (y >= 180 && y < 220) c = bars[x * 8 / w];
            else if (x % 8 == 0) c = x % 32 == 0 ? red : white;
            else if (y % 16 == 0) c = 0x8410;
            if (x == 0 || y == 0 || x == w - 1 || y == h - 1) c = x == 0 ? green : x == w - 1 ? blue : white;
            // Fine-detail strip (rows 120-159): alternating 1-px columns, a 1-px
            // checkerboard, then 1x digits (drawn below).
            if (y >= 120 && y < 160 && x > 0 && x < w - 1) {
                if (x < w / 3) c = x % 2 ? white : black;
                else if (x < 2 * w / 3) c = (x + y) % 2 ? white : black;
                else c = 0x2104;
            }
            fb[y * w + x] = c;
        }
    for (unsigned row = 0; row < 5; ++row)
        for (unsigned i = 0; i < 10 && 2 * w / 3 + 4 + (i + 1) * 4 < w - 1; ++i)
            draw_glyph(i, 2 * w / 3 + 4 + i * 4, 122 + row * 7, white, 1, 0x2104);
}

// True while the current frame is still in progress (also bounded by one frame
// of cycles, so the desktop build, whose frame counter never moves mid-frame, returns).
bool same_frame(std::uint32_t frame, std::uint64_t start) {
    return platform::frame_counter() == frame && platform::cycles() - start < platform::cycles_per_frame;
}

// Saturates SDRAM with the kind of traffic the core generates (large stores and
// copies), until the next frame starts. Accesses are volatile so the compiler
// cannot drop them (the buffers are otherwise never read).
std::uint32_t load_buffer[2][320 * 240];
void memory_load_until_next_frame() {
    volatile std::uint32_t* a = load_buffer[0];
    volatile std::uint32_t* b = load_buffer[1];
    const std::uint32_t frame = platform::frame_counter();
    const std::uint64_t start = platform::cycles();
    std::uint32_t value = 0;
    while (same_frame(frame, start)) {
        for (unsigned i = 0; i < 320 * 240; ++i) {
            a[i] = ++value;
            if ((i & 1023) == 0 && !same_frame(frame, start)) return;
        }
        for (unsigned i = 0; i < 320 * 240; ++i) {
            b[i] = a[i];
            if ((i & 1023) == 0 && !same_frame(frame, start)) return;
        }
    }
}

// Diagnostics "Memory benchmark": average CPU cycles per access, times 10, for
//   1 read 32-bit, 64 KB buffer (larger than the 4 KB data cache)
//   2 write 32-bit, 64 KB buffer
//   3 write 16-bit, 64 KB buffer
//   4 read 32-bit, 2 KB buffer (fits in the cache)
//   5 write 32-bit, 2 KB buffer
//   6 read 32-bit, framebuffer
//   7 write 32-bit, framebuffer
//   8 copy 32-bit (read + write per word), 64 KB to 64 KB
// Loop overhead is included (a few cycles per access).
void run_memory_benchmark() {
    constexpr unsigned large = 16384, small = 512, total = 65536;
    volatile std::uint32_t* big = load_buffer[0];
    volatile std::uint32_t* dst = load_buffer[1];
    volatile std::uint16_t* big16 = reinterpret_cast<volatile std::uint16_t*>(load_buffer[1]);
    volatile std::uint32_t* fb = reinterpret_cast<volatile std::uint32_t*>(platform::framebuffer());
    std::uint32_t sink = 0;
    unsigned results[8];
    const auto time = [](auto&& body) {
        const std::uint64_t t = platform::cycles();
        body();
        return static_cast<unsigned>((platform::cycles() - t) * 10 / total);
    };
    results[0] = time([&] { for (unsigned r = 0; r < total / large; ++r) for (unsigned i = 0; i < large; ++i) sink += big[i]; });
    results[1] = time([&] { for (unsigned r = 0; r < total / large; ++r) for (unsigned i = 0; i < large; ++i) big[i] = i; });
    results[2] = time([&] { for (unsigned r = 0; r < total / (2 * large); ++r) for (unsigned i = 0; i < 2 * large; ++i) big16[i] = static_cast<std::uint16_t>(i); });
    results[3] = time([&] { for (unsigned r = 0; r < total / small; ++r) for (unsigned i = 0; i < small; ++i) sink += big[i]; });
    results[4] = time([&] { for (unsigned r = 0; r < total / small; ++r) for (unsigned i = 0; i < small; ++i) big[i] = i; });
    results[5] = time([&] { for (unsigned r = 0; r < total / large; ++r) for (unsigned i = 0; i < large; ++i) sink += fb[i]; });
    results[6] = time([&] { for (unsigned r = 0; r < total / large; ++r) for (unsigned i = 0; i < large; ++i) fb[i] = 0x21042104u; });
    results[7] = time([&] { for (unsigned r = 0; r < total / large; ++r) for (unsigned i = 0; i < large; ++i) dst[i] = big[i]; });
    // Display: index, then cycles x10 (e.g. 125 = 12.5 cycles per access).
    std::uint16_t* out = platform::framebuffer();
    for (unsigned i = 0; i < platform::fb_width * platform::fb_height; ++i) out[i] = 0x2104;
    for (unsigned i = 0; i < 8; ++i) {
        draw_glyph(i + 1, 40, 30 + i * 22, yellow, 2, 0x2104);
        draw_number(results[i], 6, 80, 30 + i * 22, white, 0x2104);
    }
    if (sink == 0x12345678u) platform::log(""); // keep the reads observable
    char text[160];
    std::snprintf(text, sizeof text, "[bench] x10 cycles: %u %u %u %u %u %u %u %u\n", results[0], results[1],
                  results[2], results[3], results[4], results[5], results[6], results[7]);
    platform::log(text);
}

// Rewrites the framebuffer with the (unchanged) test pattern until the next frame.
void pattern_redraw_until_next_frame() {
    const std::uint32_t frame = platform::frame_counter();
    const std::uint64_t start = platform::cycles();
    while (same_frame(frame, start)) draw_test_pattern();
}
}

int main(int argc, char** argv) {
    platform::init(argc, argv);
    retro_set_environment(environment);
    retro_set_video_refresh(video_refresh);
    retro_set_audio_sample(audio_sample);
    retro_set_audio_sample_batch(audio_batch);
    retro_set_input_poll(input_poll);
    retro_set_input_state(input_state);
    retro_init();
    if (!retro_load_game(nullptr)) {
        platform::log("[frontend] retro_load_game failed\n");
        for (;;) platform::wait_frame();
    }
    std::uint64_t used = 0;
    std::uint32_t late_frames = 0, last_frame = platform::frame_counter();
    unsigned window_steps = 0, window_drawn = 0, drawn_percent = 100;
    bool pattern_shown = false, frozen = false, benchmark_shown = false;
    while (platform::running()) {
        platform::wait_frame();
        const std::uint32_t now = platform::frame_counter();
        const unsigned elapsed = now - last_frame; // frames since logic last advanced
        last_frame = now;
        const unsigned diagnostics = platform::setting(settings::diagnostics);
        if (diagnostics == settings::diagnostics_benchmark) {
            if (!benchmark_shown) run_memory_benchmark();
            benchmark_shown = true;
            platform::present();
            continue;
        }
        benchmark_shown = false;
        const bool pattern = diagnostics >= settings::diagnostics_pattern && diagnostics <= settings::diagnostics_pattern_redraw;
        if (pattern) {
            if (!pattern_shown) draw_test_pattern();
            pattern_shown = true;
        } else pattern_shown = false;
        discard_video = diagnostics == settings::diagnostics_pattern_game;
        if (pattern && !discard_video) {
            // The core is paused while the pattern is shown.
            platform::present();
            if (diagnostics == settings::diagnostics_pattern_load) memory_load_until_next_frame();
            if (diagnostics == settings::diagnostics_pattern_redraw) pattern_redraw_until_next_frame();
            continue;
        }
        if (diagnostics == settings::diagnostics_freeze) {
            // Convert one game frame, then leave the framebuffer and CPU alone.
            if (!frozen) retro_run();
            frozen = true;
            platform::present();
            continue;
        }
        frozen = false;
        // Catch up on frames that passed while the previous frame was drawn.
        const unsigned catch_up = std::min(elapsed > 0 ? elapsed - 1 : 0, max_catch_up);
        ctvg_skip_video = true;
        for (unsigned i = 0; i < catch_up; ++i) retro_run();
        ctvg_skip_video = false;
        window_steps += catch_up + 1;
        ++window_drawn;
        if (window_steps >= 60) {
            drawn_percent = window_drawn * 100 / window_steps;
            window_steps = window_drawn = 0;
        }
        const std::uint32_t frame = platform::frame_counter();
        const std::uint64_t start = platform::cycles();
        retro_run();
        if (diagnostics == settings::diagnostics_load) draw_load(used, convert_cycles, drawn_percent);
        platform::present();
        used = platform::cycles() - start;
        if (platform::frame_counter() != frame) ++late_frames;
        if (frame % 600 == 0) {
            char text[96];
            std::snprintf(text, sizeof text, "[frontend] frame %lu: %lu cycles last frame, %lu late frames\n",
                          static_cast<unsigned long>(frame), static_cast<unsigned long>(used),
                          static_cast<unsigned long>(late_frames));
            platform::log(text);
        }
    }
    retro_unload_game();
    retro_deinit();
    return 0;
}
