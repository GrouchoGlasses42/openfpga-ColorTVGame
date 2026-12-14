// Receives the .ctg game file the Pocket loads into data slot 0 (data.json,
// bridge address 0x00000000) and extracts the game ID. File format (the
// simulator's docs/CONTENT_FORMAT.md): exactly 5 bytes, ASCII "CTG1" then one
// unsigned ID byte, valid IDs 0..16.
//
// The bridge delivers 32-bit words, big-endian (core_top.v sets
// bridge_endian_little = 0): word 0 = 0x43544731 ("CTG1"), word 1 holds the ID
// in bits [31:24].
//
// Runs in the bridge clock domain (clk_74a). The registers are not reset by the
// core reset: the Pocket loads the file while the core is held in reset, and
// the ID must survive the release. They start invalid at configuration.
module ctg_loader (
    input  logic        clk,            // clk_74a
    input  logic        bridge_wr,
    input  logic [31:0] bridge_addr,
    input  logic [31:0] bridge_wr_data,
    output logic [4:0]  game_id,
    output logic        game_valid
);
    localparam logic [31:0] Magic = 32'h43544731; // "CTG1"
    // Power-up values are intentional (see above).
    /* verilator lint_off PROCASSINIT */
    localparam int MaxId = 16;

    logic       magic_ok = 1'b0;
    logic       id_written = 1'b0;
    logic [7:0] id_byte = 8'hff;

    always_ff @(posedge clk) begin
        if (bridge_wr && bridge_addr[31:28] == 4'h0) begin
            if (bridge_addr[27:0] == 28'h0) begin
                magic_ok <= bridge_wr_data == Magic;
                id_written <= 1'b0;   // a new file is arriving
            end
            if (bridge_addr[27:0] == 28'h4) begin
                id_byte <= bridge_wr_data[31:24];
                id_written <= 1'b1;
            end
        end
    end

    /* verilator lint_on PROCASSINIT */

    assign game_valid = magic_ok && id_written && id_byte <= MaxId;
    assign game_id = id_byte[4:0];
endmodule
