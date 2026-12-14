// Simulation wrapper: audio_engine feeding i2s_out, as the core connects them.
module audio_i2s_top (
    input  logic               clk,
    input  logic               reset,
    input  logic               frame,
    input  logic               clear_game_tone,
    input  logic [4:0]         game_events,
    input  logic               game_shooting,
    input  logic signed [11:0] game_x,
    input  logic               racing_start,
    input  logic               racing_bonus,
    input  logic signed [11:0] racing_bonus_x,
    input  logic               racing_collision,
    input  logic signed [11:0] racing_collision_x,
    input  logic               clear_demo,
    input  logic [4:0]         demo_events,
    input  logic               demo_shooting,
    input  logic signed [11:0] demo_x,
    input  logic               render_preview,
    input  logic               render_paused,
    input  logic [4:0]         content_id,
    input  logic [7:0]         racing_speed,
    input  logic               stereo,
    input  logic signed [11:0] engine_x,
    output logic signed [15:0] sample_l,
    output logic signed [15:0] sample_r,
    output logic               sample_strobe,
    output logic               audio_mclk,
    output logic               audio_lrck,
    output logic               audio_dac,
    output logic               audio_sclk
);
    audio_engine engine (
        .clk, .reset, .frame, .clear_game_tone, .game_events, .game_shooting, .game_x,
        .shooting_fire_sound(1'b1), .racing_start, .racing_bonus, .racing_bonus_x,
        .racing_collision, .racing_collision_x,
        .clear_demo, .demo_events, .demo_shooting, .demo_x, .render_preview, .render_finished(1'b0), .render_paused,
        .content_id, .racing_speed, .stereo, .engine_x,
        .sample_l, .sample_r, .sample_strobe,
        .racing_starting(), .racing_recovering(), .racing_player_visible());

    i2s_out i2s (
        .clk, .reset, .sample_l, .sample_r,
        .audio_mclk, .audio_lrck, .audio_dac, .audio_sclk);
endmodule
