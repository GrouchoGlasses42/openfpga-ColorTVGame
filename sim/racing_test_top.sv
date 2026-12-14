// Simulation wrapper: racing_logic plus racing_render on its scene outputs, so
// sim/racing_test.cpp can drive a session and read every pixel of the frame.
module racing_test_top (
    input  logic               clk, reset,
    input  logic               cmd_init, cmd_game_start, cmd_game_reset, cmd_game_step, cmd_demo_step,
    input  logic               from_preview, demo_new,
    input  logic [31:0]        game_seed, demo_seed,
    output logic               busy,
    input  logic [7:0]         buttons0, buttons1, pressed0,
    input  logic [8:0]         sensitivity,
    output logic signed [7:0]  digital_rem1, digital_rem2,   // the game's digital_remainder_, digital_remainder2_
    input  logic [1:0]         mode, speed_switch,
    input  logic               more_cars, wall_crash, zigzag, bad_road,
    input  logic               racing_starting, racing_recovering, racing_player_visible,
    output logic               start_racing, collision, bonus,
    output logic [8:0]         collision_x, bonus_x,
    output logic [4:0]         events,
    output logic               rumble0, rumble1,
    output logic [7:0]         speed,
    output logic [8:0]         engine_x,
    output logic               finished,
    output logic [3:0]         score_tens, score_ones, score2_tens, score2_ones,
    output logic               score_two_players,
    output logic               demo_live, show_score,
    output logic               st_two_players, st_narrow, st_more_cars, st_wall_crash, st_zigzag, st_bad_road,
    output logic [8:0]         road_scroll,
    output logic               dirt_top, dirt_bottom,
    output logic [8:0]         dirt_split,
    output logic [8:0]         player_x, player2_x,
    output logic               player_visible, player2_visible,
    output logic [8:0]         car0_x, car1_x, car2_x, car3_x,
    output logic signed [10:0] car0_y, car1_y, car2_y, car3_y,
    output logic [3:0]         collided,
    output logic [3:0]         car_zero,
    output logic [7:0]         live_speed, score, score2, collisions, collisions2,
    output logic               section_collided, section_collided2, live_finished,
    output logic [15:0]        frame,
    output logic [7:0]         selected_speed,
    output logic [9:0]         movement_remainder,
    output logic [11:0]        frames_remaining,
    output logic signed [23:0] road_position,
    output logic [31:0]        road_seed,
    output logic [13:0]        path_position, extra_path_position,
    output logic               path_direction, extra_path_direction,
    output logic [16:0]        blink_samples, blink_samples2,
    output logic [3:0]         wiggle_offset, wiggle_offset2,
    output logic [4:0]         wiggle_frame, wiggle_frame2,
    output logic [5:0]         game_cfg, demo_cfg,
    output logic [7:0]         high_gear_speed,
    output logic [9:0]         mt_game, mt_game_road, mt_demo, mt_demo_road,

    input  logic [8:0]         x,
    input  logic [7:0]         y,
    output logic [23:0]        rgb
);
    racing_logic game (.*, .ss_ld(1'b0), .ss_d('0), .ss_q(),   // save states: not used here
                       .ss_mem_sel(1'b0), .ss_mem_addr('0), .ss_mem_we(1'b0), .ss_mem_wdata('0), .ss_mem_q());
    assign digital_rem1 = game.digital_rem1;
    assign digital_rem2 = game.digital_rem2;
    racing_render render (.*);
endmodule
