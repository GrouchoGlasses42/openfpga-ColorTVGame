// One rally game as the simulator's core runs it (core.cpp, rally branch of
// retro_run), and the launch-menu preview of the rally games (ctg::Demo::step,
// demo.cpp, content IDs 0-13). The real match and the preview never run at the
// same time and both start from a full reset, so they share one tennis_logic
// and one rally_opponent (two banks of opponent state).
//
// Real match. `reset` = opponent.reset(); rally_difficulty.reset(); tennis.reset()
// (the match start). `step`: one gameplay frame,
//     int directions[2]{paddle_direction(0), paddle_direction(1)};
//     if (opponent_modes[id]) {
//         difficulty = rally_difficulty.effective(opponent_modes[id]);
//         directions[1] = opponent.step(tennis.state(), difficulty, difficulty == 1);
//     }
//     before = tennis.state();
//     events = tennis.step({directions[0], directions[1], {true, !opponent_modes[id]}});
//     rally_difficulty.advance(before, events & sound_mask);
// Player 1 is always human (buttons0). Player 2 is human (buttons1) when
// opponent_mode is 0, otherwise the computer (opponent bank 1) at computer paddle
// speed. Direction = down - up (both pressed: hold), as Controls::paddle_direction.
//
// Preview. `demo_step` (with `demo_new`): one Demo::step(game_id, movement_rebound,
// anti_stalemate, {high_speed, {small_paddle0, small_paddle1}, ..., ice_hockey})
// for a rally ID. demo_new = 1 is Demo's changed_game (a new preview: tennis =
// make_rally_game(id), opponents and paddle smoothing reset, frame_ = 0). The
// preview's TennisB keeps make_rally_game's winning score 15 and endless off,
// whatever winning_score / endless say. Opponent bank 0 is opponents_[0] (left,
// fed the mirrored state), bank 1 opponents_[1] (right).
//
// Commands are one-cycle pulses while !busy (demo_step wins if both are
// raised); outputs are valid when busy falls. Hold the inputs while busy. The
// match and the preview share the TennisB state: after a `reset` or a match
// `step`, the next demo_step must have demo_new = 1 (core.cpp's demo.reset()
// on every non-preview frame guarantees it); after a preview, the next match
// starts with `reset`.
//
// Command length: an opponent step is at most 75 clocks plus, for ping-pong,
// one clock per predicted frame (|vx| is 4 or 8 in play, so < 100 frames; at
// most ~4200 with any 12-bit state); TennisB::step at most ~50 (Tennis Variant
// block pushes included). Observed worst cases in sim-rally-demo: 127 clocks
// per match step, 164 per preview step (two opponent steps, smoothing,
// TennisB::step, reset after a point).
module rally_game (
    // BEGIN save state ports (tools/gen_savestate.py)
    input  logic           ss_ld,   // load the chain from ss_d this clock
    input  logic [ 653:0]  ss_d,
    output logic [ 653:0]  ss_q,
    // END save state ports
    input  logic               clk,
    input  logic               reset,            // match start
    input  logic               step,             // one gameplay frame
    input  logic               demo_step,        // one Demo::step frame
    input  logic               demo_new,         // with demo_step: Demo's changed_game
    output logic               busy,

    input  logic [3:0]         game_id,          // content ID 0..13
    input  logic [1:0]         opponent_mode,    // 0 human player 2 (default), 1 easy, 2 medium, 3 hard
    input  logic [7:0]         buttons0, buttons1, // CONVENTIONS.md bits: 0 up, 1 down

    // Options; simulator defaults in brackets. Sampled by every command; may
    // change between commands (the simulator's setters are applied as it does).
    input  logic               high_speed,       // [0] set_options / DemoOptions::high_speed
    input  logic               small_paddle0,    // [0]
    input  logic               small_paddle1,    // [0]
    input  logic               anti_stalemate,   // [1] set_anti_stalemate (game and preview)
    input  logic               movement_rebound, // [0] set_rebound_mode (game and preview)
    input  logic               endless,          // [0] real match only
    input  logic [7:0]         winning_score,    // [15] real match only
    input  logic               ice_hockey,       // [0] set_ice_hockey / DemoOptions::ice_hockey
    input  logic [8:0]         sensitivity,      // D-pad sensitivity (25..400) for the match; the preview uses 100

    // TennisState and events of the last command (see tennis_logic)
    output logic signed [11:0] paddle0_y, paddle1_y,
    output logic signed [11:0] ball_x, ball_y,
    output logic signed [7:0]  ball_vx, ball_vy,
    output logic [7:0]         score0, score1,
    output logic               winner_set,
    output logic               winner,
    output logic [7:0]         serve_wait,
    output logic               hockey_barrier_closed,
    output logic [3:0]         sounds,           // TennisB::step's sounds (game; for a preview see demo_events)
    output logic [1:0]         hits,

    // Preview results, valid after a demo_step.
    output logic [4:0]         demo_events,      // Demo::step's return: events & sound_mask
    output logic signed [11:0] demo_x,           // core.cpp step_demo's trigger_demo x

    // Private state, for the frame-by-frame comparison (leave unconnected).
    output logic [31:0]        random_state,
    output logic [1:0]         horizontal_rebounds,
    output logic               missed0, missed1,
    output logic               spawning,
    output logic               serving_side,
    output logic signed [7:0]  serve_vx, serve_vy,
    output logic               previous_trajectory,
    output logic [1:0]         displacement0, displacement1,
    output logic signed [14:0] ice_velocity0, ice_velocity1,
    output logic signed [8:0]  ice_remainder0, ice_remainder1,
    output logic               scoring_side,
    output logic               last_block_set,
    output logic [4:0]         last_block,
    output logic signed [7:0]  block_collision_speed,
    output logic [3:0]         block_bounces,
    // Opponent bank 1: the game's opponent, Demo::opponents_[1]
    output logic [3:0]         opponent_countdown,
    output logic [1:0]         opponent_difficulty,
    output logic               opponent_hockey_easy,
    output logic [31:0]        opponent_random,
    output logic signed [11:0] opponent_target,
    // Opponent bank 0: Demo::opponents_[0]
    output logic [3:0]         left_countdown,
    output logic [1:0]         left_difficulty,
    output logic               left_hockey_easy,
    output logic [31:0]        left_random,
    output logic signed [11:0] left_target,
    // RallyDifficulty (real match)
    output logic [9:0]         active_frames,
    output logic [11:0]        hard_cycle_frames,
    // Demo: frame_ % 360, paddle_direction_ (-1/0/+1), reversal_frames_ (0..2)
    output logic [8:0]         demo_frame,
    output logic signed [1:0]  smooth_direction0, smooth_direction1,
    output logic [1:0]         smooth_reversals0, smooth_reversals1
);
    typedef enum logic [3:0] {
        Idle,
        GameOpponent, GameTennis,                              // real match
        DemoLeftSwap, DemoLeft, DemoLeftWait,                  // opponents_[0] on the mirrored state
        DemoRightSwap, DemoRight, DemoRightWait,               // opponents_[1]
        DemoTennis, DemoTennisWait, DemoFinish
    } phase_t;
    phase_t phase;
    assign busy = phase != Idle;

    logic in_demo;
    assign in_demo = phase >= DemoLeftSwap;

    logic computer;
    assign computer = opponent_mode != 2'd0;

    // ---- RallyDifficulty
    logic [1:0] effective;          // RallyDifficulty::effective(opponent_mode)
    always_comb begin
        effective = opponent_mode;
        if (opponent_mode == 2'd2 && active_frames >= 10'd900) effective = 2'd1;
        if (opponent_mode == 2'd3 && hard_cycle_frames >= 12'd1800) effective = hard_cycle_frames < 12'd2700 ? 2'd2 : 2'd1;
    end

    // ---- sequencing
    logic opponent_busy, tennis_busy, ai_up, ai_down;
    logic tennis_reset, opponent_reset, tennis_step, opponent_step, opponent_swap, clear_ice;
    logic quiet;                    // before.serve_wait || before.winner != -1 (RallyDifficulty::advance)
    logic fresh;                    // the running demo_step had demo_new
    logic signed [11:0] previous_ball_x;
    logic prev_high_speed, prev_ice_hockey;   // Demo::options_ of the previous preview step
    logic left_up, left_down;       // opponents_[0]'s direction
    logic move_up0, move_down0, move_up1, move_down1;   // the preview's TennisInput directions
    logic point;
    assign point = sounds[2];

    logic start_demo, start_game;
    assign start_demo = phase == Idle && demo_step;
    assign start_game = phase == Idle && step && !demo_step;

    // tennis = make_rally_game(id) / tennis.reset(), with the opponents' reset.
    assign tennis_reset = reset || (start_demo && demo_new) || (phase == DemoTennisWait && !tennis_busy && point);
    assign opponent_reset = tennis_reset;
    // set_ice_hockey on the same preview when the option changes (clears the ice motion).
    assign clear_ice = start_demo && !demo_new && ice_hockey != prev_ice_hockey;
    assign opponent_swap = phase == DemoLeftSwap || phase == DemoRightSwap;
    assign opponent_step = (start_game && computer) || phase == DemoLeft || phase == DemoRight;
    assign tennis_step = (phase == GameOpponent && !opponent_busy) || phase == DemoTennis;

    // smooth_paddle(side, direction) -> {new paddle_direction_, new reversal_frames_, result}
    function automatic logic [5:0] smooth(input logic signed [1:0] held, input logic [1:0] reversals,
                                          input logic signed [1:0] direction);
        if (direction == 2'sd0) return {held, 2'd0, 2'sd0};
        if (held != 2'sd0 && direction != held && reversals != 2'd2) return {held, reversals + 2'd1, 2'sd0};
        return {direction, 2'd0, direction};
    endfunction

    always_ff @(posedge clk) begin
        if (reset) begin
            phase <= Idle;
            active_frames <= '0;
            hard_cycle_frames <= '0;
            quiet <= 1'b0;
            fresh <= 1'b0;
            previous_ball_x <= '0;
            prev_high_speed <= 1'b0;
            prev_ice_hockey <= 1'b0;
            left_up <= 1'b0;
            left_down <= 1'b0;
            move_up0 <= 1'b0;
            move_down0 <= 1'b0;
            move_up1 <= 1'b0;
            move_down1 <= 1'b0;
            demo_events <= '0;
            demo_x <= '0;
            demo_frame <= '0;
            smooth_direction0 <= '0;
            smooth_direction1 <= '0;
            smooth_reversals0 <= '0;
            smooth_reversals1 <= '0;
        end else begin
            case (phase)
                Idle: begin
                    if (demo_step) begin
                        fresh <= demo_new;
                        previous_ball_x <= ball_x;
                        // changed_game, or !changed_game && high_speed changed: reset_paddle_smoothing()
                        if (demo_new || high_speed != prev_high_speed) begin
                            smooth_direction0 <= '0;
                            smooth_direction1 <= '0;
                            smooth_reversals0 <= '0;
                            smooth_reversals1 <= '0;
                        end
                        if (demo_new) demo_frame <= '0;
                        prev_high_speed <= high_speed;
                        prev_ice_hockey <= ice_hockey;
                        phase <= DemoLeftSwap;
                    end else if (step) begin
                        quiet <= serve_wait != 0 || winner_set;
                        phase <= GameOpponent;
                    end
                end

                // ---- real match
                GameOpponent: if (!opponent_busy) phase <= GameTennis;
                GameTennis: if (!tennis_busy) begin
                    // rally_difficulty.advance(before, events & sound_mask)
                    if (quiet || point) begin
                        active_frames <= '0;
                        hard_cycle_frames <= '0;
                    end else begin
                        if (active_frames < 10'd900) active_frames <= active_frames + 10'd1;
                        hard_cycle_frames <= hard_cycle_frames == 12'd3599 ? 12'd1800 : hard_cycle_frames + 12'd1;
                    end
                    phase <= Idle;
                end

                // ---- preview
                DemoLeftSwap: phase <= DemoLeft;            // active bank: opponents_[0]
                DemoLeft: phase <= DemoLeftWait;
                DemoLeftWait: if (!opponent_busy) begin
                    left_up <= ai_up;
                    left_down <= ai_down;
                    phase <= DemoRightSwap;
                end
                DemoRightSwap: phase <= DemoRight;          // active bank: opponents_[1]
                DemoRight: phase <= DemoRightWait;
                DemoRightWait: if (!opponent_busy) begin
                    logic signed [1:0] left, right;
                    logic [5:0]        smooth0, smooth1;
                    left = left_down ? 2'sd1 : (left_up ? -2'sd1 : 2'sd0);
                    right = ai_down ? 2'sd1 : (ai_up ? -2'sd1 : 2'sd0);
                    smooth0 = smooth(smooth_direction0, smooth_reversals0, left);
                    smooth1 = smooth(smooth_direction1, smooth_reversals1, right);
                    if (high_speed) begin
                        {smooth_direction0, smooth_reversals0} <= smooth0[5:2];
                        {smooth_direction1, smooth_reversals1} <= smooth1[5:2];
                        left = $signed(smooth0[1:0]);
                        right = $signed(smooth1[1:0]);
                    end
                    move_up0 <= left < 0;
                    move_down0 <= left > 0;
                    move_up1 <= right < 0;
                    move_down1 <= right > 0;
                    phase <= DemoTennis;
                end
                DemoTennis: phase <= DemoTennisWait;
                DemoTennisWait: if (!tennis_busy) begin
                    demo_events <= {1'b0, sounds};
                    if (point) begin   // tennis.reset(); opponents reset; reset_paddle_smoothing()
                        smooth_direction0 <= '0;
                        smooth_direction1 <= '0;
                        smooth_reversals0 <= '0;
                        smooth_reversals1 <= '0;
                    end
                    phase <= DemoFinish;
                end
                DemoFinish: begin
                    // (same_demo && (events & (sound_point | sound_win))) ? previous_ball_x : tennis.state().ball_x
                    demo_x <= !fresh && demo_events[3:2] != 2'd0 ? previous_ball_x : ball_x;
                    demo_frame <= demo_frame == 9'd359 ? 9'd0 : demo_frame + 9'd1;   // ++frame_ (only % 360 is used)
                    phase <= Idle;
                end
                default: phase <= Idle;
            endcase
        end
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_ld) begin
            active_frames <= ss_d[9:0];
            demo_events <= ss_d[14:10];
            demo_frame <= ss_d[23:15];
            demo_x <= ss_d[35:24];
            fresh <= ss_d[36:36];
            hard_cycle_frames <= ss_d[48:37];
            left_down <= ss_d[49:49];
            left_up <= ss_d[50:50];
            move_down0 <= ss_d[51:51];
            move_down1 <= ss_d[52:52];
            move_up0 <= ss_d[53:53];
            move_up1 <= ss_d[54:54];
            phase <= phase_t'(ss_d[58:55]);
            prev_high_speed <= ss_d[59:59];
            prev_ice_hockey <= ss_d[60:60];
            previous_ball_x <= ss_d[72:61];
            quiet <= ss_d[73:73];
            smooth_direction0 <= ss_d[75:74];
            smooth_direction1 <= ss_d[77:76];
            smooth_reversals0 <= ss_d[79:78];
            smooth_reversals1 <= ss_d[81:80];
        end
        // END save state
    end

    // ---- the opponent: the mirrored state for opponents_[0]
    logic mirror;
    assign mirror = phase == DemoLeft || phase == DemoLeftWait;
    logic signed [11:0] seen_ball_x, seen_paddle;
    logic signed [7:0]  seen_ball_vx;
    logic               seen_small;
    assign seen_ball_x  = mirror ? 12'sd320 - ball_x : ball_x;     // width - ball_x
    assign seen_ball_vx = mirror ? -ball_vx : ball_vx;
    assign seen_paddle  = mirror ? paddle0_y : paddle1_y;          // swapped paddles
    assign seen_small   = mirror ? small_paddle0 : small_paddle1;

    // Demo: difficulty = (frame_ / 180) % 2 == 0 ? 3 : 1, explicitly_selected_easy = false.
    logic [1:0] opponent_level;
    logic       opponent_easy;
    assign opponent_level = in_demo ? (demo_frame < 9'd180 ? 2'd3 : 2'd1) : effective;
    assign opponent_easy  = in_demo ? 1'b0 : effective == 2'd1;

    rally_opponent opponent (
        .ss_ld, .ss_d(ss_d[298:82]), .ss_q(ss_q[298:82]), // save state (tools/gen_savestate.py)
        .clk, .reset(opponent_reset), .step(opponent_step), .swap(opponent_swap), .busy(opponent_busy),
        .difficulty_in(opponent_level), .easy_select(opponent_easy), .game_id,
        .ball_x(seen_ball_x), .ball_y, .ball_vx(seen_ball_vx), .ball_vy, .paddle1_y(seen_paddle),
        .small_paddle1(seen_small), .serving(serve_wait != 0), .winner_set,
        .up(ai_up), .down(ai_down),
        .countdown(opponent_countdown), .difficulty(opponent_difficulty), .hockey_easy(opponent_hockey_easy),
        .random(opponent_random), .target(opponent_target),
        .shadow_countdown(left_countdown), .shadow_difficulty(left_difficulty), .shadow_hockey_easy(left_hockey_easy),
        .shadow_random(left_random), .shadow_target(left_target));

    // ---- TennisB
    logic up0, down0, up1, down1, human0, human1;
    always_comb begin
        if (in_demo) begin
            // tennis.step({left, right, {high_speed, high_speed}})
            {up0, down0, up1, down1} = {move_up0, move_down0, move_up1, move_down1};
            human0 = high_speed;
            human1 = high_speed;
        end else begin
            up0 = buttons0[0];
            down0 = buttons0[1];
            up1 = computer ? ai_up : buttons1[0];
            down1 = computer ? ai_down : buttons1[1];
            human0 = 1'b1;
            human1 = !computer;
        end
    end

    tennis_logic tennis (
        .ss_ld, .ss_d(ss_d[653:299]), .ss_q(ss_q[653:299]), // save state (tools/gen_savestate.py)
        .clk, .reset(tennis_reset), .step(tennis_step), .busy(tennis_busy), .game_id,
        .up0, .down0, .up1, .down1, .human0, .human1, .sensitivity(in_demo ? 9'd100 : sensitivity),
        .high_speed, .small_paddle0, .small_paddle1, .anti_stalemate, .movement_rebound,
        .endless(in_demo ? 1'b0 : endless), .winning_score(in_demo ? 8'd15 : winning_score),
        .ice_hockey, .clear_ice,
        .paddle0_y, .paddle1_y, .ball_x, .ball_y, .ball_vx, .ball_vy, .score0, .score1,
        .winner_set, .winner, .serve_wait, .hockey_barrier_closed, .sounds, .hits,
        .random_state, .horizontal_rebounds, .missed0, .missed1, .spawning, .serving_side,
        .serve_vx, .serve_vy, .previous_trajectory, .displacement0, .displacement1,
        .ice_velocity0, .ice_velocity1, .ice_remainder0, .ice_remainder1, .scoring_side,
        .last_block_set, .last_block, .block_collision_speed, .block_bounces);
    // BEGIN save state chain (tools/gen_savestate.py)
    assign ss_q[81:0] = {smooth_reversals1, smooth_reversals0, smooth_direction1, smooth_direction0, quiet,
        previous_ball_x, prev_ice_hockey, prev_high_speed, phase, move_up1, move_up0, move_down1,
        move_down0, left_up, left_down, hard_cycle_frames, fresh, demo_x, demo_frame, demo_events,
        active_frames};
    // END save state chain
endmodule
