// Simulation wrapper: rally_scene + rally_render as a function of game state and
// pixel position, for comparison with the simulator's renderer. Clock once after
// changing the state (rally_scene registers its outputs), then evaluate pixels.
// The scene's shapes and score digits are also outputs, for the exhaustive
// arithmetic checks.
module render_test_top (
    input  logic               clk,
    input  logic [3:0]         game_id,
    input  logic               ice_hockey, hockey_barrier_closed,
    input  logic signed [11:0] paddle0_y, paddle1_y, ball_x, ball_y,
    input  logic               small_paddle0, small_paddle1,
    input  logic               serve_wait, winner_set, show_score,
    input  logic [7:0]         score0, score1,
    input  logic [8:0]         x,
    input  logic [7:0]         y,
    output logic [23:0]        rgb,
    output logic [7:0]         paddle0_top, paddle0_bottom, paddle1_top, paddle1_bottom,
    output logic signed [11:0] ball_left, ball_top,
    output logic [3:0]         score0_ones, score0_tens, score1_ones, score1_tens
);
    logic [23:0] background, court, line_colour, net_colour, score_colour, paddle0_colour, paddle1_colour, ball_colour;
    logic top_line, bottom_line, dashed_net, barrier, blocks, ping_pong_net, hockey_walls, ice, hockey_ball;
    logic doubles, hockey_inner;
    logic ball_visible, score_visible;
    logic score0_has_tens, score1_has_tens, score0_wide;

    rally_scene scene (.*);
    rally_render render (.*);
endmodule
