// Sound: hardware port of ctg::Audio (third_party/color-tv-game-simulator/src/
// audio.h, audio.cpp), producing the simulator's 48 kHz stereo samples.
//
// Timing (clk = 12.288 MHz = 256 clocks per 48 kHz sample):
//   `frame` is a one-cycle pulse, exactly 204,800 clocks (800 samples) apart.
//   All other inputs are latched on the `frame` cycle and stand for the calls
//   core.cpp makes for that frame: the game step's calls (clear_game_tone,
//   start_racing, trigger_game, bonus, collision), the menu preview's calls
//   (clear_demo, trigger_demo), then render() with the render_* parameters.
//   They are applied in this order:
//       clear_game_tone(); start_racing(); trigger_game(); bonus(); collision();
//       clear_demo(); trigger_demo();
//       render(preview, finished, paused, content_id, racing_speed, stereo, engine_x)
//   (core.cpp never issues clear_game_tone and trigger_game, or start_racing and
//   bonus/collision, in the same frame; clear_demo then trigger_demo in one
//   frame is the same as trigger_demo alone; every other pair commutes, in
//   particular the demo calls with the game calls.)
//   All-zero preview inputs (clear_demo, demo_events, render_preview) give the
//   behaviour of the engine before the preview tone existed.
//
// The two C++ Tone members game_ and demo_ are two register banks sharing one
// tone datapath (only one tone renders per frame): the "active" bank feeds the
// datapath, the "shadow" bank only holds. At the start of a frame, within the
// 4 clocks before the first sample is computed, the calls for the bank that is
// active are applied, the banks are swapped, the calls for the other bank are
// applied, and the banks are swapped back if needed so that the active bank is
// demo_ when render_preview is set and game_ otherwise. `demo_active` tells
// which bank is active.
//   The frame's 800 samples follow: counting the clock edge that samples
//   `frame` as edge 0, sample i (0..799) is registered onto sample_l/sample_r
//   at edge 12 + 256 * i (sample_strobe high for the following cycle) and
//   holds for 256 clocks; the last one appears 244 clocks before the next
//   `frame`. When no frame pulse has come for 800 samples (and
//   after reset) the outputs carry silence, still strobed every 256 clocks.
//   By the next `frame` pulse the internal state equals the C++ object's state
//   after the render() call, bit for bit, except `filtered` (see below).
//
// Racing timers: racing_starting / racing_recovering / racing_player_visible
// are the C++ getters' values after this frame's render(), i.e. what core.cpp
// reads at the start of the next game step. They are computed in advance,
// registered at edge 2 after `frame` and held until edge 2 of the next frame,
// so the next game step can read them any time in between. After reset
// they hold the values of a freshly constructed ctg::Audio (recovering).
// The C++ renderer's view.racing_player_visible is read after the step's
// collision()/start_racing() calls; for that value use
//     racing_collision || racing_start || racing_player_visible
// with the step's own racing_collision/racing_start strobes.
//
// `reset` = construction of ctg::Audio (power-up), not a new match.
//
// The tones' collision/alternating sounds go through a high-pass filter
// computed in double in the C++ (filtered = 0.9974 * (filtered + input -
// previous_input)). Here `filtered` is fixed point with 32 fraction bits and a
// 48-bit coefficient (the double 0.9974 to 1e-15), so the internal value
// differs from the double by < 1e-8. Samples are nevertheless bit-exact: a
// trigger restarts a tone from Tone{} and pause/preview only freeze it, so the
// filter path can only ever produce the samples of 4 fixed trajectories
// (collision period 100 / 200, alternating point / win), and sim/audio_test.cpp
// compares all of them in full, sample by sample, with zero differences.
module audio_engine (
    // BEGIN save state ports (tools/gen_savestate.py)
    input  logic           ss_ld,   // load the chain from ss_d this clock
    input  logic [ 907:0]  ss_d,
    output logic [ 907:0]  ss_q,
    // END save state ports
    input  logic               clk,                 // 12.288 MHz
    input  logic               reset,               // ctg::Audio construction
    input  logic               frame,               // one cycle, every 204,800 clocks

    // ---- step calls (latched at `frame`)
    input  logic               clear_game_tone,     // audio_engine.clear_game_tone()
    input  logic [4:0]         game_events,         // trigger_game events, sound bits only
                                                    // (core.cpp masks with sound_mask);
                                                    // 0 = no trigger_game call
    input  logic               game_shooting,       // trigger_game's `shooting` (Shooting, id 14)
    input  logic signed [11:0] game_x,              // trigger_game's x
    input  logic               shooting_fire_sound, // core option, default 1: 0 drops sound_shot
                                                    // from Shooting's events (core.cpp)
    input  logic               racing_start,        // start_racing()
    input  logic               racing_bonus,        // bonus(racing_bonus_x)
    input  logic signed [11:0] racing_bonus_x,
    input  logic               racing_collision,    // collision(racing_collision_x)
    input  logic signed [11:0] racing_collision_x,

    // ---- menu preview calls (latched at `frame`)
    input  logic               clear_demo,          // audio_engine.clear_demo(): demo_ = {}
    input  logic [4:0]         demo_events,         // trigger_demo events, sound bits only (masked by
                                                    // the session, fire-sound option included);
                                                    // 0 = no trigger_demo call
    input  logic               demo_shooting,       // trigger_demo's id == 14
    input  logic signed [11:0] demo_x,              // trigger_demo's x

    // ---- render() parameters (latched at `frame`)
    input  logic               render_preview,      // render()'s preview: play demo_, not game_,
                                                    // and end the racing timers
    input  logic               render_finished,     // result()
    input  logic               render_paused,
    input  logic [4:0]         content_id,          // 0..16
    input  logic [7:0]         racing_speed,        // race.speed, Racing units 30..233
    input  logic               stereo,              // colortvgame_stereo (default off)
    input  logic signed [11:0] engine_x,            // two_players ? 160 : player.x + width / 2

    // ---- outputs
    output logic signed [15:0] sample_l,
    output logic signed [15:0] sample_r,
    output logic               sample_strobe,
    output logic               racing_starting,
    output logic               racing_recovering,
    output logic               racing_player_visible
);
    // Audio constants.
    localparam int CrashSegment = 12960, CrashTotal = 6 * CrashSegment;          // 77,760
    localparam int BonusTone = 6336, BonusTotal = 8 * BonusTone + 12288;         // 62,976
    localparam int StartInterval = 51200, StartPulse = 25440;
    localparam int StartTotal = 3 * StartInterval + 38640;                       // 192,240
    // Racing speeds.
    localparam int StartSpeed = 30, LowSpeed = 136, MediumSpeed = 166, MaxSpeed = 233;
    // TennisSound bits (sound_wall is bit 0).
    localparam int SndPaddle = 1, SndPoint = 2, SndWin = 3, SndShot = 4;
    // 0.9974 (as a double) * 2^48, rounded.
    localparam logic [47:0] Decay = 48'd280743141771208;
    localparam int FracBits = 32;

    // ---- latched inputs
    logic               clear_q, shooting_q, fire_q, start_q, bonus_q, collision_q;
    logic [4:0]         events_q;
    logic signed [11:0] game_x_q, bonus_x_q, collision_x_q, engine_x_q;
    logic               finished_q, paused_q, stereo_q;
    logic [4:0]         id_q;
    logic [7:0]         speed_q;
    logic               clear_demo_q, demo_shooting_q, preview_q;
    logic [4:0]         demo_events_q;
    logic signed [11:0] demo_x_q;

    // ---- ctg::Audio state
    // Active tone bank (feeds the datapath): demo_ when demo_active, else game_.
    logic               demo_active;
    logic [13:0]        remaining, total;
    logic [15:0]        phase;
    logic [7:0]         period;
    logic               collision, alternating;
    logic signed [11:0] tone_x;
    logic signed [49:0] filtered;          // Q17.32
    logic signed [14:0] previous_input;    // -6000, 0 or 6000
    // Shadow tone bank: the other Tone, held.
    logic [13:0]        s_remaining, s_total;
    logic [15:0]        s_phase;
    logic [7:0]         s_period;
    logic               s_collision, s_alternating;
    logic signed [11:0] s_tone_x;
    logic signed [49:0] s_filtered;
    logic signed [14:0] s_previous_input;
    logic [16:0]        crash_sample;
    logic [17:0]        start_sample;
    logic [15:0]        bonus_sample;
    logic [15:0]        crash_phase, bonus_phase, start_phase, engine_phase;
    logic signed [11:0] crash_x, bonus_x;

    // ---- sequencing
    logic [7:0]         tick;              // clock within the sample
    logic [9:0]         index;             // sample within the frame; 800 = idle

    // ---- per-frame values
    logic [13:0]        engine_num;
    logic [1:0]         engine_band;
    logic [8:0]         engine_frequency;

    // ---- per-sample pipeline
    logic               tone_on, racing_on;
    logic signed [14:0] tone_input;
    logic signed [49:0] tone_sum;
    logic signed [98:0] tone_product;
    logic [48:0]        tone_magnitude;
    logic               tone_negative;
    logic [58:0]        tone_faded;
    logic signed [15:0] mono;
    logic signed [11:0] position;
    logic [22:0]        scaled_l, scaled_r;
    logic               negative_out;

    // ---- helpers (comparisons against the constants instead of divisions)
    function automatic logic crash_odd(input logic [16:0] s);  // (s / 12960) % 2
        crash_odd = (s >= 17'(CrashSegment) && s < 17'(2 * CrashSegment)) ||
                    (s >= 17'(3 * CrashSegment) && s < 17'(4 * CrashSegment)) ||
                    (s >= 17'(5 * CrashSegment));
    endfunction

    function automatic logic [9:0] bonus_frequency(input logic [15:0] s);
        if (s >= 16'(8 * BonusTone)) bonus_frequency = 10'd874;
        else if (s < 16'(BonusTone) || (s >= 16'(3 * BonusTone) && s < 16'(4 * BonusTone)) ||
                 (s >= 16'(6 * BonusTone) && s < 16'(7 * BonusTone))) bonus_frequency = 10'd475;
        else if ((s >= 16'(BonusTone) && s < 16'(2 * BonusTone)) || (s >= 16'(4 * BonusTone) && s < 16'(5 * BonusTone)) ||
                 (s >= 16'(7 * BonusTone))) bonus_frequency = 10'd627;
        else bonus_frequency = 10'd874;
    endfunction

    function automatic logic start_tone(input logic [17:0] s);  // final || s % 51200 < 25440
        start_tone = s < 18'(StartPulse) ||
                     (s >= 18'(StartInterval) && s < 18'(StartInterval + StartPulse)) ||
                     (s >= 18'(2 * StartInterval) && s < 18'(2 * StartInterval + StartPulse)) ||
                     s >= 18'(3 * StartInterval);
    endfunction

    function automatic logic [15:0] advance(input logic [15:0] p, input logic [9:0] f);  // (p + f) % 48000
        logic [16:0] sum;
        sum = 17'(p) + 17'(f);
        advance = sum >= 17'd48000 ? 16'(sum - 17'd48000) : 16'(sum);
    endfunction

    // render()'s Racing branch runs this frame.
    logic racing_render;
    assign racing_render = id_q == 5'd15 && !preview_q && !finished_q && !paused_q;

    // ---- predicted timers after this frame's render (from the post-event state)
    logic [17:0] crash_after, start_after, bonus_after, crash_gap, bonus_run;
    always_comb begin
        crash_gap = 18'(CrashTotal) - 18'(crash_sample);                 // samples before the bonus may run
        bonus_run = crash_gap >= 18'd800 ? 18'd0 : 18'd800 - crash_gap;
        crash_after = 18'(crash_sample) + 18'd800;
        if (crash_after > 18'(CrashTotal)) crash_after = 18'(CrashTotal);
        start_after = start_sample + 18'd800;
        if (start_after > 18'(StartTotal)) start_after = 18'(StartTotal);
        bonus_after = 18'(bonus_sample) + bonus_run;
        if (bonus_after > 18'(BonusTotal)) bonus_after = 18'(BonusTotal);
        if (!racing_render) begin                                 // render() leaves them as they are
            crash_after = 18'(crash_sample);
            start_after = start_sample;
            bonus_after = 18'(bonus_sample);
        end
    end

    // ---- tone pipeline helpers
    logic [15:0]        midpoint;
    logic signed [14:0] input_next;
    logic signed [49:0] tone_rounded;
    logic [13:0]        elapsed;
    logic               slow_half;
    logic [16:0]        alt_phase;
    logic [15:0]        faded_integer;
    logic [15:0]        tone_integer;
    always_comb begin
        midpoint = alternating ? 16'd24000 : 16'(period >> 1);
        input_next = remaining > 14'd960 ? (phase < midpoint ? -15'sd6000 : 15'sd6000) : previous_input;
        tone_rounded = 50'((tone_product + (99'sd1 <<< 47)) >>> 48);
        elapsed = total - remaining;
        slow_half = ((elapsed / 14'd720) & 14'd1) != 0;            // frequency 240 instead of 480
        alt_phase = 17'(phase) + (slow_half ? 17'd240 : 17'd480);
        // floor(m * remaining / 960) of a Q.32 magnitude = floor(floor(P / 2^38) / 15).
        faded_integer = 16'(19'(tone_faded >> 38) / 19'd15);
        tone_integer = remaining <= 14'd960 ? 16'(faded_integer) : 16'(tone_magnitude >> FracBits);
    end

    // ---- stereo helpers
    logic signed [11:0] clamped;
    logic [8:0]         gain_l, gain_r;
    logic [15:0]        mono_magnitude;
    always_comb begin
        clamped = position < 12'sd0 ? 12'sd0 : position > 12'sd320 ? 12'sd320 : position;
        gain_l = 12'sd320 - clamped > 12'sd160 ? 9'd160 : 9'(12'sd320 - clamped);
        gain_r = clamped > 12'sd160 ? 9'd160 : 9'(clamped);
        mono_magnitude = mono < 16'sd0 ? 16'(-mono) : 16'(mono);
    end

    // ---- tone calls for the bank that is active (game_ or demo_): Audio::trigger
    // arguments and the clear of that bank.
    logic [4:0]         call_events;
    logic               call_shooting, call_clear;
    logic signed [11:0] call_x;
    always_comb begin
        if (demo_active) begin
            call_events = demo_events_q;
            call_shooting = demo_shooting_q;
            call_x = demo_x_q;
            call_clear = clear_demo_q;
        end else begin
            call_events = events_q & ((shooting_q && !fire_q) ? 5'b01111 : 5'b11111);
            call_shooting = shooting_q;
            call_x = game_x_q;
            call_clear = clear_q;
        end
    end

    // Bank swap: at clock 1 of the frame always, at clock 3 when the active bank
    // is not the one render() plays.
    logic do_swap;
    assign do_swap = index == 10'd0 && (tick == 8'd1 || (tick == 8'd3 && demo_active != preview_q));

    always_ff @(posedge clk) begin
        if (reset) begin
            s_remaining <= '0; s_total <= '0; s_phase <= '0; s_period <= '0;
            s_collision <= 1'b0; s_alternating <= 1'b0; s_tone_x <= 12'sd160;
            s_filtered <= '0; s_previous_input <= '0;
        end else if (!frame && do_swap) begin
            s_remaining <= remaining; s_total <= total; s_phase <= phase; s_period <= period;
            s_collision <= collision; s_alternating <= alternating; s_tone_x <= tone_x;
            s_filtered <= filtered; s_previous_input <= previous_input;
        end
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_ld) begin
            s_alternating <= ss_d[0:0];
            s_collision <= ss_d[1:1];
            s_filtered <= ss_d[51:2];
            s_period <= ss_d[59:52];
            s_phase <= ss_d[75:60];
            s_previous_input <= ss_d[90:76];
            s_remaining <= ss_d[104:91];
            s_tone_x <= ss_d[116:105];
            s_total <= ss_d[130:117];
        end
        // END save state
    end

    always_ff @(posedge clk) begin
        sample_strobe <= 1'b0;
        if (reset) begin
            demo_active <= 1'b0;
            remaining <= '0; total <= '0; phase <= '0; period <= '0;
            collision <= 1'b0; alternating <= 1'b0; tone_x <= 12'sd160;
            filtered <= '0; previous_input <= '0;
            crash_sample <= '0; crash_phase <= '0;          // construction starts crash recovery at zero
            bonus_sample <= 16'(BonusTotal); bonus_phase <= '0;
            start_sample <= 18'(StartTotal); start_phase <= '0;
            engine_phase <= '0; crash_x <= 12'sd160; bonus_x <= 12'sd160;
            racing_starting <= 1'b0; racing_recovering <= 1'b1; racing_player_visible <= 1'b1;
            sample_l <= '0; sample_r <= '0;
            tick <= '0; index <= 10'd800;
            clear_q <= 1'b0; events_q <= '0; shooting_q <= 1'b0; fire_q <= 1'b1; game_x_q <= 12'sd160;
            start_q <= 1'b0; bonus_q <= 1'b0; collision_q <= 1'b0;
            bonus_x_q <= 12'sd160; collision_x_q <= 12'sd160; engine_x_q <= 12'sd160;
            finished_q <= 1'b0; paused_q <= 1'b0; stereo_q <= 1'b0; id_q <= '0; speed_q <= 8'(StartSpeed);
            clear_demo_q <= 1'b0; demo_events_q <= '0; demo_shooting_q <= 1'b0; demo_x_q <= 12'sd160;
            preview_q <= 1'b0;
        end else if (frame) begin
            clear_q <= clear_game_tone; events_q <= game_events; shooting_q <= game_shooting;
            fire_q <= shooting_fire_sound; game_x_q <= game_x;
            start_q <= racing_start; bonus_q <= racing_bonus; collision_q <= racing_collision;
            bonus_x_q <= racing_bonus_x; collision_x_q <= racing_collision_x; engine_x_q <= engine_x;
            finished_q <= render_finished; paused_q <= render_paused; stereo_q <= stereo;
            id_q <= content_id; speed_q <= racing_speed;
            clear_demo_q <= clear_demo; demo_events_q <= demo_events; demo_shooting_q <= demo_shooting;
            demo_x_q <= demo_x; preview_q <= render_preview;
            tick <= '0;
            index <= '0;
        end else begin
            tick <= tick + 8'd1;
            if (tick == 8'd255 && index != 10'd800) index <= index + 10'd1;
            if (do_swap) begin
                remaining <= s_remaining; total <= s_total; phase <= s_phase; period <= s_period;
                collision <= s_collision; alternating <= s_alternating; tone_x <= s_tone_x;
                filtered <= s_filtered; previous_input <= s_previous_input;
                demo_active <= !demo_active;
            end
            // Clocks 0 and 2 of the frame: the calls for the active tone bank
            // (game_ or demo_), one bank each (swapped in between at clock 1).
            if (index == 10'd0 && (tick == 8'd0 || tick == 8'd2)) begin
                if (call_clear) begin
                    remaining <= '0;
                    if (demo_active) begin                // clear_demo(): demo_ = {}
                        total <= '0; phase <= '0; period <= '0;
                        collision <= 1'b0; alternating <= 1'b0; tone_x <= 12'sd160;
                        filtered <= '0; previous_input <= '0;
                    end
                end
                if (call_events != 5'd0) begin            // Audio::trigger, then x
                    phase <= '0; filtered <= '0; previous_input <= '0;
                    tone_x <= call_x;
                    collision <= !(call_events[SndWin] || call_events[SndPoint]) &&
                                 (!call_shooting || call_events[SndPaddle] || call_events[SndShot]);
                    alternating <= call_events[SndPoint] || call_events[SndWin];
                    if (call_events[SndPoint] || call_events[SndWin]) begin
                        period <= '0;
                        total <= call_events[SndWin] ? 14'(4800 + 960) : 14'(11280 + 960);
                        remaining <= call_events[SndWin] ? 14'(4800 + 960) : 14'(11280 + 960);
                    end else if (!call_shooting || call_events[SndPaddle] || call_events[SndShot]) begin
                        period <= call_events[SndPaddle] ? 8'd100 : 8'd200;
                        total <= '0;
                        remaining <= 14'(2160 + 960);
                    end else begin                        // Shooting wall: plain square wave
                        period <= 8'd60;
                        total <= '0;
                        remaining <= 14'd2400;
                    end
                end
            end
            case (tick)
                // ---- once per frame: the step's Racing calls, then render()'s prologue
                8'd0: if (index == 10'd0) begin
                    if (start_q) begin
                        start_sample <= '0; start_phase <= '0; engine_phase <= '0;
                        crash_sample <= 17'(CrashTotal);
                        bonus_sample <= 16'(BonusTotal); bonus_phase <= '0;
                    end
                    if (bonus_q) begin bonus_sample <= '0; bonus_phase <= '0; bonus_x <= bonus_x_q; end
                    if (collision_q) begin crash_sample <= '0; crash_phase <= '0; crash_x <= collision_x_q; end
                    if (preview_q || finished_q) begin
                        crash_sample <= 17'(CrashTotal);
                        bonus_sample <= 16'(BonusTotal);
                        start_sample <= 18'(StartTotal);
                    end
                end
                8'd1: if (index == 10'd0) begin
                    racing_recovering <= crash_after < 18'(CrashTotal);
                    racing_starting <= start_after < 18'(StartTotal);
                    racing_player_visible <= !(crash_after < 18'(CrashTotal)) || !crash_odd(17'(crash_after));
                    if (speed_q <= 8'(LowSpeed)) begin
                        engine_band <= 2'd0; engine_num <= 14'd65 * 14'(speed_q - 8'(StartSpeed));
                    end else if (speed_q <= 8'(MediumSpeed)) begin
                        engine_band <= 2'd1; engine_num <= 14'd50 * 14'(speed_q - 8'(LowSpeed));
                    end else begin
                        engine_band <= 2'd2; engine_num <= 14'd150 * 14'(speed_q - 8'(MediumSpeed));
                    end
                end
                8'd2: if (index == 10'd0) begin
                    case (engine_band)
                        2'd0:    engine_frequency <= 9'd128 + 9'(engine_num / 14'(LowSpeed - StartSpeed));
                        2'd1:    engine_frequency <= 9'd193 + 9'(engine_num / 14'(MediumSpeed - LowSpeed));
                        default: engine_frequency <= 9'd243 + 9'(engine_num / 14'(MaxSpeed - MediumSpeed));
                    endcase
                end

                // ---- every sample: the active tone (demo_ when previewing, else game_)
                8'd4: if (index != 10'd800) begin
                    tone_on <= remaining != 14'd0 && !paused_q;
                    racing_on <= racing_render;
                    tone_input <= input_next;
                    tone_sum <= filtered + ((50'(input_next) - 50'(previous_input)) <<< FracBits);
                end
                8'd5: tone_product <= tone_sum * $signed({1'b0, Decay});
                8'd6: if (index != 10'd800) begin
                    if (tone_on && (collision || alternating)) begin
                        filtered <= tone_rounded;
                        previous_input <= tone_input;
                    end
                    tone_negative <= tone_rounded < 0;
                    tone_magnitude <= 49'(tone_rounded < 0 ? -tone_rounded : tone_rounded);
                end
                8'd7: tone_faded <= 59'(tone_magnitude) * 59'(remaining);
                8'd8: if (index != 10'd800) begin
                    position <= tone_x;
                    if (!tone_on) mono <= '0;
                    else begin
                        if (collision || alternating) mono <= tone_negative ? -$signed(tone_integer) : $signed(tone_integer);
                        else mono <= phase < 16'(period >> 1) ? 16'sd6000 : -16'sd6000;
                        if (alternating) phase <= alt_phase >= 17'd48000 ? 16'(alt_phase - 17'd48000) : 16'(alt_phase);
                        else phase <= phase + 16'd1 == 16'(period) ? '0 : phase + 16'd1;
                        remaining <= remaining - 14'd1;
                    end
                end

                // ---- every sample: Racing's start / engine / bonus / crash sounds
                8'd9: if (index != 10'd800 && racing_on) begin
                    position <= 12'sd160;
                    if (start_sample < 18'(StartTotal)) begin
                        if (start_tone(start_sample)) begin
                            mono <= start_phase < 16'd4800 ? 16'sd6000 : -16'sd667;
                            start_phase <= advance(start_phase, start_sample >= 18'(3 * StartInterval) ? 10'd484 : 10'd164);
                        end
                        start_sample <= start_sample + 18'd1;
                    end else begin
                        position <= engine_x_q;
                        mono <= engine_phase < 16'd4800 ? 16'sd6000 : -16'sd667;
                        engine_phase <= advance(engine_phase, 10'(engine_frequency));
                    end
                    if (crash_sample >= 17'(CrashTotal) && bonus_sample < 16'(BonusTotal)) begin
                        position <= bonus_x;
                        mono <= bonus_phase < 16'd4800 ? 16'sd6000 : -16'sd667;
                        bonus_phase <= advance(bonus_phase, bonus_frequency(bonus_sample));
                        bonus_sample <= bonus_sample + 16'd1;
                    end
                    if (crash_sample < 17'(CrashTotal)) begin
                        position <= crash_x;
                        mono <= crash_phase < 16'd4800 ? 16'sd6000 : -16'sd667;
                        crash_phase <= advance(crash_phase, crash_odd(crash_sample) ? 10'd627 : 10'd320);
                        crash_sample <= crash_sample + 17'd1;
                    end
                end

                // ---- every sample: stereo balance, output
                8'd10: begin
                    negative_out <= mono < 16'sd0;
                    scaled_l <= 23'(mono_magnitude) * 23'(stereo_q ? gain_l : 9'd160);
                    scaled_r <= 23'(mono_magnitude) * 23'(stereo_q ? gain_r : 9'd160);
                end
                8'd11: begin
                    sample_strobe <= 1'b1;
                    if (index == 10'd800) begin
                        sample_l <= '0;
                        sample_r <= '0;
                    end else begin
                        // x * g / 160 truncated toward zero = floor(floor(|x| g / 32) / 5), signed.
                        sample_l <= negative_out ? -(16'(18'(scaled_l >> 5) / 18'd5)) : 16'(18'(scaled_l >> 5) / 18'd5);
                        sample_r <= negative_out ? -(16'(18'(scaled_r >> 5) / 18'd5)) : 16'(18'(scaled_r >> 5) / 18'd5);
                    end
                end
                default: ;
            endcase
        end
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_ld) begin
            alternating <= ss_d[131:131];
            bonus_phase <= ss_d[147:132];
            bonus_q <= ss_d[148:148];
            bonus_sample <= ss_d[164:149];
            bonus_x <= ss_d[176:165];
            bonus_x_q <= ss_d[188:177];
            clear_demo_q <= ss_d[189:189];
            clear_q <= ss_d[190:190];
            collision <= ss_d[191:191];
            collision_q <= ss_d[192:192];
            collision_x_q <= ss_d[204:193];
            crash_phase <= ss_d[220:205];
            crash_sample <= ss_d[237:221];
            crash_x <= ss_d[249:238];
            demo_active <= ss_d[250:250];
            demo_events_q <= ss_d[255:251];
            demo_shooting_q <= ss_d[256:256];
            demo_x_q <= ss_d[268:257];
            engine_band <= ss_d[270:269];
            engine_frequency <= ss_d[279:271];
            engine_num <= ss_d[293:280];
            engine_phase <= ss_d[309:294];
            engine_x_q <= ss_d[321:310];
            events_q <= ss_d[326:322];
            filtered <= ss_d[376:327];
            finished_q <= ss_d[377:377];
            fire_q <= ss_d[378:378];
            game_x_q <= ss_d[390:379];
            id_q <= ss_d[395:391];
            mono <= ss_d[411:396];
            negative_out <= ss_d[412:412];
            paused_q <= ss_d[413:413];
            period <= ss_d[421:414];
            phase <= ss_d[437:422];
            position <= ss_d[449:438];
            preview_q <= ss_d[450:450];
            previous_input <= ss_d[465:451];
            racing_on <= ss_d[466:466];
            racing_player_visible <= ss_d[467:467];
            racing_recovering <= ss_d[468:468];
            racing_starting <= ss_d[469:469];
            remaining <= ss_d[483:470];
            sample_l <= ss_d[499:484];
            sample_r <= ss_d[515:500];
            sample_strobe <= ss_d[516:516];
            scaled_l <= ss_d[539:517];
            scaled_r <= ss_d[562:540];
            shooting_q <= ss_d[563:563];
            speed_q <= ss_d[571:564];
            start_phase <= ss_d[587:572];
            start_q <= ss_d[588:588];
            start_sample <= ss_d[606:589];
            stereo_q <= ss_d[607:607];
            tone_faded <= ss_d[666:608];
            tone_input <= ss_d[681:667];
            tone_magnitude <= ss_d[730:682];
            tone_negative <= ss_d[731:731];
            tone_on <= ss_d[732:732];
            tone_product <= ss_d[831:733];
            tone_sum <= ss_d[881:832];
            tone_x <= ss_d[893:882];
            total <= ss_d[907:894];
        end
        // END save state
    end
    // BEGIN save state chain (tools/gen_savestate.py)
    assign ss_q[907:0] = {total, tone_x, tone_sum, tone_product, tone_on, tone_negative, tone_magnitude, tone_input,
        tone_faded, stereo_q, start_sample, start_q, start_phase, speed_q, shooting_q, scaled_r,
        scaled_l, sample_strobe, sample_r, sample_l, remaining, racing_starting, racing_recovering,
        racing_player_visible, racing_on, previous_input, preview_q, position, phase, period,
        paused_q, negative_out, mono, id_q, game_x_q, fire_q, finished_q, filtered, events_q,
        engine_x_q, engine_phase, engine_num, engine_frequency, engine_band, demo_x_q,
        demo_shooting_q, demo_events_q, demo_active, crash_x, crash_sample, crash_phase,
        collision_x_q, collision_q, collision, clear_q, clear_demo_q, bonus_x_q, bonus_x,
        bonus_sample, bonus_q, bonus_phase, alternating, s_total, s_tone_x, s_remaining,
        s_previous_input, s_phase, s_period, s_filtered, s_collision, s_alternating};
    // END save state chain
endmodule
