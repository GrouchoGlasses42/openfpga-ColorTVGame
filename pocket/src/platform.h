#pragma once
// Hardware interface used by the frontend. Two implementations:
//   hw_pocket.cpp - Analogue Pocket via the openfpga-litex RISC-V SoC
//   hw_host.cpp   - headless desktop build for testing (scripted input, BMP dumps)
#include <cstddef>
#include <cstdint>

#ifndef CTVG_FB_WIDTH
#define CTVG_FB_WIDTH 320 // 320: reprogram video timing; 266: keep SoC default timing and resample
#endif

namespace platform {
// The SoC's video output adds one black column on each side of the active area.
// In 320 mode the framebuffer is 318 wide, so the Pocket receives exactly 320
// pixels per line (a multiple of 64, scaled by an integer 5x to 1600x1200).
// The core's outermost columns (0 and 319, playfield surround) are not shown.
constexpr unsigned fb_width = CTVG_FB_WIDTH == 320 ? 318 : CTVG_FB_WIDTH;
constexpr unsigned fb_height = 240;
constexpr unsigned interact_count = 16;

// APF controller bits (cont*_key), as exposed by the SoC.
enum ApfKey : std::uint32_t {
    key_up = 1u << 0, key_down = 1u << 1, key_left = 1u << 2, key_right = 1u << 3,
    key_a = 1u << 4, key_b = 1u << 5, key_x = 1u << 6, key_y = 1u << 7,
    key_l1 = 1u << 8, key_r1 = 1u << 9, key_l2 = 1u << 10, key_r2 = 1u << 11,
    key_l3 = 1u << 12, key_r3 = 1u << 13, key_select = 1u << 14, key_start = 1u << 15,
};

void init(int argc, char** argv);
bool running();                       // host build stops after its scripted frame count
void wait_frame();                    // block until the next vblank
std::uint32_t frame_counter();        // frames displayed since start
std::uint32_t buttons(unsigned port); // cont*_key, ports 0-3
std::uint32_t joystick(unsigned port);// cont*_joy: lx[7:0] ly[15:8] rx[23:16] ry[31:24]
std::uint32_t setting(unsigned index);// interact.json value at 0x10000100 + 4*index
std::uint16_t* framebuffer();         // RGB565, fb_width x fb_height
void present();                       // frame finished (host: optional dump)
unsigned audio_fill();                // queued stereo samples (FIFO holds 4095)
void audio_push(const std::int16_t* stereo, std::size_t frames);
std::uint64_t cycles();               // CPU cycle counter
constexpr std::uint32_t cycles_per_frame = 57'120'000 / 60;
void log(const char* text);
}
