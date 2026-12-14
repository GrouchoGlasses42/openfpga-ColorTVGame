// Save states (Pocket Memories and sleep): streams the core's state between the
// register chains / random-number RAMs and the blob buffer (savestate_apf.sv).
//
// The state only changes at fixed points of the frame: the session and the games
// run right after frame_end (line 250) and are idle until the next one; the
// audio engine renders the frame's 800 samples from the audio pulse (line 10)
// and has emitted the last one 244 clocks before the next pulse. So:
//   * the game chain and the RAMs are streamed at P0 (line P0Line, x = 0),
//     when the session is idle (if it is not, P0 of the next frame is used);
//   * the audio chain is streamed at P1 (line VStart - 1, x = P1X), after the
//     last sample of the frame and before the next audio pulse,
// both within the same gap between two game steps, for saving and loading
// alike. A loaded state therefore continues exactly as the saved one did, and
// the free-running counters (video timing, audio tick and sample index) have
// the same values at those points in every frame, so they are not saved.
//
// Chains: a chain is all of a group's registers concatenated (tools/
// gen_savestate.py); with `ld` high the registers take `d`. Here a chain plus a
// pad register forms a ring of whole words that shifts 32 bits per clock:
// word k of the blob is bits [32k+31:32k]. Saving rotates the ring once (it
// ends where it started), loading shifts the blob words in.
//
// Blob (32-bit words, Pocket byte order = big-endian words on the bridge):
//   0 magic "CTVS"   1 layout signature (SS_LAYOUT)   2 {format, game file id}
//   3 size in bytes  then game chain, Shooting RAM (2 x 624 words), Racing RAM
//   (4 x 624 words), audio chain.
// A load whose header does not match (other core version or other game file)
// is refused before anything changes.
module savestate_ctrl #(
    parameter int        GAME_W   = 32,
    parameter int        AUDIO_W  = 32,
    parameter [31:0]     LAYOUT   = 32'h0,
    parameter int        P0Line   = 300,
    parameter int        P1Line   = 9,
    parameter int        P1X      = 200
) (
    input  logic               clk,
    input  logic               reset,
    input  logic [9:0]         x_count, y_count,
    input  logic               idle,          // session and games idle
    input  logic               game_valid,
    input  logic [4:0]         game_id,       // from the .ctg file

    // requests from savestate_apf (one-cycle pulses) and the answer
    input  logic               save_req,
    input  logic               load_req,
    output logic               done,          // one-cycle pulse
    output logic               fail,          // with done
    output logic               active,        // a save or load is in progress
    output logic [31:0]        bytes,         // blob size (constant)

    // blob buffer (registered read, 1 clock)
    output logic [11:0]        buf_addr,
    output logic               buf_we,
    output logic [31:0]        buf_wdata,
    input  logic [31:0]        buf_rdata,

    // chains
    output logic               game_ld,
    output logic [GAME_W-1:0]  game_d,
    input  logic [GAME_W-1:0]  game_q,
    output logic               audio_ld,
    output logic [AUDIO_W-1:0] audio_d,
    input  logic [AUDIO_W-1:0] audio_q,

    // RAMs (registered read, 1 clock): Shooting's 2 x 1024 (624 used), Racing's 2496
    output logic               shoot_sel,
    output logic [10:0]        shoot_addr,
    output logic               shoot_we,
    output logic [31:0]        shoot_wdata,
    input  logic [31:0]        shoot_q,
    output logic               race_sel,
    output logic [11:0]        race_addr,
    output logic               race_we,
    output logic [31:0]        race_wdata,
    input  logic [31:0]        race_q
);
    localparam int GameWords = (GAME_W + 31) / 32, AudioWords = (AUDIO_W + 31) / 32;
    localparam int ShootWords = 2 * 624, RaceWords = 4 * 624;
    localparam int Header = 4;
    localparam int GameBase = Header, ShootBase = GameBase + GameWords, RaceBase = ShootBase + ShootWords;
    localparam int AudioBase = RaceBase + RaceWords, Words = AudioBase + AudioWords;
    localparam logic [31:0] Magic = 32'h43545653;   // "CTVS"
    localparam logic [7:0]  Format = 8'd1;
    localparam int Bytes = Words * 4;

    // ---------------------------------------------------------------- rings
    localparam int GameRing = GameWords * 32, AudioRing = AudioWords * 32;
    logic [GameRing-1:0]  game_ring, game_next;
    logic [AudioRing-1:0] audio_ring, audio_next;
    logic [31:0]          in_word;
    generate
        if (GameRing > GAME_W) begin : g_game_pad
            logic [GameRing-GAME_W-1:0] pad;
            assign game_ring = {pad, game_q};
            always_ff @(posedge clk) if (game_ld) pad <= game_next[GameRing-1:GAME_W];
        end else begin : g_game_nopad
            assign game_ring = game_q;
        end
        if (AudioRing > AUDIO_W) begin : g_audio_pad
            logic [AudioRing-AUDIO_W-1:0] pad;
            assign audio_ring = {pad, audio_q};
            always_ff @(posedge clk) if (audio_ld) pad <= audio_next[AudioRing-1:AUDIO_W];
        end else begin : g_audio_nopad
            assign audio_ring = audio_q;
        end
    endgenerate
    assign game_next = {in_word, game_ring[GameRing-1:32]};
    assign audio_next = {in_word, audio_ring[AudioRing-1:32]};
    assign game_d = game_next[GAME_W-1:0];
    assign audio_d = audio_next[AUDIO_W-1:0];

    // ---------------------------------------------------------------- sequencer
    typedef enum logic [3:0] {
        Idle, CheckHdr, Wait0, Header0, GameS, ShootS, RaceS, Wait1, AudioS, Finish
    } stage_t;
    stage_t     stage;
    logic       loading;
    logic [12:0] k;          // word counter within a section (one ahead for reads)
    logic        rd_valid;   // the buffer / RAM read issued last clock returns now
    logic [12:0] rd_k;       // its word index

    // Requests are remembered through reset: the Pocket may ask for a load (wake
    // from sleep) while the core is still held in reset.
    /* verilator lint_off PROCASSINIT */
    logic save_pend = 1'b0, load_pend = 1'b0;
    /* verilator lint_on PROCASSINIT */
    always_ff @(posedge clk) begin
        if (save_req) save_pend <= 1'b1;
        if (load_req) load_pend <= 1'b1;
        if (!reset && stage == Idle && (save_pend || load_pend)) begin
            save_pend <= 1'b0;
            load_pend <= 1'b0;
        end
    end

    wire at_p0 = x_count == 10'd0 && y_count == 10'(P0Line);
    wire at_p1 = x_count == 10'(P1X) && y_count == 10'(P1Line);

    // Shooting RAM address of word j (0..1247): bank 0 at 0, bank 1 at 1024
    function automatic logic [10:0] shoot_ram(input logic [12:0] j);
        return j < 13'd624 ? 11'(j) : 11'(j - 13'd624 + 13'd1024);
    endfunction

    assign active = stage != Idle;
    assign bytes = 32'(Bytes);

    always_comb begin
        buf_addr = 12'(k);
        buf_we = 1'b0;
        buf_wdata = 32'h0;
        game_ld = 1'b0;
        audio_ld = 1'b0;
        in_word = buf_rdata;
        shoot_sel = stage == ShootS || stage == GameS;   // also blocks the game's writes while its registers rotate
        shoot_addr = shoot_ram(k);
        shoot_we = 1'b0;
        shoot_wdata = buf_rdata;
        race_sel = stage == RaceS || stage == GameS;
        race_addr = 12'(k);
        race_we = 1'b0;
        race_wdata = buf_rdata;
        case (stage)
            CheckHdr: buf_addr = 12'(k);
            Header0: if (!loading) begin
                buf_addr = 12'(k);
                buf_we = 1'b1;
                case (k[1:0])
                    2'd0: buf_wdata = Magic;
                    2'd1: buf_wdata = LAYOUT;
                    2'd2: buf_wdata = {Format, 19'd0, game_id};
                    default: buf_wdata = 32'(Bytes);
                endcase
            end
            GameS: if (!loading) begin
                // rotate: word k leaves at the bottom and re-enters at the top
                buf_addr = 12'(GameBase) + 12'(k);
                buf_we = 1'b1;
                buf_wdata = game_ring[31:0];
                in_word = game_ring[31:0];
                game_ld = 1'b1;
            end else begin
                buf_addr = 12'(GameBase) + 12'(k);   // read word k; shift word k-1 in
                game_ld = rd_valid;
            end
            ShootS: if (!loading) begin
                buf_addr = 12'(ShootBase) + 12'(rd_k);
                buf_we = rd_valid;
                buf_wdata = shoot_q;
            end else begin
                buf_addr = 12'(ShootBase) + 12'(k);
                shoot_addr = shoot_ram(rd_k);
                shoot_we = rd_valid;
            end
            RaceS: if (!loading) begin
                buf_addr = 12'(RaceBase) + 12'(rd_k);
                buf_we = rd_valid;
                buf_wdata = race_q;
            end else begin
                buf_addr = 12'(RaceBase) + 12'(k);
                race_addr = 12'(rd_k);
                race_we = rd_valid;
            end
            AudioS: if (!loading) begin
                buf_addr = 12'(AudioBase) + 12'(k);
                buf_we = 1'b1;
                buf_wdata = audio_ring[31:0];
                in_word = audio_ring[31:0];
                audio_ld = 1'b1;
            end else begin
                buf_addr = 12'(AudioBase) + 12'(k);
                audio_ld = rd_valid;
            end
            default: ;
        endcase
    end

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (reset) begin
            stage <= Idle;
            fail <= 1'b0;
            k <= '0;
            rd_valid <= 1'b0;
            rd_k <= '0;
            loading <= 1'b0;
        end else begin
            rd_k <= k;
            case (stage)
                Idle: begin
                    k <= '0;
                    rd_valid <= 1'b0;
                    if (save_pend || load_pend) begin
                        loading <= load_pend && !save_pend;
                        fail <= 1'b0;
                        if (!game_valid) begin
                            fail <= 1'b1;
                            done <= 1'b1;
                        end else if (load_pend && !save_pend) begin
                            stage <= CheckHdr;
                            k <= 13'd1;   // word 0 is being read now
                        end else
                            stage <= Wait0;
                    end
                end
                // header words 0..2 come back one clock after their address
                CheckHdr: begin
                    k <= k + 13'd1;
                    case (rd_k)
                        13'd0: if (buf_rdata != Magic) fail <= 1'b1;
                        13'd1: if (buf_rdata != LAYOUT) fail <= 1'b1;
                        13'd2: if (buf_rdata[31:24] != Format || buf_rdata[4:0] != game_id) fail <= 1'b1;
                        default: ;
                    endcase
                    if (rd_k == 13'd2) begin
                        if (buf_rdata[31:24] != Format || buf_rdata[4:0] != game_id || fail) begin
                            done <= 1'b1;
                            fail <= 1'b1;
                            stage <= Idle;
                        end else
                            stage <= Wait0;
                    end
                end
                Wait0: begin
                    k <= '0;
                    rd_valid <= 1'b0;
                    if (at_p0 && idle) stage <= loading ? GameS : Header0;
                end
                Header0: begin
                    k <= k + 13'd1;
                    if (k == 13'd3) begin
                        k <= '0;
                        stage <= GameS;
                    end
                end
                GameS: begin
                    k <= k + 13'd1;
                    rd_valid <= loading;
                    if (!loading && k == 13'(GameWords - 1)) begin
                        k <= '0;
                        rd_valid <= 1'b0;
                        stage <= ShootS;
                    end
                    if (loading && rd_valid && rd_k == 13'(GameWords - 1)) begin
                        k <= '0;
                        rd_valid <= 1'b0;
                        stage <= ShootS;
                    end
                end
                ShootS, RaceS: begin
                    k <= k + 13'd1;
                    rd_valid <= 1'b1;
                    if (rd_valid && rd_k == 13'(stage == ShootS ? ShootWords - 1 : RaceWords - 1)) begin
                        k <= '0;
                        rd_valid <= 1'b0;
                        stage <= stage == ShootS ? RaceS : Wait1;
                    end
                end
                Wait1: begin
                    k <= '0;
                    rd_valid <= 1'b0;
                    if (at_p1) stage <= AudioS;
                end
                AudioS: begin
                    k <= k + 13'd1;
                    rd_valid <= loading;
                    if ((!loading && k == 13'(AudioWords - 1)) || (loading && rd_valid && rd_k == 13'(AudioWords - 1))) begin
                        k <= '0;
                        rd_valid <= 1'b0;
                        stage <= Finish;
                    end
                end
                Finish: begin
                    done <= 1'b1;
                    stage <= Idle;
                end
                default: stage <= Idle;
            endcase
        end
    end
endmodule
