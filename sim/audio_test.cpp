// Runs rtl/audio_engine.sv and the simulator's ctg::Audio side by side, clock by
// clock, and compares every 48 kHz sample (exactly), the racing timer outputs
// every frame and the complete internal state (game_ and demo_ tones, racing
// timers) at every frame boundary.
//
// Phase 1, exhaustive filter trajectories: the collision/alternating sounds go
// through the C++ double high-pass filter (fixed point in the hardware). A
// trigger restarts a tone from Tone{} and nothing else changes its course
// (pause and preview freeze it, clear_game_tone/clear_demo end it), so every
// sample that path can ever produce belongs to one of 4 trajectories (collision
// period 100 / 200, alternating point / win). Each is played to the end on both
// tone banks, mono and stereo, and compared sample by sample.
// Phase 2, random: long randomized sequences for every content id with random
// combinations of all calls (game and demo tone, racing), preview / paused /
// finished runs, stereo on/off and the racing timers.
#include "Vaudio_engine.h"
#include "Vaudio_engine___024root.h"
#include "verilated.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <vector>

#define private public
#include "audio.h"
#undef private
#include "racing.h"
#include "tennis_b.h"

namespace {
constexpr unsigned frame_clocks = 204800;

struct Bench {
    Vaudio_engine hw;
    unsigned long long cycle = 0;
    void tick() {
        hw.clk = 0; hw.eval();
        hw.clk = 1; hw.eval();
        ++cycle;
    }
};

struct FrameInput {
    bool clear = false, start = false, bonus = false, collision = false;
    unsigned events = 0;
    bool shooting = false, fire_sound = true;
    int game_x = 160, bonus_x = 160, collision_x = 160;
    bool clear_demo = false;
    unsigned demo_events = 0, demo_id = 0;
    int demo_x = 160;
    bool preview = false, finished = false, paused = false, stereo = false;
    unsigned id = 0, speed = ctg::Racing::start_speed;
    int engine_x = 160;
};

long long sext(unsigned long long v, int bits) {
    return static_cast<long long>(v << (64 - bits)) >> (64 - bits);
}

struct Coverage {
    unsigned long long samples = 0, nonzero = 0, filtered = 0, faded = 0, alternating = 0, collision_tone = 0, plain = 0,
                       start = 0, start_final = 0, engine = 0, bonus = 0, crash = 0, stereo = 0, paused = 0,
                       finished = 0, triggers = 0, clears = 0, starts = 0, collisions = 0, bonuses = 0,
                       masked_shots = 0, bonus_waits = 0, clamped_left = 0, clamped_right = 0,
                       preview = 0, preview_paused = 0, preview_finished = 0, preview_racing = 0,
                       preview_timer_resets = 0, demo_triggers = 0, demo_shooting_triggers = 0, demo_clears = 0,
                       demo_clear_trigger = 0, demo_samples = 0, demo_filtered = 0, game_held = 0, demo_held = 0,
                       bank_changes = 0, both_triggers = 0, trajectories = 0, trajectory_samples = 0;
};
}  // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Bench b;
    Vaudio_engine& hw = b.hw;
    auto& r = *hw.rootp;
    ctg::Audio ref;
    std::mt19937 rng(argc > 1 ? std::atoi(argv[1]) : 1977);
    const auto chance = [&](double percent) { return std::uniform_real_distribution<double>(0, 100)(rng) < percent; };
    const auto pick = [&](int lo, int hi) { return std::uniform_int_distribution<int>(lo, hi)(rng); };

    hw.frame = 0;
    hw.reset = 1; b.tick(); b.tick(); hw.reset = 0;
    for (int i = 0; i < 1000; ++i) b.tick();   // idle before the first frame pulse
    unsigned long long silent_violations = 0;
    // After reset: a freshly constructed Audio (crash recovery running), silence.
    if (hw.racing_starting != ref.racing_starting() || hw.racing_recovering != ref.racing_recovering() ||
        hw.racing_player_visible != ref.racing_player_visible() || hw.sample_l || hw.sample_r) {
        std::printf("reset state differs\n");
        ++silent_violations;
    }

    Coverage cov;
    unsigned long long frames = 0, failures = silent_violations, timer_checks = 0;
    double max_filter_error = 0;
    unsigned strobe_offset = 0;
    bool offset_known = false;

    // The hardware's game_ / demo_ tone: the active bank is demo_ when demo_active.
    struct ToneState { long long remaining, phase, period, total, collision, alternating, x, previous_input; double filtered; };
    const auto hw_tone = [&](bool demo) {
        const bool active = r.audio_engine__DOT__demo_active == static_cast<unsigned>(demo);
        if (active)
            return ToneState{r.audio_engine__DOT__remaining, r.audio_engine__DOT__phase, r.audio_engine__DOT__period,
                             r.audio_engine__DOT__total, r.audio_engine__DOT__collision, r.audio_engine__DOT__alternating,
                             sext(r.audio_engine__DOT__tone_x, 12), sext(r.audio_engine__DOT__previous_input, 15),
                             static_cast<double>(sext(r.audio_engine__DOT__filtered, 50)) / 4294967296.0};
        return ToneState{r.audio_engine__DOT__s_remaining, r.audio_engine__DOT__s_phase, r.audio_engine__DOT__s_period,
                         r.audio_engine__DOT__s_total, r.audio_engine__DOT__s_collision, r.audio_engine__DOT__s_alternating,
                         sext(r.audio_engine__DOT__s_tone_x, 12), sext(r.audio_engine__DOT__s_previous_input, 15),
                         static_cast<double>(sext(r.audio_engine__DOT__s_filtered, 50)) / 4294967296.0};
    };
    unsigned previous_bank = 0;

    // One frame: the reference calls in core.cpp's order, the hardware frame
    // pulse with the same inputs, then every sample, the timers and the state.
    const auto run_frame = [&](const FrameInput& in) {
        // ---- reference
        const auto game_before = ref.game_, demo_before = ref.demo_;
        const bool timers_running = ref.racing_starting() || ref.racing_recovering() ||
                                    ref.bonus_sample_ < ctg::Audio::racing_bonus_total_samples;
        if (in.clear) { ref.clear_game_tone(); ++cov.clears; }
        if (in.start) { ref.start_racing(); ++cov.starts; }
        unsigned events = in.events;
        if (in.shooting && !in.fire_sound) {
            if (events & ctg::sound_shot) ++cov.masked_shots;
            events &= ~static_cast<unsigned>(ctg::sound_shot);
        }
        if (events) { ref.trigger_game(events, in.shooting, in.game_x); ++cov.triggers; }
        if (in.bonus) { ref.bonus(in.bonus_x); ++cov.bonuses; }
        if (in.collision) { ref.collision(in.collision_x); ++cov.collisions; }
        if (in.clear_demo) { ref.clear_demo(); ++cov.demo_clears; }
        if (in.demo_events) {
            ref.trigger_demo(in.demo_events, in.demo_id, in.demo_x);
            ++cov.demo_triggers;
            if (in.demo_id == 14) ++cov.demo_shooting_triggers;
            if (in.clear_demo) ++cov.demo_clear_trigger;
            if (events) ++cov.both_triggers;
        }
        const auto tone = in.preview ? ref.demo_ : ref.game_;
        const unsigned start_mid = ref.start_sample_, crash_mid = ref.crash_sample_, bonus_mid = ref.bonus_sample_;
        const auto expected = ref.render(in.preview, in.finished, in.paused, in.id, in.speed, in.stereo, in.engine_x);

        // ---- hardware: one frame pulse, then 204,800 clocks.
        hw.clear_game_tone = in.clear;
        hw.game_events = in.events;
        hw.game_shooting = in.shooting;
        hw.game_x = in.game_x & 0xfff;
        hw.shooting_fire_sound = in.fire_sound;
        hw.racing_start = in.start;
        hw.racing_bonus = in.bonus;
        hw.racing_bonus_x = in.bonus_x & 0xfff;
        hw.racing_collision = in.collision;
        hw.racing_collision_x = in.collision_x & 0xfff;
        hw.clear_demo = in.clear_demo;
        hw.demo_events = in.demo_events;
        hw.demo_shooting = in.demo_id == 14;
        hw.demo_x = in.demo_x & 0xfff;
        hw.render_preview = in.preview;
        hw.render_finished = in.finished;
        hw.render_paused = in.paused;
        hw.content_id = in.id;
        hw.racing_speed = in.speed;
        hw.stereo = in.stereo;
        hw.engine_x = in.engine_x & 0xfff;
        hw.frame = 1;
        const unsigned long long frame_cycle = b.cycle;
        b.tick();
        hw.frame = 0;
        // Scramble the inputs: only the values latched at `frame` may matter.
        hw.clear_game_tone = 1; hw.game_events = 0x1f; hw.racing_start = 1; hw.racing_bonus = 1;
        hw.racing_collision = 1; hw.render_finished = 1; hw.render_paused = 1; hw.content_id = 15;
        hw.racing_speed = 233; hw.stereo = 1;
        hw.clear_demo = 1; hw.demo_events = 0x1f; hw.demo_shooting = !hw.demo_shooting; hw.demo_x = 0x800;
        hw.render_preview = !in.preview;

        unsigned got = 0;
        for (unsigned c = 1; c < frame_clocks && !failures; ++c) {
            b.tick();
            if (c == 3) {
                // Timers: valid from frame + 3, equal to the getters after render().
                ++timer_checks;
                if (hw.racing_starting != ref.racing_starting() || hw.racing_recovering != ref.racing_recovering() ||
                    hw.racing_player_visible != ref.racing_player_visible()) {
                    std::printf("frame %llu: timers hw %d%d%d expected %d%d%d\n", frames, hw.racing_starting,
                                hw.racing_recovering, hw.racing_player_visible, ref.racing_starting(),
                                ref.racing_recovering(), ref.racing_player_visible());
                    ++failures;
                }
            }
            if (!hw.sample_strobe) continue;
            const unsigned offset = static_cast<unsigned>(b.cycle - frame_cycle) - 256 * got;
            if (!offset_known) { strobe_offset = offset; offset_known = true; }
            if (offset != strobe_offset || got >= 800) {
                std::printf("frame %llu: strobe %u at offset %u\n", frames, got, offset);
                ++failures;
                break;
            }
            const int hl = static_cast<std::int16_t>(hw.sample_l), hr = static_cast<std::int16_t>(hw.sample_r);
            const int el = expected[2 * got], er = expected[2 * got + 1];
            if (hl != el || hr != er) {
                std::printf("frame %llu sample %u (id %u%s%s%s%s): hw %d,%d expected %d,%d\n", frames, got, in.id,
                            in.preview ? " preview" : "", in.paused ? " paused" : "", in.finished ? " finished" : "",
                            in.stereo ? " stereo" : "", hl, hr, el, er);
                ++failures;
            }
            if (el || er) ++cov.nonzero;
            ++got;
        }
        if (!failures && got != 800) { std::printf("frame %llu: %u samples\n", frames, got); ++failures; }

        // ---- complete state at the frame boundary: both tones and the racing timers.
        struct Field { const char* name; long long hw, ref; };
        for (int bank = 0; bank < 2 && !failures; ++bank) {
            const auto& t = bank ? ref.demo_ : ref.game_;
            const auto h = hw_tone(bank != 0);
            const Field fields[] = {
                {"remaining", h.remaining, t.remaining}, {"phase", h.phase, t.phase}, {"period", h.period, t.period},
                {"total", h.total, t.total}, {"collision", h.collision, t.collision},
                {"alternating", h.alternating, t.alternating}, {"x", h.x, t.x},
                {"previous_input", h.previous_input, static_cast<long long>(t.previous_input)},
            };
            for (const auto& fl : fields)
                if (!failures && fl.hw != fl.ref) {
                    std::printf("frame %llu (id %u): %s.%s hw %lld expected %lld\n", frames, in.id,
                                bank ? "demo_" : "game_", fl.name, fl.hw, fl.ref);
                    ++failures;
                }
            if (t.previous_input != static_cast<double>(static_cast<long long>(t.previous_input))) {
                std::printf("frame %llu: previous_input not an integer\n", frames);
                ++failures;
            }
            max_filter_error = std::max(max_filter_error, std::fabs(h.filtered - t.filtered));
            if (std::fabs(h.filtered - t.filtered) > 1e-6) {
                std::printf("frame %llu: %s.filtered hw %.12f expected %.12f\n", frames, bank ? "demo_" : "game_",
                            h.filtered, t.filtered);
                ++failures;
            }
        }
        const Field fields[] = {
            {"demo_active", r.audio_engine__DOT__demo_active, in.preview},
            {"crash_sample", r.audio_engine__DOT__crash_sample, ref.crash_sample_},
            {"crash_phase", r.audio_engine__DOT__crash_phase, ref.crash_phase_},
            {"bonus_sample", r.audio_engine__DOT__bonus_sample, ref.bonus_sample_},
            {"bonus_phase", r.audio_engine__DOT__bonus_phase, ref.bonus_phase_},
            {"start_sample", r.audio_engine__DOT__start_sample, ref.start_sample_},
            {"start_phase", r.audio_engine__DOT__start_phase, ref.start_phase_},
            {"engine_phase", r.audio_engine__DOT__engine_phase, ref.engine_phase_},
            {"crash_x", sext(r.audio_engine__DOT__crash_x, 12), ref.crash_x_},
            {"bonus_x", sext(r.audio_engine__DOT__bonus_x, 12), ref.bonus_x_},
        };
        for (const auto& fl : fields)
            if (!failures && fl.hw != fl.ref) {
                std::printf("frame %llu (id %u): %s hw %lld expected %lld\n", frames, in.id, fl.name, fl.hw, fl.ref);
                ++failures;
            }

        // ---- coverage
        cov.samples += 800;
        if (in.paused) cov.paused += 800;
        if (in.finished) cov.finished += 800;
        if (in.stereo) cov.stereo += 800;
        if (in.preview) {
            ++cov.preview;
            if (in.paused) ++cov.preview_paused;
            if (in.finished) ++cov.preview_finished;
            if (in.id == 15) {
                ++cov.preview_racing;
                if (timers_running) ++cov.preview_timer_resets;
            }
            if (game_before.remaining && ref.game_.remaining) ++cov.game_held;
        } else if (demo_before.remaining && ref.demo_.remaining) ++cov.demo_held;
        if (r.audio_engine__DOT__demo_active != previous_bank) ++cov.bank_changes;
        previous_bank = r.audio_engine__DOT__demo_active;
        if (!in.paused) {
            const unsigned played = std::min(800u, tone.remaining);
            if (in.preview) {
                cov.demo_samples += played;
                if (tone.collision || tone.alternating) cov.demo_filtered += played;
            }
            if (tone.collision || tone.alternating) {
                cov.filtered += played;
                (tone.alternating ? cov.alternating : cov.collision_tone) += played;
                cov.faded += tone.remaining > 960 ? (played > tone.remaining - 960 ? played - (tone.remaining - 960) : 0) : played;
            } else cov.plain += played;
        }
        if (in.id == 15 && !in.preview && !in.finished && !in.paused) {
            const unsigned started = ref.start_sample_ - start_mid;
            cov.start += started;
            if (ref.start_sample_ > 3 * ctg::Audio::racing_start_interval)
                cov.start_final += ref.start_sample_ - std::max(start_mid, 3 * ctg::Audio::racing_start_interval);
            cov.engine += 800 - started;
            cov.crash += ref.crash_sample_ - crash_mid;
            cov.bonus += ref.bonus_sample_ - bonus_mid;
            if (crash_mid < ctg::Audio::racing_crash_total_samples && bonus_mid < ctg::Audio::racing_bonus_total_samples)
                ++cov.bonus_waits;
            if (in.stereo && in.engine_x < 0) ++cov.clamped_left;
            if (in.stereo && in.engine_x > 320) ++cov.clamped_right;
        }
        ++frames;
    };

    // ---- phase 1: every filter trajectory to the end, on both banks, mono and stereo.
    // Events: paddle (collision, period 100), wall (collision, period 200), point and
    // win (alternating); the other tone bank is triggered too and held meanwhile.
    const unsigned kinds[4] = {ctg::sound_paddle, ctg::sound_wall, ctg::sound_point, ctg::sound_win};
    for (int stereo = 0; stereo < 2 && !failures; ++stereo)
        for (int demo = 0; demo < 2 && !failures; ++demo)
            for (int k = 0; k < 4 && !failures; ++k) {
                FrameInput in;
                in.id = demo ? 3 : 0;
                in.stereo = stereo;
                in.preview = demo;
                in.game_x = in.demo_x = stereo ? 40 + 80 * k : 160;
                (demo ? in.demo_events : in.events) = kinds[k];
                (demo ? in.events : in.demo_events) = kinds[3 - k];   // the held bank
                const unsigned length = kinds[k] == ctg::sound_point ? 11280 + 960 : kinds[k] == ctg::sound_win ? 4800 + 960 : 2160 + 960;
                unsigned frames_run = 0;
                do {
                    run_frame(in);
                    in.events = in.demo_events = 0;
                    ++frames_run;
                } while ((demo ? ref.demo_.remaining : ref.game_.remaining) && !failures);
                if (!failures && frames_run != (length + 799) / 800) {
                    std::printf("trajectory %u (%s): %u frames, expected %u\n", kinds[k], demo ? "demo" : "game",
                                frames_run, (length + 799) / 800);
                    ++failures;
                }
                ++cov.trajectories;
                cov.trajectory_samples += length;
            }

    // ---- phase 2: random.
    // Content sequence: every id 0..16 in long segments, Racing longer, then
    // segments that switch id every frame, then menu-heavy segments (preview most
    // of the time, the game tone held behind it).
    struct Segment { int id; unsigned frames; bool menu; };
    std::vector<Segment> segments;
    for (int id = 0; id <= 16; ++id) segments.push_back({id, id == 15 ? 4500u : 400u, false});
    for (int id = 0; id <= 16; ++id) segments.push_back({id, 200u, false});
    segments.push_back({-1, 1000, false});
    for (int id = 0; id <= 16; ++id) segments.push_back({id, id == 15 ? 600u : 150u, true});
    segments.push_back({-1, 600, true});

    FrameInput in;
    int engine_walk = 160;
    unsigned speed_walk = ctg::Racing::start_speed;
    for (const auto& seg : segments) {
        if (failures) break;
        const bool stereo_segment = chance(50), fire_segment = chance(70);
        bool paused = false, finished = false, stereo = stereo_segment, preview = seg.menu;
        for (unsigned f = 0; f < seg.frames && !failures; ++f) {
            in = FrameInput{};
            in.id = seg.id >= 0 ? static_cast<unsigned>(seg.id) : static_cast<unsigned>(pick(0, 16));
            // Pause, result and preview screens come in runs.
            if (chance(paused ? 8 : 1.5)) paused = !paused;
            if (chance(finished ? 5 : 0.7)) finished = !finished;
            if (chance(0.5)) stereo = !stereo;
            // (Rarely in the long game segments, so that Racing's countdown can run out.)
            const bool preview_toggle = chance(seg.menu ? (preview ? 2 : 10) : (preview ? 6 : in.id == 15 ? 0.2 : 1.5));
            if (preview_toggle) preview = !preview;
            in.preview = preview; in.paused = paused; in.finished = finished; in.stereo = stereo;
            in.fire_sound = fire_segment;
            in.clear = chance(2);
            if (chance(in.id == 15 ? 3 : 12)) in.events = chance(30) ? 1u << pick(0, 4) : static_cast<unsigned>(pick(1, 31));
            in.shooting = in.id == 14 ? true : chance(8);
            in.game_x = chance(5) ? pick(-200, 500) : pick(-20, 340);
            const bool racing = in.id == 15;
            in.start = chance(racing ? 0.4 : 0.05);
            in.bonus = chance(racing ? 1.2 : 0.1);
            in.collision = chance(racing ? 1.0 : 0.1);
            in.bonus_x = pick(-30, 350);
            in.collision_x = pick(-30, 350);
            if (chance(3)) speed_walk = static_cast<unsigned>(pick(ctg::Racing::start_speed, ctg::Racing::max_speed));
            else speed_walk = static_cast<unsigned>(std::clamp<int>(static_cast<int>(speed_walk) + pick(-1, 1),
                                                                   ctg::Racing::start_speed, ctg::Racing::max_speed));
            in.speed = speed_walk;
            engine_walk = chance(1) ? 160 : chance(1) ? pick(-60, 380) : std::clamp(engine_walk + pick(-4, 4), -60, 380);
            in.engine_x = engine_walk;
            // Demo tone calls: the menu's preview of in.id (sometimes another id).
            in.demo_id = chance(85) ? in.id : static_cast<unsigned>(pick(0, 16));
            in.clear_demo = chance(preview_toggle ? 50 : preview ? 3 : 2);
            if (chance(preview ? 12 : 3))
                in.demo_events = chance(30) ? 1u << pick(0, 4) : static_cast<unsigned>(pick(1, 31));
            in.demo_x = chance(5) ? pick(-200, 500) : pick(-20, 340);
            run_frame(in);
        }
    }

    std::printf("%llu frames, %llu stereo samples compared (%llu nonzero), %llu timer checks, %llu failed\n",
                frames, cov.samples, cov.nonzero, timer_checks, failures);
    std::printf("sample strobe at frame + %u + 256 * i\n", strobe_offset);
    std::printf("filter trajectories: %llu played to the end (%llu samples), max |filtered| error %.3g\n",
                cov.trajectories, cov.trajectory_samples, max_filter_error);
    std::printf("filter path: %llu samples (%llu collision, %llu alternating, %llu in the fade), all exact\n",
                cov.filtered, cov.collision_tone, cov.alternating, cov.faded);
    std::printf("coverage: %llu plain tone, %llu start (%llu final tone), %llu engine, %llu bonus, %llu crash samples,\n"
                "          %llu bonus-behind-crash frames, %llu paused, %llu finished, %llu stereo samples,\n"
                "          %llu engine_x clamps left / %llu right,\n"
                "          %llu trigger_game, %llu clear_game_tone, %llu start_racing, %llu collision, %llu bonus, "
                "%llu shots muted by the fire-sound option\n",
                cov.plain, cov.start, cov.start_final, cov.engine, cov.bonus, cov.crash, cov.bonus_waits, cov.paused,
                cov.finished, cov.stereo, cov.clamped_left, cov.clamped_right, cov.triggers, cov.clears, cov.starts,
                cov.collisions, cov.bonuses, cov.masked_shots);
    std::printf("preview:  %llu frames (%llu paused, %llu finished, %llu Racing, %llu ending racing timers),\n"
                "          %llu demo-tone samples (%llu filtered), %llu trigger_demo (%llu shooting, %llu after clear_demo,\n"
                "          %llu with trigger_game), %llu clear_demo, %llu frames with the game tone held behind the\n"
                "          preview, %llu with the demo tone held behind the game, %llu bank changes\n",
                cov.preview, cov.preview_paused, cov.preview_finished, cov.preview_racing, cov.preview_timer_resets,
                cov.demo_samples, cov.demo_filtered, cov.demo_triggers, cov.demo_shooting_triggers,
                cov.demo_clear_trigger, cov.both_triggers, cov.demo_clears, cov.game_held, cov.demo_held,
                cov.bank_changes);
    // Every case above must have been reached.
    const struct { const char* name; unsigned long long count; } required[] = {
        {"start final tone", cov.start_final}, {"bonus behind crash", cov.bonus_waits},
        {"engine_x clamp", cov.clamped_left * cov.clamped_right}, {"muted shot", cov.masked_shots},
        {"plain tone", cov.plain}, {"preview paused", cov.preview_paused}, {"preview finished", cov.preview_finished},
        {"preview ending racing timers", cov.preview_timer_resets}, {"demo shooting", cov.demo_shooting_triggers},
        {"clear_demo + trigger_demo", cov.demo_clear_trigger}, {"trigger_demo + trigger_game", cov.both_triggers},
        {"game tone held", cov.game_held}, {"demo tone held", cov.demo_held},
        {"plain demo tone", cov.demo_samples - cov.demo_filtered},
    };
    for (const auto& q : required)
        if (!q.count) { std::printf("coverage hole: %s\n", q.name); ++failures; }
    return failures ? 1 : 0;
}
