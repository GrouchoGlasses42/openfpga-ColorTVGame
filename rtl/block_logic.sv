// Block Kuzushi game logic (simulator content ID 16): a port of the simulator's
// BlockKuzushi (block_kuzushi.h / block_kuzushi.cpp) plus its per-frame glue in
// core.cpp:
//
//   block.step(controls.block_direction(), pressed & (A | Y), test_infinite_lives,
//              controls.block_axis(), analog_sensitivity, digital_sensitivity)
//
// modelled for the digital D-pad path at the D-pad sensitivity `sensitivity`
// (digital_motion with a remainder; above 100 the paddle is swept from its
// previous x for the ball check), no analog stick and no infinite lives. One `step`
// pulse runs one BlockKuzushi::step(): a short sequence of clocked stages, one
// per section of the C++ function; the ball's pixel-by-pixel loop runs one
// stage per pixel move (at most 4 iterations of 4 stages each per frame).
//
// One instance serves both the real match and the menu preview (ctg::Demo's
// `block`, demo.cpp Demo::step for id 16): with demo_mode = 1 a `step` is
//   if (changed_game (demo_new) || finished) block.reset();   // 3 balls
//   delta = ball_x + block_ball_width / 2 - (paddle_x + paddle_width / 2);
//   block.step((delta > 2) - (delta < -2), serving);           // serve = level
// The two never run at the same time; the real match's previous_score, the
// only state that survives a preview, is saved by the session and restored
// with previous_mode 3 at START (core.cpp block.prepare(block_balls())).
//
// Commands: `reset` (1 clock, busy stays low; outputs valid on the next clock)
// and `step` (busy high until done, at most ~22 clocks). step is ignored while
// busy; reset is accepted at any time.
//
// Units, names and rules follow block_kuzushi.h; comments quote the C++ where
// the translation is not obvious. Verified frame by frame against
// BlockKuzushi::step and Renderer::render_block in sim/block_test.cpp.
module block_logic (
    // BEGIN save state ports (tools/gen_savestate.py)
    input  logic           ss_ld,   // load the chain from ss_d this clock
    input  logic [ 256:0]  ss_d,
    output logic [ 256:0]  ss_q,
    // END save state ports
    input  logic               clk,
    input  logic               reset,          // start a match (see previous_mode), synchronous
    input  logic               step,           // one-cycle pulse: run BlockKuzushi::step()
    input  logic               demo_mode,      // level: steps are preview steps (Demo::step(16))
    input  logic               demo_new,       // level, sampled with step in demo_mode: Demo's
                                               // changed_game (block.reset() before the step)
    output logic               busy,
    input  logic [8:0]         sensitivity,    // D-pad sensitivity (25..400); preview steps use 100
    output logic signed [7:0]  digital_remainder,  // the match's digital_remainder_ (for the tests)

    // Held buttons (CONVENTIONS.md): bit 2 left, 3 right; direction = right - left
    // (controls.cpp block_direction). pressed0[4] = A or Y newly pressed this
    // frame (core.cpp pressed & (A | Y)): the serve. Both unused in demo_mode.
    input  logic [7:0]         buttons0,
    input  logic [7:0]         pressed0,
    input  logic [7:0]         buttons1,       // unused: one-player game

    // Options, sampled at reset.
    // BALLS (core.cpp block_balls() = 3 + 2 * block_balls_index):
    //   0 = 3 balls (simulator default), 1 = 5 balls, 2 = 7 balls, 3 = 3 balls.
    input  logic [1:0]         balls_option,
    // What happens to the "previous score" display at reset:
    //   0 = clear:    fresh BlockKuzushi{} + prepare(): previous_score = 0
    //                 (core.cpp select_game; use at power-on).
    //   1 = keep:     prepare(): previous_score unchanged (core.cpp "Start").
    //   2 = retry:    reset(): previous_score = score (core.cpp result/pause
    //                 "Retry"/"Exit"; use when a new match follows a played one).
    //   3 = restore:  prepare() with previous_score = previous_in (core.cpp
    //                 "Start" after a preview ran on this instance; previous_in /
    //                 previous_bcd_in = previous_score / previous_bcd saved by the
    //                 session after the real match's last reset).
    input  logic [1:0]         previous_mode,
    input  logic [15:0]        previous_in,
    input  logic [11:0]        previous_bcd_in,  // previous_in % 1000 in BCD (as previous_bcd)

    // BlockKuzushiState
    output logic [83:0]        bricks,         // bit row * 14 + col; row 0 at the top
    output logic signed [10:0] paddle_x,
    output logic signed [10:0] ball_x, ball_y,
    output logic [4:0]         paddle_width,   // 24, or 12 after the ball touches the ceiling
    output logic signed [3:0]  ball_vx, ball_vy,
    output logic [15:0]        score, previous_score,
    output logic [2:0]         balls_remaining,
    output logic [1:0]         banks_cleared,
    output logic               serving, finished, cleared, rebuild_pending,

    // Per-step results, valid from the end of a step until the next one.
    output logic [3:0]         events,         // core.cpp sound events: 1 wall, 2 paddle, 4 point, 8 win
                                               // (Audio::trigger_game(events, false, ball_x) when non-zero)
    output logic               paddle_hit,     // step() return value (core.cpp: pulse_rumble)

    // score % 1000 and previous_score % 1000 as three BCD digits (hundreds in
    // [11:8]), for block_render.
    output logic [11:0]        score_bcd, previous_bcd,

    // Private BlockKuzushi members, exposed for the frame-by-frame comparison.
    // (infinite_wait_ and analog_remainder_ stay 0 on this path.)
    output logic               first_serve_pending, first_flight, passing_bank,
    output logic               feint_active, feint_eligible,
    output logic [1:0]         speed_level,
    output logic               speed_x_fraction, speed_y_fraction,
    output logic [1:0]         feint_x_fraction,
    output logic               feint_y_fraction,
    output logic [1:0]         first_flight_fraction
);
    // block_kuzushi.h constants
    localparam int FieldLeft = 32, FieldTop = 16, FieldWidth = 256, FieldHeight = 240;
    localparam int FieldRight = FieldLeft + FieldWidth;                 // 288
    localparam int Columns = 14, Rows = 6;
    localparam int BrickWidth = 14, BrickHeight = 6, BrickPitch = 18, RowPitch = 8;
    localparam int BankLeft = 36, BankTop = 42;                         // block_bank_left / top
    localparam int BankBottom = BankTop + (Rows - 1) * RowPitch + BrickHeight; // 88
    localparam int PaddleWidth = 24, PaddleHeight = 4, PaddleY = 218;
    localparam int BallWidth = 6, BallHeight = 4;
    localparam int ServeBallY = FieldTop + 2;                           // field_top + block_cell

    localparam logic [3:0] SoundWall = 4'd1, SoundPaddle = 4'd2, SoundPoint = 4'd4, SoundWin = 4'd8;

    typedef enum logic [3:0] {
        Idle, Prep, Paddle, Speed, Feint, MoveX, CheckX, MoveY, CheckY, Finish
    } stage_t;
    stage_t stage;
    assign busy = stage != Idle;

    // ---- per-step working registers
    logic               serve_now, left_now, right_now;
    logic [4:0]         pw;                 // const int paddle_width = state_.paddle_width
    logic [2:0]         horizontal, vertical, steps, iteration;
    logic [3:0]         x_progress, y_progress;
    logic [15:0]        before_score;
    logic               before_serving, before_finished;
    logic signed [3:0]  before_vx, before_vy;

    // ---- hit_brick(), on the registered ball position: the first present brick
    // in row-major order that overlaps the ball. Columns and rows overlap
    // independently: overlaps(x, y, 6, 4, bx, by, 14, 6).
    logic [Columns-1:0] column_overlap;
    logic [Rows-1:0]    row_overlap;
    logic               brick_found;
    logic [6:0]         brick_index;
    logic [2:0]         brick_row;
    logic [83:0]        bricks_after;
    logic               bank_empty_after;
    always_comb begin
        for (int c = 0; c < Columns; ++c)
            column_overlap[c] = ball_x < 11'(BankLeft + c * BrickPitch + BrickWidth) &&
                                ball_x + 11'sd6 > 11'(BankLeft + c * BrickPitch);
        for (int r = 0; r < Rows; ++r)
            row_overlap[r] = ball_y < 11'(BankTop + r * RowPitch + BrickHeight) &&
                             ball_y + 11'sd4 > 11'(BankTop + r * RowPitch);
        brick_found = 1'b0;
        brick_index = '0;
        brick_row = '0;
        for (int r = 0; r < Rows; ++r)
            for (int c = 0; c < Columns; ++c)
                if (!brick_found && bricks[r * Columns + c] && row_overlap[r] && column_overlap[c]) begin
                    brick_found = 1'b1;
                    brick_index = 7'(r * Columns + c);
                    brick_row = 3'(r);
                end
        bricks_after = bricks & ~(84'd1 << brick_index);
        bank_empty_after = bricks_after == '0;
    end

    // score += row < 2 ? 8 : row < 4 ? 4 : 2, also in BCD (mod 1000).
    logic [3:0]  brick_points;
    logic [11:0] score_bcd_after;
    always_comb begin
        logic [4:0] ones;
        logic [3:0] tens, hundreds;
        brick_points = brick_row < 3'd2 ? 4'd8 : brick_row < 3'd4 ? 4'd4 : 4'd2;
        ones = 5'(score_bcd[3:0]) + 5'(brick_points);
        tens = score_bcd[7:4];
        hundreds = score_bcd[11:8];
        if (ones >= 5'd10) begin
            ones = ones - 5'd10;
            if (tens == 4'd9) begin
                tens = 4'd0;
                hundreds = hundreds == 4'd9 ? 4'd0 : hundreds + 4'd1;
            end else tens = tens + 4'd1;
        end
        score_bcd_after = {hundreds, tens, ones[3:0]};
    end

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

    // ---- paddle movement: digital_motion(direction, 3, sensitivity, digital_remainder_)
    logic signed [7:0]  digital_rem;        // digital_remainder_ (the match's; the preview's stays 0 in effect)
    assign digital_remainder = digital_rem;
    logic signed [10:0] prev_x;             // previous_paddle_x
    logic [8:0]         sens;
    logic [15:0]        motion;
    assign sens = demo_mode ? 9'd100 : sensitivity;
    logic signed [10:0] paddle_min, paddle_max, paddle_moved, serve_ball_x;
    always_comb begin
        logic signed [10:0] next;
        // paddle_min_x = field_left + w / 8 - w; paddle_max_x = field_left + field_width - w / 8
        paddle_min = 11'(FieldLeft) + 11'(pw >> 3) - 11'(pw);
        paddle_max = 11'(FieldRight) - 11'(pw >> 3);
        motion = digital_motion(right_now && !left_now ? 2'sd1 : left_now && !right_now ? -2'sd1 : 2'sd0, 5'd3, sens, digital_rem);
        next = paddle_x + 11'($signed(motion[15:8]));
        paddle_moved = next < paddle_min ? paddle_min : next > paddle_max ? paddle_max : next;
        // ball_x = paddle_x + (paddle_width - ball_width) / 2
        serve_ball_x = paddle_moved + 11'((pw - 5'd6) >> 1);
    end

    // ---- the ball against the paddle (CheckY), on the registered position
    logic               paddle_overlap;
    logic signed [10:0] hit_offset;
    logic               centre_hit;
    always_comb begin
        logic signed [10:0] sx, sw;
        // sensitivity > 100: x = min(previous_paddle_x, paddle_x), width + |paddle_x - previous_paddle_x|
        sx = paddle_x;
        sw = $signed({6'd0, pw});
        if (sens > 9'd100) begin
            sx = prev_x < paddle_x ? prev_x : paddle_x;
            sw = sw + (paddle_x > prev_x ? paddle_x - prev_x : prev_x - paddle_x);
        end
        paddle_overlap = ball_x < sx + sw && ball_x + 11'sd6 > sx &&
                         ball_y < 11'(PaddleY + PaddleHeight) && ball_y + 11'sd4 > 11'(PaddleY);
        // offset = ball_x + ball_width / 2 - (paddle_x + paddle_width / 2)
        hit_offset = ball_x + 11'sd3 - (paddle_x + 11'(pw >> 1));
        // offset >= -paddle_width / 6 && offset < paddle_width / 6 (24 -> 4, 12 -> 2)
        centre_hit = pw == 5'd24 ? (hit_offset >= -11'sd4 && hit_offset < 11'sd4)
                                 : (hit_offset >= -11'sd2 && hit_offset < 11'sd2);
    end

    logic signed [3:0] dx, dy;
    assign dx = ball_vx > 0 ? 4'sd1 : -4'sd1;
    assign dy = ball_vy > 0 ? 4'sd1 : -4'sd1;

    function automatic logic [2:0] magnitude(input logic signed [3:0] v);
        return v < 0 ? 3'(-v) : 3'(v);
    endfunction

    // prepare(balls) (previous_score handled by the caller)
    task automatic prepare_state(input logic [2:0] balls);
        stage <= Idle;
        digital_rem <= '0;      // reset_input()
        prev_x <= 11'(FieldLeft + (FieldWidth - PaddleWidth) / 2);
        bricks <= '1;
        paddle_x <= 11'(FieldLeft + (FieldWidth - PaddleWidth) / 2);
        ball_x <= 11'(FieldLeft + (FieldWidth - BallWidth) / 2);
        ball_y <= 11'(PaddleY - BallHeight);
        paddle_width <= 5'(PaddleWidth);
        ball_vx <= 4'sd1;
        ball_vy <= -4'sd2;
        score <= '0;
        score_bcd <= '0;
        balls_remaining <= balls;
        banks_cleared <= '0;
        serving <= 1'b1;
        finished <= 1'b0;
        cleared <= 1'b0;
        rebuild_pending <= 1'b0;
        events <= '0;
        paddle_hit <= 1'b0;
        first_serve_pending <= 1'b1;
        first_flight <= 1'b0;
        passing_bank <= 1'b0;
        feint_active <= 1'b0;
        feint_eligible <= 1'b0;
        speed_level <= '0;
        speed_x_fraction <= 1'b0;
        speed_y_fraction <= 1'b0;
        feint_x_fraction <= '0;
        feint_y_fraction <= 1'b0;
        first_flight_fraction <= '0;
    endtask

    // Latch one step's inputs and the state before it (for the sound events).
    task automatic begin_step(input logic serve, input logic left, input logic right);
        serve_now <= serve;
        left_now <= left;
        right_now <= right;
        pw <= paddle_width;
        events <= '0;
        paddle_hit <= 1'b0;
        before_score <= score;
        before_serving <= serving;
        before_finished <= finished;
        before_vx <= ball_vx;
        before_vy <= ball_vy;
    endtask

    logic unused_inputs;   // up/down/fire levels/gears are not used by this game
    assign unused_inputs = &{1'b0, buttons0[7:4], buttons0[1:0], pressed0[7:5], pressed0[3:0], buttons1};

    // Demo: delta = ball_x + 3 - (paddle_x + paddle_width / 2), dead zone 2.
    logic signed [10:0] demo_delta;
    assign demo_delta = ball_x + 11'sd3 - (paddle_x + 11'(paddle_width >> 1));

    always_ff @(posedge clk) begin
        if (reset) begin
            prepare_state(balls_option == 2'd1 ? 3'd5 : balls_option == 2'd2 ? 3'd7 : 3'd3);
            case (previous_mode)
                2'd0: begin previous_score <= '0; previous_bcd <= '0; end
                2'd1: ;
                2'd2: begin previous_score <= score; previous_bcd <= score_bcd; end
                default: begin previous_score <= previous_in; previous_bcd <= previous_bcd_in; end
            endcase
        end else begin
            case (stage)
                Idle: if (step && demo_mode) begin
                    // Demo: if (changed_game || finished) block.reset() (3 balls).
                    if (demo_new || finished) begin
                        prepare_state(3'd3);
                        previous_score <= score;
                        previous_bcd <= score_bcd;
                    end
                    stage <= Prep;
                end else if (step) begin
                    begin_step(pressed0[4], buttons0[2], buttons0[3]);
                    // if (state_.finished) return false;  (core.cpp no longer steps then)
                    if (!finished) stage <= Paddle;
                end

                // Demo: block.step((delta > 2) - (delta < -2), s.serving)
                Prep: begin
                    begin_step(serving, demo_delta < -11'sd2, demo_delta > 11'sd2);
                    stage <= Paddle;
                end

                Paddle: begin
                    logic still_serving;
                    paddle_x <= paddle_moved;
                    prev_x <= paddle_x;
                    if (!demo_mode) digital_rem <= $signed(motion[7:0]);
                    still_serving = serving;
                    stage <= Speed;
                    if (serving) begin
                        if (first_serve_pending) begin
                            ball_x <= serve_ball_x;
                            ball_y <= 11'(PaddleY - BallHeight);
                        end
                        // if (!serve || balls_remaining == 0) return false;
                        if (!serve_now || balls_remaining == 3'd0) stage <= Finish;
                        else begin
                            balls_remaining <= balls_remaining - 3'd1;
                            serving <= 1'b0;
                            still_serving = 1'b0;
                            passing_bank <= 1'b1;
                            if (first_serve_pending) begin
                                first_serve_pending <= 1'b0;
                                first_flight <= 1'b1;
                                ball_x <= 11'(FieldRight - BallWidth);
                                ball_y <= 11'(ServeBallY);
                                ball_vx <= -4'sd2;
                                ball_vy <= 4'sd1;
                            end
                        end
                    end
                    if (!still_serving && serve_now && feint_eligible) begin
                        feint_active <= 1'b1;
                        feint_eligible <= 1'b0;
                        feint_x_fraction <= '0;
                        feint_y_fraction <= 1'b0;
                    end
                end

                // horizontal/vertical pixels this frame, with the first-flight
                // and speed-level fractions.
                Speed: begin
                    logic [2:0] h, v;
                    logic [3:0] flight, sx, sy;
                    h = magnitude(ball_vx);
                    v = magnitude(ball_vy);
                    if (first_flight) begin
                        flight = 4'(first_flight_fraction) + 4'd5;
                        v = 3'(flight >> 2);
                        first_flight_fraction <= flight[1:0];
                    end
                    sx = 4'(speed_x_fraction) + 4'(h) * (4'd2 + 4'(speed_level));
                    sy = 4'(speed_y_fraction) + 4'(v) * (4'd2 + 4'(speed_level));
                    horizontal <= 3'(sx >> 1);
                    vertical <= 3'(sy >> 1);
                    speed_x_fraction <= sx[0];
                    speed_y_fraction <= sy[0];
                    stage <= Feint;
                end

                Feint: begin
                    logic [2:0] h, v;
                    logic [3:0] fx, fy;
                    h = horizontal;
                    v = vertical;
                    if (feint_active) begin
                        fx = 4'(feint_x_fraction) + 4'(h) * 4'd3;
                        fy = 4'(feint_y_fraction) + 4'(v);
                        h = 3'(fx >> 2);
                        v = 3'(fy >> 1);
                        feint_x_fraction <= fx[1:0];
                        feint_y_fraction <= fy[0];
                    end
                    horizontal <= h;
                    vertical <= v;
                    steps <= h > v ? h : v;
                    // x_progress = y_progress = steps - 1
                    x_progress <= 4'(h > v ? h : v) - 4'd1;
                    y_progress <= 4'(h > v ? h : v) - 4'd1;
                    iteration <= '0;
                    stage <= MoveX;
                end

                MoveX: begin
                    logic [3:0] progress;
                    progress = x_progress + 4'(horizontal);
                    if (iteration == steps) stage <= Finish;
                    else if (progress >= 4'(steps)) begin
                        x_progress <= progress - 4'(steps);
                        ball_x <= ball_x + 11'(dx);
                        stage <= CheckX;
                    end else begin
                        x_progress <= progress;
                        stage <= MoveY;
                    end
                end

                // if (x < field_left || x + w > field_right || (!passing_bank_ && hit_brick()))
                CheckX: begin
                    logic wall;
                    wall = ball_x < 11'(FieldLeft) || ball_x + 11'sd6 > 11'(FieldRight);
                    if (wall || (!passing_bank && brick_found)) begin
                        ball_x <= ball_x - 11'(dx);
                        ball_vx <= -ball_vx;
                    end
                    if (!wall && !passing_bank && brick_found) begin
                        // hit_brick() side effects
                        bricks <= bricks_after;
                        score <= score + 16'(brick_points);
                        score_bcd <= score_bcd_after;
                        if (brick_row < 3'd2) speed_level <= 2'd2;
                        else if (brick_row < 3'd4 && speed_level == 2'd0) speed_level <= 2'd1;
                        if (bank_empty_after) begin
                            banks_cleared <= banks_cleared + 2'd1;
                            rebuild_pending <= banks_cleared == 2'd0;
                            cleared <= banks_cleared == 2'd1;
                        end
                    end
                    stage <= MoveY;
                end

                MoveY: begin
                    logic [3:0] progress;
                    progress = y_progress + 4'(vertical);
                    if (progress >= 4'(steps)) begin
                        y_progress <= progress - 4'(steps);
                        ball_y <= ball_y + 11'(dy);
                        stage <= CheckY;
                    end else begin
                        y_progress <= progress;
                        iteration <= iteration + 3'd1;
                        stage <= MoveX;
                    end
                end

                CheckY: begin
                    logic still_passing, ceiling;
                    still_passing = passing_bank && !(ball_y >= 11'(BankBottom));
                    passing_bank <= still_passing;
                    ceiling = ball_y < 11'(FieldTop);
                    iteration <= iteration + 3'd1;
                    stage <= MoveX;
                    if (ceiling || (!still_passing && brick_found)) begin
                        if (!ceiling) begin
                            // hit_brick() side effects
                            bricks <= bricks_after;
                            score <= score + 16'(brick_points);
                            score_bcd <= score_bcd_after;
                            if (brick_row < 3'd2) speed_level <= 2'd2;
                            else if (brick_row < 3'd4 && speed_level == 2'd0) speed_level <= 2'd1;
                            if (bank_empty_after) begin
                                banks_cleared <= banks_cleared + 2'd1;
                                rebuild_pending <= banks_cleared == 2'd0;
                                cleared <= banks_cleared == 2'd1;
                            end
                        end
                        if (ceiling && paddle_width == 5'(PaddleWidth)) begin
                            // paddle_width = 12; paddle_x += 6; clamp to [21, 287]
                            logic signed [10:0] centred;
                            centred = paddle_x + 11'sd6;
                            paddle_width <= 5'(PaddleWidth / 2);
                            paddle_x <= centred < 11'sd21 ? 11'sd21 : centred > 11'sd287 ? 11'sd287 : centred;
                        end
                        ball_y <= ball_y - 11'(dy);
                        ball_vy <= -ball_vy;
                    end else if (dy > 0 && paddle_overlap) begin
                        ball_y <= ball_y - 11'(dy);
                        // vy = -vy; on the first flight vy = -2 (vx is set below either way)
                        ball_vy <= first_flight ? -4'sd2 : -ball_vy;
                        paddle_hit <= 1'b1;
                        if (first_flight) begin
                            first_flight <= 1'b0;
                            passing_bank <= 1'b0;
                        end
                        // Only the first cleared bank is rebuilt, on a subsequent paddle return.
                        if (rebuild_pending) begin
                            bricks <= '1;
                            rebuild_pending <= 1'b0;
                        end
                        feint_active <= 1'b0;
                        feint_eligible <= pw < 5'(PaddleWidth) || centre_hit;
                        feint_x_fraction <= '0;
                        feint_y_fraction <= 1'b0;
                        ball_vx <= hit_offset < 0 ? -4'sd1 : 4'sd1;
                    end else if (ball_y >= 11'(FieldHeight)) begin
                        // The ball is lost; break out of the loop.
                        passing_bank <= 1'b0;
                        feint_active <= 1'b0;
                        feint_eligible <= 1'b0;
                        speed_level <= '0;
                        speed_x_fraction <= 1'b0;
                        speed_y_fraction <= 1'b0;
                        if (balls_remaining == 3'd0) finished <= 1'b1;
                        else begin
                            serving <= 1'b1;
                            ball_x <= ball_x < 11'(FieldLeft) ? 11'(FieldLeft)
                                    : ball_x > 11'(FieldRight - BallWidth) ? 11'(FieldRight - BallWidth) : ball_x;
                            ball_y <= 11'(ServeBallY);
                        end
                        stage <= Finish;
                    end
                end

                // core.cpp: sound events from the state before and after the step.
                Finish: begin
                    logic [3:0] e;
                    e = '0;
                    if (score != before_score) e = SoundPaddle;
                    else if ((!before_serving && serving) || (!before_finished && finished)) e = SoundPoint;
                    else if (!before_serving && (ball_vx != before_vx || ball_vy != before_vy)) e = SoundWall;
                    if (finished) e = e | SoundWin;
                    events <= e;
                    stage <= Idle;
                end

                default: stage <= Idle;
            endcase
        end
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_ld) begin
            ball_vx <= ss_d[3:0];
            ball_vy <= ss_d[7:4];
            ball_x <= ss_d[18:8];
            ball_y <= ss_d[29:19];
            balls_remaining <= ss_d[32:30];
            banks_cleared <= ss_d[34:33];
            bricks <= ss_d[118:35];
            cleared <= ss_d[119:119];
            digital_rem <= ss_d[127:120];
            events <= ss_d[131:128];
            feint_active <= ss_d[132:132];
            feint_eligible <= ss_d[133:133];
            feint_x_fraction <= ss_d[135:134];
            feint_y_fraction <= ss_d[136:136];
            finished <= ss_d[137:137];
            first_flight <= ss_d[138:138];
            first_flight_fraction <= ss_d[140:139];
            first_serve_pending <= ss_d[141:141];
            horizontal <= ss_d[144:142];
            iteration <= ss_d[147:145];
            paddle_hit <= ss_d[148:148];
            paddle_width <= ss_d[153:149];
            paddle_x <= ss_d[164:154];
            passing_bank <= ss_d[165:165];
            prev_x <= ss_d[176:166];
            previous_bcd <= ss_d[188:177];
            previous_score <= ss_d[204:189];
            rebuild_pending <= ss_d[205:205];
            score <= ss_d[221:206];
            score_bcd <= ss_d[233:222];
            serving <= ss_d[234:234];
            speed_level <= ss_d[236:235];
            speed_x_fraction <= ss_d[237:237];
            speed_y_fraction <= ss_d[238:238];
            stage <= stage_t'(ss_d[242:239]);
            steps <= ss_d[245:243];
            vertical <= ss_d[248:246];
            x_progress <= ss_d[252:249];
            y_progress <= ss_d[256:253];
        end
        // END save state
    end
    // BEGIN save state chain (tools/gen_savestate.py)
    assign ss_q[256:0] = {y_progress, x_progress, vertical, steps, stage, speed_y_fraction, speed_x_fraction,
        speed_level, serving, score_bcd, score, rebuild_pending, previous_score, previous_bcd,
        prev_x, passing_bank, paddle_x, paddle_width, paddle_hit, iteration, horizontal,
        first_serve_pending, first_flight_fraction, first_flight, finished, feint_y_fraction,
        feint_x_fraction, feint_eligible, feint_active, events, digital_rem, cleared, bricks,
        banks_cleared, balls_remaining, ball_y, ball_x, ball_vy, ball_vx};
    // END save state chain
endmodule
