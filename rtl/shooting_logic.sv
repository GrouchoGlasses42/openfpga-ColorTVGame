// Shooting Game (simulator content ID 14) game logic: a port of the
// simulator's class Shooting (shooting.h / shooting.cpp) plus the glue that
// drives it. Two flavours, chosen by the DEMO parameter:
//
// DEMO = 0, the real match: core.cpp's `shooting` + `shooting_random` and the
// resolve/apply glue around them. Commands (one-cycle pulses, see "Commands"):
//   seed_load  shooting_random.seed(seed) (static init: std::mt19937 seeded once
//              per session) and the game object as retro_init leaves it
//              (Shooting{}, apply_options() with nothing resolved, reset()).
//   reset      start_shooting_match() = resolve_shooting_settings() +
//              Shooting::reset(); the generator is NOT reseeded.
//   resolve    resolve_shooting_settings() alone (core.cpp on an Original
//              features toggle): draws from the generator, set_options (clamps
//              the live shooter/target positions), set_target_behavior.
//   restart    Shooting::reset() alone (core.cpp shooting.reset(): select_game,
//              result/pause exits, Original toggle during a match, retro_reset).
//   step       core.cpp's gameplay call
//                shooting.step(controls.shooting_direction(0), pressed & (A | Y),
//                              controls.shooting_direction(1), effective_target() != 0,
//                              true, {0, 0}, 100, 100)
//              (100% D-pad, no analog stick) followed by
//                if (events & sound_paddle) resolve_shooting_settings();
//
// DEMO = 1, the preview: ctg::Demo's `shooting` + `shooting_random_`
// (demo.cpp, Demo::step for id 14 with core.cpp's DemoOptions). Command:
//   step       one Demo::step(14, ...). With demo_new = 1 (Demo's changed_game):
//              shooting = Shooting{}, shooting_random_.seed(1), frame_ = 0, then
//              Demo::resolve_shooting_settings(options). Otherwise it re-resolves
//              when target/direction/size/speed/original differ from the
//              previous preview step's. Then: if finished, resolve + reset();
//              shooting.step((delta > 3) - (delta < -3), frame_ % 45 == 0,
//              (frame_ / 60) % 2 ? -1 : 1, target_mode != 0, false) with
//              delta = target centre - shooter_y; on a hit, resolve; ++frame_.
//              (Shot limit 15 and endless off: the Demo never changes them.)
//   seed_load, reset, resolve, restart are unused (tie to 0).
//
// Options: the session passes core.cpp's effective values (effective_target(),
// effective_direction(), effective_size(), effective_speed(), the effective
// shot limit = 15 when original). Encodings (renderer.cpp, Shooting menu):
//   target_mode     0 MANUAL (player 2 moves the target), 1 SLOW (6),
//                   2 NORMAL (11, default), 3 FAST (16), 4 RANDOM (1..3 drawn at
//                   every resolve); 5..7 behave as 2 (demo.cpp; undefined in
//                   core.cpp). Speeds in quarter-pixels per frame.
//   target_dir_mode 0 DOWN (default), 1 UP, 2 RANDOM (drawn; automatic target
//                   only), 3 BOUNCE (automatic target only)
//   target_size     0 LARGE (default), 1 SMALL, 2 RANDOM (drawn); 3 = large
//   shot_speed      0 LOW (default), 1 HIGH, 2 RANDOM (drawn); 3 = low
//   original        Original features mode: set_options' small_paddle[0] is
//                   resolved_small instead of !resolved_high_speed.
//   shot_limit      default 15 (game only; read every step like shot_limit_)
//   endless         default 0 (game only; Shooting::set_endless)
//   fire_sound      only masks audio_events (the session drives
//                   !original && option)
// target/direction/size/speed/original are read at resolve time; target_mode
// (automatic target) and shot_limit/endless at every step, as in the C++.
//
// Randomness: std::mt19937 (shooting_mt19937) and libstdc++'s
// uniform_int_distribution<unsigned> (Lemire's method).
//
// Commands are accepted only while !busy (one per clock); seed_load is
// accepted at any time. Results are valid when busy falls (restart: on the
// next clock, busy stays low). Timing (clocks, pulse to busy low): step 4-5,
// + ~7 per random draw when a hit re-resolves (worst ~37); resolve/reset 5-34;
// seed_load ~626; DEMO step 5-100 (up to three resolves), with demo_new + ~626
// of generator seeding. (A uniform(1, 3) draw rejects and redraws only when
// the generator output is exactly 0.)
//
// The core uses the two instances through shooting_pair (end of this file),
// which shares one two-bank generator between them (SHARED_RNG = 1).
//
// Verified frame by frame against Shooting + the core.cpp glue and ctg::Demo
// in sim/shooting_test.cpp.
module shooting_logic #(
    parameter bit DEMO = 1'b0,
    parameter bit SHARED_RNG = 1'b0   // 1: use the rng_* ports (shooting_pair) instead of an own generator
) (
    // BEGIN save state ports (tools/gen_savestate.py)
    input  logic           ss_ld,   // load the chain from ss_d this clock
    input  logic [ 322:0]  ss_d,
    output logic [ 322:0]  ss_q,
    // END save state ports
    input  logic               clk,
    input  logic               seed_load,      // game: seed the generator, power-on state
    input  logic               reset,          // game: start_shooting_match()
    input  logic               resolve,        // game: resolve_shooting_settings()
    input  logic               restart,        // game: Shooting::reset()
    input  logic               step,           // one-cycle pulse: one frame
    input  logic               demo_new,       // DEMO: with step, Demo's changed_game
    output logic               busy,
    output logic               step_done,      // one-cycle pulse when a step has finished

    // Held button state, CONVENTIONS.md layout: bit 0 up, 1 down.
    // buttons0 = player 1 (shooter), buttons1 = player 2 (manual target).
    // pressed0[4] = A or Y newly pressed this frame (core.cpp pressed & (A | Y)).
    // Game only (the preview plays itself).
    input  logic [7:0]         buttons0,
    input  logic [7:0]         buttons1,
    input  logic [7:0]         pressed0,
    input  logic [8:0]         sensitivity,    // game: D-pad sensitivity (25..400) for the shooter and a manual target
    input  logic [31:0]        seed,           // game: read at seed_load

    // Options (see above for encodings and defaults).
    input  logic               original,         // default 0
    input  logic [2:0]         target_mode,      // default 2
    input  logic [1:0]         target_dir_mode,  // default 0
    input  logic [1:0]         target_size,      // default 0
    input  logic [1:0]         shot_speed,       // default 0
    input  logic [7:0]         shot_limit,       // default 15
    input  logic               endless,          // default 0
    input  logic               fire_sound,       // default 1

    // ShootingState
    output logic signed [11:0] shooter_y,
    output logic signed [11:0] target_y,
    output logic [11:0]        shot_x,         // also the preview's demo sound x
    output logic signed [11:0] shot_y,
    output logic [31:0]        shots,          // saturating, as the C++ unsigned
    output logic [31:0]        hits,
    output logic [31:0]        frame,          // wraps to 0 after 0xffffffff
    output logic               flying,
    output logic               hit,
    output logic               finished,

    // For the renderer
    output logic               target_visible, // Shooting::target_visible()
    output logic               shot_visible,   // Shooting::shot_visible()
    output logic [3:0]         shots_tens,     // shots / 10 % 10
    output logic [3:0]         shots_ones,     // shots % 10
    output logic               shots_ge10,     // shots >= 10
    output logic               shots_ge20,     // shots >= 20
    output logic [3:0]         hits_tens,
    output logic [3:0]         hits_ones,
    output logic               hits_ge10,
    output logic               hits_ge20,

    // Events of the last step (held until the next step)
    output logic [4:0]         events,         // step()'s sound bits (& sound_mask): 0 wall
                                               // (unused), 1 paddle (hit), 2 point (shot
                                               // left), 3 win (limit reached), 4 shot (fired)
    output logic               player1_shot,   // event_player1_shot (rumble in the simulator)
    output logic [4:0]         audio_events,   // events with shot masked when !fire_sound

    // Private Shooting members and resolved glue settings, for the test.
    output logic               high_speed,     // high_speed_ (= resolved high speed)
    output logic               small_shooter,  // small_paddle_[0]
    output logic               small_target,   // small_paddle_[1] (= resolved small)
    output logic [4:0]         target_speed,   // target_speed_
    output logic               target_up,      // target_direction_ < 0
    output logic               start_up,       // target_start_direction_ < 0
    output logic               target_bounce,  // target_bounce_
    output logic signed [11:0] target_position,// target_position_ (quarter pixels)
    output logic [11:0]        shot_position,  // shot_position_ (quarter pixels)
    output logic [5:0]         target_blink_phase,
    output logic [5:0]         shot_blink_phase,
    output logic [15:0]        rng_draws,      // generator outputs consumed since seeding (wraps)
    output logic [5:0]         demo_fire_phase,  // DEMO: frame_ % 45
    output logic [6:0]         demo_dir_phase,   // DEMO: frame_ % 120

    // SHARED_RNG = 1: an external shooting_mt19937 generator (see shooting_pair).
    output logic               rng_seed_req,     // reseed (seed: `seed`, DEMO: 1)
    output logic               rng_next_req,     // one output please
    input  logic               rng_busy_in,
    input  logic               rng_valid_in,
    input  logic [31:0]        rng_value_in
);
    localparam logic [4:0] SoundPaddle = 5'd2, SoundPoint = 5'd4, SoundWin = 5'd8, SoundShot = 5'd16;

    typedef enum logic [3:0] {
        Idle, Seeding, Restart, Prep, Move, Shot, Sweep, Check, ResolveSlot, ResolveWait, ResolveDraw, Apply
    } stage_t;
    stage_t stage;   // power-up value Idle (0)
    assign busy = stage != Idle;

    // What follows a resolve (Apply): match reset or not, and where to go.
    typedef enum logic [1:0] { ThenIdle, ThenStepDone, ThenRestart, ThenPrep } then_t;
    then_t then_stage;
    logic  then_reset;   // Shooting::reset() after the resolve

    // ---- random generator
    logic        rng_seed, rng_next, rng_busy, rng_valid;
    logic [31:0] rng_value;
    assign rng_seed = DEMO ? (stage == Idle && step && demo_new) : seed_load;
    assign rng_seed_req = rng_seed;
    assign rng_next_req = rng_next;
    generate
    if (SHARED_RNG) begin : external_rng
        assign rng_busy = rng_busy_in;
        assign rng_valid = rng_valid_in;
        assign rng_value = rng_value_in;
    end else begin : own_rng
        // Standalone use (module tests): no save-state chain here.
        /* verilator lint_off PINMISSING */
        shooting_mt19937 rng (
            .clk, .reset(rng_seed), .seed(DEMO ? 32'd1 : seed), .next(rng_next), .bank(1'b0), .busy(rng_busy),
            .valid(rng_valid), .value(rng_value),
            .ss_mem_sel(1'b0), .ss_mem_addr('0), .ss_mem_we(1'b0), .ss_mem_wdata('0), .ss_mem_q());
        /* verilator lint_on PINMISSING */
        logic unused_rng_ports;
        assign unused_rng_ports = &{1'b0, rng_busy_in, rng_valid_in, rng_value_in};
    end
    endgenerate

    // ---- inputs of the step being run
    logic       fire;
    logic [1:0] dir0, dir1;      // 0 none, 1 down (+1), 2 up (-1)
    logic signed [7:0]  digital_rem0, digital_rem1;   // digital_remainder_[0] (shooter), [1] (manual target)
    logic signed [11:0] sweep_offset;                 // previous_target_position - min_position
    logic signed [7:0]  sweep_move, sweep_k;          // manual movement (0 otherwise) and the offset being checked
    logic               swept;                        // a position on the path overlaps the shot
    logic       unused_inputs;   // left/right/gears are not used by this game
    assign unused_inputs = &{1'b0, buttons0[7:2], buttons1[7:2], pressed0[7:5], pressed0[3:0]};

    // Previous preview step's options (Demo::options_).
    logic [2:0] old_target;
    logic [1:0] old_dir, old_size, old_speed;
    logic       old_original;
    logic       options_changed;
    assign options_changed = {old_target, old_dir, old_size, old_speed, old_original} !=
                             {target_mode, target_dir_mode, target_size, shot_speed, original};

    // controls.paddle_direction: (down != 0) - (up != 0); both held = 0.
    function automatic logic [1:0] direction(input logic up, input logic down);
        return down && !up ? 2'd1 : (up && !down ? 2'd2 : 2'd0);
    endfunction

    // ---- geometry (shooting.h)
    function automatic logic signed [11:0] shooter_half(input logic is_small);
        return is_small ? 12'sd8 : 12'sd16;             // paddle_height(0) / 2
    endfunction
    function automatic logic signed [11:0] min_position(input logic is_small);
        return is_small ? 12'sd0 : -12'sd32;           // target_min_y() * 4
    endfunction
    function automatic logic signed [11:0] max_position(input logic is_small);
        return is_small ? 12'sd835 : 12'sd867;          // target_max_y() * 4 + 3
    endfunction
    function automatic logic signed [11:0] position_range(input logic is_small);
        return is_small ? 12'sd836 : 12'sd900;          // (max_y - min_y + 1) * 4
    endfunction
    function automatic logic signed [11:0] clamp_shooter(input logic signed [11:0] y, input logic is_small);
        logic signed [11:0] lo, hi;
        lo = 12'sd24 - shooter_half(is_small);
        hi = 12'sd216 + shooter_half(is_small);
        return y < lo ? lo : (y > hi ? hi : y);
    endfunction
    // digital_motion(direction, speed, sensitivity, remainder) (analog_motion.h):
    // {movement, new remainder}; the remainder is dropped on stop or reversal,
    // sum / 100 and sum % 100 truncate (|sum| * 5243 >> 19 is |sum| / 100 below 9800).
    function automatic logic [15:0] digital_motion(input logic signed [1:0] md_dir, input logic [4:0] md_speed,
                                                   input logic [8:0] md_sens, input logic signed [7:0] md_rem);
        logic signed [15:0] md_sum, md_move;
        logic [14:0] md_mag, md_quot;
        logic [28:0] md_prod;
        md_sum = (md_dir == 2'sd0 || (md_rem > 0 && md_dir < 0) || (md_rem < 0 && md_dir > 0)) ? 16'sd0 : 16'(md_rem);
        if (md_dir > 0) md_sum = md_sum + 16'(14'(md_speed) * 14'(md_sens));
        if (md_dir < 0) md_sum = md_sum - 16'(14'(md_speed) * 14'(md_sens));
        md_mag = md_sum < 0 ? 15'(-md_sum) : 15'(md_sum);
        md_prod = 29'(md_mag) * 29'd5243;
        md_quot = 15'(md_prod[28:19]);
        md_move = md_sum < 0 ? 16'sd0 - 16'(md_quot) : 16'(md_quot);
        return {8'(md_move), 8'(md_sum - md_move * 16'sd100)};
    endfunction
    function automatic logic signed [1:0] signed_dir(input logic [1:0] d);   // 1 down (+), 2 up (-)
        return d == 2'd1 ? 2'sd1 : d == 2'd2 ? -2'sd1 : 2'sd0;
    endfunction

    // C++ int division by 4 truncates toward zero.
    function automatic logic signed [11:0] quarter(input logic signed [11:0] v);
        return (v + (v < 0 ? 12'sd3 : 12'sd0)) >>> 2;
    endfunction

    // ---- visibility
    assign target_visible = target_blink_phase < 6'd45;   // target_blinking_ is always set
    assign shot_visible = flying && shot_blink_phase < 6'd24;
    assign audio_events = events & ~(fire_sound ? 5'd0 : SoundShot);

    // ---- resolve_shooting_settings(): four slots, each fixed or drawn
    logic [1:0] slot;                 // 0 target, 1 direction, 2 size, 3 speed
    logic [1:0] r_target, r_dir;      // resolved target (1..3 when random) and direction
    logic       r_small, r_high;
    logic       slot_draws;           // this slot needs a random number
    logic       slot_three;           // ... from uniform(1, 3) (else uniform(0, 1))
    always_comb begin
        case (slot)
            2'd0: slot_draws = target_mode == 3'd4;
            2'd1: slot_draws = target_mode != 3'd0 && target_dir_mode == 2'd2;
            2'd2: slot_draws = target_size == 2'd2;
            default: slot_draws = shot_speed == 2'd2;
        endcase
        slot_three = slot == 2'd0;
    end
    // uniform_int_distribution<unsigned>: Lemire, product = g * range, accept when
    // low = product % 2^32 >= (-range % range) (0 for range 2, 1 for range 3),
    // result = product >> 32. Without a multiplier: range 2 gives g >> 31 and
    // never rejects; range 3 gives 0 / 1 / 2 for g below 0x55555556 / below
    // 0xAAAAAAAB / above (3g >= 2^32, 3g >= 2^33) and rejects only g = 0
    // (3g = 0 mod 2^32, 3 being odd).
    logic        reject;
    logic [1:0]  drawn;
    assign reject = slot_three && rng_value == 32'd0;
    assign drawn = !slot_three ? {1'b0, rng_value[31]}
                 : rng_value >= 32'haaaaaaab ? 2'd2 : rng_value >= 32'h55555556 ? 2'd1 : 2'd0;

    // ---- BCD score digits: value % 100 and sticky >= 10 / >= 20 flags.
    function automatic logic [9:0] bcd_increment(input logic [3:0] tens, input logic [3:0] ones,
                                                 input logic ge10, input logic ge20);
        logic carry;
        carry = ones == 4'd9;
        return {carry ? (tens == 4'd9 ? 4'd0 : tens + 4'd1) : tens,
                carry ? 4'd0 : ones + 4'd1,
                ge10 | carry, ge20 | (carry & ge10)};
    endfunction

    task automatic match_reset_state();  // Shooting::reset()
        shooter_y <= 12'sd117;
        target_y <= 12'sd101;
        shot_x <= '0;
        shot_y <= '0;
        shots <= '0;
        hits <= '0;
        frame <= '0;
        flying <= 1'b0;
        hit <= 1'b0;
        finished <= 1'b0;
        target_position <= 12'sd405;
        digital_rem0 <= '0;     // analog_remainder_ = {}; digital_remainder_ = {}
        digital_rem1 <= '0;
        shot_position <= '0;
        target_blink_phase <= '0;
        shot_blink_phase <= '0;
        target_up <= start_up;
        {shots_tens, shots_ones, shots_ge10, shots_ge20} <= '0;
        {hits_tens, hits_ones, hits_ge10, hits_ge20} <= '0;
    endtask

    task automatic default_object(input logic small0);  // Shooting{} settings (+ small_paddle_[0])
        high_speed <= 1'b0;
        small_shooter <= small0;
        small_target <= 1'b0;
        target_speed <= 5'd11;
        start_up <= 1'b0;
        target_bounce <= 1'b0;
        r_target <= 2'd2;
        r_dir <= '0;
        r_small <= 1'b0;
        r_high <= 1'b0;
        rng_draws <= '0;
        events <= '0;
        player1_shot <= 1'b0;
    endtask

    task automatic begin_resolve(input then_t follow, input logic with_reset);
        slot <= '0;
        then_stage <= follow;
        then_reset <= with_reset;
        stage <= ResolveSlot;
    endtask

    always_ff @(posedge clk) begin
        rng_next <= 1'b0;
        step_done <= 1'b0;
        if (!DEMO && seed_load) begin
            // static init of shooting_random; retro_init: apply_options() with
            // nothing resolved (set_options(false, {true, false})), reset().
            stage <= Seeding;
            default_object(1'b1);
            match_reset_state();
            target_up <= 1'b0;
        end else case (stage)
            Idle: if (!DEMO && step) begin
                // pressed & (A | Y); controls.shooting_direction(0/1)
                fire <= pressed0[4];
                dir0 <= direction(buttons0[0], buttons0[1]);
                dir1 <= direction(buttons1[0], buttons1[1]);
                events <= '0;
                player1_shot <= 1'b0;
                // if (state_.finished) return sound_none;
                if (finished) step_done <= 1'b1;
                else stage <= Move;
            end else if (!DEMO && reset) begin
                begin_resolve(ThenIdle, 1'b1);
            end else if (!DEMO && resolve) begin
                begin_resolve(ThenIdle, 1'b0);
            end else if (!DEMO && restart) begin
                match_reset_state();
            end else if (DEMO && step) begin
                events <= '0;
                player1_shot <= 1'b0;
                {old_target, old_dir, old_size, old_speed, old_original} <=
                    {target_mode, target_dir_mode, target_size, shot_speed, original};
                if (demo_new) begin
                    // shooting = ctg::Shooting{}; shooting_random_.seed(1); frame_ = 0
                    default_object(1'b0);
                    match_reset_state();
                    target_up <= 1'b0;
                    demo_fire_phase <= '0;
                    demo_dir_phase <= '0;
                    stage <= Seeding;
                end else if (options_changed) begin
                    begin_resolve(ThenRestart, 1'b0);
                end else stage <= Restart;
            end

            Seeding: if (!rng_busy) begin
                if (DEMO) begin_resolve(ThenRestart, 1'b0);
                else stage <= Idle;
            end

            // Demo: if (state.finished) { resolve_shooting_settings(options); shooting.reset(); }
            Restart: if (finished) begin_resolve(ThenPrep, 1'b1);
                     else stage <= Prep;

            // Demo's controls for this step, from the state after any resolve/reset.
            Prep: begin
                logic signed [11:0] delta;
                // target_top() + paddle_height(1) / 2 - shooter_y = target_y + 16 - shooter_y
                delta = target_y + 12'sd16 - shooter_y;
                dir0 <= delta > 12'sd3 ? 2'd1 : delta < -12'sd3 ? 2'd2 : 2'd0;
                fire <= demo_fire_phase == 6'd0;
                dir1 <= demo_dir_phase < 7'd60 ? 2'd1 : 2'd2;
                stage <= Move;
            end

            // Shooter (game: digital_motion(direction, 6, sensitivity, remainder);
            // demo: clamp(direction, -1, 1) * 3) and target.
            Move: begin
                logic signed [11:0] offset, next_offset, movement, phase, folded, span, period, range, shooter_move;
                logic automatic_target;
                logic [15:0] motion0, motion1;
                automatic_target = target_mode != 3'd0;
                // the preview's Shooting steps at the default 100% (its manual target moves 24)
                motion0 = digital_motion(signed_dir(dir0), 5'd6, DEMO ? 9'd100 : sensitivity, digital_rem0);
                motion1 = digital_motion(signed_dir(dir1), 5'd24, DEMO ? 9'd100 : sensitivity, digital_rem1);
                shooter_move = DEMO ? 12'(signed_dir(dir0)) * 12'sd3 : 12'($signed(motion0[15:8]));
                if (!DEMO) begin
                    digital_rem0 <= $signed(motion0[7:0]);
                    digital_rem1 <= automatic_target ? 8'sd0 : $signed(motion1[7:0]);
                end
                shooter_y <= clamp_shooter(shooter_y + shooter_move, small_shooter);
                range = position_range(small_target);
                span = range - 12'sd1;
                period = span + span;
                offset = target_position - min_position(small_target);
                if (automatic_target && target_bounce) begin
                    phase = target_up ? period - offset : offset;
                    folded = phase + 12'(target_speed);
                    if (folded >= period) folded = folded - period;
                    next_offset = folded <= span ? folded : period - folded;
                    target_up <= !(folded < span);   // target_speed_ is never 0
                end else begin
                    // automatic: (target_speed_ % range) * target_direction_;
                    // manual: digital_motion(direction, 24, sensitivity, remainder)
                    movement = automatic_target ? (target_up ? -(12'(target_speed)) : 12'(target_speed))
                                                : 12'($signed(motion1[15:8]));
                    next_offset = offset + movement;
                    if (next_offset < 0) next_offset = next_offset + range;
                    else if (next_offset >= range) next_offset = next_offset - range;
                end
                target_position <= next_offset + min_position(small_target);
                // the manual target's path for the swept shot check (Sweep)
                sweep_offset <= offset;
                sweep_move <= DEMO || automatic_target ? 8'sd0 : $signed(motion1[15:8]);
                sweep_k <= '0;
                swept <= 1'b0;
                frame <= frame + 32'd1;
                target_blink_phase <= target_blink_phase == 6'd58 ? 6'd0 : target_blink_phase + 6'd2;
                if (DEMO) begin  // ++frame_ (its values were used in Prep)
                    demo_fire_phase <= demo_fire_phase == 6'd44 ? 6'd0 : demo_fire_phase + 6'd1;
                    demo_dir_phase <= demo_dir_phase == 7'd119 ? 7'd0 : demo_dir_phase + 7'd1;
                end
                stage <= Shot;
            end

            Shot: begin
                logic        now_flying;
                logic [11:0] position;
                target_y <= quarter(target_position);
                now_flying = flying;
                position = shot_position;
                if (fire && !flying) begin
                    now_flying = 1'b1;
                    flying <= 1'b1;
                    hit <= 1'b0;
                    shot_y <= shooter_y;
                    shot_blink_phase <= '0;
                    position = 12'd190;
                    events <= events | SoundShot;
                    player1_shot <= 1'b1;
                end else if (flying) begin
                    // (phase + 2) % 39
                    shot_blink_phase <= shot_blink_phase >= 6'd37 ? shot_blink_phase - 6'd37 : shot_blink_phase + 6'd2;
                end
                if (now_flying) begin
                    position = position + (high_speed ? 12'd24 : 12'd12);
                    shot_position <= position;
                    shot_x <= position >> 2;
                end
                stage <= Sweep;
            end

            // if (!automatic_target && digital_sensitivity > 100): the target's positions
            // from the previous one up to (not including) the new one, one per clock.
            Sweep: begin
                logic signed [11:0] position, top, height;
                if (DEMO || !flying || sensitivity <= 9'd100 || 8'(sweep_k) == sweep_move || swept) stage <= Check;
                else begin
                    position = sweep_offset + 12'(sweep_k);
                    if (position < 0) position = position + position_range(small_target);
                    else if (position >= position_range(small_target)) position = position - position_range(small_target);
                    top = quarter(position + min_position(small_target)) + (small_target ? 12'sd8 : 12'sd0);
                    height = small_target ? 12'sd16 : 12'sd33;
                    swept <= shot_y + 12'sd2 > top && shot_y - 12'sd2 < top + height;
                    sweep_k <= sweep_move < 0 ? sweep_k - 8'sd1 : sweep_k + 8'sd1;
                end
            end

            Check: begin
                logic signed [11:0] top, height, sx;
                logic        overlap, leave, scored;
                logic [31:0] count;
                logic [7:0]  limit;   // shot_limit_ (the Demo's Shooting{} keeps 15)
                top = target_y + (small_target ? 12'sd8 : 12'sd0);   // target_top()
                height = small_target ? 12'sd16 : 12'sd33;           // paddle_height(1)
                sx = $signed(shot_x);
                overlap = (shot_y + 12'sd2 > top && shot_y - 12'sd2 < top + height) || swept;
                leave = flying && shot_x >= 12'd320;
                scored = flying && !hit && sx + 12'sd7 > 12'sd265 && sx < 12'sd273 && overlap;
                limit = DEMO ? 8'd15 : shot_limit;
                stage <= Idle;
                if (scored) begin
                    hit <= 1'b1;
                    if (hits != 32'hffffffff) begin
                        // (the preview never passes 15: narrow counters there)
                        hits <= DEMO ? {27'd0, hits[4:0] + 5'd1} : hits + 32'd1;
                        {hits_tens, hits_ones, hits_ge10, hits_ge20} <= bcd_increment(hits_tens, hits_ones, hits_ge10, hits_ge20);
                    end
                    events <= events | SoundPaddle;
                    // if (events & sound_paddle) resolve_shooting_settings();
                    begin_resolve(ThenStepDone, 1'b0);
                end else step_done <= 1'b1;
                if (leave) begin
                    flying <= 1'b0;
                    hit <= 1'b0;
                    count = shots;
                    if (shots != 32'hffffffff) begin
                        count = shots + 32'd1;
                        {shots_tens, shots_ones, shots_ge10, shots_ge20} <= bcd_increment(shots_tens, shots_ones, shots_ge10, shots_ge20);
                    end
                    shots <= DEMO ? {27'd0, count[4:0]} : count;
                    if (DEMO ? count[4:0] >= 5'd15 : !endless && count >= 32'(limit)) begin
                        finished <= 1'b1;
                        events <= events | SoundPoint | SoundWin;
                    end else events <= events | SoundPoint;
                end
            end

            // const unsigned target = selected_target == 4 ? uniform(1, 3) : selected_target;
            //   (demo.cpp: ... : selected < 4 ? selected : 2)
            // const unsigned direction = selected_target != 0 && selected_direction == 2 ? uniform(0, 1) : selected_direction;
            // small = size == 2 ? uniform(0, 1) != 0 : size == 1;
            // high_speed = speed == 2 ? uniform(0, 1) != 0 : speed == 1;
            ResolveSlot: begin
                if (slot_draws) begin
                    rng_next <= 1'b1;
                    rng_draws <= rng_draws + 16'd1;
                    stage <= ResolveWait;
                end else begin
                    case (slot)
                        2'd0: r_target <= target_mode[2] ? 2'd2 : target_mode[1:0];
                        2'd1: r_dir <= target_dir_mode;
                        2'd2: r_small <= target_size == 2'd1;
                        default: r_high <= shot_speed == 2'd1;
                    endcase
                    slot <= slot + 2'd1;
                    if (slot == 2'd3) stage <= Apply;
                end
            end
            ResolveWait: if (rng_valid) stage <= ResolveDraw;
            ResolveDraw: begin
                if (reject) begin
                    rng_next <= 1'b1;
                    rng_draws <= rng_draws + 16'd1;
                    stage <= ResolveWait;
                end else begin
                    case (slot)
                        2'd0: r_target <= drawn + 2'd1;
                        2'd1: r_dir <= drawn;
                        2'd2: r_small <= drawn[0];
                        default: r_high <= drawn[0];
                    endcase
                    slot <= slot + 2'd1;
                    stage <= slot == 2'd3 ? Apply : ResolveSlot;
                end
            end

            // shooting.set_options(high, {original ? small : !high, small});
            // shooting.set_target_behavior(speeds[target], direction == 1 ? -1 : 1, true, direction == 3);
            // then, when then_reset, shooting.reset().
            Apply: begin
                logic signed [11:0] position;
                logic               bounce, small0;
                small0 = original ? r_small : !r_high;
                high_speed <= r_high;
                small_shooter <= small0;
                small_target <= r_small;
                shooter_y <= clamp_shooter(shooter_y, small0);
                position = target_position < min_position(r_small) ? min_position(r_small)
                         : target_position > max_position(r_small) ? max_position(r_small) : target_position;
                target_position <= position;
                target_y <= quarter(position);
                target_speed <= r_target == 2'd1 ? 5'd6 : r_target == 2'd3 ? 5'd16 : 5'd11;  // {11, 6, 11, 16}
                start_up <= r_dir == 2'd1;
                bounce = r_dir == 2'd3;
                if (!bounce || !target_bounce) target_up <= r_dir == 2'd1;
                target_bounce <= bounce;
                if (then_reset) begin
                    match_reset_state();
                    target_up <= r_dir == 2'd1;
                end
                case (then_stage)
                    ThenIdle: stage <= Idle;
                    ThenStepDone: begin step_done <= 1'b1; stage <= Idle; end
                    ThenRestart: stage <= Restart;
                    default: stage <= Prep;
                endcase
            end

            default: stage <= Idle;
        endcase
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_ld) begin
            demo_dir_phase <= ss_d[6:0];
            demo_fire_phase <= ss_d[12:7];
            digital_rem0 <= ss_d[20:13];
            digital_rem1 <= ss_d[28:21];
            dir0 <= ss_d[30:29];
            dir1 <= ss_d[32:31];
            events <= ss_d[37:33];
            finished <= ss_d[38:38];
            fire <= ss_d[39:39];
            flying <= ss_d[40:40];
            frame <= ss_d[72:41];
            high_speed <= ss_d[73:73];
            hit <= ss_d[74:74];
            hits <= ss_d[106:75];
            hits_ge10 <= ss_d[107:107];
            hits_ge20 <= ss_d[108:108];
            hits_ones <= ss_d[112:109];
            hits_tens <= ss_d[116:113];
            old_dir <= ss_d[118:117];
            old_original <= ss_d[119:119];
            old_size <= ss_d[121:120];
            old_speed <= ss_d[123:122];
            old_target <= ss_d[126:124];
            player1_shot <= ss_d[127:127];
            r_dir <= ss_d[129:128];
            r_high <= ss_d[130:130];
            r_small <= ss_d[131:131];
            r_target <= ss_d[133:132];
            rng_draws <= ss_d[149:134];
            rng_next <= ss_d[150:150];
            shooter_y <= ss_d[162:151];
            shot_blink_phase <= ss_d[168:163];
            shot_position <= ss_d[180:169];
            shot_x <= ss_d[192:181];
            shot_y <= ss_d[204:193];
            shots <= ss_d[236:205];
            shots_ge10 <= ss_d[237:237];
            shots_ge20 <= ss_d[238:238];
            shots_ones <= ss_d[242:239];
            shots_tens <= ss_d[246:243];
            slot <= ss_d[248:247];
            small_shooter <= ss_d[249:249];
            small_target <= ss_d[250:250];
            stage <= stage_t'(ss_d[254:251]);
            start_up <= ss_d[255:255];
            step_done <= ss_d[256:256];
            sweep_k <= ss_d[264:257];
            sweep_move <= ss_d[272:265];
            sweep_offset <= ss_d[284:273];
            swept <= ss_d[285:285];
            target_blink_phase <= ss_d[291:286];
            target_bounce <= ss_d[292:292];
            target_position <= ss_d[304:293];
            target_speed <= ss_d[309:305];
            target_up <= ss_d[310:310];
            target_y <= ss_d[322:311];
        end
        // END save state
    end
    // BEGIN save state chain (tools/gen_savestate.py)
    assign ss_q[322:0] = {target_y, target_up, target_speed, target_position, target_bounce, target_blink_phase,
        swept, sweep_offset, sweep_move, sweep_k, step_done, start_up, stage, small_target,
        small_shooter, slot, shots_tens, shots_ones, shots_ge20, shots_ge10, shots, shot_y, shot_x,
        shot_position, shot_blink_phase, shooter_y, rng_next, rng_draws, r_target, r_small, r_high,
        r_dir, player1_shot, old_target, old_speed, old_size, old_original, old_dir, hits_tens,
        hits_ones, hits_ge20, hits_ge10, hits, hit, high_speed, frame, flying, fire, finished,
        events, dir1, dir0, digital_rem1, digital_rem0, demo_fire_phase, demo_dir_phase};
    // END save state chain
endmodule

// The core's two Shooting Game instances with one shared generator RAM and
// datapath (shooting_mt19937 with two banks: core.cpp's shooting_random and
// Demo's shooting_random_): `game` (DEMO = 0, the real match) and `preview`
// (DEMO = 1, the menu preview). See shooting_logic for the commands and
// options; both instances read the same option inputs (core.cpp's effective
// values). The session runs one command at a time (wait for busy low), so the
// two never use the generator at the same time.
//
// The scene outputs (for shooting_render) show the instance selected by
// view_demo (render_shooting(preview ? demo.shooting : shooting)).
module shooting_pair (
    // BEGIN save state ports (tools/gen_savestate.py)
    input  logic           ss_ld,   // load the chain from ss_d this clock
    input  logic [ 806:0]  ss_d,
    output logic [ 806:0]  ss_q,
    // END save state ports
    input  logic               clk,
    // Real match commands (shooting_logic DEMO = 0)
    input  logic               seed_load,      // seed shooting_random from `seed` (once per session)
    input  logic               reset,          // start_shooting_match()
    input  logic               resolve,        // resolve_shooting_settings()
    input  logic               restart,        // shooting.reset()
    input  logic               step,           // gameplay frame
    // Preview commands (shooting_logic DEMO = 1)
    input  logic               demo_step,      // Demo::step(14, ...)
    input  logic               demo_new,       // with demo_step: changed_game
    output logic               busy,           // either instance working
    output logic               step_done,      // game step finished (pulse)
    output logic               demo_step_done, // preview step finished (pulse)

    input  logic [7:0]         buttons0, buttons1, pressed0,
    input  logic [8:0]         sensitivity,
    input  logic [31:0]        seed,
    input  logic               original,
    input  logic [2:0]         target_mode,
    input  logic [1:0]         target_dir_mode, target_size, shot_speed,
    input  logic [7:0]         shot_limit,
    input  logic               endless, fire_sound,

    // Scene of the view_demo instance, for shooting_render
    input  logic               view_demo,
    output logic               hit, small_shooter, small_target, target_visible, shot_visible,
    output logic signed [11:0] shooter_y, target_y, shot_y,
    output logic [11:0]        shot_x,
    output logic [3:0]         shots_tens, shots_ones, hits_tens, hits_ones,
    output logic               shots_ge10, shots_ge20, hits_ge10, hits_ge20,

    // Real match results (valid when busy is low)
    output logic               finished,       // ShootingState::finished (core.cpp result())
    output logic [4:0]         events,         // last game step's events (& sound_mask)
    output logic [4:0]         audio_events,   // ... shot masked when !fire_sound
    output logic               player1_shot,   // event_player1_shot (rumble)
    output logic [11:0]        game_shot_x,    // ShootingState::shot_x (trigger_game x)
    // Preview results
    output logic [4:0]         demo_events,    // Demo::step's return value
    output logic [4:0]         demo_audio_events, // ... shot masked when !fire_sound
    output logic [11:0]        demo_shot_x,    // demo.shooting.state().shot_x (trigger_demo x)
    // save states (savestate_ctrl.sv): the generator's state RAM
    input  logic               ss_mem_sel,
    input  logic [10:0]        ss_mem_addr,
    input  logic               ss_mem_we,
    input  logic [31:0]        ss_mem_wdata,
    output logic [31:0]        ss_mem_q
);
    logic        g_seed, g_next, d_seed, d_next, rng_busy, rng_valid;
    logic [31:0] rng_value;
    shooting_mt19937 #(.BANKS(2)) rng (
        .ss_ld, .ss_d(ss_d[160:0]), .ss_q(ss_q[160:0]), // save state (tools/gen_savestate.py)
        .clk, .reset(g_seed | d_seed), .seed(d_seed ? 32'd1 : seed), .next(g_next | d_next),
        .bank(d_seed | d_next), .busy(rng_busy), .valid(rng_valid), .value(rng_value),
        .ss_mem_sel, .ss_mem_addr, .ss_mem_we, .ss_mem_wdata, .ss_mem_q);

    logic               g_busy, d_busy;
    logic               g_hit, g_small_shooter, g_small_target, g_target_visible, g_shot_visible;
    logic signed [11:0] g_shooter_y, g_target_y, g_shot_y;
    logic [3:0]         g_shots_tens, g_shots_ones, g_hits_tens, g_hits_ones;
    logic               g_shots_ge10, g_shots_ge20, g_hits_ge10, g_hits_ge20;
    logic               d_hit, d_small_shooter, d_small_target, d_target_visible, d_shot_visible, d_finished;
    logic signed [11:0] d_shooter_y, d_target_y, d_shot_y;
    logic [3:0]         d_shots_tens, d_shots_ones, d_hits_tens, d_hits_ones;
    logic               d_shots_ge10, d_shots_ge20, d_hits_ge10, d_hits_ge20, d_player1_shot;

    shooting_logic #(.DEMO(1'b0), .SHARED_RNG(1'b1)) game (
        .ss_ld, .ss_d(ss_d[483:161]), .ss_q(ss_q[483:161]), // save state (tools/gen_savestate.py)
        .clk, .seed_load, .reset, .resolve, .restart, .step, .demo_new(1'b0),
        .busy(g_busy), .step_done,
        .buttons0, .buttons1, .pressed0, .sensitivity, .seed, .original, .target_mode, .target_dir_mode, .target_size,
        .shot_speed, .shot_limit, .endless, .fire_sound,
        .shooter_y(g_shooter_y), .target_y(g_target_y), .shot_x(game_shot_x), .shot_y(g_shot_y),
        .shots(), .hits(), .frame(), .flying(), .hit(g_hit), .finished,
        .target_visible(g_target_visible), .shot_visible(g_shot_visible),
        .shots_tens(g_shots_tens), .shots_ones(g_shots_ones), .shots_ge10(g_shots_ge10), .shots_ge20(g_shots_ge20),
        .hits_tens(g_hits_tens), .hits_ones(g_hits_ones), .hits_ge10(g_hits_ge10), .hits_ge20(g_hits_ge20),
        .events, .player1_shot, .audio_events,
        .high_speed(), .small_shooter(g_small_shooter), .small_target(g_small_target), .target_speed(),
        .target_up(), .start_up(), .target_bounce(), .target_position(), .shot_position(),
        .target_blink_phase(), .shot_blink_phase(), .rng_draws(), .demo_fire_phase(), .demo_dir_phase(),
        .rng_seed_req(g_seed), .rng_next_req(g_next), .rng_busy_in(rng_busy), .rng_valid_in(rng_valid),
        .rng_value_in(rng_value));

    shooting_logic #(.DEMO(1'b1), .SHARED_RNG(1'b1)) preview (
        .ss_ld, .ss_d(ss_d[806:484]), .ss_q(ss_q[806:484]), // save state (tools/gen_savestate.py)
        .clk, .seed_load(1'b0), .reset(1'b0), .resolve(1'b0), .restart(1'b0), .step(demo_step), .demo_new,
        .busy(d_busy), .step_done(demo_step_done),
        .buttons0, .buttons1, .pressed0, .sensitivity, .seed, .original, .target_mode, .target_dir_mode, .target_size,
        .shot_speed, .shot_limit, .endless, .fire_sound,
        .shooter_y(d_shooter_y), .target_y(d_target_y), .shot_x(demo_shot_x), .shot_y(d_shot_y),
        .shots(), .hits(), .frame(), .flying(), .hit(d_hit), .finished(d_finished),
        .target_visible(d_target_visible), .shot_visible(d_shot_visible),
        .shots_tens(d_shots_tens), .shots_ones(d_shots_ones), .shots_ge10(d_shots_ge10), .shots_ge20(d_shots_ge20),
        .hits_tens(d_hits_tens), .hits_ones(d_hits_ones), .hits_ge10(d_hits_ge10), .hits_ge20(d_hits_ge20),
        .events(demo_events), .player1_shot(d_player1_shot), .audio_events(demo_audio_events),
        .high_speed(), .small_shooter(d_small_shooter), .small_target(d_small_target), .target_speed(),
        .target_up(), .start_up(), .target_bounce(), .target_position(), .shot_position(),
        .target_blink_phase(), .shot_blink_phase(), .rng_draws(), .demo_fire_phase(), .demo_dir_phase(),
        .rng_seed_req(d_seed), .rng_next_req(d_next), .rng_busy_in(rng_busy), .rng_valid_in(rng_valid),
        .rng_value_in(rng_value));

    logic unused_preview;
    assign unused_preview = &{1'b0, d_finished, d_player1_shot};
    assign busy = g_busy | d_busy;

    always_comb begin
        if (view_demo) begin
            {hit, small_shooter, small_target, target_visible, shot_visible} =
                {d_hit, d_small_shooter, d_small_target, d_target_visible, d_shot_visible};
            {shooter_y, target_y, shot_y, shot_x} = {d_shooter_y, d_target_y, d_shot_y, demo_shot_x};
            {shots_tens, shots_ones, hits_tens, hits_ones} = {d_shots_tens, d_shots_ones, d_hits_tens, d_hits_ones};
            {shots_ge10, shots_ge20, hits_ge10, hits_ge20} = {d_shots_ge10, d_shots_ge20, d_hits_ge10, d_hits_ge20};
        end else begin
            {hit, small_shooter, small_target, target_visible, shot_visible} =
                {g_hit, g_small_shooter, g_small_target, g_target_visible, g_shot_visible};
            {shooter_y, target_y, shot_y, shot_x} = {g_shooter_y, g_target_y, g_shot_y, game_shot_x};
            {shots_tens, shots_ones, hits_tens, hits_ones} = {g_shots_tens, g_shots_ones, g_hits_tens, g_hits_ones};
            {shots_ge10, shots_ge20, hits_ge10, hits_ge20} = {g_shots_ge10, g_shots_ge20, g_hits_ge10, g_hits_ge20};
        end
    end
    // BEGIN save state chain (tools/gen_savestate.py)
    // END save state chain
endmodule
