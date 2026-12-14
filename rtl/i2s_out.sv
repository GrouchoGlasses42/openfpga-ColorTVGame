// Analogue Pocket audio output: 48 kHz stereo, signed 16-bit, I2S, in the core's
// own 12.288 MHz clock domain (no clock crossing).
//
// APF requirements (Analogue developer docs, "Bus Communication"): MCLK
// 12.288 MHz = 256 Fs; SCLK = 64 Fs = MCLK / 4 is re-created on the system FPGA
// edge-synchronous with MCLK (it is not a pin); data latched on SCLK rising
// edges; LRCK low = left, high = right; I2S: first bit one SCLK after the LRCK
// edge; 16 active bits then 16 spacer bits per channel.
//
// MCLK choice: audio_mclk is the core clock itself (the PLL's 12.288 MHz
// output, 74.25 MHz * fractional = 12.287999 MHz). The template instead derives
// MCLK from clk_74a with a fractional accumulator, which has a full 13.5 ns
// (one clk_74a period) of edge jitter and runs at a rate slightly different
// from the core clock, so samples would need a clock-domain crossing and would
// occasionally slip. Using the core clock, the sample generator (exactly 256
// clocks per sample) and the serialiser share one clock: every sample is sent
// exactly once, there is no CDC, and MCLK is a clean PLL clock. 12.287999 MHz
// is 0.08 ppm from nominal, far inside any audio tolerance.
//
// Signal timing, with c = an 8-bit counter of MCLK (= clk) rising edges that
// wraps every 256 clocks (one LRCK period), and b = c[7:2] the bit slot 0..63:
//   - LRCK and DAC change only on the MCLK rising edge that starts a bit slot
//     (c[1:0] == 0), plus clock-to-out; they then hold for 4 MCLK periods.
//     The re-created SCLK falls on that edge and rises 2 MCLK later, mid-bit.
//   - LRCK = 0 for b = 0..31 (left), 1 for b = 32..63 (right): 128 MCLK each.
//   - Within a channel slot p = b % 32: p = 0 is the I2S delay bit (0),
//     p = 1..16 carry the sample MSB first (bit 16 - p), p = 17..31 are 0.
//   - sample_l and sample_r are both captured on the clock edge before b = 0
//     (c == 255); they must be stable registers there. audio_engine updates
//     them exactly once per 256 clocks, so each sample is transmitted once,
//     with a fixed latency of under 512 clocks.
//   - audio_sclk is SCLK for debugging only (high for c[1:0] = 2, 3).
module i2s_out (
    input  logic               clk,          // 12.288 MHz core clock, also MCLK
    input  logic               reset,
    input  logic signed [15:0] sample_l,
    input  logic signed [15:0] sample_r,
    output logic               audio_mclk,
    output logic               audio_lrck,
    output logic               audio_dac,
    output logic               audio_sclk     // not a Pocket pin; debug
);
    logic [7:0]  count, next_count;
    logic [15:0] word_l, word_r;
    logic [4:0]  slot_bit;
    logic [15:0] word;

    assign audio_mclk = clk;
    assign next_count = count + 8'd1;
    assign slot_bit = next_count[6:2];
    assign word = next_count[7] ? word_r : word_l;

    always_ff @(posedge clk) begin
        if (reset) begin
            count <= '0;
            word_l <= '0;
            word_r <= '0;
            audio_lrck <= 1'b0;
            audio_dac <= 1'b0;
            audio_sclk <= 1'b0;
        end else begin
            count <= next_count;
            audio_sclk <= next_count[1];
            if (count == 8'd255) begin
                word_l <= sample_l;
                word_r <= sample_r;
            end
            if (count[1:0] == 2'd3) begin        // next clock starts bit slot next_count[7:2]
                audio_lrck <= next_count[7];
                audio_dac <= slot_bit >= 5'd1 && slot_bit <= 5'd16 ? word[4'(5'd16 - slot_bit)] : 1'b0;
            end
        end
    end
endmodule
