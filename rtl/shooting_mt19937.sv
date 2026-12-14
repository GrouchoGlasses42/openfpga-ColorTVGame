// std::mt19937 (32-bit Mersenne Twister, as in libstdc++), for the Shooting
// Game's generators (core.cpp: std::mt19937 shooting_random; demo.cpp:
// Demo::shooting_random_).
//
// `reset` seeds it like std::mt19937(seed): x[0] = seed,
// x[i] = 1812433253 * (x[i-1] ^ (x[i-1] >> 30)) + i, one word per clock
// (624 clocks, `busy` high). Each `next` pulse then produces the next output
// of operator() after 4 clocks (`valid` pulse, `value`).
//
// BANKS = 2 holds two independent generators (time-multiplexed: one datapath,
// one RAM, a state bank each); `bank` selects the generator a `reset` or
// `next` pulse applies to (ignored with BANKS = 1).
//
// The 624-word states live in a simple dual-port RAM (one read, one write per
// clock; inferred as block RAM). Instead of regenerating all 624 words at once
// (libstdc++'s _M_gen_rand), each output computes one word of the recurrence
//   x[k+624] = x[k+397] ^ twist(x[k], x[k+1])
// in place, in a circular buffer: the output sequence is identical.
module shooting_mt19937 #(
    parameter int BANKS = 1
) (
    // BEGIN save state ports (tools/gen_savestate.py)
    input  logic           ss_ld,   // load the chain from ss_d this clock
    input  logic [ 160:0]  ss_d,
    output logic [ 160:0]  ss_q,
    // END save state ports
    input  logic        clk,
    input  logic        reset,   // synchronous: (re)seed generator `bank` with `seed`
    input  logic [31:0] seed,
    input  logic        next,    // one-cycle request; ignored while busy
    input  logic        bank,    // generator for this reset / next (BANKS = 2)
    output logic        busy,
    output logic        valid,   // one-cycle pulse: `value` holds the new output
    output logic [31:0] value,
    // save states (savestate_ctrl.sv): direct access to the state RAM while idle
    input  logic        ss_mem_sel,
    input  logic [10:0] ss_mem_addr,   // {bank, word}
    input  logic        ss_mem_we,
    input  logic [31:0] ss_mem_wdata,
    output logic [31:0] ss_mem_q       // registered read, 1 clock
);
    localparam int N = 624, M = 397;
    localparam int AW = BANKS > 1 ? 11 : 10;

    typedef enum logic [2:0] { Seed, Ready, Read0, Read1, Read2, Twist } stage_t;
    stage_t stage;
    assign busy = stage != Ready;

    logic cur;   // generator in use (0 with BANKS = 1)

    // ---- state RAM: {bank, x[0..623]}, no reset (fully written while seeding)
    logic [31:0]   mem [0:(BANKS > 1 ? 2048 : N)-1];
    logic [AW-1:0] raddr, waddr;
    logic [31:0]   rdata, wdata;
    logic          we;
    logic [AW-1:0] ram_waddr, ram_raddr;
    assign ram_waddr = ss_mem_sel ? AW'(ss_mem_addr) : waddr;
    assign ram_raddr = ss_mem_sel ? AW'(ss_mem_addr) : raddr;
    always_ff @(posedge clk) begin
        if (ss_mem_sel ? ss_mem_we : we) mem[ram_waddr] <= ss_mem_sel ? ss_mem_wdata : wdata;
        rdata <= mem[ram_raddr];
    end
    assign ss_mem_q = rdata;

    // Per generator: k mod 624 (the word replaced by the next output),
    // (k + 1) mod 624 and (k + 397) mod 624.
    logic [9:0]  index_bank [2], index1_bank [2], far_bank [2];   // [1] unused with BANKS = 1
    logic [9:0]  index, index1, far;   // of generator `cur`
    assign index = index_bank[cur];
    assign index1 = index1_bank[cur];
    assign far = far_bank[cur];

    logic [31:0] seed_word; // last word written while seeding
    logic        word0_upper;   // bit 31 of x[k]
    logic [30:0] word1_lower;   // bits 30..0 of x[k+1]

    // Seeding: x[i] = 1812433253 * (x[i-1] ^ (x[i-1] >> 30)) + i
    logic [31:0] seed_next;
    assign seed_next = 32'd1812433253 * (seed_word ^ (seed_word >> 30)) + 32'(index);

    // Recurrence for x[k+624] from x[k], x[k+1] (the bits kept above) and x[k+397] (rdata).
    logic [31:0] mixed, twisted, tempered;
    always_comb begin
        logic [31:0] t;
        mixed = {word0_upper, word1_lower};
        twisted = rdata ^ (mixed >> 1) ^ (mixed[0] ? 32'h9908b0df : 32'h0);
        t = twisted;
        t = t ^ (t >> 11);
        t = t ^ ((t << 7) & 32'h9d2c5680);
        t = t ^ ((t << 15) & 32'hefc60000);
        tempered = t ^ (t >> 18);
    end

    function automatic logic [AW-1:0] address(input logic b, input logic [9:0] i);
        return BANKS > 1 ? AW'({b, i}) : AW'(i);
    endfunction

    always_comb begin
        we = 1'b0;
        waddr = address(cur, index);
        wdata = twisted;
        raddr = address(cur, index);
        case (stage)
            Seed: begin
                we = 1'b1;
                wdata = index == 10'd0 ? seed_word : seed_next;
            end
            Read0: raddr = address(cur, index);
            Read1: raddr = address(cur, index1);
            Read2: raddr = address(cur, far);
            Twist: we = 1'b1;
            default: ;
        endcase
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            stage <= Seed;
            cur <= BANKS > 1 ? bank : 1'b0;
            index_bank[BANKS > 1 ? bank : 1'b0] <= '0;
            seed_word <= seed;
            valid <= 1'b0;
            value <= '0;
        end else begin
            valid <= 1'b0;
            case (stage)
                Seed: begin
                    if (index != 10'd0) seed_word <= seed_next;
                    if (index == 10'(N - 1)) begin
                        index_bank[cur] <= '0;
                        index1_bank[cur] <= 10'd1;
                        far_bank[cur] <= 10'(M);
                        stage <= Ready;
                    end else index_bank[cur] <= index + 10'd1;
                end
                Ready: if (next) begin
                    cur <= BANKS > 1 ? bank : 1'b0;
                    stage <= Read0;
                end
                Read0: stage <= Read1;                       // rdata <= x[k] at the end
                Read1: begin word0_upper <= rdata[31]; stage <= Read2; end
                Read2: begin word1_lower <= rdata[30:0]; stage <= Twist; end
                Twist: begin                                 // rdata = x[k+397]
                    value <= tempered;
                    valid <= 1'b1;
                    index_bank[cur] <= index1;
                    index1_bank[cur] <= index1 == 10'(N - 1) ? '0 : index1 + 10'd1;
                    far_bank[cur] <= far == 10'(N - 1) ? '0 : far + 10'd1;
                    stage <= Ready;
                end
                default: stage <= Ready;
            endcase
        end
        // BEGIN save state (tools/gen_savestate.py)
        if (ss_ld) begin
            cur <= ss_d[0:0];
            far_bank[0] <= ss_d[10:1];
            far_bank[1] <= ss_d[20:11];
            index1_bank[0] <= ss_d[30:21];
            index1_bank[1] <= ss_d[40:31];
            index_bank[0] <= ss_d[50:41];
            index_bank[1] <= ss_d[60:51];
            seed_word <= ss_d[92:61];
            stage <= stage_t'(ss_d[95:93]);
            valid <= ss_d[96:96];
            value <= ss_d[128:97];
            word0_upper <= ss_d[129:129];
            word1_lower <= ss_d[160:130];
        end
        // END save state
    end
    // BEGIN save state chain (tools/gen_savestate.py)
    assign ss_q[160:0] = {word1_lower, word0_upper, value, valid, stage, seed_word, index_bank[1], index_bank[0],
        index1_bank[1], index1_bank[0], far_bank[1], far_bank[0], cur};
    // END save state chain
endmodule
