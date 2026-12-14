// Color TV-Game core: video timing, the session (menus, previews, pause and
// result screens; rtl/session.sv), the games, the menu overlay and sound, all
// in the 12.288 MHz pixel clock domain.
//
// Video timing is the openFPGA core template's: 400 x 512 clocks per frame
// = 60.000 Hz, 320 x 240 active starting at (10, 10), single-cycle VS at (0, 0)
// and HS at x = 3, as the APF video spec requires; all video outputs are
// delayed by the overlay pipeline (OverlayDelay clocks) together.
//
// The game is chosen by the .ctg file the Pocket loads (game_id, simulator
// content IDs: 0-13 rally games, 14 Shooting, 15 Racing 112, 16 Block
// Kuzushi). The session runs once per frame, right after the last active
// line (core.cpp retro_run), so the next frame shows its result; the audio
// frame pulse at line VStart of the next frame consumes that frame's sound
// calls (Audio::render after the frame's logic, as core.cpp).
//
// Core Settings (pkg/Cores/core/interact.json, tools/gen_interact.py), the
// simulator's frontend options that apply here; value 0 = simulator default:
//   0 Color: on / off (grayscale)
//   1 Demo sounds: on / off
//   2 Stereo: no / yes
//   3 Shooting fire sound: on / off
//   4 Original features mode: off / on
//   5 Rebound behavior: hit position / paddle movement
//   6 Anti-stalemate: on / off
module ctvg_core (
    input  logic         clk,          // 12.288 MHz pixel clock
    input  logic         reset_n,
    input  logic [15:0]  buttons1,     // APF cont1_key[15:0], already synchronised
    input  logic [15:0]  buttons2,
    input  logic [4:0]   game_id,      // from the .ctg file
    input  logic         game_valid,
    input  logic [255:0] settings,     // settings_regs values, synchronised
    input  logic         pause,        // Pocket menu open (synchronised): no frames run

    // save states (savestate_apf.sv, core side)
    input  logic         ss_save,      // one-cycle requests
    input  logic         ss_load,
    output logic         ss_done,      // one-cycle pulse, ss_fail with it
    output logic         ss_fail,
    output logic [11:0]  ss_buf_addr,  // blob buffer, registered read
    output logic         ss_buf_we,
    output logic [31:0]  ss_buf_wdata,
    input  logic [31:0]  ss_buf_rdata,
    output logic [31:0]  ss_bytes,     // blob size in bytes (constant)

    output logic [23:0]  video_rgb,
    output logic         video_de,
    output logic         video_vs,
    output logic         video_hs,
    output logic signed [15:0] audio_l,
    output logic signed [15:0] audio_r,
    output logic         audio_strobe, // new sample (every 256 clocks)
    output logic [31:0]  session_seed  // test hook: the seed the session started with
);
    // BEGIN save state chains (tools/gen_savestate.py)
    // Chain roots for rtl/savestate_ctrl.sv: SS_GAME (session, games and
    // visible_before_render) and SS_AUDIO (audio_engine). SS_LAYOUT changes
    // whenever the saved registers change, so older saves are refused.
    localparam int SS_GAME_W = 3770, SS_AUDIO_W = 908;
    localparam logic [31:0] SS_LAYOUT = 32'h4fd4cbfd;
    logic                  ss_game_ld, ss_audio_ld;
    logic [SS_GAME_W-1:0]  ss_game_d, ss_game_q;
    logic [SS_AUDIO_W-1:0] ss_audio_d, ss_audio_q;
    assign ss_game_q[0:0] = {visible_before_render};
    // END save state chains
    localparam int HTotal = 400, VTotal = 512, HStart = 10, VStart = 10, HActive = 320, VActive = 240;
    localparam int OverlayDelay = 5;

    // ---------------------------------------------------------------- timing
    logic [9:0] x_count, y_count;
    logic       active, frame_end, audio_frame, run_frame;
    logic [8:0] visible_x;
    logic [7:0] visible_y;
    assign active = x_count >= HStart && x_count < HStart + HActive &&
                    y_count >= VStart && y_count < VStart + VActive;
    // While the Pocket menu is open no frame runs (core.cpp: no retro_run): a
    // frame's audio pulse and game step are skipped together (run_frame is
    // latched at the start of the frame), so the pulse after a pause still
    // plays the sound calls of the last step before it.
    assign frame_end = x_count == 0 && y_count == VStart + VActive && run_frame;
    assign audio_frame = x_count == 0 && y_count == VStart && run_frame;
    assign visible_x = 9'(x_count - HStart);
    assign visible_y = 8'(y_count - VStart);

    // ---------------------------------------------------------------- settings
    logic set_color, set_demo_sounds, set_stereo, set_fire_sound, set_original, movement_rebound, anti_stalemate;
    assign set_color        = settings[16 * 0] == 1'b0;
    assign set_demo_sounds  = settings[16 * 1] == 1'b0;
    assign set_stereo       = settings[16 * 2];
    assign set_fire_sound   = settings[16 * 3] == 1'b0;
    assign set_original     = settings[16 * 4];
    assign movement_rebound = settings[16 * 5];
    assign anti_stalemate   = settings[16 * 6] == 1'b0;
    // D-pad sensitivity slider (percent): as core.cpp's sensitivity(), a value
    // other than 25..400 in steps of 5 (0 before the Pocket writes it) is 100.
    logic [15:0] dpad_raw;
    logic [8:0]  set_sensitivity, sensitivity;
    assign dpad_raw = settings[16 * 7 +: 16];
    assign set_sensitivity = dpad_raw >= 16'd25 && dpad_raw <= 16'd400 && dpad_raw % 16'd5 == 16'd0 ? dpad_raw[8:0] : 9'd100;

    // Seed for the generators the simulator seeds from std::random_device: a
    // counter that runs from FPGA configuration and is never reset, latched
    // when the session starts.
    /* verilator lint_off PROCASSINIT */
    logic [31:0] seed_counter = 32'd0;
    /* verilator lint_on PROCASSINIT */
    always_ff @(posedge clk) seed_counter <= seed_counter + 32'd1;   // never reset

    // ---------------------------------------------------------------- session
    logic        loaded, detail, original;
    logic [4:0]  content;
    logic [7:0]  player1, player2, pressed0;
    logic [1:0]  opponent_mode, racing_mode, racing_speed, balls_option, target_dir_mode, target_size, shot_speed;
    logic        high_speed, small_paddle0, small_paddle1, ice_hockey, fire_sound;
    logic        more_cars, wall_crash, zigzag, bad_road;
    logic [7:0]  winning_score, shot_limit;
    logic [2:0]  target_mode;
    logic        rally_show_score, shoot_view_demo, shoot_show_score, block_show_score;
    logic        rally_reset, rally_step, rally_demo;
    logic        shoot_seed, shoot_start, shoot_resolve, shoot_restart, shoot_step, shoot_demo;
    logic        race_init, race_start_cmd, race_reset, race_step, race_demo;
    logic        block_reset, block_step, block_demo_mode, demo_new, from_preview;
    logic [1:0]  block_mode;
    logic [15:0] block_prev_in;
    logic [11:0] block_prev_bcd_in;
    logic [31:0] seed_shoot, seed_race, seed_demo_race;
    logic        a_clear_game_tone, a_racing_start, a_racing_bonus, a_racing_collision, a_game_shooting;
    logic        a_clear_demo, a_demo_shooting, a_preview, a_finished, a_paused, a_stereo;
    logic [4:0]  a_game_events, a_demo_events;
    logic signed [11:0] a_game_x, a_bonus_x, a_collision_x, a_demo_x;
    localparam int RowBits = 68;
    logic [9*RowBits-1:0] menu_rows;
    logic        darken, hl_valid, up_arrow, down_arrow, gray, outline;
    logic [8:0]  hl_x0, hl_x1;
    logic [7:0]  hl_y0, hl_y1;

    logic is_rally, is_shooting, is_racing, is_block;
    assign is_rally = loaded && content <= 5'd13;
    assign is_shooting = loaded && content == 5'd14;
    assign is_racing = loaded && content == 5'd15;
    assign is_block = loaded && content == 5'd16;

    // game module status
    logic               rally_busy, shoot_busy, race_busy, block_busy, busy;
    logic signed [11:0] rally_paddle0, rally_paddle1, rally_ball_x, rally_ball_y, rally_demo_x;
    logic [7:0]         rally_score0, rally_score1, rally_serve_wait;
    logic               rally_winner_set, rally_winner, rally_barrier;
    logic [3:0]         rally_sounds;
    logic [4:0]         rally_demo_events;
    logic               shoot_finished;
    logic [4:0]         shoot_audio_events, shoot_demo_events;
    logic [11:0]        shoot_game_x, shoot_demo_x;
    logic               race_finished, race_start, race_collision, race_bonus;
    logic [8:0]         race_collision_x, race_bonus_x;
    logic [83:0]        bricks;
    logic signed [10:0] block_paddle_x, block_ball_x, block_ball_y;
    logic [4:0]         block_paddle_width;
    logic [11:0]        block_score_bcd, block_previous_bcd;
    logic [15:0]        block_previous;
    logic [2:0]         block_balls;
    logic               block_serving, block_finished, block_cleared;
    logic [3:0]         block_events;
    assign busy = is_rally ? rally_busy : is_shooting ? shoot_busy : is_racing ? race_busy : is_block && block_busy;

    session session_ (
        .ss_ld(ss_game_ld), .ss_d(ss_game_d[1021:1]), .ss_q(ss_game_q[1021:1]), // save state (tools/gen_savestate.py)
        .clk, .reset(!reset_n), .frame_end, .game_valid, .game_id, .keys1(buttons1), .keys2(buttons2), .seed_counter,
        .set_color, .set_demo_sounds, .set_stereo, .set_fire_sound, .set_original, .set_sensitivity, .sensitivity,
        .busy,
        .rally_winner_set, .rally_winner, .rally_ball_x, .rally_sounds, .rally_demo_events, .rally_demo_x,
        .shoot_finished, .shoot_audio_events, .shoot_x(shoot_game_x), .shoot_demo_events, .shoot_demo_x,
        .race_finished, .race_start, .race_collision, .race_bonus, .race_collision_x, .race_bonus_x,
        .block_finished, .block_cleared, .block_events, .block_ball_x, .block_previous,
        .block_previous_bcd,
        .rally_reset, .rally_step, .rally_demo,
        .shoot_seed, .shoot_start, .shoot_resolve, .shoot_restart, .shoot_step, .shoot_demo,
        .race_init, .race_start_cmd, .race_reset, .race_step, .race_demo,
        .block_reset, .block_step, .block_demo_mode, .demo_new, .from_preview,
        .block_mode, .block_prev_in, .block_prev_bcd_in,
        .seed_shoot, .seed_race, .seed_demo_race, .seed_out(session_seed),
        .loaded, .content_id(content), .player1, .player2, .pressed0,
        .opponent_mode, .high_speed, .small_paddle0, .small_paddle1, .winning_score, .ice_hockey,
        .original_features(original), .target_mode, .target_dir_mode, .target_size, .shot_speed, .shot_limit,
        .fire_sound, .racing_mode, .racing_speed, .more_cars, .wall_crash, .zigzag, .bad_road, .balls_option,
        .detail, .rally_show_score, .shoot_view_demo, .shoot_show_score, .block_show_score,
        .a_clear_game_tone, .a_racing_start, .a_racing_bonus, .a_racing_collision, .a_game_events,
        .a_game_shooting, .a_game_x, .a_bonus_x, .a_collision_x, .a_clear_demo, .a_demo_events,
        .a_demo_shooting, .a_demo_x, .a_preview, .a_finished, .a_paused, .a_stereo,
        .rows(menu_rows), .darken, .hl_valid, .up_arrow, .down_arrow, .gray, .outline,
        .hl_x0, .hl_x1, .hl_y0, .hl_y1, .idle(session_idle));

    // ---------------------------------------------------------------- rally games (0-13): match and preview
    rally_game rally (
        .ss_ld(ss_game_ld), .ss_d(ss_game_d[1675:1022]), .ss_q(ss_game_q[1675:1022]), // save state (tools/gen_savestate.py)
        .clk, .reset(!reset_n || rally_reset), .step(rally_step), .demo_step(rally_demo), .demo_new,
        .busy(rally_busy),
        .game_id(content[3:0]), .opponent_mode,
        .buttons0(player1), .buttons1(player2), .sensitivity,
        .high_speed, .small_paddle0, .small_paddle1,
        .anti_stalemate, .movement_rebound, .endless(1'b0),
        .winning_score, .ice_hockey,
        .paddle0_y(rally_paddle0), .paddle1_y(rally_paddle1), .ball_x(rally_ball_x), .ball_y(rally_ball_y),
        .ball_vx(), .ball_vy(), .score0(rally_score0), .score1(rally_score1),
        .winner_set(rally_winner_set), .winner(rally_winner), .serve_wait(rally_serve_wait),
        .hockey_barrier_closed(rally_barrier), .sounds(rally_sounds), .hits(),
        .demo_events(rally_demo_events), .demo_x(rally_demo_x),
        .random_state(), .horizontal_rebounds(), .missed0(), .missed1(), .spawning(), .serving_side(),
        .serve_vx(), .serve_vy(), .previous_trajectory(), .displacement0(), .displacement1(),
        .ice_velocity0(), .ice_velocity1(), .ice_remainder0(), .ice_remainder1(), .scoring_side(),
        .last_block_set(), .last_block(), .block_collision_speed(), .block_bounces(),
        .opponent_countdown(), .opponent_difficulty(), .opponent_hockey_easy(), .opponent_random(),
        .opponent_target(), .left_countdown(), .left_difficulty(), .left_hockey_easy(), .left_random(),
        .left_target(), .active_frames(), .hard_cycle_frames(), .demo_frame(),
        .smooth_direction0(), .smooth_direction1(), .smooth_reversals0(), .smooth_reversals1());

    logic [23:0] background, court, line_colour, net_colour, score_colour, paddle0_colour, paddle1_colour, ball_colour;
    logic top_line, bottom_line, dashed_net, barrier, blocks, ping_pong_net, hockey_walls, ice, hockey_ball, doubles, hockey_inner;
    logic [7:0] paddle0_top, paddle0_bottom, paddle1_top, paddle1_bottom;
    logic signed [11:0] ball_left, ball_top;
    logic ball_visible, score_visible;
    logic [3:0] score0_ones, score0_tens, score1_ones, score1_tens;
    logic score0_has_tens, score1_has_tens, score0_wide;
    logic [23:0] rally_rgb;

    rally_scene rally_scene_ (
        .clk, .game_id(content[3:0]), .ice_hockey, .hockey_barrier_closed(rally_barrier),
        .paddle0_y(rally_paddle0), .paddle1_y(rally_paddle1),
        .small_paddle0, .small_paddle1,
        .ball_x(rally_ball_x), .ball_y(rally_ball_y), .serve_wait(rally_serve_wait != 8'd0),
        .winner_set(rally_winner_set), .show_score(rally_show_score), .score0(rally_score0), .score1(rally_score1),
        .background, .court, .line_colour, .net_colour, .score_colour, .paddle0_colour, .paddle1_colour, .ball_colour,
        .top_line, .bottom_line, .dashed_net, .barrier, .blocks, .ping_pong_net, .hockey_walls, .ice, .hockey_ball,
        .doubles, .hockey_inner, .paddle0_top, .paddle0_bottom, .paddle1_top, .paddle1_bottom,
        .ball_left, .ball_top, .ball_visible, .score_visible,
        .score0_ones, .score0_tens, .score1_ones, .score1_tens, .score0_has_tens, .score1_has_tens, .score0_wide);

    rally_render rally_render_ (
        .x(visible_x), .y(visible_y),
        .background, .court, .line_colour, .net_colour, .score_colour, .paddle0_colour, .paddle1_colour, .ball_colour,
        .top_line, .bottom_line, .dashed_net, .barrier, .blocks, .ping_pong_net, .hockey_walls, .ice, .hockey_ball,
        .doubles, .hockey_inner, .paddle0_top, .paddle0_bottom, .paddle1_top, .paddle1_bottom,
        .ball_left, .ball_top, .ball_visible, .score_visible,
        .score0_ones, .score0_tens, .score1_ones, .score1_tens, .score0_has_tens, .score1_has_tens, .score0_wide,
        .rgb(rally_rgb));

    // ---------------------------------------------------------------- Block Kuzushi (16): match and preview share one instance
    logic [23:0] block_rgb;
    block_logic block (
        .ss_ld(ss_game_ld), .ss_d(ss_game_d[1932:1676]), .ss_q(ss_game_q[1932:1676]), // save state (tools/gen_savestate.py)
        .clk, .reset(!reset_n || block_reset), .step(block_step), .demo_mode(block_demo_mode), .demo_new,
        .busy(block_busy),
        .buttons0(player1), .pressed0, .buttons1(player2), .balls_option, .sensitivity, .digital_remainder(),
        .previous_mode(reset_n ? block_mode : 2'd0), .previous_in(block_prev_in), .previous_bcd_in(block_prev_bcd_in),
        .bricks, .paddle_x(block_paddle_x), .ball_x(block_ball_x), .ball_y(block_ball_y),
        .paddle_width(block_paddle_width), .ball_vx(), .ball_vy(), .score(), .previous_score(block_previous),
        .balls_remaining(block_balls), .banks_cleared(), .serving(block_serving), .finished(block_finished),
        .cleared(block_cleared), .rebuild_pending(), .events(block_events), .paddle_hit(),
        .score_bcd(block_score_bcd), .previous_bcd(block_previous_bcd),
        .first_serve_pending(), .first_flight(), .passing_bank(), .feint_active(), .feint_eligible(),
        .speed_level(), .speed_x_fraction(), .speed_y_fraction(), .feint_x_fraction(), .feint_y_fraction(),
        .first_flight_fraction());

    block_render block_render_ (
        .x(visible_x), .y(visible_y), .bricks, .score_bcd(block_score_bcd), .previous_bcd(block_previous_bcd),
        .balls_remaining(block_balls), .paddle_x(block_paddle_x), .paddle_width(block_paddle_width),
        .ball_x(block_ball_x), .ball_y(block_ball_y), .serving(block_serving), .show_score(block_show_score),
        .rgb(block_rgb));

    // ---------------------------------------------------------------- Shooting (14): match + preview pair
    logic signed [11:0] shooter_y, target_y, shot_y;
    logic [11:0]        shot_x;
    logic               shoot_hit, target_visible, shot_visible, small_shooter, small_target;
    logic [3:0]         shots_tens, shots_ones, hits_tens, hits_ones;
    logic               shots_ge10, shots_ge20, hits_ge10;
    logic [23:0]        shoot_rgb;

    shooting_pair shooting (
        .ss_ld(ss_game_ld), .ss_d(ss_game_d[2739:1933]), .ss_q(ss_game_q[2739:1933]), // save state (tools/gen_savestate.py)
        .clk, .seed_load(shoot_seed), .reset(shoot_start), .resolve(shoot_resolve), .restart(shoot_restart),
        .step(shoot_step), .demo_step(shoot_demo), .demo_new, .busy(shoot_busy), .step_done(), .demo_step_done(),
        .buttons0(player1), .buttons1(player2), .pressed0, .sensitivity, .seed(seed_shoot), .original,
        .target_mode, .target_dir_mode, .target_size, .shot_speed, .shot_limit, .endless(1'b0), .fire_sound,
        .view_demo(shoot_view_demo),
        .hit(shoot_hit), .small_shooter, .small_target, .target_visible, .shot_visible,
        .shooter_y, .target_y, .shot_y, .shot_x,
        .shots_tens, .shots_ones, .hits_tens, .hits_ones, .shots_ge10, .shots_ge20, .hits_ge10, .hits_ge20(),
        .finished(shoot_finished), .events(), .audio_events(shoot_audio_events), .player1_shot(),
        .game_shot_x(shoot_game_x), .demo_events(), .demo_audio_events(shoot_demo_events), .demo_shot_x(shoot_demo_x),
        .ss_mem_sel(ss_shoot_sel), .ss_mem_addr(ss_shoot_addr), .ss_mem_we(ss_shoot_we),
        .ss_mem_wdata(ss_shoot_wdata), .ss_mem_q(ss_shoot_q));

    shooting_render shooting_render_ (
        .x(visible_x), .y(visible_y), .show_score(shoot_show_score), .hit(shoot_hit), .shooter_y, .small_shooter,
        .target_y, .small_target, .target_visible, .shot_x, .shot_y, .shot_visible,
        .shots_tens, .shots_ones, .shots_ge10, .shots_ge20, .hits_tens, .hits_ones, .hits_ge10,
        .rgb(shoot_rgb));

    // ---------------------------------------------------------------- Racing 112 (15): match and preview
    logic        racing_starting, racing_recovering, racing_player_visible;
    // core.cpp draws the race with racing_player_visible read after the step
    // and before that frame's audio render. audio_engine updates its output just
    // after the audio frame pulse (to the value after that render), so hold the
    // value from before the pulse for the whole displayed frame.
    logic        visible_before_render;
    logic [7:0]  race_speed;
    logic [8:0]  race_engine_x;
    logic        race_show_score, race_score_2p;
    logic        st_two_players, st_narrow, st_more_cars, dirt_top, dirt_bottom, player_visible, player2_visible;
    logic [8:0]  road_scroll, dirt_split, player_x, player2_x, car0_x, car1_x, car2_x, car3_x;
    logic signed [10:0] car0_y, car1_y, car2_y, car3_y;
    logic [3:0]  collided, score_tens, score_ones, score2_tens, score2_ones;
    logic [23:0] race_rgb;

    racing_logic racing (
        .ss_ld(ss_game_ld), .ss_d(ss_game_d[3769:2740]), .ss_q(ss_game_q[3769:2740]), // save state (tools/gen_savestate.py)
        .clk, .reset(!reset_n), .cmd_init(race_init), .cmd_game_start(race_start_cmd), .cmd_game_reset(race_reset),
        .cmd_game_step(race_step), .cmd_demo_step(race_demo), .from_preview, .demo_new,
        .game_seed(seed_race), .demo_seed(seed_demo_race), .busy(race_busy),
        .buttons0(player1), .buttons1(player2), .pressed0, .sensitivity,
        .mode(racing_mode), .speed_switch(racing_speed), .more_cars, .wall_crash, .zigzag, .bad_road,
        .racing_starting, .racing_recovering, .racing_player_visible(visible_before_render),
        .start_racing(race_start), .collision(race_collision), .collision_x(race_collision_x),
        .bonus(race_bonus), .bonus_x(race_bonus_x), .events(), .rumble0(), .rumble1(),
        .speed(race_speed), .engine_x(race_engine_x), .finished(race_finished),
        .score_tens, .score_ones, .score2_tens, .score2_ones, .score_two_players(race_score_2p),
        .demo_live(), .show_score(race_show_score),
        .st_two_players, .st_narrow, .st_more_cars, .st_wall_crash(), .st_zigzag(), .st_bad_road(),
        .road_scroll, .dirt_top, .dirt_bottom, .dirt_split, .player_x, .player2_x, .player_visible, .player2_visible,
        .car0_x, .car1_x, .car2_x, .car3_x, .car0_y, .car1_y, .car2_y, .car3_y, .collided,
        .car_zero(), .live_speed(), .score(), .score2(), .collisions(), .collisions2(), .section_collided(),
        .section_collided2(), .live_finished(), .frame(), .selected_speed(), .movement_remainder(),
        .frames_remaining(), .road_position(), .road_seed(), .path_position(), .extra_path_position(),
        .path_direction(), .extra_path_direction(), .blink_samples(), .blink_samples2(), .wiggle_offset(),
        .wiggle_offset2(), .wiggle_frame(), .wiggle_frame2(), .game_cfg(), .demo_cfg(), .high_gear_speed(),
        .mt_game(), .mt_game_road(), .mt_demo(), .mt_demo_road(),
        .ss_mem_sel(ss_race_sel), .ss_mem_addr(ss_race_addr), .ss_mem_we(ss_race_we),
        .ss_mem_wdata(ss_race_wdata), .ss_mem_q(ss_race_q));

    racing_render racing_render_ (
        .x(visible_x), .y(visible_y), .st_two_players, .st_narrow, .st_more_cars, .road_scroll,
        .dirt_top, .dirt_bottom, .dirt_split, .player_x, .player2_x, .player_visible, .player2_visible,
        .car0_x, .car1_x, .car2_x, .car3_x, .car0_y, .car1_y, .car2_y, .car3_y, .collided,
        .show_score(race_show_score), .score_two_players(race_score_2p),
        .score_tens, .score_ones, .score2_tens, .score2_ones, .rgb(race_rgb));

    // ---------------------------------------------------------------- sound
    audio_engine audio (
        .ss_ld(ss_audio_ld), .ss_d(ss_audio_d[907:0]), .ss_q(ss_audio_q[907:0]), // save state (tools/gen_savestate.py)
        .clk, .reset(!reset_n), .frame(audio_frame && loaded),
        .clear_game_tone(a_clear_game_tone), .game_events(a_game_events), .game_shooting(a_game_shooting),
        .game_x(a_game_x), .shooting_fire_sound(fire_sound),
        .racing_start(a_racing_start), .racing_bonus(a_racing_bonus), .racing_bonus_x(a_bonus_x),
        .racing_collision(a_racing_collision), .racing_collision_x(a_collision_x),
        .clear_demo(a_clear_demo), .demo_events(a_demo_events), .demo_shooting(a_demo_shooting), .demo_x(a_demo_x),
        .render_preview(a_preview), .render_finished(a_finished), .render_paused(a_paused),
        .content_id(content), .racing_speed(is_racing ? race_speed : 8'd30),
        .stereo(a_stereo), .engine_x(is_racing ? 12'(race_engine_x) : 12'sd160),
        .sample_l(audio_l), .sample_r(audio_r), .sample_strobe(audio_strobe),
        .racing_starting, .racing_recovering, .racing_player_visible);

    // ---------------------------------------------------------------- save states
    // Game chain and RAMs at line 300 (the frame's game work ends within 3,300
    // clocks of frame_end, i.e. by line 259), audio chain at line 9, x = 200
    // (after the frame's last sample, registered at x = 156).
    logic        session_idle;
    logic        ss_shoot_sel, ss_shoot_we, ss_race_sel, ss_race_we;
    logic [10:0] ss_shoot_addr;
    logic [11:0] ss_race_addr;
    logic [31:0] ss_shoot_wdata, ss_shoot_q, ss_race_wdata, ss_race_q;
    savestate_ctrl #(.GAME_W(SS_GAME_W), .AUDIO_W(SS_AUDIO_W), .LAYOUT(SS_LAYOUT),
                     .P0Line(300), .P1Line(VStart - 1), .P1X(200)) savestate (
        .clk, .reset(!reset_n), .x_count, .y_count, .idle(session_idle && !busy), .game_valid, .game_id,
        .save_req(ss_save), .load_req(ss_load), .done(ss_done), .fail(ss_fail), .active(), .bytes(ss_bytes),
        .buf_addr(ss_buf_addr), .buf_we(ss_buf_we), .buf_wdata(ss_buf_wdata), .buf_rdata(ss_buf_rdata),
        .game_ld(ss_game_ld), .game_d(ss_game_d), .game_q(ss_game_q),
        .audio_ld(ss_audio_ld), .audio_d(ss_audio_d), .audio_q(ss_audio_q),
        .shoot_sel(ss_shoot_sel), .shoot_addr(ss_shoot_addr), .shoot_we(ss_shoot_we),
        .shoot_wdata(ss_shoot_wdata), .shoot_q(ss_shoot_q),
        .race_sel(ss_race_sel), .race_addr(ss_race_addr), .race_we(ss_race_we),
        .race_wdata(ss_race_wdata), .race_q(ss_race_q));

    // ---------------------------------------------------------------- picture: game, then menus
    logic [23:0] pixel, overlay_rgb;
    always_comb begin
        if (is_rally) pixel = rally_rgb;
        else if (is_block) pixel = block_rgb;
        else if (is_shooting) pixel = shoot_rgb;
        else if (is_racing) pixel = race_rgb;
        else pixel = 24'h000000;   // no valid game file yet
    end

    menu_overlay #(.ROW_BITS(RowBits)) overlay (
        .clk, .x(visible_x), .y(visible_y), .line_load(x_count == 10'd1), .game_rgb(pixel),
        .rows(menu_rows), .darken, .hl_valid, .up_arrow, .down_arrow, .gray, .outline,
        .hl_x0, .hl_x1, .hl_y0, .hl_y1, .rgb(overlay_rgb));

    logic [OverlayDelay-1:0] de_pipe, vs_pipe, hs_pipe;
    always_ff @(posedge clk) begin  // synchronous reset
        if (!reset_n) begin
            x_count <= '0;
            y_count <= '0;
            video_rgb <= '0;
            video_de <= 1'b0;
            video_vs <= 1'b0;
            video_hs <= 1'b0;
            de_pipe <= '0;
            vs_pipe <= '0;
            hs_pipe <= '0;
            visible_before_render <= 1'b1;
            run_frame <= 1'b1;
        end else begin
            if (x_count == 0 && y_count == 0) run_frame <= !pause;
            x_count <= x_count == HTotal - 1 ? '0 : x_count + 10'd1;
            if (x_count == HTotal - 1) y_count <= y_count == VTotal - 1 ? '0 : y_count + 10'd1;

            de_pipe <= {de_pipe[OverlayDelay-2:0], active};
            vs_pipe <= {vs_pipe[OverlayDelay-2:0], x_count == 0 && y_count == 0};
            hs_pipe <= {hs_pipe[OverlayDelay-2:0], x_count == 3};
            video_vs <= vs_pipe[OverlayDelay-1];
            video_hs <= hs_pipe[OverlayDelay-1];
            video_de <= de_pipe[OverlayDelay-1];
            video_rgb <= de_pipe[OverlayDelay-1] ? overlay_rgb : 24'h0;

            if (audio_frame) visible_before_render <= racing_player_visible;
        end
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_game_ld) begin
            visible_before_render <= ss_game_d[0:0];
        end
        // END save state
    end
endmodule
