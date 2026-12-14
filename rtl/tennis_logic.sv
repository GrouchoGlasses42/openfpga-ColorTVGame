// Rally game logic: a port of the simulator's TennisB (tennis_b.cpp) for every
// rally game, content IDs 0-13 (Tennis/Hockey/Volleyball Variant and Original,
// Ping-Pong; singles and doubles). One `step` pulse runs one TennisB::step():
// a sequence of clocked stages, one per section of the C++ function, so every
// division by a constant stays in its own stage. The block loops of Tennis
// Variant and Volleyball Variant visit one block per clock, in the C++ order,
// and Tennis Variant's "push the ball outside the struck face" while loops run
// one iteration per clock, so they match the C++ by construction. A step takes
// at most about 90 clocks.
//
// Units, names and rules follow tennis_b.h / tennis_b.cpp; comments quote the
// C++ where the translation is not obvious. Verified frame by frame against
// TennisB::step in sim/tennis_test.cpp.
//
// Inputs are digital only (no analog stick), at the D-pad sensitivity
// `sensitivity` (25..400 %, core.cpp's digital_sensitivity): a human paddle
// moves by digital_motion (analog_motion.h, with a remainder), the ice target is
// scaled by it, and a human paddle with sensitivity > 100 or fast on ice is
// "swept" from its previous position for the collisions (needs_sweep).
//
// Area: no division circuits. hockey_x() comparisons with constants become
// comparisons of the court x with generated thresholds (hockey_x is monotonic);
// hockey_y() is a reciprocal multiply (one DSP, exact for every 12-bit input);
// the random draws' % 3 / % 6 / % 10 use digit sums; signed divisions by powers
// of two are shifts with the truncation bias. sim/rally_demo_test.cpp checks the
// constants and the arithmetic exhaustively.
//
// The same instance serves the real match and the launch-menu preview
// (rally_game): option inputs may change between steps where the simulator
// calls a setter (set_options, set_rebound_mode, set_anti_stalemate,
// set_ice_hockey via clear_ice).
module tennis_logic (
    // BEGIN save state ports (tools/gen_savestate.py)
    input  logic           ss_ld,   // load the chain from ss_d this clock
    input  logic [ 354:0]  ss_d,
    output logic [ 354:0]  ss_q,
    // END save state ports
    input  logic               clk,
    input  logic               reset,          // TennisB::reset(), synchronous
    input  logic               step,           // one-cycle pulse: run TennisB::step()
    output logic               busy,

    // Game: simulator content ID 0..13, decoded as make_rally_game() in
    // game_catalog.h. Hold steady between resets.
    input  logic [3:0]         game_id,

    // TennisInput, per player: direction (-1 up, +1 down; both = 0) and
    // TennisInput::human (1: human speed 8, 0: computer speed 4).
    input  logic               up0, down0, up1, down1,
    input  logic               human0, human1,
    input  logic [8:0]         sensitivity,        // TennisInput::digital_sensitivity (25..400)

    // Options (TennisB::set_options and friends), sampled while stepping; they
    // may change between steps. Simulator defaults: high_speed 0, small paddles 0,
    // anti_stalemate 1, movement_rebound 0, endless 0, winning_score 15, ice_hockey 0.
    input  logic               high_speed,
    input  logic               small_paddle0, small_paddle1,
    input  logic               anti_stalemate,     // set_anti_stalemate: while 0 (and idle) the rebound count is cleared
    input  logic               movement_rebound,   // set_rebound_mode
    input  logic               endless,            // set_endless
    input  logic [7:0]         winning_score,      // set_winning_score
    input  logic               ice_hockey,         // TennisState::ice_hockey = hockey && ice_hockey
    input  logic               clear_ice,          // pulse while idle: set_ice_hockey's ice_velocity_ = ice_remainder_ = {}

    // TennisState
    output logic signed [11:0] paddle0_y, paddle1_y,
    output logic signed [11:0] ball_x, ball_y,
    output logic signed [7:0]  ball_vx, ball_vy,
    output logic [7:0]         score0, score1,     // saturate at 255 (C++: UINT_MAX)
    output logic               winner_set,
    output logic               winner,             // valid when winner_set
    output logic [7:0]         serve_wait,
    output logic               hockey_barrier_closed,
    output logic [3:0]         sounds,             // TennisSound bits of the last step
    output logic [1:0]         hits,               // event_player1/2_hit of the last step

    // Private TennisB members, exposed for the frame-by-frame comparison.
    output logic [31:0]        random_state,
    output logic [1:0]         horizontal_rebounds,
    output logic               missed0, missed1,
    output logic               spawning,           // tennis_spawning_
    output logic               serving_side,
    output logic signed [7:0]  serve_vx, serve_vy,
    output logic               previous_trajectory,
    output logic [1:0]         displacement0, displacement1, // sign of paddle_displacement_: 0, 1 (+), 2 (-)
    output logic signed [14:0] ice_velocity0, ice_velocity1,
    output logic signed [8:0]  ice_remainder0, ice_remainder1,
    output logic               scoring_side,       // hockey_scoring_side_
    output logic               last_block_set,     // last_block_ != -1
    output logic [4:0]         last_block,         // last_block_ when last_block_set
    output logic signed [7:0]  block_collision_speed,
    output logic [3:0]         block_bounces       // min(volleyball_block_bounces_, 10)
);
    // make_rally_game(id)
    logic doubles, hockey, volleyball, tennis_a, hockey_a, volleyball_a, ping_pong, ice;
    assign doubles      = game_id < 4'd14 && game_id[0];
    assign hockey       = game_id >= 4'd4 && game_id <= 4'd7;
    assign volleyball   = game_id >= 4'd8 && game_id <= 4'd11;
    assign tennis_a     = game_id <= 4'd1;
    assign hockey_a     = game_id == 4'd4 || game_id == 4'd5;
    assign volleyball_a = game_id == 4'd8 || game_id == 4'd9;
    assign ping_pong    = game_id == 4'd12 || game_id == 4'd13;
    assign ice          = hockey && ice_hockey;   // TennisState::ice_hockey

    // TennisB constants
    localparam int Height = 240, BallRadius = 2, ServeDelay = 130;
    localparam int FaceLeft = 16 + BallRadius, FaceRight = 304 - BallRadius; // paddle_left/right +- radius
    localparam int InnerLeft = 96, InnerRight = 224;
    localparam int FieldTop = 20, FieldBottom = 220;
    localparam int GoalTop = 75, GoalBottom = 165;
    localparam int WallLeft = 10 + BallRadius, WallRight = 310 - BallRadius;
    localparam logic signed [11:0] PaddleMin = -12'sd17, PaddleMax = 12'sd270;           // normal paddles
    localparam logic signed [11:0] SmallPaddleMin = -12'sd7, SmallPaddleMax = 12'sd260;  // small paddles

    localparam logic [3:0] SoundWall = 4'd1, SoundPaddle = 4'd2, SoundPoint = 4'd4, SoundWin = 4'd8;

    // ---- generated by tools/gen_rally_tables (do not edit by hand) ----
    // Net / barrier faces: while (hockey_x(left) + 3 < 156) ++left; while (hockey_x(right) - 3 >= 164) --right;
    localparam logic signed [11:0] NetLeftFace = 12'sd151, NetRightFace = 12'sd169;
    // Volleyball Variant block faces by colour and column (tennis_b.cpp face loops).
    localparam logic signed [11:0] BlockFaceRed0 = 12'sd144; // block x 139
    localparam logic signed [11:0] BlockFaceRed1 = 12'sd175; // block x 163
    localparam logic signed [11:0] BlockFaceGreen0 = 12'sd145; // block x 151
    localparam logic signed [11:0] BlockFaceGreen1 = 12'sd176; // block x 175
    // hockey_paddle_face(display_left, moving_right)
    localparam logic signed [11:0] HockeyOuterLeftFaceR = 12'sd16, HockeyOuterLeftFaceL = 12'sd20;
    localparam logic signed [11:0] HockeyOuterRightFaceR = 12'sd300, HockeyOuterRightFaceL = 12'sd304;
    localparam logic signed [11:0] HockeyInnerLeftFaceR = 12'sd111, HockeyInnerLeftFaceL = 12'sd115;
    localparam logic signed [11:0] HockeyInnerRightFaceR = 12'sd205, HockeyInnerRightFaceL = 12'sd209;
    // vy = lround(|vx| * tan(clamp((4*hockey_y(ball_y) - (4*block.y + 12.5)) / 65, -1, 1) * 50 deg)),
    // indexed by {|vx|[3:0], d + 2} with d = hockey_y(ball_y) - block.y in -2..5.
    function automatic logic signed [7:0] block_slope(input logic [3:0] speed, input logic [2:0] row);
        case ({speed, row})
            7'd104, 7'd112, 7'd120: return -8'sd4;
            7'd72, 7'd80, 7'd88, 7'd96, 7'd97, 7'd105, 7'd113, 7'd121, 7'd122: return -8'sd3;
            7'd48, 7'd56, 7'd57, 7'd64, 7'd65, 7'd73, 7'd74, 7'd81, 7'd82, 7'd89, 7'd90, 7'd98,
            7'd106, 7'd114, 7'd115, 7'd123: return -8'sd2;
            7'd16, 7'd24, 7'd25, 7'd26, 7'd32, 7'd33, 7'd34, 7'd40, 7'd41, 7'd42, 7'd43, 7'd49,
            7'd50, 7'd51, 7'd58, 7'd59, 7'd66, 7'd67, 7'd75, 7'd76, 7'd83, 7'd84, 7'd91, 7'd92,
            7'd99, 7'd100, 7'd107, 7'd108, 7'd116, 7'd124: return -8'sd1;
            7'd47, 7'd55, 7'd63, 7'd71, 7'd79, 7'd87, 7'd94, 7'd95, 7'd102, 7'd103, 7'd110, 7'd111,
            7'd118, 7'd119, 7'd126: return 8'sd1;
            7'd127: return 8'sd2;
            default: return 8'sd0;
        endcase
    endfunction
    // hockey_x thresholds: hockey_x(x) <= c <=> x <= XLe<c>; hockey_x(x) >= c <=> x >= XGe<c> (M = minus)
    localparam logic signed [11:0] XGe75 = 12'sd49; // tennis_spawning_ ends: hockey_x(x) >= 75
    localparam logic signed [11:0] XLe200 = 12'sd213; // ... && hockey_x(x) <= 200
    localparam logic signed [11:0] XLe38 = 12'sd1; // hockey scoring side: hockey_x(old_x) - 3 <= 35
    localparam logic signed [11:0] XGe282 = 12'sd320; // ... || hockey_x(old_x) + 3 >= 285
    localparam logic signed [11:0] XGe159 = 12'sd159; // volleyball net: 635 <= 4 * hockey_x(old_x)
    localparam logic signed [11:0] XLe161 = 12'sd162; // ... && 4 * hockey_x(old_x) <= 645
    localparam logic signed [11:0] XLe160 = 12'sd161; // ping-pong net: hockey_x(..) <= 160
    localparam logic signed [11:0] XGe160 = 12'sd160; // ping-pong net: hockey_x(..) >= 160
    localparam logic signed [11:0] XLeM4 = -12'sd56; // score: display_x + 4 <= 0
    localparam logic signed [11:0] XGe323 = 12'sd374; // score: display_x - 3 >= width
    localparam logic signed [11:0] XLeM1 = -12'sd52; // scorer: display_x < 0
    localparam logic signed [11:0] XGe136 = 12'sd129; // Tennis Variant block x 139: hockey_x(x) + 4 > 139
    localparam logic signed [11:0] XLe147 = 12'sd144; // ... && hockey_x(x) - 3 < 145
    localparam logic signed [11:0] XLe171 = 12'sd175; // ... && hockey_x(x) - 3 < 169
    localparam logic signed [11:0] XGe148 = 12'sd145; // Tennis Variant block x 151: hockey_x(x) + 4 > 151
    localparam logic signed [11:0] XLe159 = 12'sd159; // ... && hockey_x(x) - 3 < 157
    localparam logic signed [11:0] XGe172 = 12'sd176; // Tennis Variant block x 175: hockey_x(x) + 4 > 175
    localparam logic signed [11:0] XLe183 = 12'sd191; // ... && hockey_x(x) - 3 < 181
    // ---- end of generated section ----

    // ---- pure arithmetic: sim-rally-math extracts and checks these functions ----
    // hockey_y(y) = 21 + y * 188 / 240 (C++ truncation) for every 12-bit y:
    // floor(|y| * 47 / 60) = floor(|y| * 205347 / 2^18) for |y| <= 2048, since
    // 205347 / 2^18 - 47 / 60 < 1 / (60 * 2048). (Same text in rally_scene.sv.)
    function automatic logic signed [11:0] hockey_y(input logic signed [11:0] y);
        logic [11:0] magnitude, quotient;
        logic [29:0] product;
        magnitude = y[11] ? 12'(-y) : 12'(y);
        product = 30'(magnitude) * 30'd205347;
        quotient = product[29:18];
        return y[11] ? 12'sd21 - $signed(quotient) : 12'sd21 + $signed(quotient);
    endfunction

    // Residues of a 24-bit draw without dividers: 4 = 1 (mod 3), 16 = 1 (mod 5).
    function automatic logic [1:0] mod3(input logic [23:0] value);
        logic [5:0] sum;      // twelve base-4 digits: at most 36
        logic [3:0] fold;     // at most 2 + 3 + 3
        logic [2:0] last;     // at most 2 + 3
        sum = '0;
        for (int i = 0; i < 12; i++) sum = sum + 6'(value[2 * i +: 2]);
        fold = 4'(sum[5:4]) + 4'(sum[3:2]) + 4'(sum[1:0]);
        last = 3'(fold[3:2]) + 3'(fold[1:0]);
        return last >= 3'd3 ? 2'(last - 3'd3) : 2'(last);
    endfunction
    function automatic logic [2:0] mod5(input logic [23:0] value);
        logic [6:0] sum;      // six nibbles: at most 90
        logic [4:0] fold;     // at most 5 + 15
        logic [3:0] last;     // fold[4] set implies fold[3:0] <= 4: at most 15
        sum = '0;
        for (int i = 0; i < 6; i++) sum = sum + 7'(value[4 * i +: 4]);
        fold = 5'(sum[6:4]) + 5'(sum[3:0]);
        last = 4'(fold[4]) + fold[3:0];
        return last == 4'd15 ? 3'd0 : last >= 4'd10 ? 3'(last - 4'd10) : last >= 4'd5 ? 3'(last - 4'd5) : 3'(last);
    endfunction

    // C++ signed division by 2^k (truncation toward zero).
    function automatic logic signed [15:0] div4(input logic signed [15:0] value);
        return (value + (value < 0 ? 16'sd3 : 16'sd0)) >>> 2;
    endfunction
    function automatic logic signed [15:0] div8(input logic signed [15:0] value);
        return (value + (value < 0 ? 16'sd7 : 16'sd0)) >>> 3;
    endfunction
    function automatic logic signed [14:0] div256(input logic signed [14:0] value);
        return (value + (value < 0 ? 15'sd255 : 15'sd0)) >>> 8;
    endfunction

    // ---- end of pure arithmetic ----

    function automatic logic signed [7:0] times_speed(input logic signed [7:0] value);
        return high_speed ? value <<< 1 : value;   // * (high_speed ? 2 : 1)
    endfunction

    // tennis_a_block(color, row, column): 6 x 4 pixels at x 139 / 163 (red, colour 0)
    // or 151 / 175 (green); see block_columns.
    function automatic logic signed [11:0] block_top(input logic color, input logic [2:0] row);
        return 12'(color ? 28 : 44) + 12'({row, 5'd0});   // + row * 32
    endfunction
    // hockey_x(ball_x) + 4 > block.x && hockey_x(ball_x) - 3 < block.x + block.width
    function automatic logic block_columns(input logic signed [11:0] x, input logic color, input logic column);
        case ({color, column})
            2'b00:   return x >= XGe136 && x <= XLe147;   // red, x 139
            2'b01:   return x >= XGe160 && x <= XLe171;   // red, x 163
            2'b10:   return x >= XGe148 && x <= XLe159;   // green, x 151
            default: return x >= XGe172 && x <= XLe183;   // green, x 175
        endcase
    endfunction

    typedef enum logic [4:0] {
        Idle, IceVelocity, Paddles, Serve, ServeRandom1, ServeRandom2, ServeRandom3, Escape, Prepare,
        VolleyNet, VolleyNetRandom, Blocks, BlockPush, BlockFaces, BlockHit, BlockRandom, PingNet,
        Move, Barrier, Inner0, Inner1, Paddle0, Paddle1, Walls, Score, DoScore
    } stage_t;
    stage_t stage;
    assign busy = stage != Idle;

    logic signed [11:0] old_x;
    logic               downward;
    logic               scorer;
    logic signed [14:0] ice_sum0, ice_sum1;        // ice_remainder_ + ice_velocity_, before / 256
    logic signed [7:0]  digital_rem0, digital_rem1; // digital_remainder_
    logic signed [11:0] prev_paddle0, prev_paddle1; // previous_paddles (paddle_y before this step's move)

    // needs_sweep(owner), on the state after the paddles moved
    logic sweep0, sweep1;
    assign sweep0 = human0 && (sensitivity > 9'd100 || (ice && (paddle0_y - prev_paddle0 > 12'sd8 ||
                    paddle0_y - prev_paddle0 < -12'sd8 || ice_velocity0 > 15'sd2048 || ice_velocity0 < -15'sd2048)));
    assign sweep1 = human1 && (sensitivity > 9'd100 || (ice && (paddle1_y - prev_paddle1 > 12'sd8 ||
                    paddle1_y - prev_paddle1 < -12'sd8 || ice_velocity1 > 15'sd2048 || ice_velocity1 < -15'sd2048)));
    logic [4:0]         block_index;               // (color * 6 + row) * 2 + column
    logic               block_hit;                 // Volleyball Variant: a face is crossed
    logic signed [11:0] hit_face, hit_top;
    logic signed [11:0] push_top;                  // Tennis Variant: struck block's y
    logic               push_red;

    // ---- shared conversions of the registered state
    logic signed [11:0] ball_dy;
    logic [31:0]        lcg_next;          // the one LCG multiplier
    logic [1:0]         draw_mod3;         // (random_state_ >> 8) % 3
    logic [2:0]         draw_mod5;         // (random_state_ >> 8) % 5
    assign ball_dy = hockey_y(ball_y);
    assign lcg_next = random_state * 32'd1664525 + 32'd1013904223;
    assign draw_mod3 = mod3(random_state[31:8]);
    assign draw_mod5 = mod5(random_state[31:8]);

    // Next stage after the obstacle sections (volleyball net, Tennis Variant
    // blocks, Volleyball Variant blocks, ping-pong net), in C++ order.
    function automatic stage_t next_obstacle(input stage_t done);
        if (done < VolleyNet && volleyball && !volleyball_a) return VolleyNet;
        if (done < Blocks && tennis_a) return Blocks;
        if (done < BlockFaces && volleyball_a && ball_vx != 0) return BlockFaces;
        if (done < PingNet && ping_pong && ball_vx != 0) return PingNet;
        return Move;
    endfunction

    // obstacle_vy(vy): if (vy != ball_vy) horizontal_rebounds_ = 0; ball_vy = vy;
    // (written inline in each stage as two assignments)

    // ---- paddle_rebound(owner, offset), as a function of the current state.
    // Returns {new horizontal_rebounds, rebound}.
    function automatic logic [9:0] paddle_rebound(input logic owner, input logic signed [11:0] offset);
        logic signed [7:0] speed, rebound, magnitude;
        logic [1:0]        sign, rebounds;
        logic [11:0]       distance;
        speed = high_speed ? 8'sd2 : 8'sd1;
        sign = owner ? displacement1 : displacement0;
        if (movement_rebound && sign != 2'd0) begin
            distance = offset < 0 ? 12'(-offset) : 12'(offset);
            magnitude = distance <= 3 ? 8'sd0 : distance <= 7 ? 8'sd1 : distance <= 14 ? 8'sd2 : 8'sd3;
            rebound = times_speed(sign == 2'd2 ? -magnitude : magnitude);
        end else begin
            rebound = times_speed(offset < -12'sd7 ? -8'sd3 : offset > 12'sd7 ? 8'sd3 : (ball_vy < 0 ? -8'sd2 : 8'sd2));
        end
        rebounds = horizontal_rebounds;
        if (!anti_stalemate || rebound != 0) rebounds = 2'd0;
        else if (rebounds == 2'd2) begin   // ++horizontal_rebounds_ == 3
            rebounds = 2'd0;
            rebound = speed;
        end else rebounds = rebounds + 2'd1;
        return {rebounds, rebound};
    endfunction

    // ---- one paddle (inner or outer), on the registered state.
    //   Inner0/Inner1: the doubles loop (i = 0, 1); Paddle0/Paddle1: the final loop.
    logic signed [11:0] face;
    logic               owner, crosses, overlaps, past, hit, missed_now, back;
    logic signed [11:0] paddle_y_now, offset, paddle_top, visible_top, visible_bottom;
    logic [9:0]         rebound_result;
    always_comb begin
        logic slot;                 // i
        logic inner, is_small;
        logic signed [11:0] prev_y, prev_top, prev_bottom;   // the swept paddle's previous rows
        inner = stage == Inner0 || stage == Inner1;
        slot = stage == Inner1 || stage == Paddle1;
        back = 1'b0;
        if (inner && hockey) begin
            // The swapped inner paddles: i = 0 at hockey_inner_left belongs to player 2.
            owner = !slot;
            face = slot ? (ball_vx > 0 ? HockeyInnerRightFaceR : HockeyInnerRightFaceL)
                        : (ball_vx > 0 ? HockeyInnerLeftFaceR : HockeyInnerLeftFaceL);
            crosses = ball_vx > 0 ? (old_x < face && ball_x >= face) : (ball_vx < 0 && old_x > face && ball_x <= face);
            back = slot ? ball_vx > 0 : ball_vx < 0;
        end else begin
            owner = slot;
            if (inner) face = (slot ? 12'(InnerRight) : 12'(InnerLeft)) + (ball_vx < 0 ? 12'(BallRadius) : -(12'(BallRadius)));
            else if (hockey) face = slot ? HockeyOuterRightFaceR : HockeyOuterLeftFaceL;
            else face = slot ? 12'(FaceRight) : 12'(FaceLeft);
            crosses = slot ? (ball_vx > 0 && old_x <= face && ball_x >= face)
                           : (ball_vx < 0 && old_x >= face && ball_x <= face);
        end
        paddle_y_now = owner ? paddle1_y : paddle0_y;
        is_small = owner ? small_paddle1 : small_paddle0;
        offset = ball_y - paddle_y_now;
        // paddle_visible_top / paddle_visible_bottom, swept from the previous
        // position when needs_sweep(owner): swept_top / swept_bottom
        paddle_top = hockey_y(paddle_y_now) - (is_small ? 12'sd8 : 12'sd16);
        visible_top = paddle_top < FieldTop ? 12'(FieldTop) : paddle_top;
        visible_bottom = paddle_top + (is_small ? 12'sd16 : 12'sd32);
        if (visible_bottom > FieldBottom) visible_bottom = 12'(FieldBottom);
        prev_y = hockey_y(owner ? prev_paddle1 : prev_paddle0);
        prev_top = prev_y - (is_small ? 12'sd8 : 12'sd16);       // paddle_pixels / 2
        prev_bottom = prev_y + (is_small ? 12'sd8 : 12'sd16);
        if ((owner ? sweep1 : sweep0) && prev_top < visible_top) visible_top = prev_top < FieldTop ? 12'(FieldTop) : prev_top;
        if ((owner ? sweep1 : sweep0) && prev_bottom > visible_bottom)
            visible_bottom = prev_bottom > FieldBottom ? 12'(FieldBottom) : prev_bottom;
        overlaps = ball_dy + 12'sd3 > visible_top && ball_dy - 12'sd2 < visible_bottom;
        past = slot ? old_x < face : old_x > face;   // outer: ball still in front, clear the miss
        missed_now = past ? 1'b0 : (slot ? missed1 : missed0);
        if (!spawning && crosses && !overlaps) missed_now = 1'b1;
        hit = inner ? (crosses && overlaps) : (!spawning && crosses && overlaps && !missed_now);
        rebound_result = paddle_rebound(owner, offset);
    end

    // ---- Tennis Variant / Volleyball Variant: the block at block_index.
    logic               blk_color, blk_column, blk_red, blk_overlaps, blk_rows;
    logic [2:0]         blk_row;
    logic signed [11:0] blk_top, blk_face;
    always_comb begin
        logic [3:0] in_colour;   // index within the colour: row * 2 + column
        blk_color = block_index >= 5'd12;
        in_colour = 4'(blk_color ? block_index - 5'd12 : block_index);
        blk_row = in_colour[3:1];
        blk_column = in_colour[0];
        blk_red = !blk_color;
        blk_top = block_top(blk_color, blk_row);
        blk_rows = !(ball_dy + 12'sd3 <= blk_top || ball_dy - 12'sd2 >= blk_top + 12'sd4);
        blk_overlaps = blk_rows && block_columns(ball_x, blk_color, blk_column);
        blk_face = blk_red ? (blk_column ? BlockFaceRed1 : BlockFaceRed0) : (blk_column ? BlockFaceGreen1 : BlockFaceGreen0);
    end

    // ---- paddle movement
    function automatic logic signed [1:0] direction(input logic up, input logic down);
        return down && !up ? 2'sd1 : (up && !down ? -2'sd1 : 2'sd0);
    endfunction

    // Ice: ice_velocity_ += (target - v) / (target ? 4 : 8); stop when slow and released.
    // A human's target is dir * 2048 * sensitivity / 100 (truncated): (s * 5243) >> 8 is
    // 2048 * s / 100 for every valid s (sim/tennis_test.cpp).
    function automatic logic signed [14:0] ice_velocity(input logic signed [14:0] v, input logic signed [1:0] dir,
                                                        input logic human, input logic [8:0] sens);
        logic signed [15:0] target, change;
        logic signed [15:0] next;
        logic [21:0] scaled;
        scaled = 22'(sens) * 22'd5243;
        target = dir == 2'sd0 ? 16'sd0 : (human ? 16'(scaled[21:8]) : 16'sd1024);   // dir * speed * 256 (* s / 100)
        if (dir < 0) target = -target;
        change = target != 0 ? div4(target - 16'(v)) : div8(target - 16'(v));
        next = 16'(v) + change;
        if (target == 0 && next > -16'sd4 && next < 16'sd4) next = 16'sd0;
        return 15'(next);
    endfunction

    function automatic logic signed [11:0] clamp_paddle(input logic signed [11:0] next, input logic is_small);
        logic signed [11:0] low, high;
        low = is_small ? SmallPaddleMin : PaddleMin;
        high = is_small ? SmallPaddleMax : PaddleMax;
        return next < low ? low : (next > high ? high : next);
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

    function automatic logic [1:0] displacement_sign(input logic signed [11:0] old_y, input logic signed [11:0] new_y,
                                                     input logic [1:0] previous);
        return new_y == old_y ? previous : (new_y > old_y ? 2'd1 : 2'd2);
    endfunction

    always_ff @(posedge clk) begin
        if (reset) begin
            stage <= Idle;
            paddle0_y <= 12'(Height / 2);
            paddle1_y <= 12'(Height / 2);
            ball_x <= '0;
            ball_y <= '0;
            ball_vx <= '0;
            ball_vy <= '0;
            score0 <= '0;
            score1 <= '0;
            winner_set <= 1'b0;
            winner <= 1'b0;
            serve_wait <= 8'(ServeDelay);
            hockey_barrier_closed <= 1'b0;
            sounds <= '0;
            hits <= '0;
            random_state <= 32'd1;
            horizontal_rebounds <= '0;
            missed0 <= 1'b0;
            missed1 <= 1'b0;
            spawning <= 1'b0;
            serving_side <= 1'b0;
            serve_vx <= '0;
            serve_vy <= '0;
            previous_trajectory <= 1'b0;
            displacement0 <= '0;
            displacement1 <= '0;
            ice_velocity0 <= '0;
            ice_velocity1 <= '0;
            ice_remainder0 <= '0;
            ice_remainder1 <= '0;
            scoring_side <= 1'b0;
            last_block_set <= 1'b0;
            last_block <= '0;
            block_collision_speed <= '0;
            block_bounces <= '0;
            old_x <= '0;
            downward <= 1'b0;
            scorer <= 1'b0;
            ice_sum0 <= '0;
            ice_sum1 <= '0;
            digital_rem0 <= '0;
            digital_rem1 <= '0;
            prev_paddle0 <= 12'(Height / 2);
            prev_paddle1 <= 12'(Height / 2);
            block_index <= '0;
            block_hit <= 1'b0;
            hit_face <= '0;
            hit_top <= '0;
            push_top <= '0;
            push_red <= 1'b0;
        end else begin
            case (stage)
                Idle: begin
                    // set_anti_stalemate(false) clears the count, and nothing sets it while disabled.
                    if (!anti_stalemate) horizontal_rebounds <= '0;
                    if (clear_ice) begin
                        ice_velocity0 <= '0;
                        ice_velocity1 <= '0;
                        ice_remainder0 <= '0;
                        ice_remainder1 <= '0;
                    end
                    if (step) begin
                        sounds <= '0;
                        hits <= '0;
                        // if (state_.winner != -1) return sound_none;
                        if (!winner_set) stage <= ice ? IceVelocity : Paddles;
                    end
                end

                // Ice hockey: new velocity and remainder + velocity, per player.
                IceVelocity: begin
                    logic signed [14:0] v0, v1;
                    v0 = ice_velocity(ice_velocity0, direction(up0, down0), human0, sensitivity);
                    v1 = ice_velocity(ice_velocity1, direction(up1, down1), human1, sensitivity);
                    ice_velocity0 <= v0;
                    ice_velocity1 <= v1;
                    ice_sum0 <= 15'(ice_remainder0) + v0;
                    ice_sum1 <= 15'(ice_remainder1) + v1;
                    stage <= Paddles;
                end

                Paddles: begin
                    logic signed [11:0] new0, new1, move0, move1;
                    logic signed [14:0] whole0, whole1;
                    logic [15:0] motion0, motion1;
                    // movement = ice_remainder_ / 256; ice_remainder_ %= 256 (C++ truncation)
                    whole0 = div256(ice_sum0);
                    whole1 = div256(ice_sum1);
                    if (ice) begin
                        move0 = 12'(whole0);
                        move1 = 12'(whole1);
                    end else begin
                        // human: digital_motion(direction, 8, sensitivity, digital_remainder_);
                        // computer: direction * 4 (digital_remainder_ kept)
                        motion0 = digital_motion(direction(up0, down0), 5'd8, sensitivity, digital_rem0);
                        motion1 = digital_motion(direction(up1, down1), 5'd8, sensitivity, digital_rem1);
                        move0 = human0 ? 12'($signed(motion0[15:8])) : 12'(direction(up0, down0)) * 12'sd4;
                        move1 = human1 ? 12'($signed(motion1[15:8])) : 12'(direction(up1, down1)) * 12'sd4;
                        if (human0) digital_rem0 <= $signed(motion0[7:0]);
                        if (human1) digital_rem1 <= $signed(motion1[7:0]);
                    end
                    prev_paddle0 <= paddle0_y;
                    prev_paddle1 <= paddle1_y;
                    new0 = clamp_paddle(paddle0_y + move0, small_paddle0);
                    new1 = clamp_paddle(paddle1_y + move1, small_paddle1);
                    if (ice) begin
                        if ((new0 == (small_paddle0 ? SmallPaddleMin : PaddleMin) && ice_velocity0 < 0) ||
                            (new0 == (small_paddle0 ? SmallPaddleMax : PaddleMax) && ice_velocity0 > 0)) begin
                            ice_velocity0 <= '0;
                            ice_remainder0 <= '0;
                        end else ice_remainder0 <= 9'(ice_sum0 - (whole0 <<< 8));
                        if ((new1 == (small_paddle1 ? SmallPaddleMin : PaddleMin) && ice_velocity1 < 0) ||
                            (new1 == (small_paddle1 ? SmallPaddleMax : PaddleMax) && ice_velocity1 > 0)) begin
                            ice_velocity1 <= '0;
                            ice_remainder1 <= '0;
                        end else ice_remainder1 <= 9'(ice_sum1 - (whole1 <<< 8));
                    end
                    displacement0 <= displacement_sign(paddle0_y, new0, displacement0);
                    displacement1 <= displacement_sign(paddle1_y, new1, displacement1);
                    paddle0_y <= new0;
                    paddle1_y <= new1;
                    stage <= serve_wait != 0 ? Serve : Escape;
                end

                // if (state_.serve_wait) { ...; if (--serve_wait == 0) hockey_serve(); return; }
                Serve: begin
                    horizontal_rebounds <= '0;
                    serve_wait <= serve_wait - 8'd1;
                    stage <= Idle;
                    if (serve_wait == 8'd1) begin
                        // hockey_serve()
                        ball_x <= serving_side ? 12'sd286 : 12'sd35;
                        ball_y <= serving_side ? paddle1_y : paddle0_y;
                        spawning <= !hockey && !volleyball;   // tennis_spawning_
                        if (previous_trajectory) begin
                            logic signed [7:0] speed;
                            speed = serve_vx != 0 ? (serve_vx < 0 ? -serve_vx : serve_vx) : (high_speed ? 8'sd8 : 8'sd4);
                            ball_vx <= serving_side ? -speed : speed;
                            ball_vy <= serve_vy;
                        end else begin
                            random_state <= lcg_next;  // consume the original position draw
                            stage <= ServeRandom1;
                        end
                    end
                end
                ServeRandom1: begin
                    random_state <= lcg_next;
                    downward <= lcg_next[8];  // (next >> 8) % 2
                    ball_vx <= times_speed(serving_side ? -8'sd4 : 8'sd4);
                    stage <= ServeRandom2;
                end
                ServeRandom2: begin
                    random_state <= lcg_next;
                    stage <= ServeRandom3;
                end
                ServeRandom3: begin
                    logic [2:0] mod6;
                    logic [7:0] magnitude;
                    // draw % 6 from draw % 2 and draw % 3
                    mod6 = draw_mod3[0] == random_state[8] ? 3'(draw_mod3) : 3'(draw_mod3) + 3'd3;
                    // max_slope = downward && serving_side_ == 1 ? 6 : 4
                    magnitude = 8'd1 + ((downward && serving_side) ? 8'(mod6) : 8'(random_state[9:8]));
                    ball_vy <= times_speed(8'(magnitude));
                    stage <= Idle;
                end

                // Hockey can also escape vertically after entering the scoring side.
                Escape: begin
                    if (hockey && (ball_dy + 12'sd3 <= 0 || ball_dy - 12'sd2 >= 12'(Height))) begin
                        scorer <= 1'b0;
                        stage <= DoScore;
                    end else stage <= Prepare;
                end

                Prepare: begin
                    if (spawning && ball_x >= XGe75 && ball_x <= XLe200) spawning <= 1'b0;
                    old_x <= ball_x;
                    if (hockey && (ball_x <= XLe38 || ball_x >= XGe282)) scoring_side <= 1'b1;
                    block_index <= '0;
                    block_hit <= 1'b0;
                    hit_face <= ball_vx > 0 ? 12'sd321 : -12'sd1;
                    stage <= next_obstacle(Prepare);
                end

                // Volleyball Original net: 635 <= 4 * hockey_x(old_x) <= 645
                VolleyNet: begin
                    if (old_x >= XGe159 && old_x <= XLe161) begin
                        random_state <= lcg_next;
                        sounds <= sounds | SoundWall;
                        stage <= VolleyNetRandom;
                    end else stage <= next_obstacle(VolleyNet);
                end
                VolleyNetRandom: begin
                    // if ((random_state_ >> 8) % 10u != 0) obstacle_vy(-ball_vy);
                    if ((random_state[8] || draw_mod5 != 3'd0) && ball_vy != 0) begin
                        ball_vy <= -ball_vy;
                        horizontal_rebounds <= '0;
                    end
                    stage <= next_obstacle(VolleyNet);
                end

                // Tennis Variant blocks, one per clock in C++ order.
                Blocks: begin
                    logic bounce;
                    bounce = blk_overlaps && ((blk_red && ball_vy > 0) || (!blk_red && ball_vy < 0));
                    if (blk_overlaps) begin
                        if (!last_block_set || last_block != block_index || block_collision_speed != ball_vy) begin
                            sounds <= sounds | SoundWall;
                            last_block_set <= 1'b1;
                            last_block <= block_index;
                            block_collision_speed <= ball_vy;
                        end
                        if (bounce) begin
                            ball_vy <= -ball_vy;           // obstacle_vy(-vy), vy != 0
                            horizontal_rebounds <= '0;
                            push_top <= blk_top;
                            push_red <= blk_red;
                        end
                    end
                    if (bounce) stage <= BlockPush;
                    else if (block_index == 5'd23) stage <= next_obstacle(Blocks);
                    else block_index <= block_index + 5'd1;
                end
                // Place the rendered ball immediately outside the struck face:
                //   red:   while (hockey_y(ball_y) + 3 > block.y) --ball_y;
                //   green: while (hockey_y(ball_y) - 2 < block.y + block.height) ++ball_y;
                BlockPush: begin
                    if (push_red && ball_dy + 12'sd3 > push_top) ball_y <= ball_y - 12'sd1;
                    else if (!push_red && ball_dy - 12'sd2 < push_top + 12'sd4) ball_y <= ball_y + 12'sd1;
                    else if (block_index == 5'd23) stage <= next_obstacle(Blocks);
                    else begin
                        block_index <= block_index + 5'd1;
                        stage <= Blocks;
                    end
                end

                // Volleyball Variant: the first crossed block face in travel order.
                BlockFaces: begin
                    if (blk_red == (ball_vx < 0) && blk_rows) begin
                        if (ball_vx > 0 ? (ball_x <= blk_face && ball_x + 12'(ball_vx) >= blk_face && blk_face < hit_face)
                                        : (ball_x >= blk_face && ball_x + 12'(ball_vx) <= blk_face && blk_face > hit_face)) begin
                            block_hit <= 1'b1;
                            hit_face <= blk_face;
                            hit_top <= blk_top;
                        end
                    end
                    if (block_index == 5'd23) stage <= BlockHit;
                    else block_index <= block_index + 5'd1;
                end
                BlockHit: begin
                    if (!block_hit) stage <= next_obstacle(BlockFaces);
                    else begin
                        logic signed [7:0]  speed, vy;
                        logic signed [11:0] d;
                        ball_x <= 12'sd2 * hit_face - ball_x;
                        speed = ball_vx < 0 ? -ball_vx : ball_vx;
                        if (block_bounces < 4'd10) begin
                            // directed: table from the simulator's tan/lround expression
                            d = ball_dy - hit_top + 12'sd2;
                            vy = block_slope(speed[3:0], d[2:0]);
                            if (vy != ball_vy) horizontal_rebounds <= '0;
                            ball_vy <= vy;
                            block_bounces <= block_bounces + 4'd1;
                            ball_vx <= -ball_vx;
                            sounds <= sounds | SoundPaddle;
                            stage <= ping_pong ? PingNet : Move;   // next_obstacle(BlockFaces); ball_vx != 0
                        end else begin
                            random_state <= lcg_next;
                            stage <= BlockRandom;
                        end
                    end
                end
                BlockRandom: begin
                    logic [23:0]       choice;
                    logic signed [7:0] speed, vy;
                    choice = random_state[31:8];
                    speed = ball_vx < 0 ? -ball_vx : ball_vx;
                    // (choice % 3 - 1) * speed
                    if (ball_vy == 0) vy = draw_mod3 == 2'd0 ? -speed : (draw_mod3 == 2'd1 ? 8'sd0 : speed);
                    else if (!choice[0]) vy = -ball_vy;
                    else vy = 8'sd0;
                    if (vy != ball_vy) horizontal_rebounds <= '0;
                    ball_vy <= vy;
                    if (block_bounces < 4'd10) block_bounces <= block_bounces + 4'd1;
                    ball_vx <= -ball_vx;
                    sounds <= sounds | SoundPaddle;
                    stage <= ping_pong ? PingNet : Move;
                end

                // Ping-pong net: solid lower part reflects, the upper part only turns the ball down.
                PingNet: begin
                    logic signed [11:0] net_face, next_x;
                    logic               net_crosses;
                    next_x = old_x + 12'(ball_vx);
                    net_face = ball_vx > 0 ? NetLeftFace : NetRightFace;
                    net_crosses = ball_vx > 0 ? (old_x < NetLeftFace && next_x >= NetLeftFace)
                                              : (old_x > NetRightFace && next_x <= NetRightFace);
                    if (net_crosses && ball_dy + 12'sd3 >= 12'sd155) begin
                        ball_x <= 12'sd2 * net_face - ball_x;
                        ball_vx <= -ball_vx;
                        sounds <= sounds | SoundWall;
                    end else if (ball_dy + 12'sd3 < 12'sd155 &&
                                 ((old_x <= XLe160 && next_x >= XGe160) || (old_x >= XGe160 && next_x <= XLe160))) begin
                        if (ball_vy < 0) begin
                            ball_vy <= -ball_vy;
                            horizontal_rebounds <= '0;
                        end
                        sounds <= sounds | SoundWall;
                    end
                    stage <= Move;
                end

                Move: begin
                    logic signed [11:0] x, y;
                    logic signed [7:0]  vy;
                    x = ball_x + 12'(ball_vx);
                    y = ball_y + 12'(ball_vy);
                    vy = ball_vy;
                    if (!scoring_side && ((y < BallRadius && ball_vy < 0) || (y > Height - BallRadius && ball_vy > 0))) begin
                        y = y < BallRadius ? 12'(2 * BallRadius) - y : 12'(2 * (Height - BallRadius)) - y;
                        vy = -ball_vy;              // obstacle_vy(-vy): vy changes, so the count resets
                        horizontal_rebounds <= '0;
                        sounds <= sounds | SoundWall;
                    end
                    ball_x <= x;
                    ball_y <= y;
                    ball_vy <= vy;
                    if (hockey_a) stage <= Barrier;
                    else if (doubles && (hockey || !spawning)) stage <= Inner0;
                    else stage <= Paddle0;
                end

                // Hockey Variant barrier: solid except the open middle gap.
                Barrier: begin
                    logic barrier_crosses;
                    logic signed [11:0] barrier_face;
                    barrier_face = ball_vx > 0 ? NetLeftFace : NetRightFace;
                    barrier_crosses = ball_vx > 0 ? (old_x < NetLeftFace && ball_x >= NetLeftFace)
                                                  : (ball_vx < 0 && old_x > NetRightFace && ball_x <= NetRightFace);
                    if (barrier_crosses && (hockey_barrier_closed || ball_dy - 12'sd2 <= 12'sd68 || ball_dy + 12'sd3 >= 12'sd155)) begin
                        ball_x <= 12'sd2 * barrier_face - ball_x;
                        ball_vx <= -ball_vx;
                        hockey_barrier_closed <= 1'b0;
                        sounds <= sounds | SoundWall;
                    end
                    stage <= doubles && (hockey || !spawning) ? Inner0 : Paddle0;
                end

                // Doubles inner paddles; the first hit ends the loop.
                Inner0, Inner1: begin
                    if (hit) begin
                        if (hockey && back) begin
                            ball_vy <= -ball_vy;    // direct assignment, not obstacle_vy
                        end else begin
                            ball_x <= 12'sd2 * face - ball_x;
                            ball_vx <= -ball_vx;
                            ball_vy <= $signed(rebound_result[7:0]);
                            horizontal_rebounds <= rebound_result[9:8];
                            if (volleyball_a && !hockey) block_bounces <= '0;
                        end
                        sounds <= sounds | SoundPaddle;
                        hits <= hits | (owner ? 2'b10 : 2'b01);
                        stage <= Paddle0;
                    end else stage <= stage == Inner0 ? Inner1 : Paddle0;
                end

                Paddle0, Paddle1: begin
                    if (stage == Paddle0) missed0 <= missed_now; else missed1 <= missed_now;
                    if (hit) begin
                        ball_x <= 12'sd2 * face - ball_x;
                        ball_vx <= -ball_vx;
                        ball_vy <= $signed(rebound_result[7:0]);
                        horizontal_rebounds <= rebound_result[9:8];
                        if (volleyball_a) block_bounces <= '0;
                        sounds <= sounds | SoundPaddle;
                        hits <= hits | (stage == Paddle0 ? 2'b01 : 2'b10);
                    end
                    stage <= stage == Paddle0 ? Paddle1 : (hockey ? Walls : Score);
                end

                // Hockey side walls outside the goal mouth.
                Walls: begin
                    if (!scoring_side && (ball_y - 12'(BallRadius) < GoalTop || ball_y + 12'(BallRadius) > GoalBottom)) begin
                        if (ball_vx < 0 && old_x >= WallLeft && ball_x <= WallLeft) begin
                            ball_x <= 12'(2 * WallLeft) - ball_x;
                            ball_vx <= -ball_vx;
                            if (hockey_a) hockey_barrier_closed <= 1'b1;
                            sounds <= sounds | SoundWall;
                        end else if (ball_vx > 0 && old_x <= WallRight && ball_x >= WallRight) begin
                            ball_x <= 12'(2 * WallRight) - ball_x;
                            ball_vx <= -ball_vx;
                            if (hockey_a) hockey_barrier_closed <= 1'b1;
                            sounds <= sounds | SoundWall;
                        end
                    end
                    stage <= Score;
                end

                // if (hockey && (moved_y + 3 <= 0 || moved_y - 2 >= height)) score(0);
                // else if (display_x + 4 <= 0 || display_x - 3 >= width) score(display_x < 0 ? 1 : 0);
                Score: begin
                    if (hockey && (ball_dy + 12'sd3 <= 0 || ball_dy - 12'sd2 >= 12'(Height))) begin
                        scorer <= 1'b0;
                        stage <= DoScore;
                    end else if (ball_x <= XLeM4 || ball_x >= XGe323) begin
                        scorer <= ball_x <= XLeM1;
                        stage <= DoScore;
                    end else stage <= Idle;
                end

                DoScore: begin
                    logic [7:0] points;
                    points = scorer ? score1 : score0;
                    if (points != 8'hff) points = points + 8'd1;
                    if (scorer) score1 <= points; else score0 <= points;
                    horizontal_rebounds <= '0;
                    missed0 <= 1'b0;
                    missed1 <= 1'b0;
                    block_bounces <= '0;
                    scoring_side <= 1'b0;
                    if (!endless && points >= winning_score) begin
                        winner_set <= 1'b1;
                        winner <= scorer;
                        ball_vx <= '0;
                        ball_vy <= '0;
                        sounds <= sounds | SoundPoint | SoundWin;
                    end else begin
                        serving_side <= scorer;
                        serve_vx <= ball_vx;
                        serve_vy <= ball_vy;
                        previous_trajectory <= 1'b1;
                        ball_vx <= '0;
                        ball_vy <= '0;
                        serve_wait <= 8'(ServeDelay);
                        spawning <= 1'b0;
                        sounds <= sounds | SoundPoint;
                    end
                    stage <= Idle;
                end

                default: stage <= Idle;
            endcase
        end
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_ld) begin
            ball_vx <= ss_d[7:0];
            ball_vy <= ss_d[15:8];
            ball_x <= ss_d[27:16];
            ball_y <= ss_d[39:28];
            block_bounces <= ss_d[43:40];
            block_collision_speed <= ss_d[51:44];
            block_hit <= ss_d[52:52];
            block_index <= ss_d[57:53];
            digital_rem0 <= ss_d[65:58];
            digital_rem1 <= ss_d[73:66];
            displacement0 <= ss_d[75:74];
            displacement1 <= ss_d[77:76];
            downward <= ss_d[78:78];
            hit_face <= ss_d[90:79];
            hit_top <= ss_d[102:91];
            hits <= ss_d[104:103];
            hockey_barrier_closed <= ss_d[105:105];
            horizontal_rebounds <= ss_d[107:106];
            ice_remainder0 <= ss_d[116:108];
            ice_remainder1 <= ss_d[125:117];
            ice_sum0 <= ss_d[140:126];
            ice_sum1 <= ss_d[155:141];
            ice_velocity0 <= ss_d[170:156];
            ice_velocity1 <= ss_d[185:171];
            last_block <= ss_d[190:186];
            last_block_set <= ss_d[191:191];
            missed0 <= ss_d[192:192];
            missed1 <= ss_d[193:193];
            old_x <= ss_d[205:194];
            paddle0_y <= ss_d[217:206];
            paddle1_y <= ss_d[229:218];
            prev_paddle0 <= ss_d[241:230];
            prev_paddle1 <= ss_d[253:242];
            previous_trajectory <= ss_d[254:254];
            push_red <= ss_d[255:255];
            push_top <= ss_d[267:256];
            random_state <= ss_d[299:268];
            score0 <= ss_d[307:300];
            score1 <= ss_d[315:308];
            scorer <= ss_d[316:316];
            scoring_side <= ss_d[317:317];
            serve_vx <= ss_d[325:318];
            serve_vy <= ss_d[333:326];
            serve_wait <= ss_d[341:334];
            serving_side <= ss_d[342:342];
            sounds <= ss_d[346:343];
            spawning <= ss_d[347:347];
            stage <= stage_t'(ss_d[352:348]);
            winner <= ss_d[353:353];
            winner_set <= ss_d[354:354];
        end
        // END save state
    end
    // BEGIN save state chain (tools/gen_savestate.py)
    assign ss_q[354:0] = {winner_set, winner, stage, spawning, sounds, serving_side, serve_wait, serve_vy, serve_vx,
        scoring_side, scorer, score1, score0, random_state, push_top, push_red,
        previous_trajectory, prev_paddle1, prev_paddle0, paddle1_y, paddle0_y, old_x, missed1,
        missed0, last_block_set, last_block, ice_velocity1, ice_velocity0, ice_sum1, ice_sum0,
        ice_remainder1, ice_remainder0, horizontal_rebounds, hockey_barrier_closed, hits, hit_top,
        hit_face, downward, displacement1, displacement0, digital_rem1, digital_rem0, block_index,
        block_hit, block_collision_speed, block_bounces, ball_y, ball_x, ball_vy, ball_vx};
    // END save state chain
endmodule
