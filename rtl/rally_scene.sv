// Converts rally game state (TennisB units, see the simulator's tennis_b.h) into
// what rally_render draws: screen rectangles, the colours of the game (as in
// Renderer::render_tennis, renderer.cpp) and the score digits. Mirrors, with
// identical integer arithmetic (signed division truncates toward zero in both
// C++ and Verilog):
//   hockey_x(x) = 38 + x * 244 / 320          hockey_ball.h
//   hockey_y(y) = 21 + y * 188 / 240          hockey_ball.h
//   TennisB::paddle_top / paddle_visible_top / paddle_visible_bottom
//   Renderer::rally_score_value (tens = value / 10 % 10, ones column)
//
// All outputs are registered every clock, so rally_render's per-pixel paths
// start at flip-flops: they follow the inputs one clock later. The inputs only
// change while the game logic steps (outside the active picture).
//
// Area: no division circuits. hockey_x / hockey_y are reciprocal multiplies
// (one DSP each, exact for every 12-bit input) and the score digits use a
// reciprocal multiply by shifts and adds; sim/render_test.cpp checks them for
// every input value.
module rally_scene (
    input  logic               clk,

    input  logic [3:0]         game_id,        // content ID 0..13 (make_rally_game)
    input  logic               ice_hockey,     // option; TennisState::ice_hockey = hockey && ice_hockey
    input  logic               hockey_barrier_closed, // TennisState::hockey_barrier_closed
    input  logic signed [11:0] paddle0_y,      // TennisState::paddle_y[0] (centre)
    input  logic signed [11:0] paddle1_y,      // TennisState::paddle_y[1]
    input  logic               small_paddle0,  // TennisState::small_paddle[0]
    input  logic               small_paddle1,
    input  logic signed [11:0] ball_x,         // TennisState::ball_x
    input  logic signed [11:0] ball_y,         // TennisState::ball_y
    input  logic               serve_wait,     // TennisState::serve_wait != 0
    input  logic               winner_set,     // TennisState::winner != -1
    input  logic               show_score,     // render_tennis(show_score)
    input  logic [7:0]         score0,         // TennisState::score (tennis_logic saturates at 255)
    input  logic [7:0]         score1,

    // Colours of this game
    output logic [23:0]        background, court,
    output logic [23:0]        line_colour,    // boundary rows (top and/or bottom)
    output logic [23:0]        net_colour,     // dashed net, hockey barrier
    output logic [23:0]        score_colour,
    output logic [23:0]        paddle0_colour, paddle1_colour,
    output logic [23:0]        ball_colour,    // non-hockey ball
    // What to draw
    output logic               top_line,       // rect(rally_x(0), rally_y(0), 246, 4)
    output logic               bottom_line,    // rect(rally_x(0), rally_y(49), 246, 4)
    output logic               dashed_net,     // rows 2, 10, ..., 42 at column 20 (also the closed barrier)
    output logic               barrier,        // hockey_a: dashed net without rows 18 and 26
    output logic               blocks,         // tennis_a / volleyball_a blocks
    output logic               ping_pong_net,  // rows 34 and 42 at column 20
    output logic               hockey_walls,
    output logic               ice,
    output logic               hockey_ball,    // draw_hockey_ball colours
    output logic               doubles,
    output logic               hockey_inner,   // inner paddles at columns 14 (player 2) and 26 (player 1)
    // Shapes
    output logic [7:0]         paddle0_top,    // visible rows [top, bottom)
    output logic [7:0]         paddle0_bottom,
    output logic [7:0]         paddle1_top,
    output logic [7:0]         paddle1_bottom,
    output logic signed [11:0] ball_left,      // 7x5 ball rectangle origin
    output logic signed [11:0] ball_top,
    output logic               ball_visible,
    output logic               score_visible,
    output logic [3:0]         score0_ones, score0_tens, score1_ones, score1_tens,
    output logic               score0_has_tens, score1_has_tens,
    output logic               score0_wide     // left score >= 20: ones digit at column 8, not 5
);
    localparam int FieldTop = 20, FieldBottom = 220; // TennisB::field_top / field_bottom

    // ---- pure arithmetic: sim-rally-math extracts and checks these functions ----
    // hockey_x(x) = 38 + x * 244 / 320 (C++ truncation) for every 12-bit x:
    // floor(|x| * 61 / 80) = floor(|x| * 199885 / 2^18) for |x| <= 2048, since
    // 199885 / 2^18 - 61 / 80 < 1 / (80 * 2048).
    function automatic logic signed [11:0] hockey_x(input logic signed [11:0] x);
        logic [11:0] magnitude, quotient;
        logic [29:0] product;
        magnitude = x[11] ? 12'(-x) : 12'(x);
        product = 30'(magnitude) * 30'd199885;
        quotient = product[29:18];
        return x[11] ? 12'sd38 - $signed(quotient) : 12'sd38 + $signed(quotient);
    endfunction

    // hockey_y(y) = 21 + y * 188 / 240 (C++ truncation) for every 12-bit y:
    // floor(|y| * 47 / 60) = floor(|y| * 205347 / 2^18) for |y| <= 2048, since
    // 205347 / 2^18 - 47 / 60 < 1 / (60 * 2048). (Same text in tennis_logic.sv.)
    function automatic logic signed [11:0] hockey_y(input logic signed [11:0] y);
        logic [11:0] magnitude, quotient;
        logic [29:0] product;
        magnitude = y[11] ? 12'(-y) : 12'(y);
        product = 30'(magnitude) * 30'd205347;
        quotient = product[29:18];
        return y[11] ? 12'sd21 - $signed(quotient) : 12'sd21 + $signed(quotient);
    endfunction

    // Renderer::rally_score_value digits of a score 0..255: {value / 10 % 10, value % 10}.
    // value / 10 = (value * 205) >> 11 for value < 1029 (205 = 128 + 64 + 8 + 4 + 1).
    function automatic logic [7:0] score_digits(input logic [7:0] value);
        logic [15:0] product;
        logic [4:0]  tens;     // value / 10, at most 25
        logic [7:0]  ones;
        product = {value, 7'd0} + {1'b0, value, 6'd0} + {4'd0, value, 3'd0} + {5'd0, value, 2'd0} + {8'd0, value};
        tens = product[15:11];
        ones = value - ({tens, 3'd0} + {2'd0, tens, 1'd0});
        return {tens >= 5'd20 ? 4'(tens - 5'd20) : tens >= 5'd10 ? 4'(tens - 5'd10) : 4'(tens), ones[3:0]};
    endfunction

    // ---- end of pure arithmetic ----

    // Visible paddle rows: [max(field_top, top), min(field_bottom, top + height)).
    function automatic logic [15:0] paddle_rows(input logic signed [11:0] centre, input logic is_small);
        logic signed [11:0] top, bottom, visible_top, visible_bottom;
        top = hockey_y(centre) - (is_small ? 12'sd8 : 12'sd16);
        bottom = top + (is_small ? 12'sd16 : 12'sd32);
        visible_top = top < FieldTop ? 12'(FieldTop) : top;
        visible_bottom = bottom > FieldBottom ? 12'(FieldBottom) : bottom;
        // An empty range (paddle entirely outside the field) draws nothing.
        if (visible_bottom <= visible_top) begin
            visible_top = 12'sd0;
            visible_bottom = 12'sd0;
        end
        return {visible_top[7:0], visible_bottom[7:0]};
    endfunction

    // make_rally_game(id); render_tennis tests ping_pong, then hockey, then volleyball.
    logic is_doubles, is_hockey, is_volleyball, is_tennis_a, is_hockey_a, is_volleyball_a, is_ping_pong, is_ice;
    always_comb begin
        is_doubles      = game_id < 4'd14 && game_id[0];
        is_hockey       = game_id >= 4'd4 && game_id <= 4'd7;
        is_volleyball   = game_id >= 4'd8 && game_id <= 4'd11;
        is_tennis_a     = game_id <= 4'd1;
        is_hockey_a     = game_id == 4'd4 || game_id == 4'd5;
        is_volleyball_a = game_id == 4'd8 || game_id == 4'd9;
        is_ping_pong    = game_id == 4'd12 || game_id == 4'd13;
        is_ice          = is_hockey && ice_hockey;
    end

    always_ff @(posedge clk) begin
        {paddle0_top, paddle0_bottom} <= paddle_rows(paddle0_y, small_paddle0);
        {paddle1_top, paddle1_bottom} <= paddle_rows(paddle1_y, small_paddle1);
        ball_left <= hockey_x(ball_x) - 12'sd3;
        ball_top <= hockey_y(ball_y) - 12'sd2;
        ball_visible <= !serve_wait;
        score_visible <= show_score && (serve_wait || winner_set);
        {score0_tens, score0_ones} <= score_digits(score0);
        {score1_tens, score1_ones} <= score_digits(score1);
        score0_has_tens <= score0 >= 8'd10;
        score1_has_tens <= score1 >= 8'd10;
        score0_wide <= score0 >= 8'd20;

        doubles <= is_doubles;
        ice <= is_ice;
        top_line <= 1'b0;
        bottom_line <= 1'b0;
        dashed_net <= 1'b0;
        barrier <= 1'b0;
        blocks <= 1'b0;
        ping_pong_net <= 1'b0;
        hockey_walls <= 1'b0;
        hockey_ball <= 1'b0;
        hockey_inner <= 1'b0;
        line_colour <= 24'hffffff;
        net_colour <= 24'hfae7b4;
        if (is_ping_pong) begin
            background <= 24'h706a6a;
            court <= 24'h706a6a;
            bottom_line <= 1'b1;
            line_colour <= 24'hffffff;
            ping_pong_net <= 1'b1;
            score_colour <= 24'h8affa1;
            paddle0_colour <= 24'h9b8cff;
            paddle1_colour <= 24'h9b8cff;
            ball_colour <= 24'hffffff;
        end else if (is_hockey) begin
            background <= 24'h505068;
            court <= is_ice ? 24'hb9e4ed : 24'h2cc94c;
            hockey_walls <= 1'b1;
            // hockey_a: rows 2 + 8i for i = 0..5, the middle two only while closed
            dashed_net <= is_hockey_a && hockey_barrier_closed;
            barrier <= is_hockey_a;
            net_colour <= is_ice ? 24'h285c9c : 24'h98ff8d;  // hockey_boundary
            score_colour <= is_ice ? 24'h245574 : 24'haefbff;
            paddle0_colour <= is_ice ? 24'he67fdb : 24'hff9fff;
            paddle1_colour <= is_ice ? 24'hb5cf60 : 24'hd5e87c;
            ball_colour <= 24'h98ff8d;
            hockey_ball <= 1'b1;
            hockey_inner <= 1'b1;
        end else if (is_volleyball) begin
            background <= 24'h19b537;
            court <= 24'h6d70f9;
            top_line <= 1'b1;
            bottom_line <= 1'b1;
            line_colour <= 24'hcddcfb;                       // volleyball_boundary
            blocks <= is_volleyball_a;
            dashed_net <= !is_volleyball_a;
            net_colour <= 24'hc7dbfd;                        // volleyball_ball
            score_colour <= 24'hedfd84;                      // volleyball_score
            paddle0_colour <= 24'ha6e6ff;
            paddle1_colour <= 24'ha6e6ff;
            ball_colour <= 24'hc7dbfd;
        end else begin
            background <= 24'h0e7aab;
            court <= 24'hc07645;
            top_line <= 1'b1;
            bottom_line <= 1'b1;
            line_colour <= 24'hdad2b0;                       // tennis_boundary
            blocks <= is_tennis_a;
            dashed_net <= !is_tennis_a;
            net_colour <= 24'hfae7b4;                        // tennis_ball
            score_colour <= 24'hcdf0ff;
            paddle0_colour <= 24'hd0ecb2;
            paddle1_colour <= 24'hd0ecb2;
            ball_colour <= 24'hfae7b4;
        end
    end
endmodule
