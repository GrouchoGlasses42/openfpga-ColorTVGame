// Racing 112 game logic (simulator content ID 15): the two ctg::Racing objects
// of a libretro session (racing.h / racing.cpp) with their core.cpp / demo.cpp
// glue, sharing one register set:
//   - the game, core.cpp's `racing` (start_racing_match, the racing gameplay
//     branch, racing.reset() on pause / result Exit), and
//   - the preview, demo.cpp's `demo.racing` (Demo::step for id 15).
//
// Commands (one-cycle pulses while !busy, one at a time; several may follow
// each other in one frame, in core.cpp's order):
//   cmd_init        session start (power-on / game load), seeds game_seed and
//                   demo_seed:  static Racing racing, demo.racing (Racing() {
//                   reset(); } on mt19937(1) engines, default configuration);
//                   retro_init: racing.set_random_seed(game_seed);
//                   demo.racing.set_random_seed(demo_seed); retro_load_game:
//                   racing.reset(); select_game(15): racing.reset().
//                   The preview's constructor state becomes the displayed scene.
//   cmd_game_start  core.cpp start_racing_match(from_preview) with the option
//                   inputs: the seven setters on the game (each with its own
//                   reset / draws on the game's previous configuration),
//                   racing.reset(), reset_from_layout(centered layout),
//                   audio_engine.start_racing() (output start_racing).
//                   from_preview = 1: layout = demo.racing.state() (launch menu
//                   START, result Restart); 0: layout = racing.state() (pause
//                   Restart). The layout is the displayed scene, so from_preview
//                   = 1 requires the preview to be displayed (demo_live) and 0
//                   the game.
//   cmd_game_reset  racing.reset() on the game (pause / result Exit). Only its
//                   random draws are made; the displayed scene is unchanged and
//                   the game's outputs (finished, score digits, speed,
//                   engine_x) become those of the reset state.
//   cmd_game_step   one frame of core.cpp's racing gameplay branch:
//                   racing_starting ? racing.step_preview(in, in2) :
//                   racing.step(in, in2), then the bonus / collision sound
//                   calls and rumble conditions. The game must be displayed.
//   cmd_demo_step   Demo::step(15, ..., options) with options racing_mode =
//                   mode, racing_more_cars, racing_zigzag, racing_bad_road;
//                   demo_new = changed_game (demo.current_id() != 15). Without
//                   demo_new the preview must be displayed, i.e. no game start
//                   or game step since its last demo step (a game reset is
//                   fine: result Exit continues the result screen's preview).
// Option inputs are sampled at the command pulse: all of them by
// cmd_game_start, mode / more_cars / zigzag / bad_road by cmd_demo_step. mode 3
// acts as 0 (core.cpp never produces it).
//
// One register set: the two objects' states are never needed at the same time
// (verified in sim/racing_test.cpp). Each object keeps its own configuration
// (two_players_, narrow_, more_cars_, zigzag_, bad_road_, high_gear_speed_,
// state_.wall_crash) and its own random_ and road_random_ (four mt19937 states
// in one RAM). The register set holds the displayed object (output demo_live):
// game resets whose state the C++ discards before using it (start_racing_match's
// setters and first reset, racing.reset() on Exit, the preview's setters before
// reset_preview()) make their draws only; reset_from_layout(layout) runs in
// place on the registers holding the layout. The game's score digits,
// two_players, finished, speed and engine_x are latched after every game
// command, for the result screen (preview plus the game's score).
//
// Outputs:
//   - Game outputs (start_racing, collision(+x), bonus(+x), events, rumble0/1,
//     speed, engine_x, finished, score digits, score_two_players): written only
//     by game commands (cleared at their pulse, valid from busy low) and held
//     through demo commands; start_racing after cmd_game_start, the others
//     after cmd_game_step. finished = racing.state().finished (core.cpp result()).
//   - Scene (for racing_render): the displayed object's state; st_* are its
//     configuration flags. show_score = render the game's score (the game is
//     displayed, or the result screen: preview + render_racing_score(game)).
//     player_visible / player2_visible: 1 for the preview (render_racing(demo,
//     false)), else as render_racing(game, true, racing_player_visible).
//   - Audio coupling (racing_starting / racing_recovering /
//     racing_player_visible inputs) as before: ctg::Audio getters after the
//     previous frame's audio render, sampled at cmd_game_step;
//     racing_player_visible is also used combinationally for the 1P picture.
//   - Buttons: buttons0 = player 1 (left, right, L = gear low, R = gear high),
//     buttons1 = player 2 (left, right only); pressed0 = buttons newly pressed
//     this frame (core.cpp `pressed`): a gear acts when newly pressed and the
//     other gear is not held.
//
// Randomness: std::mt19937 states live in a 4 x 624-word RAM (generated lazily,
// one word per draw, equivalent to libstdc++'s block regeneration);
// std::uniform_int_distribution is libstdc++'s (GCC 11+) Lemire method; the
// road seed is road_random_()'s raw output. racing_dirt_at's renewal schedule
// is walked from its origin each time.
//
// Units, names and rules follow racing.h / racing.cpp; comments quote the C++.
module racing_logic (
    // BEGIN save state ports (tools/gen_savestate.py)
    input  logic           ss_ld,   // load the chain from ss_d this clock
    input  logic [1029:0]  ss_d,
    output logic [1029:0]  ss_q,
    // END save state ports
    input  logic               clk,
    input  logic               reset,              // synchronous: idle; issue cmd_init before anything else
    input  logic               cmd_init, cmd_game_start, cmd_game_reset, cmd_game_step, cmd_demo_step,
    input  logic               from_preview,       // with cmd_game_start
    input  logic               demo_new,           // with cmd_demo_step
    input  logic [31:0]        game_seed, demo_seed, // with cmd_init
    output logic               busy,

    // Held buttons and newly pressed buttons per frame, sampled at cmd_game_step:
    // bit 2 left, 3 right, 5 gear low (L), 6 gear high (R). Gears are player 1 only.
    input  logic [7:0]         buttons0, buttons1, pressed0,
    input  logic [8:0]         sensitivity,        // D-pad sensitivity (25..400), the game's steering

    // Options (core.cpp globals, simulator defaults in brackets).
    input  logic [1:0]         mode,               // racing_mode [0]: 0 1P spacious, 1 1P narrow, 2 two players
    input  logic [1:0]         speed_switch,       // racing_speed [2]: HIGH lever 0 low 136, 1 medium 166, 2 high 233 (3 acts as 2)
    input  logic               more_cars,          // racing_more_cars [0] MORE CARS
    input  logic               wall_crash,         // racing_wall_crash [0] WALL CRASH
    input  logic               zigzag,             // racing_zigzag [0] CAR PATH: 0 STRAIGHT, 1 ZIGZAG
    input  logic               bad_road,           // racing_bad_road [0] BAD ROAD

    // ctg::Audio state, from the audio module (see above).
    input  logic               racing_starting, racing_recovering, racing_player_visible,

    // Game outputs (see above).
    output logic               start_racing,       // audio_engine.start_racing() (after cmd_game_start)
    output logic               collision,          // audio_engine.collision(collision_x)
    output logic [8:0]         collision_x,
    output logic               bonus,              // audio_engine.bonus(bonus_x)
    output logic [8:0]         bonus_x,
    output logic [4:0]         events,             // RacingEvent bits returned by step (0 for step_preview)
    output logic               rumble0, rumble1,   // core.cpp pulse_rumble(0/1) conditions
    output logic [7:0]         speed,              // game RacingState::speed (audio engine pitch)
    output logic [8:0]         engine_x,           // core.cpp engine_x: 160 in 2P, else player centre
    output logic               finished,           // game RacingState::finished (core.cpp result())
    output logic [3:0]         score_tens, score_ones, score2_tens, score2_ones, // game score digits
    output logic               score_two_players,  // game RacingState::two_players (render_racing_score)

    // Scene for racing_render (the displayed object).
    output logic               demo_live,          // 1: the preview (demo.racing), 0: the game
    output logic               show_score,         // draw the game's score (render_racing_score)
    output logic               st_two_players, st_narrow, st_more_cars, st_wall_crash, st_zigzag, st_bad_road,
    output logic [8:0]         road_scroll,
    output logic               dirt_top, dirt_bottom, // racing_dirt_at for rows < dirt_split / >= dirt_split
    output logic [8:0]         dirt_split,
    output logic [8:0]         player_x, player2_x, // player y is always 194
    output logic               player_visible, player2_visible,
    output logic [8:0]         car0_x, car1_x, car2_x, car3_x,   // traffic[0], traffic[1], traffic2[0], traffic2[1]
    output logic signed [10:0] car0_y, car1_y, car2_y, car3_y,
    output logic [3:0]         collided,

    // Remaining state of the displayed object and private members, for verification.
    output logic [3:0]         car_zero,           // traffic entry is {} (0 x 0) instead of 24 x 30
    output logic [7:0]         live_speed, score, score2, collisions, collisions2,
    output logic               section_collided, section_collided2, live_finished,
    output logic [15:0]        frame,              // saturates at 0xffff
    output logic [7:0]         selected_speed,
    output logic [9:0]         movement_remainder,
    output logic [11:0]        frames_remaining,
    output logic signed [23:0] road_position,
    output logic [31:0]        road_seed,
    output logic [13:0]        path_position, extra_path_position,
    output logic               path_direction, extra_path_direction, // 1 = -1
    output logic [16:0]        blink_samples, blink_samples2,
    output logic [3:0]         wiggle_offset, wiggle_offset2,      // magnitude of the (negative) offset
    output logic [4:0]         wiggle_frame, wiggle_frame2,
    output logic [5:0]         game_cfg, demo_cfg, // {wall_crash, bad_road_, zigzag_, more_cars_, narrow_, two_players_}
    output logic [7:0]         high_gear_speed,    // the game's high_gear_speed_ (the preview's is always 233)
    output logic [9:0]         mt_game, mt_game_road, mt_demo, mt_demo_road, // next mt19937 word (libstdc++ _M_p % 624)
    // save states (savestate_ctrl.sv): direct access to the mt19937 RAM while idle
    input  logic               ss_mem_sel,
    input  logic [11:0]        ss_mem_addr,
    input  logic               ss_mem_we,
    input  logic [31:0]        ss_mem_wdata,
    output logic [31:0]        ss_mem_q          // registered read, 1 clock
);
    // ---- racing.h constants
    // Road x 54..265 (racing_x(col) = 54 + 4 * col), divider racing_x(26) = 158..161.
    localparam int Period = 270, DashLength = 240;
    localparam int Duration = 3840, GraceEnd = 3780;         // duration_frames, duration - 60
    localparam int StartSpeed = 30, LowSpeed = 136, MediumSpeed = 166, MaxSpeed = 233;
    localparam int BlinkTotal = 77760, BlinkFrame = 800, BlinkSegment = 12960;
    localparam logic [31:0] HashMul1 = 32'h7feb352d, HashMul2 = 32'h846ca68b;

    typedef enum logic [5:0] {
        Idle, Macro, SeedRun, ResetLatch,
        RsStart, RsGotSeed, RsOpp, RsGotX0, RsGotX1, RsPath0, RsGotP0, RsGotP1, RsWrite,
        NrStart, NrArrange, NrGotX1, NrPaths, NrGotP0, NrGotP1, BdStart, BdGot,
        StSteer, StMove, StDiv, StRoad, StWiggle, StWall,
        StTraffic, StRespawn, StRespawnPath, StRespawnX, StRespawnSet, StScore,
        PvSteer, PvWiggle, PvTraffic, PvRespawnPath, PvRespawnX, PvRespawnSet, PvMirror, PvDone,
        PathStart, PathIter, PathDecide, PathNext, Apply,
        DirtDiv, DirtFloor, DirtQuery, DirtHash1, DirtHash2, DirtRun,
        Finish, Digits,
        Draw0, Draw1, Draw2, Draw3, Draw4
    } stage_t;
    stage_t stage, draw_ret, path_ret, apply_ret, dirt_ret;
    assign busy = stage != Idle;

    typedef enum logic [2:0] { CInit, CStart, CReset, CStep, CDemo } cmd_t;
    cmd_t cmd;
    logic [3:0] ms;                     // step of the command's macro program

    // reset() variants: what the reset writes into the registers.
    typedef enum logic [2:0] {
        WmNone,     // draws only (state discarded by the C++ before use)
        WmFull,     // reset()
        WmPaths,    // start_racing_match(false): only the paths, for the centered layout
        WmEntry1,   // Demo more_cars change: the layout takes traffic[1] / traffic2[1] from set_more_cars' reset
        WmMerge     // reset_from_layout(layout held in the registers)
    } wm_t;
    wm_t rs_wm;

    // ---- options, latched at the command pulse
    logic [1:0] o_mode, o_speed;
    logic       o_more, o_wall, o_zig, o_bad, o_fp, o_new;
    logic [31:0] s_game, s_demo;
    logic       v2p, vnar;
    assign v2p = o_mode == 2'd2;
    assign vnar = o_mode == 2'd1;

    // ---- configuration of both objects; obj selects the one being operated on
    logic obj;                          // 0 game, 1 preview
    logic g_2p, g_narrow, g_more, g_zig, g_bad, g_wall;
    logic d_2p, d_narrow, d_more, d_zig, d_bad;
    logic [7:0] g_high;
    logic cfg_2p, cfg_narrow, cfg_more, cfg_zig, cfg_bad, cfg_wall, narrow_eff;
    logic [7:0] cfg_high;
    assign cfg_2p = obj ? d_2p : g_2p;
    assign cfg_narrow = obj ? d_narrow : g_narrow;
    assign cfg_more = obj ? d_more : g_more;
    assign cfg_zig = obj ? d_zig : g_zig;
    assign cfg_bad = obj ? d_bad : g_bad;
    assign cfg_wall = !obj && g_wall;
    assign cfg_high = obj ? 8'(MaxSpeed) : g_high;
    assign narrow_eff = cfg_narrow && !cfg_2p;   // state_.narrow
    assign game_cfg = {g_wall, g_bad, g_zig, g_more, g_narrow, g_2p};
    assign demo_cfg = {1'b0, d_bad, d_zig, d_more, d_narrow, d_2p};
    assign high_gear_speed = g_high;

    // the displayed object's flags (state_.two_players etc. equal the configuration)
    assign st_two_players = demo_live ? d_2p : g_2p;
    assign st_narrow = demo_live ? d_narrow && !d_2p : g_narrow && !g_2p;
    assign st_more_cars = demo_live ? d_more : g_more;
    assign st_zigzag = demo_live ? d_zig : g_zig;
    assign st_bad_road = demo_live ? d_bad : g_bad;
    assign st_wall_crash = !demo_live && g_wall;

    // opponent_x(): paired = two_players_ || (more_cars_ && !narrow_)
    logic       opp_half;               // paired || narrow_: [road.x, divider - width]
    logic [8:0] opp_left;
    logic [7:0] opp_range, path_range;  // number of values
    logic [7:0] path_limit;             // randomize_path limit in pixels
    logic       path_paired;            // narrow_ || two_players_ || more_cars_
    logic       two_paths;              // more_cars_ && (narrow_ || two_players_)
    logic       spacious_pair;          // more_cars_ && !two_players_ && !narrow_
    logic [13:0] path_lim60;            // the limit in path units (x 60)
    assign opp_half = cfg_2p || cfg_more || cfg_narrow;
    assign opp_left = opp_half ? 9'd54 : 9'd58;
    assign opp_range = opp_half ? 8'd85 : 8'd181;       // 54..138 or 58..238
    assign path_paired = cfg_narrow || cfg_2p || cfg_more;
    assign path_limit = path_paired ? 8'd80 : 8'd188;
    assign path_range = path_limit + 8'd1;
    assign path_lim60 = path_paired ? 14'd4800 : 14'd11280;
    assign two_paths = cfg_more && (cfg_narrow || cfg_2p);
    assign spacious_pair = cfg_more && !cfg_2p && !cfg_narrow;

    // ---- state (the displayed object)
    logic [8:0]         car_x [0:3];
    logic signed [10:0] car_y [0:3];
    assign car0_x = car_x[0]; assign car1_x = car_x[1]; assign car2_x = car_x[2]; assign car3_x = car_x[3];
    assign car0_y = car_y[0]; assign car1_y = car_y[1]; assign car2_y = car_y[2]; assign car3_y = car_y[3];
    logic [7:0] st_speed;
    logic       st_finished;
    assign live_speed = st_speed;
    assign live_finished = st_finished;

    // step inputs, latched at the step pulse
    logic in_l0, in_r0, in_l1, in_r1, in_high, in_low, in_recovering;
    // per-step scratch
    logic       grace, prev_off1, prev_off2, section_complete, crashed1, crashed2, scored1, scored2;
    logic [12:0] move_sum;
    logic [2:0]  distance;
    logic [1:0]  car_k;
    logic        blink_vis1, blink_vis2;
    // command scratch
    logic        l_zig, l_bad, mg_centered, nr_full, bd_full, mode_chg, more_chg;
    logic [7:0]  rs_x0, rs_x1, rs_p0, rs_p1;

    // ---- mt19937 states: 4 banks of 624 words (0 game random_, 1 game
    // road_random_, 2 preview random_, 3 preview road_random_), single port,
    // registered read.
    logic [31:0] mt_ram [0:2495];
    logic [11:0] ram_addr;
    logic        ram_we;
    logic [31:0] ram_wdata, ram_q;
    logic [11:0] mem_addr;
    assign mem_addr = ss_mem_sel ? ss_mem_addr : ram_addr;
    always_ff @(posedge clk) begin
        if (ss_mem_sel ? ss_mem_we : ram_we) mt_ram[mem_addr] <= ss_mem_sel ? ss_mem_wdata : ram_wdata;
        ram_q <= mt_ram[mem_addr];
    end
    assign ss_mem_q = ram_q;

    logic [9:0]  mt_idx [0:3];
    assign mt_game = mt_idx[0]; assign mt_game_road = mt_idx[1];
    assign mt_demo = mt_idx[2]; assign mt_demo_road = mt_idx[3];
    logic [1:0]  seed_bank, draw_bank, ram_bank;
    logic [9:0]  seed_i;
    logic [31:0] mt_val, draw_raw;
    logic        w0_top;               // bit 31 of word i
    logic [30:0] w1_low;               // bits 30..0 of word i + 1
    logic [7:0]  draw_range, draw_value;
    logic        draw_raw_mode;        // road_random_(): the raw word, no distribution
    logic [9:0]  mt_cur, mt_next, mt_far; // index, index + 1, index + 397 (mod 624)
    assign mt_cur = mt_idx[draw_bank];
    assign mt_next = mt_cur == 10'd623 ? 10'd0 : mt_cur + 10'd1;
    assign mt_far = mt_cur >= 10'd227 ? mt_cur - 10'd227 : mt_cur + 10'd397;

    function automatic logic [31:0] temper(input logic [31:0] value);
        logic [31:0] t;
        t = value ^ (value >> 11);
        t = t ^ ((t << 7) & 32'h9d2c5680);
        t = t ^ ((t << 15) & 32'hefc60000);
        return t ^ (t >> 18);
    endfunction

    // Lemire threshold -range % range = 2^32 % range, for the ranges used.
    function automatic logic [31:0] reject_below(input logic [7:0] range);
        case (range)
            8'd85:   return 32'd1;
            8'd181:  return 32'd15;
            8'd81:   return 32'd49;
            8'd189:  return 32'd130;
            default: return 32'd0;     // 2
        endcase
    endfunction

    // ---- shared 32x32 multiplier
    logic [31:0] mul_a, mul_b;
    logic [63:0] mul_p;
    logic [31:0] hash_index, hash_mid, hash_pre;
    logic [8:0]  hash_val;              // the bits of the hash the schedule uses
    always_comb begin
        hash_pre = hash_index ^ road_seed;
        hash_pre = hash_pre ^ (hash_pre >> 16);
        case (stage)
            SeedRun:   begin mul_a = mt_val ^ (mt_val >> 30); mul_b = 32'd1812433253; end
            DirtHash1: begin mul_a = hash_pre; mul_b = HashMul1; end
            DirtHash2: begin mul_a = hash_mid ^ (hash_mid >> 15); mul_b = HashMul2; end
            Draw4:     begin mul_a = draw_raw; mul_b = {24'd0, draw_range}; end
            default:   begin mul_a = '0; mul_b = '0; end
        endcase
        mul_p = mul_a * mul_b;
    end

    // The twisted word: y = upper bit of word i, lower 31 bits of word i + 1.
    logic [31:0] twist_y;
    logic [9:0]  ram_local;
    assign twist_y = {w0_top, w1_low};
    always_comb begin
        ram_we = 1'b0;
        ram_wdata = mt_val;
        ram_local = mt_cur;
        ram_bank = draw_bank;
        case (stage)
            SeedRun: begin ram_local = seed_i; ram_bank = seed_bank; ram_we = 1'b1; end
            Draw1: ram_local = mt_next;
            Draw2: ram_local = mt_far;
            Draw3: begin
                ram_wdata = ram_q ^ (twist_y >> 1) ^ (twist_y[0] ? 32'h9908b0df : 32'd0);
                ram_we = 1'b1;
            end
            default: ;
        endcase
        case (ram_bank)
            2'd0:    ram_addr = 12'(ram_local);
            2'd1:    ram_addr = 12'(ram_local) + 12'd624;
            2'd2:    ram_addr = 12'(ram_local) + 12'd1248;
            default: ram_addr = 12'(ram_local) + 12'd1872;
        endcase
    end

    // ---- dirt schedule walk
    logic signed [24:0] dirt_v;          // y - road_position - 225 at y = 0
    logic signed [24:0] dirt_q;
    logic signed [15:0] dirt_s0, query_s, run_start, run_end;
    logic               query_sel, query_fwd;
    logic [15:0]        run_k;
    logic               dirt_at_player;  // racing_dirt_at(state, player.y + player.height / 2)
    assign dirt_v = -(25'(road_position)) - 25'sd225;
    assign dirt_at_player = 9'd209 < dirt_split ? dirt_top : dirt_bottom;

    // ---- helpers
    // wall_overlap(state, player, second): +1 left wall, -1 right wall
    function automatic logic [1:0] wall_dir(input logic [8:0] x, input logic second);
        logic [8:0] left, right;
        left = second ? 9'd162 : 9'd58;   // racing_x(26) + cell : road.x + border
        right = (second || (!cfg_2p && !cfg_narrow)) ? 9'd262 : 9'd158;
        if (x < left) return 2'b01;
        if (x + 9'd24 > right) return 2'b11;
        return 2'b00;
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
    function automatic logic signed [1:0] lr_dir(input logic left_btn, input logic right_btn);   // right - left
        return right_btn && !left_btn ? 2'sd1 : left_btn && !right_btn ? -2'sd1 : 2'sd0;
    endfunction
    logic signed [7:0] digital_rem1, digital_rem2;   // the game's digital_remainder_, digital_remainder2_
    logic [8:0]        prev_x1, prev_x2;             // previous_x, previous_x2 of Racing::step

    // steer(): move by the digital_motion movement; clamp to the lane.
    function automatic logic [8:0] steer(input logic [8:0] x, input logic signed [7:0] move, input logic second);
        logic signed [10:0] next, low, high;
        low = second ? 11'sd158 : 11'sd54;
        high = cfg_2p ? (second ? 11'sd242 : 11'sd138) : (cfg_narrow ? 11'sd138 : 11'sd242);
        next = $signed({2'b0, x}) + 11'(move);
        if (next < low) next = low;
        if (next > high) next = high;
        return 9'(next);
    endfunction

    // std::clamp(x, lo, hi)
    function automatic logic [8:0] clamp9(input logic [8:0] x, input logic [8:0] lo, input logic [8:0] hi);
        return x < lo ? lo : x > hi ? hi : x;
    endfunction

    // clamp of a traffic x to the left half: [road.x, racing_x(26) + cell - width]
    function automatic logic [8:0] clamp_half(input logic [8:0] x, input logic zero);
        return clamp9(x, 9'd54, zero ? 9'd162 : 9'd138);
    endfunction

    // overlaps(player, car) with the player at y = 194, 24 x 30; the car 24 x 30
    // or, for a {} entry taken from a layout, 0 x 0.
    // The player is pw wide (24, or swept wider).
    function automatic logic overlaps(input logic [8:0] px, input logic [9:0] pw, input logic [8:0] cx,
                                      input logic signed [10:0] cy, input logic zero);
        if (zero)
            return {1'b0, px} + 10'd8 < {1'b0, cx} && {1'b0, cx} + 10'd8 < {1'b0, px} + pw &&
                   cy > 11'sd194 && cy < 11'sd224;
        return {1'b0, px} + 10'd4 < {1'b0, cx} + 10'd20 && {1'b0, cx} + 10'd8 < {1'b0, px} + pw &&
               cy > 11'sd164 && cy < 11'sd224;   // 194 < cy + 30 && cy < 194 + 30
    endfunction

    // randomize_path: position * frames_per_second
    function automatic logic [13:0] path_units(input logic [7:0] value);
        return {value, 6'd0} - {4'd0, value, 2'd0};
    endfunction

    function automatic logic [3:0] tens(input logic [7:0] value);
        logic [7:0] t;
        t = value / 8'd10;
        return 4'(t % 8'd10);
    endfunction

    function automatic logic blink_visible(input logic [16:0] remaining);
        logic [16:0] segment;
        segment = (17'(BlinkTotal) - remaining) / 17'(BlinkSegment);
        return remaining == 0 || !segment[0];
    endfunction

    // render_racing(): the preview is drawn with show_score = false (players
    // always drawn); the game's 2P cars blink from blink_samples; 1P uses the
    // audio's racing_player_visible() as core.cpp reads it for the picture,
    // after this step's collision() / start_racing() calls (both make it true).
    assign player_visible = demo_live || (g_2p ? blink_vis1 : (start_racing || collision || racing_player_visible));
    assign player2_visible = demo_live || blink_vis2;
    assign show_score = !demo_live || finished;

    // path working registers
    logic        path_idx;
    logic [13:0] pw_pos;
    logic        pw_dir;                // 1 = -1
    logic [7:0]  pw_rem;

    always_ff @(posedge clk) begin
        if (reset) begin
            stage <= Idle;
            start_racing <= 1'b0;
            collision <= 1'b0;
            bonus <= 1'b0;
            digital_rem1 <= '0; digital_rem2 <= '0;
            prev_x1 <= '0; prev_x2 <= '0;
            events <= '0;
            rumble0 <= 1'b0;
            rumble1 <= 1'b0;
            finished <= 1'b0;
            demo_live <= 1'b1;
        end else begin
            case (stage)
                // ================================================= Idle: accept a command
                Idle: if (cmd_init || cmd_game_start || cmd_game_reset || cmd_game_step || cmd_demo_step) begin
                    o_mode <= mode == 2'd3 ? 2'd0 : mode;
                    o_speed <= speed_switch;
                    o_more <= more_cars;
                    o_wall <= wall_crash;
                    o_zig <= zigzag;
                    o_bad <= bad_road;
                    o_fp <= from_preview;
                    o_new <= demo_new;
                    ms <= '0;
                    stage <= Macro;
                    if (cmd_init || !cmd_demo_step) begin   // game commands (and init) clear the game outputs
                        events <= '0;
                        rumble0 <= 1'b0;
                        rumble1 <= 1'b0;
                        start_racing <= 1'b0;
                        collision <= 1'b0;
                        bonus <= 1'b0;
                        crashed1 <= 1'b0; crashed2 <= 1'b0; scored1 <= 1'b0; scored2 <= 1'b0;
                    end
                    if (cmd_init) begin
                        cmd <= CInit;
                        s_game <= game_seed;
                        s_demo <= demo_seed;
                        // Racing's default configuration (both objects)
                        g_2p <= 1'b0; g_narrow <= 1'b0; g_more <= 1'b0; g_zig <= 1'b0; g_bad <= 1'b0; g_wall <= 1'b0;
                        g_high <= 8'(MaxSpeed);
                        d_2p <= 1'b0; d_narrow <= 1'b0; d_more <= 1'b0; d_zig <= 1'b0; d_bad <= 1'b0;
                        demo_live <= 1'b1;
                    end else if (cmd_game_start) begin
                        cmd <= CStart;
                        obj <= 1'b0;
                    end else if (cmd_game_reset) begin
                        cmd <= CReset;
                        obj <= 1'b0;
                    end else if (cmd_game_step) begin
                        logic both;
                        cmd <= CStep;
                        obj <= 1'b0;
                        both = buttons0[6] && buttons0[5];
                        in_l0 <= buttons0[2];
                        in_r0 <= buttons0[3];
                        in_l1 <= buttons1[2];
                        in_r1 <= buttons1[3];
                        // core.cpp: newly pressed R2 / L2, both held cancels
                        in_high <= !both && buttons0[6] && pressed0[6];
                        in_low <= !both && buttons0[5] && pressed0[5];
                        in_recovering <= racing_recovering;
                        if (racing_starting) stage <= PvSteer;
                        else if (st_finished) stage <= Finish;   // if (state_.finished) return racing_none;
                        else stage <= StSteer;
                    end else begin
                        cmd <= CDemo;
                        obj <= 1'b1;
                        demo_live <= 1'b1;
                    end
                end

                // ================================================= command programs
                Macro: begin
                    ms <= ms + 4'd1;
                    case (cmd)
                        // static construction, retro_init, retro_load_game, select_game(15)
                        CInit: case (ms)
                            4'd0: begin   // demo.racing{}: mt19937 random_{1}
                                obj <= 1'b1;
                                seed_bank <= 2'd2; mt_val <= 32'd1; seed_i <= '0;
                                stage <= SeedRun;
                            end
                            4'd1: begin rs_wm <= WmFull; stage <= RsStart; end   // Racing() { reset(); }
                            4'd2: begin seed_bank <= 2'd2; mt_val <= s_demo; seed_i <= '0; stage <= SeedRun; end
                            4'd3: begin seed_bank <= 2'd3; mt_val <= s_demo; seed_i <= '0; stage <= SeedRun; end
                            4'd4: begin seed_bank <= 2'd0; mt_val <= s_game; seed_i <= '0; stage <= SeedRun; end
                            4'd5: begin seed_bank <= 2'd1; mt_val <= s_game; seed_i <= '0; stage <= SeedRun; end
                            4'd6: begin obj <= 1'b0; rs_wm <= WmNone; stage <= RsStart; end   // retro_load_game
                            4'd7: begin rs_wm <= WmNone; stage <= RsStart; end                // select_game(15)
                            default: begin obj <= 1'b1; dirt_ret <= ResetLatch; stage <= DirtDiv; end
                        endcase

                        // start_racing_match(from_preview)
                        CStart: case (ms)
                            4'd0: begin
                                // the layout's flags (the displayed object's)
                                l_zig <= o_fp ? d_zig : g_zig;
                                l_bad <= o_fp ? d_bad : g_bad;
                                if (g_2p != v2p) begin   // set_two_players
                                    g_2p <= v2p; rs_wm <= WmNone; stage <= RsStart;
                                end
                            end
                            4'd1: begin nr_full <= 1'b0; stage <= NrStart; end   // set_narrow
                            4'd2: begin
                                g_high <= o_speed == 2'd0 ? 8'(LowSpeed) : o_speed == 2'd1 ? 8'(MediumSpeed) : 8'(MaxSpeed);
                                g_wall <= o_wall;
                                if (g_more != o_more) begin   // set_more_cars
                                    g_more <= o_more; rs_wm <= WmNone; stage <= RsStart;
                                end
                            end
                            4'd3: if (g_zig != o_zig) begin   // set_zigzag
                                g_zig <= o_zig; rs_wm <= WmNone; stage <= RsStart;
                            end
                            4'd4: begin bd_full <= 1'b0; stage <= BdStart; end   // set_bad_road
                            4'd5: begin   // racing.reset(): the centered layout's paths if !from_preview
                                rs_wm <= (!o_fp && g_zig && l_zig) ? WmPaths : WmNone;
                                stage <= RsStart;
                            end
                            4'd6: begin rs_wm <= WmMerge; mg_centered <= 1'b1; stage <= RsStart; end
                            default: begin demo_live <= 1'b0; dirt_ret <= Digits; stage <= DirtDiv; end
                        endcase

                        // racing.reset()
                        CReset: case (ms)
                            4'd0: begin rs_wm <= WmNone; stage <= RsStart; end
                            default: stage <= ResetLatch;
                        endcase

                        // Demo::step(15)
                        CDemo: if (o_new) case (ms)
                            // changed_game: setters, then reset_preview()
                            4'd0: if (d_2p != v2p) begin d_2p <= v2p; rs_wm <= WmNone; stage <= RsStart; end
                            4'd1: begin nr_full <= 1'b0; stage <= NrStart; end
                            4'd2: if (d_more != o_more) begin d_more <= o_more; rs_wm <= WmNone; stage <= RsStart; end
                            4'd3: if (d_zig != o_zig) begin d_zig <= o_zig; rs_wm <= WmNone; stage <= RsStart; end
                            4'd4: begin bd_full <= 1'b0; stage <= BdStart; end
                            4'd5: begin rs_wm <= WmFull; stage <= RsStart; end
                            default: begin
                                in_l0 <= 1'b0; in_r0 <= 1'b0; in_l1 <= 1'b0; in_r1 <= 1'b0;
                                stage <= PvSteer;
                            end
                        endcase else case (ms)
                            // option changes against options_ (= the preview's configuration)
                            4'd0: begin bd_full <= 1'b1; stage <= BdStart; end
                            4'd1: if (d_zig != o_zig) begin d_zig <= o_zig; rs_wm <= WmFull; stage <= RsStart; end
                            4'd2: begin
                                mode_chg <= d_2p != v2p || d_narrow != vnar;
                                if (d_2p != v2p) begin d_2p <= v2p; rs_wm <= WmFull; stage <= RsStart; end
                            end
                            4'd3: if (mode_chg) begin nr_full <= 1'b1; stage <= NrStart; end
                            4'd4: begin
                                more_chg <= d_more != o_more;
                                if (d_more != o_more) begin
                                    // layout = unwiggled_state(); set_more_cars(more)
                                    player_x <= player_x + 9'(wiggle_offset);
                                    player2_x <= player2_x + 9'(wiggle_offset2);
                                    wiggle_offset <= '0;
                                    wiggle_offset2 <= '0;
                                    d_more <= o_more;
                                    rs_wm <= o_more ? WmEntry1 : WmNone;
                                    stage <= RsStart;
                                end
                            end
                            4'd5: if (more_chg) begin   // reset_from_layout(layout)
                                l_zig <= d_zig; l_bad <= d_bad; mg_centered <= 1'b0;
                                rs_wm <= WmMerge; stage <= RsStart;
                            end
                            default: begin
                                in_l0 <= 1'b0; in_r0 <= 1'b0; in_l1 <= 1'b0; in_r1 <= 1'b0;
                                stage <= PvSteer;
                            end
                        endcase

                        default: stage <= Idle;
                    endcase
                end

                // std::mt19937::seed(mt_val) into seed_bank
                SeedRun: begin
                    mt_val <= mul_p[31:0] + 32'(seed_i) + 32'd1;
                    seed_i <= seed_i + 10'd1;
                    if (seed_i == 10'd623) begin
                        mt_idx[seed_bank] <= '0;
                        stage <= Macro;
                    end
                end

                // the game's outputs for its reset state (racing.reset(), whose state is not kept)
                ResetLatch: begin
                    finished <= 1'b0;
                    speed <= 8'(StartSpeed);
                    engine_x <= (g_narrow && !g_2p) ? 9'd108 : 9'd160;
                    score_tens <= '0; score_ones <= '0; score2_tens <= '0; score2_ones <= '0;
                    score_two_players <= g_2p;
                    stage <= Idle;
                end

                // ================================================= Racing::reset()
                // Draws: road_random_() if bad_road_, opponent_x() for traffic[0],
                // arrange_extra_traffic's opponent_x(), randomize_paths().
                RsStart: begin
                    if (cfg_bad) begin
                        draw_bank <= {obj, 1'b1}; draw_raw_mode <= 1'b1;
                        draw_ret <= RsGotSeed; stage <= Draw0;
                    end else stage <= RsOpp;
                end
                RsGotSeed: begin
                    if (rs_wm == WmFull || (rs_wm == WmMerge && !l_bad)) road_seed <= draw_raw;
                    stage <= RsOpp;
                end
                RsOpp: begin
                    draw_bank <= {obj, 1'b0}; draw_raw_mode <= 1'b0; draw_range <= opp_range;
                    draw_ret <= RsGotX0; stage <= Draw0;
                end
                RsGotX0: begin
                    rs_x0 <= draw_value;
                    if (cfg_more && (cfg_2p || cfg_narrow)) begin
                        draw_range <= opp_range; draw_ret <= RsGotX1; stage <= Draw0;
                    end else stage <= RsPath0;
                end
                RsGotX1: begin rs_x1 <= draw_value; stage <= RsPath0; end
                RsPath0: begin
                    if (cfg_zig) begin
                        draw_range <= path_range; draw_ret <= RsGotP0; stage <= Draw0;
                    end else stage <= RsWrite;
                end
                RsGotP0: begin
                    rs_p0 <= draw_value;
                    if (two_paths) begin
                        draw_range <= path_range; draw_ret <= RsGotP1; stage <= Draw0;
                    end else stage <= RsWrite;
                end
                RsGotP1: begin rs_p1 <= draw_value; stage <= RsWrite; end

                RsWrite: begin
                    logic [8:0] x0, x1, t0x, t1x;
                    x0 = opp_left + 9'(rs_x0);
                    if (spacious_pair && x0 > 9'd138) x0 = 9'd138;   // arrange_extra_traffic clamp
                    x1 = opp_left + 9'(rs_x1);
                    t0x = clamp_half(car_x[0], car_zero[0]);
                    t1x = clamp_half(car_x[1], car_zero[1]);
                    stage <= Macro;
                    case (rs_wm)
                        WmPaths: begin
                            path_position <= path_units(rs_p0);
                            path_direction <= rs_p0 == path_limit;
                            extra_path_position <= two_paths ? path_units(rs_p1) : 14'd0;
                            extra_path_direction <= two_paths && rs_p1 == path_limit;
                        end
                        WmEntry1: begin
                            // layout.traffic[1] = state().traffic[1] (the reset's), y moved
                            // half a period above traffic[0] unless spacious;
                            // layout.traffic2[1] = state().traffic2[1] (only its size is used).
                            car_x[1] <= (cfg_2p || cfg_narrow) ? x1 : x0 + 9'd104;
                            car_y[1] <= (cfg_2p || cfg_narrow) ? car_y[0] - 11'sd135 : 11'sd50;
                            car_zero[1] <= 1'b0;
                            car_zero[3] <= !cfg_2p;
                        end
                        WmFull, WmMerge: begin
                            collided <= '0;
                            frame <= '0;
                            st_speed <= 8'(StartSpeed);
                            selected_speed <= cfg_2p ? cfg_high : 8'(LowSpeed);
                            movement_remainder <= '0;
                            frames_remaining <= 12'(Duration);
                            score <= '0; score2 <= '0;
                            collisions <= '0; collisions2 <= '0;
                            section_collided <= 1'b0; section_collided2 <= 1'b0;
                            st_finished <= 1'b0;
                            blink_samples <= '0; blink_samples2 <= '0;
                            wiggle_offset <= '0; wiggle_offset2 <= '0;
                            wiggle_frame <= '0; wiggle_frame2 <= '0;
                            if (!obj) begin digital_rem1 <= '0; digital_rem2 <= '0; end
                            if (!cfg_bad) road_seed <= '0;
                            // paths: the reset's, or reset_from_layout's clamped layout paths
                            if (!cfg_zig) begin
                                path_position <= '0; path_direction <= 1'b0;
                                extra_path_position <= '0; extra_path_direction <= 1'b0;
                            end else if (rs_wm == WmMerge && l_zig) begin
                                logic [13:0] p, e;
                                p = path_position > path_lim60 ? path_lim60 : path_position;
                                e = extra_path_position > path_lim60 ? path_lim60 : extra_path_position;
                                path_position <= p;
                                extra_path_position <= e;
                                if (p == path_lim60) path_direction <= 1'b1;
                                if (e == path_lim60) extra_path_direction <= 1'b1;
                            end else begin
                                path_position <= path_units(rs_p0);
                                path_direction <= rs_p0 == path_limit;
                                extra_path_position <= two_paths ? path_units(rs_p1) : 14'd0;
                                extra_path_direction <= two_paths && rs_p1 == path_limit;
                            end
                            if (cfg_zig) begin
                                apply_ret <= Macro;
                                stage <= Apply;
                            end
                            if (rs_wm == WmFull) begin
                                road_scroll <= '0;
                                road_position <= '0;
                                player_x <= (cfg_2p || cfg_narrow) ? 9'd96 : 9'd148;
                                player2_x <= cfg_2p ? 9'd200 : 9'd148;
                                car_x[0] <= x0; car_y[0] <= 11'sd50; car_zero[0] <= 1'b0;
                                if (spacious_pair) begin
                                    car_x[1] <= x0 + 9'd104; car_y[1] <= 11'sd50; car_zero[1] <= 1'b0;
                                end else if (cfg_more) begin
                                    car_x[1] <= x1; car_y[1] <= -11'sd85; car_zero[1] <= 1'b0;
                                end else begin               // {} (clamped to road.x if narrow)
                                    car_x[1] <= narrow_eff ? 9'd54 : 9'd0; car_y[1] <= 11'sd0; car_zero[1] <= 1'b1;
                                end
                                if (cfg_2p) begin
                                    car_x[2] <= x0 + 9'd104; car_y[2] <= 11'sd50; car_zero[2] <= 1'b0;
                                    car_x[3] <= cfg_more ? x1 + 9'd104 : 9'd0;
                                    car_y[3] <= cfg_more ? -11'sd85 : 11'sd0;
                                    car_zero[3] <= !cfg_more;
                                end else begin
                                    car_x[2] <= 9'd0; car_y[2] <= 11'sd0; car_zero[2] <= 1'b1;
                                    car_x[3] <= 9'd0; car_y[3] <= 11'sd0; car_zero[3] <= 1'b1;
                                end
                            end else begin
                                // reset_from_layout: road_scroll, traffic rects and the
                                // players come from the layout (in the registers).
                                if (!cfg_bad) road_position <= '0;
                                else if (!l_bad) road_position <= 24'(road_scroll);
                                if (mg_centered) begin   // start_racing_match: the reset's players
                                    player_x <= (cfg_2p || cfg_narrow) ? 9'd96 : 9'd148;
                                    player2_x <= cfg_2p ? 9'd200 : 9'd148;
                                end else begin
                                    if (cfg_2p || cfg_narrow) player_x <= clamp9(player_x, 9'd54, 9'd138);
                                    player2_x <= cfg_2p ? clamp9(player2_x, 9'd158, 9'd242) : 9'd148;
                                end
                                if (cfg_2p) begin
                                    car_x[0] <= t0x; car_x[1] <= t1x;
                                    car_x[2] <= t0x + 9'd104; car_y[2] <= car_y[0];
                                    car_x[3] <= t1x + 9'd104; car_y[3] <= car_y[1];
                                end else begin
                                    if (cfg_narrow) begin
                                        car_x[0] <= t0x; car_x[1] <= t1x;
                                    end else if (cfg_more) begin
                                        car_x[0] <= t0x; car_x[1] <= t0x + 9'd104; car_y[1] <= car_y[0];
                                    end
                                    car_x[2] <= 9'd0; car_y[2] <= 11'sd0; car_zero[2] <= 1'b1;
                                    car_x[3] <= 9'd0; car_y[3] <= 11'sd0; car_zero[3] <= 1'b1;
                                end
                            end
                        end
                        default: ;
                    endcase
                end

                // ================================================= Racing::set_narrow(mode == 1)
                // (after set_two_players); nr_full: apply its state changes, else draws only.
                NrStart: begin
                    logic changed;
                    changed = cfg_narrow != vnar;
                    if (obj) d_narrow <= vnar; else g_narrow <= vnar;
                    if (cfg_2p) stage <= Macro;
                    else begin
                        if (!obj) digital_rem1 <= '0;   // steering_remainder_ = digital_remainder_ = 0
                        if (nr_full) begin
                            if (vnar) begin   // clamp_narrow_layout
                                car_x[0] <= clamp_half(car_x[0], car_zero[0]);
                                car_x[1] <= clamp_half(car_x[1], car_zero[1]);
                            end
                            if (changed) begin   // remove_wiggle(); player.x = player_center()
                                player_x <= vnar ? 9'd96 : 9'd148;
                                player2_x <= player2_x + 9'(wiggle_offset2);
                                wiggle_offset <= '0;
                                wiggle_offset2 <= '0;
                            end else if (vnar) player_x <= clamp9(player_x, 9'd54, 9'd138);
                        end
                        stage <= changed ? NrArrange : Macro;
                    end
                end
                NrArrange: begin   // arrange_extra_traffic()
                    if (cfg_more && !cfg_narrow) begin
                        if (nr_full) begin
                            logic [8:0] x;
                            x = clamp9(car_x[0], 9'd54, 9'd138);
                            car_x[0] <= x;
                            car_x[1] <= x + 9'd104;
                            car_y[1] <= car_y[0];
                            car_zero[1] <= car_zero[0];
                            collided[1] <= collided[0];
                        end
                        stage <= NrPaths;
                    end else if (cfg_more) begin
                        draw_bank <= {obj, 1'b0}; draw_raw_mode <= 1'b0; draw_range <= opp_range;
                        draw_ret <= NrGotX1; stage <= Draw0;
                    end else stage <= NrPaths;
                end
                NrGotX1: begin
                    if (nr_full) begin
                        car_x[1] <= opp_left + 9'(draw_value);
                        car_y[1] <= car_y[0] - 11'sd135;
                        car_zero[1] <= 1'b0;
                        collided[1] <= 1'b0;
                    end
                    stage <= NrPaths;
                end
                NrPaths: begin     // if (zigzag_) randomize_paths()
                    if (cfg_zig) begin
                        draw_bank <= {obj, 1'b0}; draw_raw_mode <= 1'b0; draw_range <= path_range;
                        draw_ret <= NrGotP0; stage <= Draw0;
                    end else stage <= Macro;
                end
                NrGotP0: begin
                    if (nr_full) begin
                        path_position <= path_units(draw_value);
                        path_direction <= draw_value == path_limit;
                    end
                    apply_ret <= Macro;
                    if (two_paths) begin
                        draw_range <= path_range; draw_ret <= NrGotP1; stage <= Draw0;
                    end else stage <= nr_full ? Apply : Macro;
                end
                NrGotP1: begin
                    if (nr_full) begin
                        extra_path_position <= path_units(draw_value);
                        extra_path_direction <= draw_value == path_limit;
                    end
                    stage <= nr_full ? Apply : Macro;
                end

                // ================================================= Racing::set_bad_road(bad_road)
                BdStart: begin
                    if (cfg_bad == o_bad) stage <= Macro;
                    else begin
                        if (obj) d_bad <= o_bad; else g_bad <= o_bad;
                        if (bd_full) begin
                            player_x <= player_x + 9'(wiggle_offset);     // remove_wiggle()
                            player2_x <= player2_x + 9'(wiggle_offset2);
                            wiggle_offset <= '0;
                            wiggle_offset2 <= '0;
                            wiggle_frame <= '0;
                            wiggle_frame2 <= '0;
                            if (o_bad) road_position <= 24'(road_scroll);
                        end
                        if (o_bad) begin
                            draw_bank <= {obj, 1'b1}; draw_raw_mode <= 1'b1;
                            draw_ret <= BdGot; stage <= Draw0;
                        end else stage <= Macro;
                    end
                end
                BdGot: begin
                    if (bd_full) road_seed <= draw_raw;
                    stage <= Macro;
                end

                // ================================================= Racing::step
                StSteer: begin
                    logic wall1, wall2;
                    logic [15:0] motion1, motion2;   // digital_motion(right - left, 6, sensitivity, remainder)
                    logic [8:0] x1, x2;
                    logic [7:0] sel;
                    grace <= frames_remaining > 12'(GraceEnd);
                    wall1 = cfg_wall && wall_dir(player_x, 1'b0) != 2'b00;
                    wall2 = cfg_2p && cfg_wall && wall_dir(player2_x, 1'b1) != 2'b00;
                    prev_off1 <= wiggle_offset != 0;
                    prev_off2 <= wiggle_offset2 != 0;
                    // remove_wiggle()
                    x1 = player_x + 9'(wiggle_offset);
                    x2 = player2_x + 9'(wiggle_offset2);
                    wiggle_offset <= '0;
                    wiggle_offset2 <= '0;
                    prev_x1 <= x1;    // previous_x, previous_x2 (after remove_wiggle)
                    prev_x2 <= x2;
                    motion1 = digital_motion(lr_dir(in_l0, in_r0), 5'd6, sensitivity, digital_rem1);
                    motion2 = digital_motion(lr_dir(in_l1, in_r1), 5'd6, sensitivity, digital_rem2);
                    if (frames_remaining > 12'(GraceEnd) || !wall1) begin
                        x1 = steer(x1, $signed(motion1[15:8]), 1'b0);
                        digital_rem1 <= $signed(motion1[7:0]);
                    end
                    if (cfg_2p && (frames_remaining > 12'(GraceEnd) || !wall2)) begin
                        x2 = steer(x2, $signed(motion2[15:8]), 1'b1);
                        digital_rem2 <= $signed(motion2[7:0]);
                    end
                    player_x <= x1;
                    player2_x <= x2;
                    sel = selected_speed;
                    if (!cfg_2p && in_high != in_low) sel = in_high ? cfg_high : 8'(LowSpeed);
                    selected_speed <= sel;
                    if (!in_recovering) begin
                        if (st_speed < sel) st_speed <= st_speed + 8'd1;
                        else if (st_speed > sel) st_speed <= st_speed - 8'd1;
                    end
                    stage <= StMove;
                end

                StMove: begin
                    move_sum <= 13'(movement_remainder) + 13'(st_speed) * 13'd16;
                    stage <= StDiv;
                end

                StDiv: begin
                    distance <= 3'(move_sum / 13'd540);
                    stage <= StRoad;
                end

                StRoad: begin
                    logic [9:0] scroll;
                    movement_remainder <= 10'(move_sum - 13'(distance) * 13'd540);
                    section_complete <= road_scroll < 9'(DashLength) && road_scroll + 9'(distance) >= 9'(DashLength);
                    scroll = 10'(road_scroll) + 10'(distance);
                    road_scroll <= scroll >= 10'(Period) ? 9'(scroll - 10'(Period)) : 9'(scroll);
                    if (cfg_bad) road_position <= road_position + 24'(distance);
                    dirt_ret <= StWiggle;
                    stage <= DirtDiv;
                end

                StWiggle: begin
                    logic [4:0] ev;
                    ev = '0;
                    // apply_wiggle()
                    if (!dirt_at_player) wiggle_frame <= '0;
                    else begin
                        if (wiggle_frame != 0 && wiggle_frame[2:0] == 0 && player_x > 9'd54) ev[3] = 1'b1;
                        if (wiggle_frame[3]) begin
                            logic [8:0] room;
                            room = player_x - 9'd54;
                            wiggle_offset <= room > 9'd8 ? 4'd8 : 4'(room);
                            player_x <= player_x - (room > 9'd8 ? 9'd8 : room);
                        end
                        wiggle_frame <= wiggle_frame == 5'd16 ? 5'd1 : wiggle_frame + 5'd1;
                    end
                    if (cfg_2p) begin
                        if (!dirt_at_player) wiggle_frame2 <= '0;
                        else begin
                            if (wiggle_frame2 != 0 && wiggle_frame2[2:0] == 0 && player2_x > 9'd158) ev[4] = 1'b1;
                            if (wiggle_frame2[3]) begin
                                logic [8:0] room;
                                room = player2_x - 9'd158;
                                wiggle_offset2 <= room > 9'd8 ? 4'd8 : 4'(room);
                                player2_x <= player2_x - (room > 9'd8 ? 9'd8 : room);
                            end
                            wiggle_frame2 <= wiggle_frame2 == 5'd16 ? 5'd1 : wiggle_frame2 + 5'd1;
                        end
                    end
                    if (prev_off1 && !dirt_at_player) ev[3] = 1'b1;
                    if (cfg_2p && prev_off2 && !dirt_at_player) ev[4] = 1'b1;
                    events <= events | ev;
                    // advance_blink
                    blink_samples <= blink_samples > 17'(BlinkFrame) ? blink_samples - 17'(BlinkFrame) : 17'd0;
                    if (cfg_2p) blink_samples2 <= blink_samples2 > 17'(BlinkFrame) ? blink_samples2 - 17'(BlinkFrame) : 17'd0;
                    stage <= StWall;
                end

                // check_wall for each player (after wiggle)
                StWall: begin
                    logic crash1, crash2;
                    logic [1:0] dir1, dir2;
                    crash1 = 1'b0;
                    crash2 = 1'b0;
                    if (cfg_wall && !grace) begin
                        dir1 = wall_dir(player_x, 1'b0);
                        if (dir1 != 2'b00) begin
                            crash1 = !(blink_samples != 0 || (!cfg_2p && in_recovering));
                            player_x <= player_x + {{7{dir1[1]}}, dir1};
                            digital_rem1 <= '0;   // recovery overrides steering
                        end
                        if (cfg_2p) begin
                            dir2 = wall_dir(player2_x, 1'b1);
                            if (dir2 != 2'b00) begin
                                crash2 = blink_samples2 == 0;
                                player2_x <= player2_x + {{7{dir2[1]}}, dir2};
                                digital_rem2 <= '0;
                            end
                        end
                    end
                    if (crash1) begin
                        section_collided <= 1'b1;
                        collisions <= collisions + 8'd1;
                        blink_samples <= 17'(BlinkTotal);
                        crashed1 <= 1'b1;
                    end
                    if (crash2) begin
                        section_collided2 <= 1'b1;
                        collisions2 <= collisions2 + 8'd1;
                        blink_samples2 <= 17'(BlinkTotal);
                        crashed2 <= 1'b1;
                    end
                    if (crash1 || crash2) begin
                        st_speed <= 8'(StartSpeed);
                        movement_remainder <= '0;
                        events <= events | 5'b00001;
                    end
                    car_k <= 2'd0;
                    path_ret <= StTraffic;
                    stage <= PathStart;
                end

                // advance_traffic: traffic[0], traffic[1], traffic2[0], traffic2[1]
                StTraffic: begin
                    logic active, second, invulnerable, hit;
                    logic signed [10:0] y;
                    logic [8:0] px, start;
                    logic [9:0] pw;
                    second = car_k[1];
                    active = car_k == 2'd0 || (car_k == 2'd1 && cfg_more) || (car_k == 2'd2 && cfg_2p) ||
                             (car_k == 2'd3 && cfg_2p && cfg_more);
                    y = car_y[car_k] + 11'(distance);
                    px = second ? player2_x : player_x;
                    start = second ? prev_x2 : prev_x1;
                    // digital_sensitivity > 100: the player swept from its previous x
                    pw = 10'd24;
                    if (sensitivity > 9'd100) begin
                        pw = pw + 10'(px > start ? px - start : start - px);
                        if (start < px) px = start;
                    end
                    invulnerable = second ? blink_samples2 != 0 : (blink_samples != 0 || (!cfg_2p && in_recovering));
                    hit = !grace && !collided[car_k] && !invulnerable && overlaps(px, pw, car_x[car_k], y, car_zero[car_k]);
                    if (active) begin
                        car_y[car_k] <= y;
                        if (hit) begin
                            collided[car_k] <= 1'b1;
                            if (second) begin
                                section_collided2 <= 1'b1;
                                collisions2 <= collisions2 + 8'd1;
                                blink_samples2 <= 17'(BlinkTotal);
                                crashed2 <= 1'b1;
                            end else begin
                                section_collided <= 1'b1;
                                collisions <= collisions + 8'd1;
                                blink_samples <= 17'(BlinkTotal);
                                crashed1 <= 1'b1;
                            end
                            st_speed <= 8'(StartSpeed);
                            movement_remainder <= '0;
                            events <= events | 5'b00001;
                        end
                    end
                    if (active && y >= 11'sd240) stage <= StRespawn;
                    else if (car_k == 2'd3) begin
                        if (cfg_zig) begin
                            apply_ret <= StScore;
                            stage <= Apply;
                        end else stage <= StScore;
                    end else car_k <= car_k + 2'd1;
                end

                StRespawn: begin
                    // if (zigzag_ && !second && (i == 0 || narrow_ || two_players_)) randomize_path(i);
                    if (cfg_zig && !car_k[1] && (!car_k[0] || cfg_narrow || cfg_2p)) begin
                        draw_bank <= {obj, 1'b0}; draw_raw_mode <= 1'b0; draw_range <= path_range;
                        draw_ret <= StRespawnPath;
                        stage <= Draw0;
                    end else stage <= StRespawnX;
                end

                StRespawnPath: begin
                    if (car_k[0]) begin
                        extra_path_position <= path_units(draw_value);
                        extra_path_direction <= draw_value == path_limit;
                    end else begin
                        path_position <= path_units(draw_value);
                        path_direction <= draw_value == path_limit;
                    end
                    stage <= StRespawnX;
                end

                StRespawnX: begin
                    if (!cfg_zig && !car_k[1] && !(spacious_pair && car_k[0])) begin
                        draw_bank <= {obj, 1'b0}; draw_raw_mode <= 1'b0; draw_range <= opp_range;
                        draw_ret <= StRespawnSet;
                        stage <= Draw0;
                    end else stage <= StRespawnSet;
                end

                StRespawnSet: begin
                    if (!cfg_zig) begin
                        if (car_k[1]) car_x[car_k] <= car_x[{1'b0, car_k[0]}] + 9'd104;
                        else if (spacious_pair && car_k[0]) car_x[car_k] <= car_x[0] + 9'd104;
                        else car_x[car_k] <= opp_left + 9'(draw_value);
                    end
                    car_y[car_k] <= car_y[car_k] - 11'sd270;
                    car_zero[car_k] <= 1'b0;   // car.rect = {x, y, traffic_width, traffic_height}
                    collided[car_k] <= 1'b0;
                    if (car_k == 2'd3) begin
                        if (cfg_zig) begin
                            apply_ret <= StScore;
                            stage <= Apply;
                        end else stage <= StScore;
                    end else begin
                        car_k <= car_k + 2'd1;
                        stage <= StTraffic;
                    end
                end

                StScore: begin
                    logic [11:0] remaining;
                    logic [4:0]  ev;
                    ev = '0;
                    if (section_complete) begin
                        if (!section_collided) begin
                            score <= score + 8'd1;
                            scored1 <= 1'b1;
                            ev[1] = 1'b1;
                        end
                        section_collided <= 1'b0;
                        if (cfg_2p) begin
                            if (!section_collided2) begin
                                score2 <= score2 + 8'd1;
                                scored2 <= 1'b1;
                                ev[1] = 1'b1;
                            end
                            section_collided2 <= 1'b0;
                        end
                    end
                    if (frame != 16'hffff) frame <= frame + 16'd1;
                    remaining = frames_remaining != 0 ? frames_remaining - 12'd1 : 12'd0;
                    frames_remaining <= remaining;
                    if (remaining == 0) begin
                        st_finished <= 1'b1;
                        ev[2] = 1'b1;
                    end
                    events <= events | ev;
                    stage <= Finish;
                end

                // ================================================= Racing::step_preview
                PvSteer: begin
                    logic [8:0] x1, x2;
                    logic [15:0] motion1, motion2;
                    x1 = player_x + 9'(wiggle_offset);
                    x2 = player2_x + 9'(wiggle_offset2);
                    wiggle_offset <= '0;
                    wiggle_offset2 <= '0;
                    // the demo object's inputs are 0 (no movement); its remainder is not the game's
                    motion1 = digital_motion(lr_dir(in_l0, in_r0), 5'd6, sensitivity, digital_rem1);
                    motion2 = digital_motion(lr_dir(in_l1, in_r1), 5'd6, sensitivity, digital_rem2);
                    player_x <= steer(x1, $signed(motion1[15:8]), 1'b0);
                    player2_x <= cfg_2p ? steer(x2, $signed(motion2[15:8]), 1'b1) : x2;
                    if (!obj) begin
                        digital_rem1 <= $signed(motion1[7:0]);
                        if (cfg_2p) digital_rem2 <= $signed(motion2[7:0]);
                    end
                    // road_scroll = (road_scroll + period - 136 / 60) % period
                    road_scroll <= road_scroll >= 9'd2 ? road_scroll - 9'd2 : road_scroll + 9'd268;
                    if (cfg_bad) road_position <= road_position - 24'sd2;
                    dirt_ret <= PvWiggle;
                    stage <= DirtDiv;
                end

                PvWiggle: begin   // apply_wiggle(), events discarded
                    if (!dirt_at_player) wiggle_frame <= '0;
                    else begin
                        if (wiggle_frame[3]) begin
                            logic [8:0] room;
                            room = player_x - 9'd54;
                            wiggle_offset <= room > 9'd8 ? 4'd8 : 4'(room);
                            player_x <= player_x - (room > 9'd8 ? 9'd8 : room);
                        end
                        wiggle_frame <= wiggle_frame == 5'd16 ? 5'd1 : wiggle_frame + 5'd1;
                    end
                    if (cfg_2p) begin
                        if (!dirt_at_player) wiggle_frame2 <= '0;
                        else begin
                            if (wiggle_frame2[3]) begin
                                logic [8:0] room;
                                room = player2_x - 9'd158;
                                wiggle_offset2 <= room > 9'd8 ? 4'd8 : 4'(room);
                                player2_x <= player2_x - (room > 9'd8 ? 9'd8 : room);
                            end
                            wiggle_frame2 <= wiggle_frame2 == 5'd16 ? 5'd1 : wiggle_frame2 + 5'd1;
                        end
                    end
                    car_k <= 2'd0;
                    stage <= PvTraffic;
                end

                PvTraffic: begin
                    logic signed [10:0] y;
                    y = car_y[car_k] - 11'sd2;
                    // car.rect.y + car.rect.height <= 0 (height 0 for a {} entry)
                    if ((car_zero[car_k] ? y : y + 11'sd30) <= 0) begin
                        car_y[car_k] <= y + 11'sd270;
                        if (cfg_zig) begin
                            if (!car_k[0] || cfg_narrow || cfg_2p) begin
                                draw_bank <= {obj, 1'b0}; draw_raw_mode <= 1'b0; draw_range <= path_range;
                                draw_ret <= PvRespawnPath;
                                stage <= Draw0;
                            end else stage <= PvMirror;
                        end else stage <= PvRespawnX;
                    end else begin
                        car_y[car_k] <= y;
                        stage <= PvMirror;
                    end
                end

                PvRespawnPath: begin
                    if (car_k[0]) begin
                        extra_path_position <= path_units(draw_value);
                        extra_path_direction <= draw_value == path_limit;
                    end else begin
                        path_position <= path_units(draw_value);
                        path_direction <= draw_value == path_limit;
                    end
                    stage <= PvMirror;
                end

                PvRespawnX: begin
                    if (spacious_pair && car_k[0]) begin
                        car_x[1] <= car_x[0] + 9'd104;
                        stage <= PvMirror;
                    end else begin
                        draw_bank <= {obj, 1'b0}; draw_raw_mode <= 1'b0; draw_range <= opp_range;
                        draw_ret <= PvRespawnSet;
                        stage <= Draw0;
                    end
                end

                PvRespawnSet: begin
                    car_x[car_k] <= opp_left + 9'(draw_value);
                    stage <= PvMirror;
                end

                PvMirror: begin
                    if (cfg_2p) begin
                        car_y[{1'b1, car_k[0]}] <= car_y[car_k];
                        car_x[{1'b1, car_k[0]}] <= car_x[car_k] + 9'd104;
                    end
                    if (car_k == 2'd0 && cfg_more) begin
                        car_k <= 2'd1;
                        stage <= PvTraffic;
                    end else begin
                        path_ret <= PvDone;
                        stage <= PathStart;
                    end
                end

                PvDone: begin
                    if (frame != 16'hffff) frame <= frame + 16'd1;
                    stage <= cmd == CDemo ? Idle : Finish;
                end

                // ================================================= advance_path()
                PathStart: begin
                    if (!cfg_zig) stage <= path_ret;
                    else begin
                        path_idx <= 1'b0;
                        pw_pos <= path_position;
                        pw_dir <= path_direction;
                        pw_rem <= path_limit;
                        stage <= PathIter;
                    end
                end

                PathIter: begin
                    logic [13:0] point, target, gap_to_target, travel;
                    logic [7:0]  rem;
                    point = path_paired ? 14'd480 : 14'd8160;
                    if (!pw_dir) target = point > pw_pos ? point : path_lim60;
                    else begin
                        target = 14'd0;
                        if (14'd1440 < pw_pos) target = 14'd1440;
                        if (point < pw_pos && point > target) target = point;
                    end
                    gap_to_target = pw_dir ? pw_pos - target : target - pw_pos;
                    travel = gap_to_target < 14'(pw_rem) ? gap_to_target : 14'(pw_rem);
                    pw_pos <= pw_dir ? pw_pos - travel : pw_pos + travel;
                    rem = pw_rem - 8'(travel);
                    pw_rem <= rem;
                    if (travel == gap_to_target) begin
                        if (target == 0 || target == path_lim60) begin
                            pw_dir <= !pw_dir;
                            stage <= rem != 0 ? PathIter : PathNext;
                        end else begin
                            draw_bank <= {obj, 1'b0}; draw_raw_mode <= 1'b0; draw_range <= 8'd2;
                            draw_ret <= PathDecide;
                            stage <= Draw0;
                        end
                    end else stage <= rem != 0 ? PathIter : PathNext;
                end

                PathDecide: begin
                    if (draw_value[0]) pw_dir <= !pw_dir;
                    stage <= pw_rem != 0 ? PathIter : PathNext;
                end

                PathNext: begin
                    if (path_idx) begin
                        extra_path_position <= pw_pos;
                        extra_path_direction <= pw_dir;
                    end else begin
                        path_position <= pw_pos;
                        path_direction <= pw_dir;
                    end
                    if (!path_idx && two_paths) begin
                        path_idx <= 1'b1;
                        pw_pos <= extra_path_position;
                        pw_dir <= extra_path_direction;
                        pw_rem <= path_limit;
                        stage <= PathIter;
                    end else begin
                        apply_ret <= path_ret;
                        stage <= Apply;
                    end
                end

                // apply_path()
                Apply: begin
                    logic [8:0] x0, x1;
                    x0 = 9'd54 + 9'(path_position / 14'd60);
                    x1 = 9'd54 + 9'(((cfg_narrow || cfg_2p) ? extra_path_position : path_position) / 14'd60);
                    car_x[0] <= x0;
                    if (cfg_more) car_x[1] <= spacious_pair ? x1 + 9'd104 : x1;
                    if (cfg_2p) car_x[2] <= x0 + 9'd104;
                    if (cfg_2p && cfg_more) car_x[3] <= x1 + 9'd104;
                    stage <= apply_ret;
                end

                // ================================================= racing_dirt_at
                // Rows y < dirt_split are in section s0 = floor((y - road_position - 225) / 270),
                // the rest in s0 + 1.
                DirtDiv: begin
                    if (!cfg_bad) begin
                        dirt_top <= 1'b0;
                        dirt_bottom <= 1'b0;
                        dirt_split <= 9'(Period);
                        stage <= dirt_ret;
                    end else begin
                        dirt_q <= dirt_v / 25'sd270;
                        stage <= DirtFloor;
                    end
                end

                DirtFloor: begin
                    logic signed [24:0] r;
                    r = dirt_v - dirt_q * 25'sd270;
                    if (r < 0) begin
                        dirt_s0 <= 16'(dirt_q - 25'sd1);
                        query_s <= 16'(dirt_q - 25'sd1);
                        dirt_split <= 9'(-r);           // 270 - (r + 270)
                    end else begin
                        dirt_s0 <= 16'(dirt_q);
                        query_s <= 16'(dirt_q);
                        dirt_split <= 9'(25'sd270 - r);
                    end
                    query_sel <= 1'b0;
                    stage <= DirtQuery;
                end

                DirtQuery: begin
                    query_fwd <= query_s >= 0;
                    run_k <= '0;
                    hash_index <= query_s >= 0 ? 32'd0 : 32'hffffffff;
                    stage <= DirtHash1;
                end

                DirtHash1: begin
                    hash_mid <= mul_p[31:0];
                    stage <= DirtHash2;
                end

                DirtHash2: begin
                    hash_val <= 9'(mul_p[31:0] ^ (mul_p[31:0] >> 16));
                    stage <= DirtRun;
                end

                DirtRun: begin
                    logic signed [15:0] st, en;
                    logic done, result;
                    done = 1'b0;
                    result = 1'b0;
                    if (query_fwd) begin
                        st = run_k == 0 ? 16'sd0 : run_end + 16'sd5 + 16'(hash_val[2:0]);
                        en = run_k == 0 ? 16'sd5 + 16'(hash_val[0]) : st + 16'sd5 + 16'(hash_val[8]);
                        if (query_s < en) begin
                            done = 1'b1;
                            result = query_s >= st;
                        end else begin
                            run_end <= en;
                            hash_index <= 32'(run_k) + 32'd1;
                        end
                    end else begin
                        en = (run_k == 0 ? 16'sd0 : run_start) - 16'sd5 - 16'(hash_val[2:0]);
                        st = en - 16'sd5 - 16'(hash_val[8]);
                        if (query_s >= en) done = 1'b1;
                        else if (query_s >= st) begin
                            done = 1'b1;
                            result = 1'b1;
                        end else begin
                            run_start <= st;
                            hash_index <= 32'hfffffffe - 32'(run_k);   // -1 - (k + 1)
                        end
                    end
                    if (!done) begin
                        run_k <= run_k + 16'd1;
                        stage <= DirtHash1;
                    end else if (!query_sel) begin
                        dirt_top <= result;
                        query_sel <= 1'b1;
                        query_s <= dirt_s0 + 16'sd1;
                        stage <= DirtQuery;
                    end else begin
                        dirt_bottom <= result;
                        stage <= dirt_ret;
                    end
                end

                // ================================================= end of a game command
                // core.cpp after the step: bonus at 50 points, collision sound,
                // rumble pulses.
                Finish: begin
                    logic [9:0] x1, x2;
                    logic first, second;
                    x1 = 10'(player_x) + 10'd12;
                    x2 = 10'(player2_x) + 10'd12;
                    first = scored1 && score == 8'd50;
                    second = cfg_2p && scored2 && score2 == 8'd50;
                    collision_x <= crashed1 && crashed2 ? 9'((x1 + x2) >> 1) : crashed2 ? 9'(x2) : 9'(x1);
                    bonus_x <= first && second ? 9'((x1 + x2) >> 1) : first ? 9'(x1) : 9'(x2);
                    rumble0 <= events[3] || crashed1;
                    rumble1 <= events[4] || crashed2;
                    stage <= Digits;
                end

                // latch the game's outputs (the game is displayed)
                Digits: begin
                    score_tens <= tens(score);
                    score_ones <= 4'(score % 8'd10);
                    score2_tens <= tens(score2);
                    score2_ones <= 4'(score2 % 8'd10);
                    score_two_players <= g_2p;
                    blink_vis1 <= blink_visible(blink_samples);
                    blink_vis2 <= blink_visible(blink_samples2);
                    speed <= st_speed;
                    engine_x <= g_2p ? 9'd160 : player_x + 9'd12;
                    finished <= st_finished;
                    if (cmd == CStart) start_racing <= 1'b1;
                    else begin
                        collision <= events[0];
                        bonus <= (scored1 && score == 8'd50) || (cfg_2p && scored2 && score2 == 8'd50);
                    end
                    stage <= Idle;
                end

                // ================================================= one draw from bank draw_bank
                // mt19937 word i (generated in place), tempered, then either the raw
                // word (road_random_()) or libstdc++ _S_nd: product = raw * range,
                // retry while low < 2^32 % range.
                Draw0: stage <= Draw1;
                Draw1: begin w0_top <= ram_q[31]; stage <= Draw2; end
                Draw2: begin w1_low <= ram_q[30:0]; stage <= Draw3; end
                Draw3: begin
                    draw_raw <= temper(ram_wdata);
                    mt_idx[draw_bank] <= mt_next;
                    stage <= Draw4;
                end
                Draw4: begin
                    if (draw_raw_mode) stage <= draw_ret;
                    else if (mul_p[31:0] < reject_below(draw_range)) stage <= Draw0;
                    else begin
                        draw_value <= mul_p[39:32];
                        stage <= draw_ret;
                    end
                end

                default: stage <= Idle;
            endcase
        end
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_ld) begin
            apply_ret <= stage_t'(ss_d[5:0]);
            bd_full <= ss_d[6:6];
            blink_samples <= ss_d[23:7];
            blink_samples2 <= ss_d[40:24];
            blink_vis1 <= ss_d[41:41];
            blink_vis2 <= ss_d[42:42];
            bonus <= ss_d[43:43];
            bonus_x <= ss_d[52:44];
            car_k <= ss_d[54:53];
            car_x[0] <= ss_d[63:55];
            car_x[1] <= ss_d[72:64];
            car_x[2] <= ss_d[81:73];
            car_x[3] <= ss_d[90:82];
            car_y[0] <= ss_d[101:91];
            car_y[1] <= ss_d[112:102];
            car_y[2] <= ss_d[123:113];
            car_y[3] <= ss_d[134:124];
            car_zero <= ss_d[138:135];
            cmd <= cmd_t'(ss_d[141:139]);
            collided <= ss_d[145:142];
            collision <= ss_d[146:146];
            collision_x <= ss_d[155:147];
            collisions <= ss_d[163:156];
            collisions2 <= ss_d[171:164];
            crashed1 <= ss_d[172:172];
            crashed2 <= ss_d[173:173];
            d_2p <= ss_d[174:174];
            d_bad <= ss_d[175:175];
            d_more <= ss_d[176:176];
            d_narrow <= ss_d[177:177];
            d_zig <= ss_d[178:178];
            demo_live <= ss_d[179:179];
            digital_rem1 <= ss_d[187:180];
            digital_rem2 <= ss_d[195:188];
            dirt_bottom <= ss_d[196:196];
            dirt_q <= ss_d[221:197];
            dirt_ret <= stage_t'(ss_d[227:222]);
            dirt_s0 <= ss_d[243:228];
            dirt_split <= ss_d[252:244];
            dirt_top <= ss_d[253:253];
            distance <= ss_d[256:254];
            draw_bank <= ss_d[258:257];
            draw_range <= ss_d[266:259];
            draw_raw <= ss_d[298:267];
            draw_raw_mode <= ss_d[299:299];
            draw_ret <= stage_t'(ss_d[305:300]);
            draw_value <= ss_d[313:306];
            engine_x <= ss_d[322:314];
            events <= ss_d[327:323];
            extra_path_direction <= ss_d[328:328];
            extra_path_position <= ss_d[342:329];
            finished <= ss_d[343:343];
            frame <= ss_d[359:344];
            frames_remaining <= ss_d[371:360];
            g_2p <= ss_d[372:372];
            g_bad <= ss_d[373:373];
            g_high <= ss_d[381:374];
            g_more <= ss_d[382:382];
            g_narrow <= ss_d[383:383];
            g_wall <= ss_d[384:384];
            g_zig <= ss_d[385:385];
            grace <= ss_d[386:386];
            hash_index <= ss_d[418:387];
            hash_mid <= ss_d[450:419];
            hash_val <= ss_d[459:451];
            in_high <= ss_d[460:460];
            in_l0 <= ss_d[461:461];
            in_l1 <= ss_d[462:462];
            in_low <= ss_d[463:463];
            in_r0 <= ss_d[464:464];
            in_r1 <= ss_d[465:465];
            in_recovering <= ss_d[466:466];
            l_bad <= ss_d[467:467];
            l_zig <= ss_d[468:468];
            mg_centered <= ss_d[469:469];
            mode_chg <= ss_d[470:470];
            more_chg <= ss_d[471:471];
            move_sum <= ss_d[484:472];
            movement_remainder <= ss_d[494:485];
            ms <= ss_d[498:495];
            mt_idx[0] <= ss_d[508:499];
            mt_idx[1] <= ss_d[518:509];
            mt_idx[2] <= ss_d[528:519];
            mt_idx[3] <= ss_d[538:529];
            mt_val <= ss_d[570:539];
            nr_full <= ss_d[571:571];
            o_bad <= ss_d[572:572];
            o_fp <= ss_d[573:573];
            o_mode <= ss_d[575:574];
            o_more <= ss_d[576:576];
            o_new <= ss_d[577:577];
            o_speed <= ss_d[579:578];
            o_wall <= ss_d[580:580];
            o_zig <= ss_d[581:581];
            obj <= ss_d[582:582];
            path_direction <= ss_d[583:583];
            path_idx <= ss_d[584:584];
            path_position <= ss_d[598:585];
            path_ret <= stage_t'(ss_d[604:599]);
            player2_x <= ss_d[613:605];
            player_x <= ss_d[622:614];
            prev_off1 <= ss_d[623:623];
            prev_off2 <= ss_d[624:624];
            prev_x1 <= ss_d[633:625];
            prev_x2 <= ss_d[642:634];
            pw_dir <= ss_d[643:643];
            pw_pos <= ss_d[657:644];
            pw_rem <= ss_d[665:658];
            query_fwd <= ss_d[666:666];
            query_s <= ss_d[682:667];
            query_sel <= ss_d[683:683];
            road_position <= ss_d[707:684];
            road_scroll <= ss_d[716:708];
            road_seed <= ss_d[748:717];
            rs_p0 <= ss_d[756:749];
            rs_p1 <= ss_d[764:757];
            rs_wm <= wm_t'(ss_d[767:765]);
            rs_x0 <= ss_d[775:768];
            rs_x1 <= ss_d[783:776];
            rumble0 <= ss_d[784:784];
            rumble1 <= ss_d[785:785];
            run_end <= ss_d[801:786];
            run_k <= ss_d[817:802];
            run_start <= ss_d[833:818];
            s_demo <= ss_d[865:834];
            s_game <= ss_d[897:866];
            score <= ss_d[905:898];
            score2 <= ss_d[913:906];
            score2_ones <= ss_d[917:914];
            score2_tens <= ss_d[921:918];
            score_ones <= ss_d[925:922];
            score_tens <= ss_d[929:926];
            score_two_players <= ss_d[930:930];
            scored1 <= ss_d[931:931];
            scored2 <= ss_d[932:932];
            section_collided <= ss_d[933:933];
            section_collided2 <= ss_d[934:934];
            section_complete <= ss_d[935:935];
            seed_bank <= ss_d[937:936];
            seed_i <= ss_d[947:938];
            selected_speed <= ss_d[955:948];
            speed <= ss_d[963:956];
            st_finished <= ss_d[964:964];
            st_speed <= ss_d[972:965];
            stage <= stage_t'(ss_d[978:973]);
            start_racing <= ss_d[979:979];
            w0_top <= ss_d[980:980];
            w1_low <= ss_d[1011:981];
            wiggle_frame <= ss_d[1016:1012];
            wiggle_frame2 <= ss_d[1021:1017];
            wiggle_offset <= ss_d[1025:1022];
            wiggle_offset2 <= ss_d[1029:1026];
        end
        // END save state
    end
    // BEGIN save state chain (tools/gen_savestate.py)
    assign ss_q[1029:0] = {wiggle_offset2, wiggle_offset, wiggle_frame2, wiggle_frame, w1_low, w0_top, start_racing,
        stage, st_speed, st_finished, speed, selected_speed, seed_i, seed_bank, section_complete,
        section_collided2, section_collided, scored2, scored1, score_two_players, score_tens,
        score_ones, score2_tens, score2_ones, score2, score, s_game, s_demo, run_start, run_k,
        run_end, rumble1, rumble0, rs_x1, rs_x0, rs_wm, rs_p1, rs_p0, road_seed, road_scroll,
        road_position, query_sel, query_s, query_fwd, pw_rem, pw_pos, pw_dir, prev_x2, prev_x1,
        prev_off2, prev_off1, player_x, player2_x, path_ret, path_position, path_idx,
        path_direction, obj, o_zig, o_wall, o_speed, o_new, o_more, o_mode, o_fp, o_bad, nr_full,
        mt_val, mt_idx[3], mt_idx[2], mt_idx[1], mt_idx[0], ms, movement_remainder, move_sum,
        more_chg, mode_chg, mg_centered, l_zig, l_bad, in_recovering, in_r1, in_r0, in_low, in_l1,
        in_l0, in_high, hash_val, hash_mid, hash_index, grace, g_zig, g_wall, g_narrow, g_more,
        g_high, g_bad, g_2p, frames_remaining, frame, finished, extra_path_position,
        extra_path_direction, events, engine_x, draw_value, draw_ret, draw_raw_mode, draw_raw,
        draw_range, draw_bank, distance, dirt_top, dirt_split, dirt_s0, dirt_ret, dirt_q,
        dirt_bottom, digital_rem2, digital_rem1, demo_live, d_zig, d_narrow, d_more, d_bad, d_2p,
        crashed2, crashed1, collisions2, collisions, collision_x, collision, collided, cmd,
        car_zero, car_y[3], car_y[2], car_y[1], car_y[0], car_x[3], car_x[2], car_x[1], car_x[0],
        car_k, bonus_x, bonus, blink_vis2, blink_vis1, blink_samples2, blink_samples, bd_full,
        apply_ret};
    // END save state chain
endmodule
