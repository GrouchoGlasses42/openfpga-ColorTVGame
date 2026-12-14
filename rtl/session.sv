// The simulator's session (core.cpp retro_run) for a game loaded from a .ctg
// file with "Lock direct-launched game" on: launch menu with the preview behind
// it, 10 s idle attract mode, pause menu, result screen, Original features mode.
// Out of scope: the game selector and its demo rotation, the hidden test menu,
// RF filter, analog sticks, rumble, preference files (menu choices persist for
// the session, as in the simulator without a save directory).
//
// Patch (patches/0001-rally-version-players-rows.patch, applied to the
// reference in the tests): rally launch menus have two more rows above START,
// VERSION (ORIGINAL/VARIANT; not for Ping-Pong) and PLAYERS (SINGLES/DOUBLES),
// which switch the content ID (id ^ 2, id ^ 1) like select_game; the locked
// game follows the switch. MODE stays per content ID as in the simulator.
// Patch 0002 (locked-menu-no-start-row): the launch menu has no START row; A or
// START starts from any row, and a choice reset to START selects the first row.
//
// Once per frame (frame_end, right after the last active line) the FSM runs
// retro_run's logic in core.cpp's order and drives the game modules with
// one-cycle commands (each waits for `busy` low):
//   load (first frame only): retro_init + retro_load_game (seeds, select_game)
//   Core Settings: Original features toggle (resolve, match reset), demo sounds
//   input: pressed / repeat navigation (Controls::menu_navigation), inactivity
//   one branch: result menu / pause menu / gameplay step / launch menu
//   step_demo (preview, and Racing's result screen) or clear_demo
//   audio commands for the next audio frame, then the menu display list.
// Everything it changes is stable before the next frame's first active line.
module session (
    // BEGIN save state ports (tools/gen_savestate.py)
    input  logic           ss_ld,   // load the chain from ss_d this clock
    input  logic [1020:0]  ss_d,
    output logic [1020:0]  ss_q,
    // END save state ports
    input  logic               clk,
    input  logic               reset,
    input  logic               frame_end,
    input  logic               game_valid,
    input  logic [4:0]         game_id,
    input  logic [15:0]        keys1, keys2,       // APF controller keys
    input  logic [31:0]        seed_counter,

    // Core Settings
    input  logic               set_color, set_demo_sounds, set_stereo, set_fire_sound, set_original,
    input  logic [8:0]         set_sensitivity,    // D-pad sensitivity (25..400), read like the other settings
    output logic [8:0]         sensitivity,        // the frame's digital_sensitivity

    // Module status
    input  logic               busy,
    input  logic               rally_winner_set, rally_winner,
    input  logic signed [11:0] rally_ball_x,
    input  logic [3:0]         rally_sounds,
    input  logic [4:0]         rally_demo_events,
    input  logic signed [11:0] rally_demo_x,
    input  logic               shoot_finished,
    input  logic [4:0]         shoot_audio_events,
    input  logic [11:0]        shoot_x,
    input  logic [4:0]         shoot_demo_events,
    input  logic [11:0]        shoot_demo_x,
    input  logic               race_finished, race_start, race_collision, race_bonus,
    input  logic [8:0]         race_collision_x, race_bonus_x,
    input  logic               block_finished, block_cleared,
    input  logic [3:0]         block_events,
    input  logic signed [10:0] block_ball_x,
    input  logic [15:0]        block_previous,
    input  logic [11:0]        block_previous_bcd,

    // Commands (one-cycle pulses) and their arguments
    output logic               rally_reset, rally_step, rally_demo,
    output logic               shoot_seed, shoot_start, shoot_resolve, shoot_restart, shoot_step, shoot_demo,
    output logic               race_init, race_start_cmd, race_reset, race_step, race_demo,
    output logic               block_reset, block_step, block_demo_mode,
    output logic               demo_new, from_preview,
    output logic [1:0]         block_mode,
    output logic [15:0]        block_prev_in,
    output logic [11:0]        block_prev_bcd_in,
    output logic [31:0]        seed_shoot, seed_race, seed_demo_race,
    output logic [31:0]        seed_out,           // the session seed (test hook)

    // Game inputs and options (core.cpp's globals, effective values)
    output logic               loaded,
    output logic [4:0]         content_id,
    output logic [7:0]         player1, player2, pressed0,
    output logic [1:0]         opponent_mode,
    output logic               high_speed, small_paddle0, small_paddle1,
    output logic [7:0]         winning_score,
    output logic               ice_hockey,         // !original_features && ice_hockey
    output logic               original_features,
    output logic [2:0]         target_mode,        // effective_target()
    output logic [1:0]         target_dir_mode, target_size, shot_speed,
    output logic [7:0]         shot_limit,
    output logic               fire_sound,         // shooting_fire_sound
    output logic [1:0]         racing_mode, racing_speed,
    output logic               more_cars, wall_crash, zigzag, bad_road,
    output logic [1:0]         balls_option,

    // Picture
    output logic               detail,
    output logic               rally_show_score, shoot_view_demo, shoot_show_score, block_show_score,

    // Audio commands for the next audio frame (held until it)
    output logic               a_clear_game_tone, a_racing_start, a_racing_bonus, a_racing_collision,
    output logic [4:0]         a_game_events,
    output logic               a_game_shooting,
    output logic signed [11:0] a_game_x, a_bonus_x, a_collision_x,
    output logic               a_clear_demo,
    output logic [4:0]         a_demo_events,
    output logic               a_demo_shooting,
    output logic signed [11:0] a_demo_x,
    output logic               a_preview, a_finished, a_paused, a_stereo,

    // Menu display list for menu_overlay (valid from the end of the frame's work)
    output logic [9*ROW_BITS-1:0] rows,
    output logic               darken, hl_valid, up_arrow, down_arrow, gray, outline,
    output logic [8:0]         hl_x0, hl_x1,
    output logic [7:0]         hl_y0, hl_y1,

    output logic               idle                // waiting for frame_end (save states)
);
    // Row record: {valid, ty[7:0], ax[8:0], aend[8:0], abase[9:0], bx[8:0], bend[8:0], bbase[9:0], arrows, color[1:0]}
    localparam int ROW_BITS = 1 + 8 + 9 + 9 + 10 + 9 + 9 + 10 + 1 + 2;

    // BEGIN generated strings (tools/gen_menu_rom.py)
    localparam logic [6:0] S_NONE = 7'd0;
    localparam logic [6:0] S_TENNIS_V = 7'd1;
    localparam logic [6:0] S_TENNIS_O = 7'd2;
    localparam logic [6:0] S_HOCKEY_V = 7'd3;
    localparam logic [6:0] S_HOCKEY_O = 7'd4;
    localparam logic [6:0] S_VOLLEY_V = 7'd5;
    localparam logic [6:0] S_VOLLEY_O = 7'd6;
    localparam logic [6:0] S_PING_PONG = 7'd7;
    localparam logic [6:0] S_SHOOTING = 7'd8;
    localparam logic [6:0] S_RACING = 7'd9;
    localparam logic [6:0] S_BLOCK = 7'd10;
    localparam logic [6:0] S_SINGLES = 7'd11;
    localparam logic [6:0] S_DOUBLES = 7'd12;
    localparam logic [6:0] S_DEMO = 7'd13;
    localparam logic [6:0] S_START = 7'd14;
    localparam logic [6:0] S_MODE = 7'd15;
    localparam logic [6:0] S_SPEED = 7'd16;
    localparam logic [6:0] S_P1_SIZE = 7'd17;
    localparam logic [6:0] S_P2_SIZE = 7'd18;
    localparam logic [6:0] S_SCORE = 7'd19;
    localparam logic [6:0] S_ICE_HOCKEY = 7'd20;
    localparam logic [6:0] S_VERSION = 7'd21;
    localparam logic [6:0] S_PLAYERS = 7'd22;
    localparam logic [6:0] S_ORIGINAL = 7'd23;
    localparam logic [6:0] S_VARIANT = 7'd24;
    localparam logic [6:0] S_2_PLAYERS = 7'd25;
    localparam logic [6:0] S_1P_EASY = 7'd26;
    localparam logic [6:0] S_1P_NORMAL = 7'd27;
    localparam logic [6:0] S_1P_HARD = 7'd28;
    localparam logic [6:0] S_HIGH = 7'd29;
    localparam logic [6:0] S_LOW = 7'd30;
    localparam logic [6:0] S_SMALL = 7'd31;
    localparam logic [6:0] S_LARGE = 7'd32;
    localparam logic [6:0] S_ON = 7'd33;
    localparam logic [6:0] S_OFF = 7'd34;
    localparam logic [6:0] S_N3 = 7'd35;
    localparam logic [6:0] S_N5 = 7'd36;
    localparam logic [6:0] S_N7 = 7'd37;
    localparam logic [6:0] S_N10 = 7'd38;
    localparam logic [6:0] S_N15 = 7'd39;
    localparam logic [6:0] S_N20 = 7'd40;
    localparam logic [6:0] S_N25 = 7'd41;
    localparam logic [6:0] S_N30 = 7'd42;
    localparam logic [6:0] S_TARGET_MOVE = 7'd43;
    localparam logic [6:0] S_DIRECTION = 7'd44;
    localparam logic [6:0] S_TARGET_SIZE = 7'd45;
    localparam logic [6:0] S_SHOTS_SPEED = 7'd46;
    localparam logic [6:0] S_SHOTS = 7'd47;
    localparam logic [6:0] S_MANUAL = 7'd48;
    localparam logic [6:0] S_SLOW = 7'd49;
    localparam logic [6:0] S_NORMAL = 7'd50;
    localparam logic [6:0] S_FAST = 7'd51;
    localparam logic [6:0] S_RANDOM = 7'd52;
    localparam logic [6:0] S_DOWN = 7'd53;
    localparam logic [6:0] S_UP = 7'd54;
    localparam logic [6:0] S_BOUNCE = 7'd55;
    localparam logic [6:0] S_BAD_ROAD = 7'd56;
    localparam logic [6:0] S_WALL_CRASH = 7'd57;
    localparam logic [6:0] S_MORE_CARS = 7'd58;
    localparam logic [6:0] S_CAR_PATH = 7'd59;
    localparam logic [6:0] S_ZIGZAG = 7'd60;
    localparam logic [6:0] S_STRAIGHT = 7'd61;
    localparam logic [6:0] S_1P_NARROW = 7'd62;
    localparam logic [6:0] S_1P_SPACIOUS = 7'd63;
    localparam logic [6:0] S_MEDIUM = 7'd64;
    localparam logic [6:0] S_BALLS = 7'd65;
    localparam logic [6:0] S_PAUSED = 7'd66;
    localparam logic [6:0] S_RESUME = 7'd67;
    localparam logic [6:0] S_RESTART = 7'd68;
    localparam logic [6:0] S_EXIT = 7'd69;
    localparam logic [6:0] S_P1_WINS = 7'd70;
    localparam logic [6:0] S_P2_WINS = 7'd71;
    localparam logic [6:0] S_GAME_OVER = 7'd72;
    localparam logic [6:0] S_LEVEL_CLEARED = 7'd73;
    localparam logic [6:0] S_SHOTS_HITS = 7'd74;
    localparam logic [6:0] S_TENNIS = 7'd75;
    localparam logic [6:0] S_HOCKEY = 7'd76;
    localparam logic [6:0] S_VOLLEYBALL = 7'd77;
    function automatic logic [9:0] str_base(input logic [6:0] id);
        case (id)
            7'd0: return 10'd0;
            7'd1: return 10'd0;
            7'd2: return 10'd14;
            7'd3: return 10'd29;
            7'd4: return 10'd43;
            7'd5: return 10'd58;
            7'd6: return 10'd76;
            7'd7: return 10'd95;
            7'd8: return 10'd104;
            7'd9: return 10'd117;
            7'd10: return 10'd127;
            7'd11: return 10'd140;
            7'd12: return 10'd147;
            7'd13: return 10'd154;
            7'd14: return 10'd195;
            7'd15: return 10'd200;
            7'd16: return 10'd204;
            7'd17: return 10'd209;
            7'd18: return 10'd216;
            7'd19: return 10'd223;
            7'd20: return 10'd228;
            7'd21: return 10'd238;
            7'd22: return 10'd245;
            7'd23: return 10'd252;
            7'd24: return 10'd260;
            7'd25: return 10'd267;
            7'd26: return 10'd276;
            7'd27: return 10'd283;
            7'd28: return 10'd292;
            7'd29: return 10'd299;
            7'd30: return 10'd303;
            7'd31: return 10'd306;
            7'd32: return 10'd311;
            7'd33: return 10'd316;
            7'd34: return 10'd318;
            7'd35: return 10'd321;
            7'd36: return 10'd322;
            7'd37: return 10'd323;
            7'd38: return 10'd324;
            7'd39: return 10'd326;
            7'd40: return 10'd328;
            7'd41: return 10'd330;
            7'd42: return 10'd332;
            7'd43: return 10'd334;
            7'd44: return 10'd345;
            7'd45: return 10'd354;
            7'd46: return 10'd365;
            7'd47: return 10'd376;
            7'd48: return 10'd381;
            7'd49: return 10'd387;
            7'd50: return 10'd391;
            7'd51: return 10'd397;
            7'd52: return 10'd401;
            7'd53: return 10'd407;
            7'd54: return 10'd411;
            7'd55: return 10'd413;
            7'd56: return 10'd419;
            7'd57: return 10'd427;
            7'd58: return 10'd437;
            7'd59: return 10'd446;
            7'd60: return 10'd454;
            7'd61: return 10'd460;
            7'd62: return 10'd468;
            7'd63: return 10'd477;
            7'd64: return 10'd488;
            7'd65: return 10'd494;
            7'd66: return 10'd499;
            7'd67: return 10'd505;
            7'd68: return 10'd511;
            7'd69: return 10'd518;
            7'd70: return 10'd522;
            7'd71: return 10'd535;
            7'd72: return 10'd548;
            7'd73: return 10'd557;
            7'd74: return 10'd570;
            7'd75: return 10'd595;
            7'd76: return 10'd601;
            7'd77: return 10'd607;
            default: return 10'd0;
        endcase
    endfunction
    function automatic logic [5:0] str_len(input logic [6:0] id);
        case (id)
            7'd0: return 6'd0;
            7'd1: return 6'd14;
            7'd2: return 6'd15;
            7'd3: return 6'd14;
            7'd4: return 6'd15;
            7'd5: return 6'd18;
            7'd6: return 6'd19;
            7'd7: return 6'd9;
            7'd8: return 6'd13;
            7'd9: return 6'd10;
            7'd10: return 6'd13;
            7'd11: return 6'd7;
            7'd12: return 6'd7;
            7'd13: return 6'd41;
            7'd14: return 6'd5;
            7'd15: return 6'd4;
            7'd16: return 6'd5;
            7'd17: return 6'd7;
            7'd18: return 6'd7;
            7'd19: return 6'd5;
            7'd20: return 6'd10;
            7'd21: return 6'd7;
            7'd22: return 6'd7;
            7'd23: return 6'd8;
            7'd24: return 6'd7;
            7'd25: return 6'd9;
            7'd26: return 6'd7;
            7'd27: return 6'd9;
            7'd28: return 6'd7;
            7'd29: return 6'd4;
            7'd30: return 6'd3;
            7'd31: return 6'd5;
            7'd32: return 6'd5;
            7'd33: return 6'd2;
            7'd34: return 6'd3;
            7'd35: return 6'd1;
            7'd36: return 6'd1;
            7'd37: return 6'd1;
            7'd38: return 6'd2;
            7'd39: return 6'd2;
            7'd40: return 6'd2;
            7'd41: return 6'd2;
            7'd42: return 6'd2;
            7'd43: return 6'd11;
            7'd44: return 6'd9;
            7'd45: return 6'd11;
            7'd46: return 6'd11;
            7'd47: return 6'd5;
            7'd48: return 6'd6;
            7'd49: return 6'd4;
            7'd50: return 6'd6;
            7'd51: return 6'd4;
            7'd52: return 6'd6;
            7'd53: return 6'd4;
            7'd54: return 6'd2;
            7'd55: return 6'd6;
            7'd56: return 6'd8;
            7'd57: return 6'd10;
            7'd58: return 6'd9;
            7'd59: return 6'd8;
            7'd60: return 6'd6;
            7'd61: return 6'd8;
            7'd62: return 6'd9;
            7'd63: return 6'd11;
            7'd64: return 6'd6;
            7'd65: return 6'd5;
            7'd66: return 6'd6;
            7'd67: return 6'd6;
            7'd68: return 6'd7;
            7'd69: return 6'd4;
            7'd70: return 6'd13;
            7'd71: return 6'd13;
            7'd72: return 6'd9;
            7'd73: return 6'd13;
            7'd74: return 6'd25;
            7'd75: return 6'd6;
            7'd76: return 6'd6;
            7'd77: return 6'd10;
            default: return 6'd0;
        endcase
    endfunction
    // END generated strings

    // ---------------------------------------------------------------- menu rows (renderer.h, patched)
    function automatic logic [3:0] row_at(input logic [4:0] id, input logic [3:0] position);
        if (id >= 5'd14) return position;
        case (position)
            4'd0: return 4'd0;   4'd1: return 4'd8;   4'd2: return 4'd9;   4'd3: return 4'd1;
            4'd4: return 4'd2;   4'd5: return 4'd3;   4'd6: return 4'd4;   4'd7: return 4'd5;
            4'd8: return 4'd6;   default: return 4'd7;
        endcase
    endfunction
    function automatic logic [3:0] option_count(input logic [4:0] id);
        return id == 5'd16 ? 4'd3 : id == 5'd15 ? 4'd8 : id == 5'd14 ? 4'd7 : 4'd10;
    endfunction
    // row_visible(id, row, original, locked = true): no RETURN, no START (the START button starts)
    function automatic logic row_visible(input logic [4:0] id, input logic [3:0] row, input logic original);
        if (row <= 4'd1) return 1'b0;
        if (id < 5'd14 && row == 4'd7 && !(id >= 5'd4 && id <= 5'd7)) return 1'b0;
        if (id >= 5'd12 && id < 5'd14 && row == 4'd8) return 1'b0;
        if (!original || id == 5'd15 || id == 5'd16) return 1'b1;
        if (id == 5'd14) return row != 4'd3 && row != 4'd6;
        return row != 4'd2 && row != 4'd6 && row != 4'd7;
    endfunction

    // ---------------------------------------------------------------- state
    logic [4:0]  id;
    logic        orig, paused, demo_running;
    logic [3:0]  menu_choice;
    logic [1:0]  pause_choice;
    logic        result_choice;
    logic [9:0]  previous;          // read_buttons bits (see btn below)
    logic [2:0]  repeat_menu;       // 0 = -1 (none), else menu + 1 (1..4)
    logic [1:0]  repeat_dir;        // 0, 1 = down (+1), 3 = up (-1)
    logic [5:0]  repeat_frames;
    logic [9:0]  inactivity;
    logic        hidden, suppress;
    logic [4:0]  rrf;               // rally_result_frames
    logic [1:0]  opp_modes [0:13];
    logic        hs, sp0, sp1, ice, more_r, wall_r, zig_r, bad_r;
    logic [7:0]  win_score, shots;
    logic [2:0]  shoot_target;
    logic [1:0]  shoot_dir, shoot_size, shoot_speed, race_mode, race_speed, balls_idx;
    logic [15:0] saved_prev;
    logic [11:0] saved_bcd;
    logic [31:0] seed_base;

    // Frame inputs, latched at frame_end
    logic [15:0] k1, k2;
    logic        s_color, s_demo_sounds, s_stereo, s_fire, s_original;
    logic [8:0]  s_sensitivity;
    assign sensitivity = s_sensitivity;

    // Controls::read_buttons bits: 0 up, 1 down, 2 left, 3 right, 4 A, 5 B, 6 start, 7 Y, 8 L2, 9 R2
    logic [9:0] btn;
    assign btn = {k1[9] | k1[11], k1[8] | k1[10], k1[7], k1[15], k1[5], k1[4], k1[3], k1[2], k1[1], k1[0]};
    localparam int B_UP = 0, B_DOWN = 1, B_LEFT = 2, B_RIGHT = 3, B_A = 4, B_B = 5, B_START = 6, B_Y = 7, B_L2 = 8, B_R2 = 9;
    logic [9:0] pressed;

    // ---------------------------------------------------------------- derived options
    logic [2:0] eff_target;
    logic [1:0] eff_dir, eff_size, eff_speed;
    assign eff_target = orig && shoot_target != 3'd0 && shoot_target != 3'd2 ? 3'd2 : shoot_target;
    assign eff_dir    = orig ? 2'd0 : shoot_dir;
    assign eff_size   = orig && shoot_size > 2'd1 ? 2'd0 : shoot_size;
    assign eff_speed  = orig && shoot_speed > 2'd1 ? 2'd0 : shoot_speed;

    assign content_id = id;
    assign original_features = orig;
    assign opponent_mode = orig || id > 5'd13 ? 2'd0 : opp_modes[id[3:0]];
    assign high_speed = hs;
    assign small_paddle0 = sp0;
    assign small_paddle1 = sp1;
    assign winning_score = orig ? 8'd15 : win_score;
    assign ice_hockey = !orig && ice;
    assign target_mode = eff_target;
    assign target_dir_mode = eff_dir;
    assign target_size = eff_size;
    assign shot_speed = eff_speed;
    assign shot_limit = orig ? 8'd15 : shots;
    assign fire_sound = !orig && s_fire;
    assign racing_mode = race_mode;
    assign racing_speed = race_speed;
    assign more_cars = more_r;
    assign wall_crash = wall_r;
    assign zigzag = zig_r;
    assign bad_road = bad_r;
    assign balls_option = balls_idx;
    assign block_prev_in = saved_prev;
    assign block_prev_bcd_in = saved_bcd;
    assign seed_out = seed_base;
    assign seed_shoot = seed_base;
    assign seed_race = seed_base ^ 32'h9e3779b9;
    assign seed_demo_race = seed_base ^ 32'h7f4a7c15;

    // Game buttons (CONVENTIONS.md): player 2 is controller 2, or X (up) / B
    // (down) on controller 1; in Racing also Y (left) / A (right).
    function automatic logic [7:0] game_buttons(input logic [15:0] k);
        return {1'b0, k[9] | k[11], k[8] | k[10], k[4] | k[7], k[3], k[2], k[1], k[0]};
    endfunction
    assign player1 = game_buttons(k1);
    assign player2 = game_buttons(k2) | {6'd0, k1[5], k1[6]} | (id == 5'd15 ? {4'd0, k1[4], k1[7], 2'd0} : 8'd0);
    assign pressed0 = {1'b0, pressed[B_R2], pressed[B_L2], pressed[B_A] | pressed[B_Y],
                       pressed[B_RIGHT], pressed[B_LEFT], pressed[B_DOWN], pressed[B_UP]};

    // result(): detail && the content's match is finished
    logic finished_now, result_now;
    assign finished_now = id == 5'd16 ? block_finished : id == 5'd15 ? race_finished :
                          id == 5'd14 ? shoot_finished : rally_winner_set;
    assign result_now = detail && finished_now;

    // Gameplay frames draw the game with its score (render_tennis/render_shooting(game, true));
    // the result screen blinks it (rally_result_frames < 24, which is 0 in pause).
    assign rally_show_score = detail && (!result_now || rrf < 5'd24);
    assign shoot_view_demo = !detail;
    assign shoot_show_score = detail && (!result_now || rrf < 5'd24);
    assign block_show_score = detail;

    // ---------------------------------------------------------------- visible launch-menu rows
    logic [3:0] vis [0:9];
    logic [3:0] vis_count, vis_choice;
    always_comb begin
        logic [3:0] k, r;
        k = 4'd0;
        vis_choice = 4'd0;
        for (int i = 0; i < 10; i++) vis[i] = 4'd1;
        for (int p = 0; p < 10; p++) begin
            r = row_at(id, 4'(p));
            if (4'(p) < option_count(id) && row_visible(id, r, orig)) begin
                vis[k] = r;
                if (r == menu_choice) vis_choice = k;
                k = k + 4'd1;
            end
        end
        vis_count = k;
    end
    // launch_layout(count, choice)
    logic [3:0] lay_first, lay_rows;
    logic [7:0] lay_y, lay_spacing;
    logic       lay_scroll;
    always_comb begin
        if (vis_count <= 4'd7) begin
            lay_first = 4'd0;
            lay_rows = vis_count;
            lay_y = vis_count == 4'd7 ? 8'd88 : 8'd98;
            lay_spacing = vis_count == 4'd7 ? 8'd15 : 8'd16;
            lay_scroll = 1'b0;
        end else begin
            lay_first = vis_choice >= 4'd5 ? vis_choice - 4'd4 : 4'd0;
            lay_rows = 4'd5;
            lay_y = 8'd98;
            lay_spacing = 8'd16;
            lay_scroll = 1'b1;
        end
    end

    // ---------------------------------------------------------------- commands
    typedef enum logic [4:0] {
        C_NONE, C_RALLY_RESET, C_RALLY_STEP, C_RALLY_DEMO,
        C_SHOOT_SEED, C_SHOOT_START, C_SHOOT_RESOLVE, C_SHOOT_RESTART, C_SHOOT_STEP, C_SHOOT_DEMO,
        C_RACE_INIT, C_RACE_START, C_RACE_RESET, C_RACE_STEP, C_RACE_DEMO,
        C_BLOCK_RESET, C_BLOCK_STEP, C_BLOCK_DEMO
    } cmd_t;
    typedef enum logic [4:0] {
        ST_IDLE, ST_LOAD, ST_LOAD_INIT, ST_LOAD_SELECT, ST_LOAD_SAVE, ST_ORIG, ST_ORIG_RESET,
        ST_LOGIC1, ST_LOGIC2, ST_GAME, ST_GAME_POST, ST_DEMO, ST_DEMO_POST, ST_FINAL, ST_BUILD,
        ST_CMD, ST_WAIT
    } state_t;
    state_t state, ret;
    assign idle = state == ST_IDLE;
    cmd_t   cmd;
    logic [1:0] wait_count;

    assign rally_reset    = state == ST_CMD && cmd == C_RALLY_RESET;
    assign rally_step     = state == ST_CMD && cmd == C_RALLY_STEP;
    assign rally_demo     = state == ST_CMD && cmd == C_RALLY_DEMO;
    assign shoot_seed     = state == ST_CMD && cmd == C_SHOOT_SEED;
    assign shoot_start    = state == ST_CMD && cmd == C_SHOOT_START;
    assign shoot_resolve  = state == ST_CMD && cmd == C_SHOOT_RESOLVE;
    assign shoot_restart  = state == ST_CMD && cmd == C_SHOOT_RESTART;
    assign shoot_step     = state == ST_CMD && cmd == C_SHOOT_STEP;
    assign shoot_demo     = state == ST_CMD && cmd == C_SHOOT_DEMO;
    assign race_init      = state == ST_CMD && cmd == C_RACE_INIT;
    assign race_start_cmd = state == ST_CMD && cmd == C_RACE_START;
    assign race_reset     = state == ST_CMD && cmd == C_RACE_RESET;
    assign race_step      = state == ST_CMD && cmd == C_RACE_STEP;
    assign race_demo      = state == ST_CMD && cmd == C_RACE_DEMO;
    assign block_reset    = state == ST_CMD && cmd == C_BLOCK_RESET;
    assign block_step     = state == ST_CMD && (cmd == C_BLOCK_STEP || cmd == C_BLOCK_DEMO);
    assign block_demo_mode = cmd == C_BLOCK_DEMO;

    // Per-frame scratch
    logic        orig_changed, game_cmd_restart, game_stepped, demo_stepped, block_save;
    cmd_t        game_cmd, game_cmd2;
    logic signed [11:0] rally_x_before;
    logic [3:0]  build_slot;
    logic [9:0]  nav_unused;

    // The game command of a "restart or exit" choice (result / pause menus):
    // tennis.reset(), opponent.reset(); shooting: start or shooting.reset();
    // racing: start_racing_match or racing.reset(); block.reset(balls).
    function automatic cmd_t restart_cmd(input logic [4:0] game, input logic restart);
        if (game == 5'd16) return C_BLOCK_RESET;
        if (game == 5'd15) return restart ? C_RACE_START : C_RACE_RESET;
        if (game == 5'd14) return restart ? C_SHOOT_START : C_SHOOT_RESTART;
        return C_RALLY_RESET;
    endfunction

    // ---------------------------------------------------------------- display list strings
    function automatic logic [6:0] title_name(input logic [4:0] game);
        case (game)
            5'd0, 5'd1:   return S_TENNIS_V;
            5'd2, 5'd3:   return S_TENNIS_O;
            5'd4, 5'd5:   return S_HOCKEY_V;
            5'd6, 5'd7:   return S_HOCKEY_O;
            5'd8, 5'd9:   return S_VOLLEY_V;
            5'd10, 5'd11: return S_VOLLEY_O;
            5'd12, 5'd13: return S_PING_PONG;
            5'd14:        return S_SHOOTING;
            5'd15:        return S_RACING;
            default:      return S_BLOCK;
        endcase
    endfunction
    // The launch menu's title for a rally game is the sport only (VERSION and PLAYERS are rows; patch 0003).
    function automatic logic [6:0] title_sport(input logic [4:0] game);
        if (game <= 5'd3) return S_TENNIS;
        if (game <= 5'd7) return S_HOCKEY;
        if (game <= 5'd11) return S_VOLLEYBALL;
        return title_name(game);
    endfunction
    function automatic logic [6:0] title_variant(input logic [4:0] game);
        return game > 5'd13 ? S_NONE : game[0] ? S_DOUBLES : S_SINGLES;
    endfunction
    function automatic logic [6:0] number(input logic [7:0] value);
        case (value)
            8'd3: return S_N3;   8'd5: return S_N5;   8'd7: return S_N7;   8'd10: return S_N10;
            8'd15: return S_N15; 8'd20: return S_N20; 8'd25: return S_N25; default: return S_N30;
        endcase
    endfunction
    // Label and value of a launch-menu option row (renderer.cpp, patched); S_NONE value = centred label.
    logic [6:0] row_label, row_value;
    logic [3:0] row_id;
    always_comb begin
        row_label = S_NONE;
        row_value = S_NONE;
        if (row_id == 4'd1) row_label = S_START;
        else if (id == 5'd16) begin
            row_label = S_BALLS;
            row_value = balls_idx == 2'd1 ? S_N5 : balls_idx == 2'd2 ? S_N7 : S_N3;
        end else if (id == 5'd15) begin
            case (row_id)
                4'd2: begin row_label = S_MODE;
                            row_value = race_mode == 2'd2 ? S_2_PLAYERS : race_mode == 2'd1 ? S_1P_NARROW : S_1P_SPACIOUS; end
                4'd3: begin row_label = S_SPEED;
                            row_value = race_speed == 2'd0 ? S_LOW : race_speed == 2'd1 ? S_MEDIUM : S_HIGH; end
                4'd4: begin row_label = S_BAD_ROAD;   row_value = bad_r ? S_ON : S_OFF; end
                4'd5: begin row_label = S_WALL_CRASH; row_value = wall_r ? S_ON : S_OFF; end
                4'd6: begin row_label = S_MORE_CARS;  row_value = more_r ? S_ON : S_OFF; end
                default: begin row_label = S_CAR_PATH; row_value = zig_r ? S_ZIGZAG : S_STRAIGHT; end
            endcase
        end else if (id == 5'd14) begin
            case (row_id)
                4'd2: begin row_label = S_TARGET_MOVE;
                    case (eff_target)
                        3'd0: row_value = S_MANUAL; 3'd1: row_value = S_SLOW; 3'd2: row_value = S_NORMAL;
                        3'd3: row_value = S_FAST;   default: row_value = S_RANDOM;
                    endcase
                end
                4'd3: begin row_label = S_DIRECTION;
                    case (eff_dir)
                        2'd0: row_value = S_DOWN; 2'd1: row_value = S_UP; 2'd2: row_value = S_RANDOM; default: row_value = S_BOUNCE;
                    endcase
                end
                4'd4: begin row_label = S_TARGET_SIZE;
                    row_value = eff_size == 2'd0 ? S_LARGE : eff_size == 2'd1 ? S_SMALL : S_RANDOM; end
                4'd5: begin row_label = S_SHOTS_SPEED;
                    row_value = eff_speed == 2'd0 ? S_LOW : eff_speed == 2'd1 ? S_HIGH : S_RANDOM; end
                default: begin row_label = S_SHOTS; row_value = number(shot_limit); end
            endcase
        end else begin
            case (row_id)
                4'd2: begin row_label = S_MODE;
                    case (opp_modes[id[3:0]])
                        2'd0: row_value = S_2_PLAYERS; 2'd1: row_value = S_1P_EASY;
                        2'd2: row_value = S_1P_NORMAL; default: row_value = S_1P_HARD;
                    endcase
                end
                4'd3: begin row_label = S_SPEED;   row_value = hs ? S_HIGH : S_LOW; end
                4'd4: begin row_label = S_P1_SIZE; row_value = sp0 ? S_SMALL : S_LARGE; end
                4'd5: begin row_label = S_P2_SIZE; row_value = sp1 ? S_SMALL : S_LARGE; end
                4'd6: begin row_label = S_SCORE;   row_value = number(winning_score); end
                4'd7: begin row_label = S_ICE_HOCKEY; row_value = ice_hockey ? S_ON : S_OFF; end
                4'd8: begin row_label = S_VERSION; row_value = id[1] ? S_ORIGINAL : S_VARIANT; end
                default: begin row_label = S_PLAYERS; row_value = id[0] ? S_DOUBLES : S_SINGLES; end
            endcase
        end
    end

    // Display mode (Renderer::render)
    typedef enum logic [2:0] { M_PLAY, M_LAUNCH, M_ATTRACT, M_PAUSE, M_RESULT } mode_t;
    mode_t mode;
    always_comb begin
        if (!detail) mode = hidden ? M_ATTRACT : M_LAUNCH;
        else if (paused) mode = M_PAUSE;
        else if (result_now) mode = M_RESULT;
        else mode = M_PLAY;
    end

    // One display-list slot (the builder fills slot build_slot per clock).
    logic        sl_valid, sl_arrows;
    logic [7:0]  sl_ty;
    logic [6:0]  sl_a, sl_b;
    logic [8:0]  sl_ax, sl_bx;
    logic [1:0]  sl_color;          // 0 white, 1 selected (0x70e0ff), 2 grey (0x888888)
    logic        sl_two;            // a label + value option row
    logic        sl_pair;           // two strings centred together (attract title)
    logic [3:0]  sl_r;
    always_comb begin
        sl_valid = 1'b0; sl_arrows = 1'b0; sl_ty = 8'd0; sl_a = S_NONE; sl_b = S_NONE;
        sl_color = 2'd0; sl_two = 1'b0; sl_pair = 1'b0;
        sl_r = 4'd0;
        row_id = 4'd1;
        case (mode)
            M_LAUNCH: begin
                if (build_slot == 4'd0) begin sl_valid = 1'b1; sl_ty = 8'd58; sl_a = title_sport(id); end
                else if (build_slot == 4'd1) sl_valid = 1'b0;   // no variant line (patch 0003)
                else begin
                    sl_r = build_slot - 4'd2;
                    row_id = lay_first + sl_r < 4'd10 ? vis[lay_first + sl_r] : 4'd1;
                    sl_valid = sl_r < lay_rows && lay_first + sl_r < vis_count;
                    sl_ty = lay_y + 8'(sl_r) * lay_spacing + 8'd3;
                    sl_a = row_label;
                    sl_b = row_value;
                    sl_two = row_value != S_NONE;
                    sl_arrows = sl_two;
                    sl_color = row_id == menu_choice ? 2'd1 : 2'd0;
                    if (id == 5'd14 && row_id == 4'd3 && eff_target == 3'd0) sl_color = 2'd2;
                end
            end
            M_ATTRACT: begin
                if (build_slot == 4'd0) begin sl_valid = 1'b1; sl_ty = 8'd4; sl_a = S_DEMO; end
                else if (build_slot == 4'd1) begin
                    sl_valid = 1'b1; sl_ty = 8'd226; sl_a = title_name(id); sl_b = title_variant(id); sl_pair = 1'b1;
                end
            end
            M_PAUSE: begin
                if (build_slot == 4'd0) begin sl_valid = 1'b1; sl_ty = 8'd70; sl_a = S_PAUSED; end
                else if (build_slot <= 4'd3) begin
                    sl_valid = 1'b1;
                    sl_ty = 8'd102 + 8'(build_slot - 4'd1) * 8'd16;
                    sl_a = build_slot == 4'd1 ? S_RESUME : build_slot == 4'd2 ? S_RESTART : S_EXIT;
                    sl_color = 2'(build_slot - 4'd1) == pause_choice ? 2'd1 : 2'd0;
                end
            end
            M_RESULT: begin
                if (build_slot == 4'd0) begin
                    sl_valid = 1'b1; sl_ty = 8'd70;
                    sl_a = id == 5'd16 && block_cleared ? S_LEVEL_CLEARED : id >= 5'd14 ? S_GAME_OVER :
                           rally_winner ? S_P2_WINS : S_P1_WINS;
                end else if (build_slot == 4'd1) begin sl_valid = id == 5'd14; sl_ty = 8'd83; sl_a = S_SHOTS_HITS; end
                else if (build_slot <= 4'd3) begin
                    sl_valid = 1'b1;
                    sl_ty = 8'd102 + 8'(build_slot - 4'd2) * 8'd16;
                    sl_a = build_slot == 4'd2 ? S_RESTART : S_EXIT;
                    sl_color = 1'(build_slot - 4'd2) == result_choice ? 2'd1 : 2'd0;
                end
            end
            default: ;
        endcase
        // Positions: label at 75 and value at 163, or centred (Graphics::centered_text).
        begin
            logic [8:0] la, lb, total;
            total = 9'd0;
            la = 9'(str_len(sl_a));
            lb = 9'(str_len(sl_b));
            if (sl_two) begin sl_ax = 9'd75; sl_bx = 9'd163; end
            else if (sl_pair) begin
                total = la + (lb != 0 ? lb + 9'd1 : 9'd0);
                sl_ax = 9'((10'd320 - 10'(total) * 10'd6) >> 1);
                sl_bx = sl_ax + (la + 9'd1) * 9'd6;
            end else begin
                sl_ax = 9'((10'd320 - 10'(la) * 10'd6) >> 1);
                sl_bx = 9'd0;
            end
        end
    end

    // ---------------------------------------------------------------- the frame FSM
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= ST_IDLE;
            ret <= ST_IDLE;
            cmd <= C_NONE;
            wait_count <= '0;
            loaded <= 1'b0;
            id <= '0;
            k1 <= '0; k2 <= '0;
            s_color <= 1'b0; s_demo_sounds <= 1'b1; s_stereo <= 1'b0; s_fire <= 1'b1; s_original <= 1'b0;
            s_sensitivity <= 9'd100;
            seed_base <= '0;
            demo_new <= 1'b0;
            from_preview <= 1'b0;
            block_mode <= 2'd0;
            rows <= '0;
            darken <= 1'b0; hl_valid <= 1'b0; up_arrow <= 1'b0; down_arrow <= 1'b0; gray <= 1'b0; outline <= 1'b0;
            hl_x0 <= '0; hl_x1 <= '0; hl_y0 <= '0; hl_y1 <= '0;
            {a_clear_game_tone, a_racing_start, a_racing_bonus, a_racing_collision, a_game_shooting,
             a_clear_demo, a_demo_shooting, a_preview, a_finished, a_paused, a_stereo} <= '0;
            a_game_events <= '0; a_demo_events <= '0;
            a_game_x <= 12'sd160; a_demo_x <= 12'sd160; a_bonus_x <= 12'sd160; a_collision_x <= 12'sd160;
            // retro_init / retro_load_game state
            orig <= 1'b0; detail <= 1'b0; paused <= 1'b0; demo_running <= 1'b0;
            menu_choice <= 4'd1; pause_choice <= '0; result_choice <= 1'b0;
            previous <= '0; repeat_menu <= 3'd0; repeat_dir <= '0; repeat_frames <= '0;
            inactivity <= '0; hidden <= 1'b0; suppress <= 1'b0; rrf <= '0;
            for (int i = 0; i < 14; i++) opp_modes[i] <= 2'd0;
            hs <= 1'b0; sp0 <= 1'b0; sp1 <= 1'b0; ice <= 1'b0;
            win_score <= 8'd15; shots <= 8'd15;
            shoot_target <= 3'd2; shoot_dir <= '0; shoot_size <= '0; shoot_speed <= '0;
            race_mode <= '0; race_speed <= 2'd2; more_r <= 1'b0; wall_r <= 1'b0; zig_r <= 1'b0; bad_r <= 1'b0;
            balls_idx <= '0;
            saved_prev <= '0; saved_bcd <= '0;
            orig_changed <= 1'b0; game_cmd <= C_NONE; game_cmd2 <= C_NONE; game_cmd_restart <= 1'b0;
            game_stepped <= 1'b0; demo_stepped <= 1'b0; block_save <= 1'b0;
            rally_x_before <= '0; build_slot <= '0;
            pressed <= '0;
        end else begin
            case (state)
                ST_IDLE:
                    if (frame_end && (loaded || game_valid)) begin
                        k1 <= keys1;
                        k2 <= keys2;
                        s_color <= set_color;
                        s_demo_sounds <= set_demo_sounds;
                        s_stereo <= set_stereo;
                        s_fire <= set_fire_sound;
                        s_original <= set_original;
                        s_sensitivity <= set_sensitivity;
                        {a_clear_game_tone, a_racing_start, a_racing_bonus, a_racing_collision, a_clear_demo} <= '0;
                        a_game_events <= '0;
                        a_demo_events <= '0;
                        game_stepped <= 1'b0;
                        demo_stepped <= 1'b0;
                        state <= loaded ? ST_ORIG : ST_LOAD;
                    end

                // ---- retro_init + retro_load_game: seeds, then select_game(id)
                ST_LOAD: begin
                    seed_base <= seed_counter;
                    id <= game_id;
                    loaded <= 1'b1;
                    state <= ST_LOAD_INIT;
                end
                ST_LOAD_INIT: begin
                    ret <= ST_LOAD_SELECT;
                    state <= ST_CMD;
                    // Racing: both objects' seeds, retro_load_game's and select_game's reset().
                    // Shooting: shooting_random's seed and the game object's state.
                    cmd <= id == 5'd15 ? C_RACE_INIT : id == 5'd14 ? C_SHOOT_SEED : C_NONE;
                end
                ST_LOAD_SELECT: begin
                    // select_game: tennis = make_rally_game(id) / block = BlockKuzushi{} + prepare
                    block_mode <= 2'd0;
                    ret <= ST_LOAD_SAVE;
                    state <= ST_CMD;
                    cmd <= id == 5'd16 ? C_BLOCK_RESET : id < 5'd14 ? C_RALLY_RESET : C_NONE;
                end
                ST_LOAD_SAVE: begin
                    saved_prev <= block_previous;
                    saved_bcd <= block_previous_bcd;
                    state <= ST_ORIG;
                end

                // ---- Core Settings read at the start of retro_run
                ST_ORIG: begin
                    orig_changed <= s_original != orig;
                    if (s_original != orig) begin
                        orig <= s_original;
                        a_clear_demo <= 1'b1;
                        if (!row_visible(id, menu_choice, s_original)) menu_choice <= 4'd1;
                        if (detail && id < 5'd15) begin
                            paused <= 1'b0;
                            result_choice <= 1'b0;
                            a_clear_game_tone <= 1'b1;
                        end
                        // resolve_shooting_settings() (Shooting's generator; other games ignore it)
                        ret <= ST_ORIG_RESET;
                        state <= ST_CMD;
                        cmd <= id == 5'd14 ? C_SHOOT_RESOLVE : C_NONE;
                    end else state <= ST_LOGIC1;
                    if (!s_demo_sounds) a_clear_demo <= 1'b1;
                end
                ST_ORIG_RESET: begin
                    // if (loaded && detail && content_id < 15) tennis.reset(); shooting.reset(); ...
                    ret <= ST_LOGIC1;
                    state <= ST_CMD;
                    cmd <= detail && id < 5'd14 ? C_RALLY_RESET : detail && id == 5'd14 ? C_SHOOT_RESTART : C_NONE;
                end

                // ---- inputs, attract timer, navigation
                ST_LOGIC1: begin
                    logic preview_menu, any, sup, hid;
                    logic [9:0] pr;
                    logic [9:0] inact;
                    logic [2:0] menu;
                    logic [1:0] dir, rdir;
                    logic [5:0] rf;
                    logic       nav_up, nav_down;
                    // A choice set to START (reset, Original features) becomes the first visible row
                    // before this frame's navigation (patch 0002).
                    if (!row_visible(id, menu_choice, orig)) menu_choice <= vis[0];
                    if (result_now && id <= 5'd14 && !paused) rrf <= rrf == 5'd31 ? 5'd0 : rrf + 5'd1;
                    else if (!result_now) rrf <= 5'd0;
                    preview_menu = !detail;
                    any = btn != 0 || (preview_menu && (k1 != 0 || k2 != 0));
                    sup = suppress; hid = hidden; inact = inactivity;
                    if (!preview_menu) begin
                        inact = 10'd0;
                        if (id != 5'd15 || !result_now) demo_running <= 1'b0;
                        hid = 1'b0; sup = 1'b0;
                    end else if (any) begin
                        inact = 10'd0;
                        if (hid) begin hid = 1'b0; sup = 1'b1; end
                    end else begin
                        sup = 1'b0;
                        if (inact < 10'd600) begin
                            inact = inact + 10'd1;
                            if (inact == 10'd600) hid = 1'b1;
                        end
                    end
                    inactivity <= inact;
                    hidden <= hid;
                    suppress <= sup;
                    pr = sup ? 10'd0 : btn & ~previous;
                    pressed <= pr;
                    previous <= btn;
                    // Controls::menu_navigation; menu ids +1: 0 none, 2 result, 3 pause, 4 launch
                    menu = result_now ? 3'd2 : paused ? 3'd3 : detail ? 3'd0 : 3'd4;
                    rdir = repeat_dir; rf = repeat_frames;
                    if (menu != repeat_menu) begin rdir = 2'd0; rf = 6'd0; end
                    dir = sup ? 2'd0 : (btn[B_DOWN] && !btn[B_UP]) ? 2'd1 : (btn[B_UP] && !btn[B_DOWN]) ? 2'd3 : 2'd0;
                    nav_up = 1'b0; nav_down = 1'b0;
                    if (menu == 3'd0 || dir == 2'd0) begin rdir = 2'd0; rf = 6'd0; end
                    else if (dir != rdir) begin
                        rdir = dir; rf = 6'd0;
                        if (dir == 2'd3 ? pr[B_UP] : pr[B_DOWN]) begin nav_up = dir == 2'd3; nav_down = dir == 2'd1; end
                        else rdir = 2'd0;
                    end else begin
                        rf = rf + 6'd1;
                        if (rf >= 6'd24 && (rf - 6'd24) % 6'd6 == 6'd0) begin
                            nav_up = dir == 2'd3; nav_down = dir == 2'd1;
                            rf = 6'd24;
                        end
                    end
                    repeat_menu <= menu;
                    repeat_dir <= rdir;
                    repeat_frames <= rf;
                    nav_unused <= {8'd0, nav_up, nav_down};
                    state <= ST_LOGIC2;
                end

                // ---- the one menu / gameplay branch of the frame
                ST_LOGIC2: begin
                    logic nav_up, nav_down, right;
                    nav_up = nav_unused[1];
                    nav_down = nav_unused[0];
                    right = pressed[B_RIGHT];
                    game_cmd <= C_NONE;
                    game_cmd2 <= C_NONE;
                    block_save <= 1'b0;
                    if (result_now) begin
                        if (nav_up || nav_down) result_choice <= !result_choice;
                        else if (pressed[B_A]) begin
                            if (result_choice) begin detail <= 1'b0; menu_choice <= 4'd1; end
                            game_cmd <= restart_cmd(id, !result_choice);
                            from_preview <= 1'b1;
                            block_mode <= 2'd2;
                            block_save <= 1'b1;
                            a_clear_game_tone <= 1'b1;
                            result_choice <= 1'b0;
                        end
                    end else if (paused) begin
                        if (pressed[B_START]) paused <= 1'b0;
                        else if (nav_up) pause_choice <= pause_choice == 2'd0 ? 2'd2 : pause_choice - 2'd1;
                        else if (nav_down) pause_choice <= pause_choice == 2'd2 ? 2'd0 : pause_choice + 2'd1;
                        else if (pressed[B_A]) begin
                            paused <= 1'b0;
                            if (pause_choice != 2'd0) begin
                                if (pause_choice == 2'd2) begin detail <= 1'b0; menu_choice <= 4'd1; end
                                game_cmd <= restart_cmd(id, pause_choice == 2'd1);
                                from_preview <= 1'b0;
                                block_mode <= 2'd2;
                                block_save <= 1'b1;
                                a_clear_game_tone <= 1'b1;
                            end
                        end
                    end else if (detail) begin
                        if (pressed[B_START]) begin paused <= 1'b1; pause_choice <= 2'd0; end
                        else begin
                            rally_x_before <= rally_ball_x;
                            game_cmd <= id == 5'd16 ? C_BLOCK_STEP : id == 5'd15 ? C_RACE_STEP :
                                        id == 5'd14 ? C_SHOOT_STEP : C_RALLY_STEP;
                        end
                    end else begin
                        // launch menu (locked: Back does nothing)
                        if (pressed[B_B]) ;
                        else if (nav_up) menu_choice <= vis[vis_choice == 4'd0 ? vis_count - 4'd1 : vis_choice - 4'd1];
                        else if (nav_down) menu_choice <= vis[vis_choice + 4'd1 == vis_count ? 4'd0 : vis_choice + 4'd1];
                        else if (menu_choice >= 4'd2 && (pressed[B_LEFT] || pressed[B_RIGHT])) begin
                            if (id == 5'd16) balls_idx <= right ? (balls_idx == 2'd2 ? 2'd0 : balls_idx + 2'd1)
                                                                : (balls_idx == 2'd0 ? 2'd2 : balls_idx - 2'd1);
                            else if (id == 5'd15) begin
                                case (menu_choice)
                                    4'd2: race_mode <= right ? (race_mode == 2'd2 ? 2'd0 : race_mode + 2'd1)
                                                             : (race_mode == 2'd0 ? 2'd2 : race_mode - 2'd1);
                                    4'd3: race_speed <= right ? (race_speed == 2'd2 ? 2'd0 : race_speed + 2'd1)
                                                              : (race_speed == 2'd0 ? 2'd2 : race_speed - 2'd1);
                                    4'd4: bad_r <= !bad_r;
                                    4'd5: wall_r <= !wall_r;
                                    4'd6: more_r <= !more_r;
                                    4'd7: zig_r <= !zig_r;
                                    default: ;
                                endcase
                            end else if (id == 5'd14) begin
                                case (menu_choice)
                                    4'd2: shoot_target <= orig ? (eff_target == 3'd0 ? 3'd2 : 3'd0)
                                                        : right ? (shoot_target >= 3'd4 ? 3'd0 : shoot_target + 3'd1)
                                                                : (shoot_target == 3'd0 ? 3'd4 : shoot_target - 3'd1);
                                    4'd3: if (shoot_target != 3'd0) shoot_dir <= right ? shoot_dir + 2'd1 : shoot_dir - 2'd1;
                                    4'd5: shoot_speed <= orig ? 2'd1 - eff_speed
                                                       : right ? (shoot_speed == 2'd2 ? 2'd0 : shoot_speed + 2'd1)
                                                               : (shoot_speed == 2'd0 ? 2'd2 : shoot_speed - 2'd1);
                                    4'd4: shoot_size <= orig ? 2'd1 - eff_size
                                                      : right ? (shoot_size == 2'd2 ? 2'd0 : shoot_size + 2'd1)
                                                              : (shoot_size == 2'd0 ? 2'd2 : shoot_size - 2'd1);
                                    4'd6: shots <= right ? (shots == 8'd30 ? 8'd5 : shots + 8'd5) : (shots == 8'd5 ? 8'd30 : shots - 8'd5);
                                    default: ;
                                endcase
                            end else if (menu_choice == 4'd8 || menu_choice == 4'd9) begin
                                // VERSION / PLAYERS: select_game(sibling)
                                id <= menu_choice == 4'd8 ? {id[4:2], !id[1], id[0]} : {id[4:1], !id[0]};
                                demo_running <= 1'b0;
                                game_cmd2 <= C_RALLY_RESET;
                            end else if (id >= 5'd4 && id <= 5'd7 && menu_choice == 4'd7) ice <= !ice;
                            else if (menu_choice == 4'd2)
                                opp_modes[id[3:0]] <= right ? opp_modes[id[3:0]] + 2'd1 : opp_modes[id[3:0]] - 2'd1;
                            else if (menu_choice == 4'd6)
                                win_score <= right ? (win_score == 8'd30 ? 8'd5 : win_score + 8'd5)
                                                   : (win_score == 8'd5 ? 8'd30 : win_score - 8'd5);
                            else if (menu_choice == 4'd3) hs <= !hs;
                            else if (menu_choice == 4'd4) sp0 <= !sp0;
                            else if (menu_choice == 4'd5) sp1 <= !sp1;
                        end else if (pressed[B_A] || pressed[B_START]) begin
                            // locked: starts from any row
                            detail <= 1'b1;
                            game_cmd <= id == 5'd16 ? C_BLOCK_RESET : id == 5'd15 ? C_RACE_START :
                                        id == 5'd14 ? C_SHOOT_START : C_RALLY_RESET;
                            from_preview <= 1'b1;
                            block_mode <= 2'd3;     // prepare(balls): previous score kept
                        end
                    end
                    state <= ST_GAME;
                end

                ST_GAME: begin
                    // the branch's game command (select_game's reset comes after the id change)
                    ret <= ST_GAME_POST;
                    state <= ST_CMD;
                    cmd <= game_cmd2 != C_NONE ? game_cmd2 : game_cmd;
                    game_stepped <= game_cmd == C_RALLY_STEP || game_cmd == C_SHOOT_STEP ||
                                    game_cmd == C_RACE_STEP || game_cmd == C_BLOCK_STEP;
                end
                ST_GAME_POST: begin
                    if (block_save && id == 5'd16) begin
                        saved_prev <= block_previous;
                        saved_bcd <= block_previous_bcd;
                    end
                    if (game_cmd == C_RACE_START) a_racing_start <= race_start;
                    if (game_stepped) begin
                        case (id)
                            5'd16: begin
                                if (block_finished) result_choice <= 1'b0;
                                a_game_events <= {1'b0, block_events};
                                a_game_shooting <= 1'b0;
                                a_game_x <= 12'(block_ball_x);
                            end
                            5'd15: begin
                                if (race_finished) result_choice <= 1'b0;
                                a_racing_bonus <= race_bonus;
                                a_bonus_x <= 12'(race_bonus_x);
                                a_racing_collision <= race_collision;
                                a_collision_x <= 12'(race_collision_x);
                            end
                            5'd14: begin
                                if (shoot_audio_events[3]) begin result_choice <= 1'b0; rrf <= 5'd0; end
                                a_game_events <= shoot_audio_events;
                                a_game_shooting <= 1'b1;
                                a_game_x <= shoot_x;
                            end
                            default: begin
                                if (rally_sounds[3]) begin result_choice <= 1'b0; rrf <= 5'd0; end
                                a_game_events <= {1'b0, rally_sounds};
                                a_game_shooting <= 1'b0;
                                a_game_x <= (rally_sounds & 4'b1100) != 0 ? rally_x_before : rally_ball_x;
                            end
                        endcase
                    end
                    state <= ST_DEMO;
                end

                // ---- step_demo(content_id) or clear_demo
                ST_DEMO: begin
                    if (!detail || (id == 5'd15 && result_now)) begin
                        demo_new <= !demo_running;
                        demo_running <= 1'b1;
                        demo_stepped <= 1'b1;
                        if (!demo_running) a_clear_demo <= 1'b1;
                        ret <= ST_DEMO_POST;
                        state <= ST_CMD;
                        cmd <= id == 5'd16 ? C_BLOCK_DEMO : id == 5'd15 ? C_RACE_DEMO :
                               id == 5'd14 ? C_SHOOT_DEMO : C_RALLY_DEMO;
                    end else begin
                        a_clear_demo <= 1'b1;
                        state <= ST_DEMO_POST;
                    end
                end
                ST_DEMO_POST: begin
                    if (demo_stepped && s_demo_sounds) begin
                        if (id == 5'd14) begin
                            a_demo_events <= shoot_demo_events;
                            a_demo_shooting <= 1'b1;
                            a_demo_x <= 12'(shoot_demo_x);
                        end else if (id < 5'd14) begin
                            a_demo_events <= rally_demo_events;
                            a_demo_shooting <= 1'b0;
                            a_demo_x <= rally_demo_x;
                        end
                    end
                    // A choice set to START (hidden) becomes the first visible row.
                    if (!row_visible(id, menu_choice, orig)) menu_choice <= vis[0];
                    state <= ST_FINAL;
                end

                // ---- audio render parameters and the menu display list
                ST_FINAL: begin
                    a_preview <= !detail;
                    a_finished <= result_now;
                    a_paused <= paused;
                    a_stereo <= !orig && s_stereo;
                    gray <= !s_color;
                    outline <= !s_color && mode != M_PLAY && mode != M_ATTRACT;
                    darken <= mode == M_LAUNCH || mode == M_PAUSE || mode == M_RESULT;
                    hl_valid <= mode == M_LAUNCH || mode == M_PAUSE || mode == M_RESULT;
                    if (mode == M_LAUNCH) begin
                        hl_x0 <= 9'd53; hl_x1 <= 9'd267;
                        hl_y0 <= lay_y + 8'(vis_choice - lay_first) * lay_spacing;
                        hl_y1 <= lay_y + 8'(vis_choice - lay_first) * lay_spacing + 8'd14;
                    end else begin
                        hl_x0 <= 9'd75; hl_x1 <= 9'd245;
                        hl_y0 <= 8'd99 + 8'(mode == M_RESULT ? {1'b0, result_choice} : pause_choice) * 8'd16;
                        hl_y1 <= 8'd113 + 8'(mode == M_RESULT ? {1'b0, result_choice} : pause_choice) * 8'd16;
                    end
                    up_arrow <= mode == M_LAUNCH && lay_scroll && lay_first != 0;
                    down_arrow <= mode == M_LAUNCH && lay_scroll && lay_first + lay_rows < vis_count;
                    build_slot <= 4'd0;
                    state <= ST_BUILD;
                end
                ST_BUILD: begin
                    logic [6:0] a, b;
                    a = sl_a; b = sl_b;
                    rows[ROW_BITS * build_slot +: ROW_BITS] <=
                        {sl_valid && str_len(a) != 0, sl_ty,
                         sl_ax, sl_ax + 9'(str_len(a)) * 9'd6, str_base(a),
                         sl_bx, sl_bx + 9'(str_len(b)) * 9'd6, str_base(b),
                         sl_arrows, sl_color};
                    build_slot <= build_slot + 4'd1;
                    if (build_slot == 4'd8) state <= ST_IDLE;
                end

                // ---- issue `cmd` (none: skip) and wait for the module
                ST_CMD: begin
                    wait_count <= 2'd2;
                    state <= cmd == C_NONE ? ret : ST_WAIT;
                end
                ST_WAIT: begin
                    if (wait_count != 0) wait_count <= wait_count - 2'd1;
                    else if (!busy) state <= ret;
                end
                default: state <= ST_IDLE;
            endcase
        end
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_ld) begin
            a_bonus_x <= ss_d[11:0];
            a_clear_demo <= ss_d[12:12];
            a_clear_game_tone <= ss_d[13:13];
            a_collision_x <= ss_d[25:14];
            a_demo_events <= ss_d[30:26];
            a_demo_shooting <= ss_d[31:31];
            a_demo_x <= ss_d[43:32];
            a_finished <= ss_d[44:44];
            a_game_events <= ss_d[49:45];
            a_game_shooting <= ss_d[50:50];
            a_game_x <= ss_d[62:51];
            a_paused <= ss_d[63:63];
            a_preview <= ss_d[64:64];
            a_racing_bonus <= ss_d[65:65];
            a_racing_collision <= ss_d[66:66];
            a_racing_start <= ss_d[67:67];
            a_stereo <= ss_d[68:68];
            bad_r <= ss_d[69:69];
            balls_idx <= ss_d[71:70];
            block_mode <= ss_d[73:72];
            block_save <= ss_d[74:74];
            build_slot <= ss_d[78:75];
            cmd <= cmd_t'(ss_d[83:79]);
            darken <= ss_d[84:84];
            demo_new <= ss_d[85:85];
            demo_running <= ss_d[86:86];
            demo_stepped <= ss_d[87:87];
            detail <= ss_d[88:88];
            down_arrow <= ss_d[89:89];
            from_preview <= ss_d[90:90];
            game_cmd <= cmd_t'(ss_d[95:91]);
            game_cmd2 <= cmd_t'(ss_d[100:96]);
            game_cmd_restart <= ss_d[101:101];
            game_stepped <= ss_d[102:102];
            gray <= ss_d[103:103];
            hidden <= ss_d[104:104];
            hl_valid <= ss_d[105:105];
            hl_x0 <= ss_d[114:106];
            hl_x1 <= ss_d[123:115];
            hl_y0 <= ss_d[131:124];
            hl_y1 <= ss_d[139:132];
            hs <= ss_d[140:140];
            ice <= ss_d[141:141];
            id <= ss_d[146:142];
            inactivity <= ss_d[156:147];
            k1 <= ss_d[172:157];
            k2 <= ss_d[188:173];
            loaded <= ss_d[189:189];
            menu_choice <= ss_d[193:190];
            more_r <= ss_d[194:194];
            nav_unused <= ss_d[204:195];
            opp_modes[0] <= ss_d[206:205];
            opp_modes[1] <= ss_d[208:207];
            opp_modes[2] <= ss_d[210:209];
            opp_modes[3] <= ss_d[212:211];
            opp_modes[4] <= ss_d[214:213];
            opp_modes[5] <= ss_d[216:215];
            opp_modes[6] <= ss_d[218:217];
            opp_modes[7] <= ss_d[220:219];
            opp_modes[8] <= ss_d[222:221];
            opp_modes[9] <= ss_d[224:223];
            opp_modes[10] <= ss_d[226:225];
            opp_modes[11] <= ss_d[228:227];
            opp_modes[12] <= ss_d[230:229];
            opp_modes[13] <= ss_d[232:231];
            orig <= ss_d[233:233];
            orig_changed <= ss_d[234:234];
            outline <= ss_d[235:235];
            pause_choice <= ss_d[237:236];
            paused <= ss_d[238:238];
            pressed <= ss_d[248:239];
            previous <= ss_d[258:249];
            race_mode <= ss_d[260:259];
            race_speed <= ss_d[262:261];
            rally_x_before <= ss_d[274:263];
            repeat_dir <= ss_d[276:275];
            repeat_frames <= ss_d[282:277];
            repeat_menu <= ss_d[285:283];
            result_choice <= ss_d[286:286];
            ret <= state_t'(ss_d[291:287]);
            rows <= ss_d[903:292];
            rrf <= ss_d[908:904];
            s_color <= ss_d[909:909];
            s_demo_sounds <= ss_d[910:910];
            s_fire <= ss_d[911:911];
            s_original <= ss_d[912:912];
            s_sensitivity <= ss_d[921:913];
            s_stereo <= ss_d[922:922];
            saved_bcd <= ss_d[934:923];
            saved_prev <= ss_d[950:935];
            seed_base <= ss_d[982:951];
            shoot_dir <= ss_d[984:983];
            shoot_size <= ss_d[986:985];
            shoot_speed <= ss_d[988:987];
            shoot_target <= ss_d[991:989];
            shots <= ss_d[999:992];
            sp0 <= ss_d[1000:1000];
            sp1 <= ss_d[1001:1001];
            state <= state_t'(ss_d[1006:1002]);
            suppress <= ss_d[1007:1007];
            up_arrow <= ss_d[1008:1008];
            wait_count <= ss_d[1010:1009];
            wall_r <= ss_d[1011:1011];
            win_score <= ss_d[1019:1012];
            zig_r <= ss_d[1020:1020];
        end
        // END save state
    end
    // BEGIN save state chain (tools/gen_savestate.py)
    assign ss_q[1020:0] = {zig_r, win_score, wall_r, wait_count, up_arrow, suppress, state, sp1, sp0, shots,
        shoot_target, shoot_speed, shoot_size, shoot_dir, seed_base, saved_prev, saved_bcd,
        s_stereo, s_sensitivity, s_original, s_fire, s_demo_sounds, s_color, rrf, rows, ret,
        result_choice, repeat_menu, repeat_frames, repeat_dir, rally_x_before, race_speed,
        race_mode, previous, pressed, paused, pause_choice, outline, orig_changed, orig,
        opp_modes[13], opp_modes[12], opp_modes[11], opp_modes[10], opp_modes[9], opp_modes[8],
        opp_modes[7], opp_modes[6], opp_modes[5], opp_modes[4], opp_modes[3], opp_modes[2],
        opp_modes[1], opp_modes[0], nav_unused, more_r, menu_choice, loaded, k2, k1, inactivity,
        id, ice, hs, hl_y1, hl_y0, hl_x1, hl_x0, hl_valid, hidden, gray, game_stepped,
        game_cmd_restart, game_cmd2, game_cmd, from_preview, down_arrow, detail, demo_stepped,
        demo_running, demo_new, darken, cmd, build_slot, block_save, block_mode, balls_idx, bad_r,
        a_stereo, a_racing_start, a_racing_collision, a_racing_bonus, a_preview, a_paused,
        a_game_x, a_game_shooting, a_game_events, a_finished, a_demo_x, a_demo_shooting,
        a_demo_events, a_collision_x, a_clear_game_tone, a_clear_demo, a_bonus_x};
    // END save state chain
endmodule
