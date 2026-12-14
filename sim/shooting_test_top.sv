// Simulation wrapper for sim/shooting_test.cpp: shooting_pair (the core's two
// shooting_logic instances, the real match and the menu preview, with one
// shared two-bank generator) and shooting_render drawing the pair's scene
// output (view_demo selects the instance, as in the core), or driven directly
// from the f_* ports (force_scene = 1) to check screen states that are hard
// to reach by playing. Every status output shows the view_demo instance.
module shooting_test_top (
    input  logic               clk,
    input  logic               seed_load, reset, resolve, restart, step,   // game instance
    input  logic               d_step, d_demo_new,                         // preview instance
    input  logic               view_demo,
    output logic               busy, step_done,
    input  logic [7:0]         buttons0, buttons1, pressed0,
    input  logic [8:0]         sensitivity,
    input  logic [31:0]        seed,
    input  logic               original,
    input  logic [2:0]         target_mode,
    input  logic [1:0]         target_dir_mode, target_size, shot_speed,
    input  logic [7:0]         shot_limit,
    input  logic               endless, fire_sound,

    output logic signed [11:0] shooter_y, target_y, shot_y, target_position,
    output logic [11:0]        shot_x, shot_position,
    output logic [31:0]        shots, hits, frame,
    output logic               flying, hit, finished, target_visible, shot_visible,
    output logic [3:0]         shots_tens, shots_ones, hits_tens, hits_ones,
    output logic               shots_ge10, shots_ge20, hits_ge10, hits_ge20,
    output logic [4:0]         events, audio_events,
    output logic               player1_shot,
    output logic               high_speed, small_shooter, small_target, target_up, start_up, target_bounce,
    output logic [4:0]         target_speed,
    output logic [5:0]         target_blink_phase, shot_blink_phase,
    output logic [15:0]        rng_draws,
    output logic [5:0]         demo_fire_phase,
    output logic [6:0]         demo_dir_phase,
    output logic               other_busy,     // busy of the instance not viewed
    output logic signed [7:0]  digital_rem0, digital_rem1,   // the viewed instance's digital_remainder_
    output logic               pair_error,     // shooting_pair outputs differ from the instances'

    // Renderer
    input  logic [8:0]         x,
    input  logic [7:0]         y,
    input  logic               show_score,
    input  logic               force_scene,
    input  logic               f_hit, f_small_shooter, f_small_target, f_target_visible, f_shot_visible,
    input  logic signed [11:0] f_shooter_y, f_target_y, f_shot_y,
    input  logic [11:0]        f_shot_x,
    input  logic [3:0]         f_shots_tens, f_shots_ones, f_hits_tens, f_hits_ones,
    input  logic               f_shots_ge10, f_shots_ge20, f_hits_ge10,
    output logic [23:0]        rgb
);
    // Status outputs of both instances, packed in the same order.
    localparam int W = 2 + 12 * 4 + 12 * 2 + 32 * 3 + 5 + 4 * 4 + 4 + 5 + 5 + 1 + 6 + 5 + 6 * 2 + 16 + 6 + 7;
    logic [W-1:0] g_status, d_status;

    // The core's instance pair: shooting_logic `game` and `preview` sharing one
    // two-bank generator; the scene outputs go to the renderer (view_demo mux).
    logic               p_hit, p_small_shooter, p_small_target, p_target_visible, p_shot_visible;
    logic signed [11:0] p_shooter_y, p_target_y, p_shot_y;
    logic [11:0]        p_shot_x, p_game_shot_x, p_demo_shot_x;
    logic [3:0]         p_shots_tens, p_shots_ones, p_hits_tens, p_hits_ones;
    logic               p_shots_ge10, p_shots_ge20, p_hits_ge10, p_hits_ge20, p_finished, p_player1_shot;
    logic [4:0]         p_events, p_audio_events, p_demo_events, p_demo_audio_events;
    logic               p_busy, p_step_done, p_demo_step_done;
    shooting_pair pair (
        .clk, .seed_load, .reset, .resolve, .restart, .step, .demo_step(d_step), .demo_new(d_demo_new),
        .busy(p_busy), .step_done(p_step_done), .demo_step_done(p_demo_step_done),
        .buttons0, .buttons1, .pressed0, .sensitivity, .seed, .original, .target_mode, .target_dir_mode, .target_size,
        .shot_speed, .shot_limit, .endless, .fire_sound, .view_demo,
        .hit(p_hit), .small_shooter(p_small_shooter), .small_target(p_small_target),
        .target_visible(p_target_visible), .shot_visible(p_shot_visible),
        .shooter_y(p_shooter_y), .target_y(p_target_y), .shot_y(p_shot_y), .shot_x(p_shot_x),
        .shots_tens(p_shots_tens), .shots_ones(p_shots_ones), .hits_tens(p_hits_tens), .hits_ones(p_hits_ones),
        .shots_ge10(p_shots_ge10), .shots_ge20(p_shots_ge20), .hits_ge10(p_hits_ge10), .hits_ge20(p_hits_ge20),
        .finished(p_finished), .events(p_events), .audio_events(p_audio_events), .player1_shot(p_player1_shot),
        .game_shot_x(p_game_shot_x), .demo_events(p_demo_events), .demo_audio_events(p_demo_audio_events),
        .demo_shot_x(p_demo_shot_x));

    // Full state of each instance (private members for the comparison), read
    // hierarchically; the pair's own outputs must agree with them.
    `define SHOOTING_STATUS(u) {u.busy, u.step_done, u.shooter_y, u.target_y, u.shot_y, u.target_position, \
        u.shot_x, u.shot_position, u.shots, u.hits, u.frame, \
        u.flying, u.hit, u.finished, u.target_visible, u.shot_visible, \
        u.shots_tens, u.shots_ones, u.hits_tens, u.hits_ones, \
        u.shots_ge10, u.shots_ge20, u.hits_ge10, u.hits_ge20, \
        u.events, u.audio_events, u.player1_shot, \
        u.high_speed, u.small_shooter, u.small_target, u.target_up, u.start_up, u.target_bounce, \
        u.target_speed, u.target_blink_phase, u.shot_blink_phase, u.rng_draws, \
        u.demo_fire_phase, u.demo_dir_phase}
    assign g_status = `SHOOTING_STATUS(pair.game);
    assign d_status = `SHOOTING_STATUS(pair.preview);
    assign other_busy = view_demo ? pair.game.busy : pair.preview.busy;
    assign digital_rem0 = view_demo ? pair.preview.digital_rem0 : pair.game.digital_rem0;
    assign digital_rem1 = view_demo ? pair.preview.digital_rem1 : pair.game.digital_rem1;

    // The pair's outputs against the instances' (any difference flags pair_error).
    assign pair_error =
        {p_busy, p_step_done, p_demo_step_done, p_hit, p_small_shooter, p_small_target,
         p_target_visible, p_shot_visible, p_shooter_y, p_target_y, p_shot_y, p_shot_x,
         p_finished, p_events, p_audio_events, p_player1_shot, p_game_shot_x,
         p_demo_events, p_demo_audio_events, p_demo_shot_x,
         p_shots_tens, p_shots_ones, p_hits_tens, p_hits_ones, p_shots_ge10, p_shots_ge20, p_hits_ge10, p_hits_ge20} !=
        {pair.game.busy | pair.preview.busy, pair.game.step_done, pair.preview.step_done,
         hit, small_shooter, small_target, target_visible, shot_visible, shooter_y, target_y, shot_y, shot_x,
         pair.game.finished, pair.game.events, pair.game.audio_events, pair.game.player1_shot,
         pair.game.shot_x, pair.preview.events, pair.preview.audio_events, pair.preview.shot_x,
         shots_tens, shots_ones, hits_tens, hits_ones, shots_ge10, shots_ge20, hits_ge10, hits_ge20};

    assign {busy, step_done, shooter_y, target_y, shot_y, target_position,
            shot_x, shot_position, shots, hits, frame,
            flying, hit, finished, target_visible, shot_visible,
            shots_tens, shots_ones, hits_tens, hits_ones,
            shots_ge10, shots_ge20, hits_ge10, hits_ge20,
            events, audio_events, player1_shot,
            high_speed, small_shooter, small_target, target_up, start_up, target_bounce,
            target_speed, target_blink_phase, shot_blink_phase, rng_draws,
            demo_fire_phase, demo_dir_phase} = view_demo ? d_status : g_status;

    shooting_render render (
        .x, .y, .show_score,
        .hit(force_scene ? f_hit : p_hit),
        .shooter_y(force_scene ? f_shooter_y : p_shooter_y),
        .small_shooter(force_scene ? f_small_shooter : p_small_shooter),
        .target_y(force_scene ? f_target_y : p_target_y),
        .small_target(force_scene ? f_small_target : p_small_target),
        .target_visible(force_scene ? f_target_visible : p_target_visible),
        .shot_x(force_scene ? f_shot_x : p_shot_x),
        .shot_y(force_scene ? f_shot_y : p_shot_y),
        .shot_visible(force_scene ? f_shot_visible : p_shot_visible),
        .shots_tens(force_scene ? f_shots_tens : p_shots_tens),
        .shots_ones(force_scene ? f_shots_ones : p_shots_ones),
        .shots_ge10(force_scene ? f_shots_ge10 : p_shots_ge10),
        .shots_ge20(force_scene ? f_shots_ge20 : p_shots_ge20),
        .hits_tens(force_scene ? f_hits_tens : p_hits_tens),
        .hits_ones(force_scene ? f_hits_ones : p_hits_ones),
        .hits_ge10(force_scene ? f_hits_ge10 : p_hits_ge10),
        .rgb);
endmodule
