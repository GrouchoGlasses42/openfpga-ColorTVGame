// Save states, Pocket side: the APF host commands 0x00A0 (save) and 0x00A4
// (load), as core_bridge_cmd decodes them, and the blob buffer.
//
// Same protocol as groucho's NintendoArcade core (cores/common/ss_apf.sv):
//   save: savestate_start rising -> ack, busy; the core streams its state into
//         the buffer (save_req, done) -> ok. The Pocket then reads SIZE bytes
//         from savestate_addr.
//   load: the Pocket writes the blob to savestate_addr, then savestate_load
//         rising -> ack, busy; the core restores from the buffer (load_req,
//         done) -> ok, or err when the core refuses the blob.
//
// The buffer is a dual-clock block RAM: port A on the bridge (clk_74a, at
// 0x40000000), port B for savestate_ctrl.sv in the core clock domain. Requests
// and completion cross the clock domains as toggles.
module savestate_apf #(
    parameter int        AW   = 12        // buffer words = 2**AW (32-bit)
) (
    input  logic [31:0] size,             // blob size in bytes (constant, <= 4 * 2**AW)
    input  logic        clk_74a,
    input  logic [31:0] bridge_addr,
    input  logic        bridge_wr,
    input  logic [31:0] bridge_wr_data,
    output logic [31:0] bridge_rd_data,   // valid for bridge_addr[31:28] == 4

    input  logic        savestate_start,
    output logic        savestate_start_ack,
    output logic        savestate_start_busy,
    output logic        savestate_start_ok,
    output logic        savestate_start_err,
    input  logic        savestate_load,
    output logic        savestate_load_ack,
    output logic        savestate_load_busy,
    output logic        savestate_load_ok,
    output logic        savestate_load_err,
    output logic [31:0] savestate_addr,
    output logic [31:0] savestate_size,
    output logic [31:0] savestate_maxloadsize,

    input  logic          clk_core,
    output logic          save_req,       // one clk_core pulse
    output logic          load_req,       // one clk_core pulse
    input  logic          done,           // one clk_core pulse
    input  logic          fail,           // with done
    input  logic [AW-1:0] buf_addr,
    input  logic          buf_we,
    input  logic [31:0]   buf_wdata,
    output logic [31:0]   buf_rdata
);
    assign savestate_addr        = 32'h40000000;
    assign savestate_size        = size;
    assign savestate_maxloadsize = size;

    // ---------------------------------------------------------------- buffer
    logic [31:0] ram [0:(1 << AW) - 1];
    wire bridge_win = bridge_addr[31:28] == 4'h4;
    // Intel's true dual-port, dual-clock template (a port that writes reads
    // back the new data), so Quartus infers an M10K pair.
    always_ff @(posedge clk_74a) begin
        if (bridge_wr && bridge_win) begin
            ram[bridge_addr[AW+1:2]] <= bridge_wr_data;
            bridge_rd_data <= bridge_wr_data;
        end else
            bridge_rd_data <= ram[bridge_addr[AW+1:2]];
    end
    always_ff @(posedge clk_core) begin
        if (buf_we) begin
            ram[buf_addr] <= buf_wdata;
            buf_rdata <= buf_wdata;
        end else
            buf_rdata <= ram[buf_addr];
    end

    // ---------------------------------------------------------------- APF handshake (clk_74a)
    /* verilator lint_off PROCASSINIT */
    logic       start_d = 1'b0, load_d = 1'b0;
    logic       req_tgl = 1'b0, req_is_load = 1'b0;
    logic       busy = 1'b0, was_load = 1'b0;
    logic [2:0] done_s = 3'd0;
    logic       done_tgl = 1'b0, fail_core = 1'b0, fail_core_s = 1'b0;
    logic [2:0] req_s = 3'd0;
    logic       is_load_s0 = 1'b0, is_load_s1 = 1'b0;
    /* verilator lint_on PROCASSINIT */

    always_ff @(posedge clk_74a) begin
        start_d <= savestate_start;
        load_d  <= savestate_load;
        done_s  <= {done_s[1:0], done_tgl};
        savestate_start_ack <= 1'b0;
        savestate_load_ack  <= 1'b0;

        if (savestate_start && !start_d && !busy) begin
            savestate_start_ack  <= 1'b1;
            savestate_start_busy <= 1'b1;
            savestate_start_ok   <= 1'b0;
            savestate_start_err  <= 1'b0;
            busy <= 1'b1;
            was_load <= 1'b0;
            req_is_load <= 1'b0;
            req_tgl <= ~req_tgl;
        end else if (savestate_load && !load_d && !busy) begin
            savestate_load_ack  <= 1'b1;
            savestate_load_busy <= 1'b1;
            savestate_load_ok   <= 1'b0;
            savestate_load_err  <= 1'b0;
            busy <= 1'b1;
            was_load <= 1'b1;
            req_is_load <= 1'b1;
            req_tgl <= ~req_tgl;
        end

        if (busy && done_s[2] != done_s[1]) begin
            busy <= 1'b0;
            if (was_load) begin
                savestate_load_busy <= 1'b0;
                savestate_load_ok   <= !fail_core_s;
                savestate_load_err  <= fail_core_s;
            end else begin
                savestate_start_busy <= 1'b0;
                savestate_start_ok   <= !fail_core_s;
                savestate_start_err  <= fail_core_s;
            end
        end
    end
    // fail_core is stable long before its done toggle is seen in clk_74a
    always_ff @(posedge clk_74a) fail_core_s <= fail_core;

    // ---------------------------------------------------------------- core side (clk_core)
    always_ff @(posedge clk_core) begin
        req_s      <= {req_s[1:0], req_tgl};
        is_load_s0 <= req_is_load;
        is_load_s1 <= is_load_s0;
        save_req   <= (req_s[2] != req_s[1]) && !is_load_s1;
        load_req   <= (req_s[2] != req_s[1]) &&  is_load_s1;
        if (done) begin
            done_tgl  <= ~done_tgl;
            fail_core <= fail;
        end
    end
endmodule
