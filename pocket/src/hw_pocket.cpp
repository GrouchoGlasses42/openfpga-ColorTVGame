// Analogue Pocket backend for the openfpga-litex SoC (agg23.RISCV 0.1.0).
// Register addresses come from third_party/openfpga-litex/litex/build/litex/software/
// include/generated/csr.h at the pinned commit, which matches the 0.1.0 bitstream.
#include "platform.h"

namespace {
constexpr std::uintptr_t csr_base = 0xF000'0000;
inline volatile std::uint32_t& reg(std::uintptr_t offset) {
    return *reinterpret_cast<volatile std::uint32_t*>(csr_base + offset);
}

// APF audio: 4096-entry FIFO of {i16 left, i16 right} at 48 kHz.
constexpr std::uintptr_t audio_out = 0x0000, audio_playback_en = 0x0004, audio_flush = 0x0008, audio_buffer_fill = 0x000C;
// APF input: cont1-4 key / joy / trig.
constexpr std::uintptr_t input_key = 0x1800, input_joy = 0x1810;
// APF interact: value i at 0x2000 + 8*i (changed flag at +4).
constexpr std::uintptr_t interact = 0x2000;
// APF video: bit0 vblank, bit1 vblank_triggered (clear on read), [31:2] frame counter.
constexpr std::uintptr_t apf_video = 0x3000;
// Timer0 uptime: write 1 to latch, then read high word, low word.
constexpr std::uintptr_t uptime_latch = 0x5020, uptime_hi = 0x5024, uptime_lo = 0x5028;
// UART (dev cart or JTAG, depending on core setting).
constexpr std::uintptr_t uart_rxtx = 0x5800, uart_txfull = 0x5804;
// Framebuffer DMA and video timing generator.
constexpr std::uintptr_t dma_base = 0x6000, dma_length = 0x6004, dma_enable = 0x6008, dma_loop = 0x6010;
constexpr std::uintptr_t vtg_enable = 0x6800, vtg_hres = 0x6804, vtg_hsync_start = 0x6808, vtg_hsync_end = 0x680C,
                         vtg_hscan = 0x6810, vtg_vres = 0x6814, vtg_vsync_start = 0x6818, vtg_vsync_end = 0x681C,
                         vtg_vscan = 0x6820;

std::uint16_t* fb = nullptr;
std::uint32_t last_frame = 0;

void configure_video() {
    fb = reinterpret_cast<std::uint16_t*>(static_cast<std::uintptr_t>(reg(dma_base)));
#if CTVG_FB_WIDTH == 320
    // The pixel clock is fixed at 5.712 MHz (CPU clock / 10): 95,200 clocks per 60 Hz frame.
    // 350 x 272 = 95,200 exactly, which keeps a true 60.000 Hz refresh.
    // h_active is the framebuffer width (318); the SoC adds a black column on each
    // side, so the Pocket receives 320 pixels per line, as declared in video.json.
    // vres stays 240 because the SoC's vblank flag is hard-wired to vcount >= 240.
    // Timing semantics follow LiteX VideoTimingGenerator (hscan/vscan are total - 1).
    constexpr unsigned h_active = platform::fb_width, h_total = 350, h_sync_offset = 8, h_sync_width = 16;
    constexpr unsigned v_active = 240, v_total = 272, v_sync_offset = 1, v_sync_width = 8;
    reg(dma_enable) = 0;
    reg(vtg_enable) = 0;
    reg(vtg_hres) = h_active;
    reg(vtg_hsync_start) = h_active + h_sync_offset;
    reg(vtg_hsync_end) = h_active + h_sync_offset + h_sync_width;
    reg(vtg_hscan) = h_total - 1;
    reg(vtg_vres) = v_active;
    reg(vtg_vsync_start) = v_active + v_sync_offset;
    reg(vtg_vsync_end) = v_active + v_sync_offset + v_sync_width;
    reg(vtg_vscan) = v_total - 1;
#else
    reg(dma_enable) = 0;
#endif
    reg(dma_length) = platform::fb_width * platform::fb_height * 2;
    for (unsigned i = 0; i < platform::fb_width * platform::fb_height; ++i) fb[i] = 0;
    reg(vtg_enable) = 1;
    reg(dma_loop) = 1;
    reg(dma_enable) = 1; // DMA waits for the end of a frame before streaming again
}
}

namespace platform {
void init(int, char**) {
    configure_video();
    reg(audio_flush) = 1;
    reg(audio_playback_en) = 0; // enabled once the first frames are queued
    last_frame = frame_counter();
}
bool running() { return true; }
std::uint32_t frame_counter() { return reg(apf_video) >> 2; }
void wait_frame() {
    while (frame_counter() == last_frame) {}
    last_frame = frame_counter();
}
std::uint32_t buttons(unsigned port) { return port < 4 ? reg(input_key + 4 * port) : 0; }
std::uint32_t joystick(unsigned port) { return port < 4 ? reg(input_joy + 4 * port) : 0x8080'8080u; }
std::uint32_t setting(unsigned index) { return index < interact_count ? reg(interact + 8 * index) : 0; }
std::uint16_t* framebuffer() { return fb; }
void present() {}
unsigned audio_fill() { return reg(audio_buffer_fill); }
void audio_push(const std::int16_t* stereo, std::size_t frames) {
    for (std::size_t i = 0; i < frames; ++i)
        reg(audio_out) = (static_cast<std::uint32_t>(static_cast<std::uint16_t>(stereo[2 * i])) << 16) |
                         static_cast<std::uint16_t>(stereo[2 * i + 1]);
    reg(audio_playback_en) = 1;
}
std::uint64_t cycles() {
    reg(uptime_latch) = 1;
    const std::uint64_t hi = reg(uptime_hi);
    return (hi << 32) | reg(uptime_lo);
}
void log(const char* text) {
    // Never block: without a dev cart or JTAG adapter the TX FIFO may never drain.
    for (; *text; ++text) {
        if (reg(uart_txfull)) return;
        reg(uart_rxtx) = static_cast<unsigned char>(*text);
    }
}
}
