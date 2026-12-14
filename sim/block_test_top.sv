// Simulation wrapper for sim/block_test.cpp: block_logic (real matches and
// menu previews on the one instance, as in the core) plus block_render.
// The renderer shows the logic's scene, or, with scene_override, a scene the
// test sets directly (synthetic states the game rarely reaches).
module block_test_top (
    input  logic               clk, reset, step, demo_mode, demo_new,
    output logic               busy,
    input  logic [7:0]         buttons0, pressed0,
    input  logic [8:0]         sensitivity,
    input  logic [1:0]         balls_option, previous_mode,
    input  logic [15:0]        previous_in,
    input  logic [11:0]        previous_bcd_in,

    output logic [83:0]        bricks,
    output logic signed [10:0] paddle_x, ball_x, ball_y,
    output logic [4:0]         paddle_width,
    output logic signed [7:0]  digital_remainder,
    output logic signed [3:0]  ball_vx, ball_vy,
    output logic [15:0]        score, previous_score,
    output logic [2:0]         balls_remaining,
    output logic [1:0]         banks_cleared,
    output logic               serving, finished, cleared, rebuild_pending,
    output logic [3:0]         events,
    output logic               paddle_hit,
    output logic [11:0]        score_bcd, previous_bcd,
    output logic               first_serve_pending, first_flight, passing_bank, feint_active, feint_eligible,
    output logic [1:0]         speed_level,
    output logic               speed_x_fraction, speed_y_fraction,
    output logic [1:0]         feint_x_fraction,
    output logic               feint_y_fraction,
    output logic [1:0]         first_flight_fraction,

    input  logic               show_score,
    input  logic               scene_override,
    input  logic [83:0]        o_bricks,
    input  logic [11:0]        o_score_bcd, o_previous_bcd,
    input  logic [2:0]         o_balls_remaining,
    input  logic signed [10:0] o_paddle_x, o_ball_x, o_ball_y,
    input  logic [4:0]         o_paddle_width,
    input  logic               o_serving,
    input  logic [8:0]         x,
    input  logic [7:0]         y,
    output logic [23:0]        rgb
);
    block_logic game (
        .clk, .reset, .step, .demo_mode, .demo_new, .busy, .buttons0, .pressed0, .buttons1(8'd0), .sensitivity, .digital_remainder,
        .balls_option, .previous_mode, .previous_in, .previous_bcd_in,
        .bricks, .paddle_x, .ball_x, .ball_y, .paddle_width, .ball_vx, .ball_vy,
        .score, .previous_score, .balls_remaining, .banks_cleared,
        .serving, .finished, .cleared, .rebuild_pending, .events, .paddle_hit,
        .score_bcd, .previous_bcd,
        .first_serve_pending, .first_flight, .passing_bank, .feint_active, .feint_eligible,
        .speed_level, .speed_x_fraction, .speed_y_fraction, .feint_x_fraction, .feint_y_fraction,
        .first_flight_fraction);

    block_render render (
        .x, .y,
        .bricks(scene_override ? o_bricks : bricks),
        .score_bcd(scene_override ? o_score_bcd : score_bcd),
        .previous_bcd(scene_override ? o_previous_bcd : previous_bcd),
        .balls_remaining(scene_override ? o_balls_remaining : balls_remaining),
        .paddle_x(scene_override ? o_paddle_x : paddle_x),
        .paddle_width(scene_override ? o_paddle_width : paddle_width),
        .ball_x(scene_override ? o_ball_x : ball_x),
        .ball_y(scene_override ? o_ball_y : ball_y),
        .serving(scene_override ? o_serving : serving),
        .show_score, .rgb);
endmodule
