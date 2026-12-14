// Pocket "Core Settings" values (interact.json). Each setting is a list or a
// slider whose value the Pocket writes to bridge address 0x10000000 + 4 * index;
// the core can read them back. A list's value 0 is always the simulator's
// default, because the registers read 0 until the Pocket writes the saved
// values (the core maps a slider's 0 to its default).
//
// Runs in the bridge clock domain (clk_74a). Not reset by the core reset: the
// Pocket writes persisted values around load time.
module settings_regs (
    input  logic        clk,            // clk_74a
    input  logic        bridge_wr,
    input  logic [31:0] bridge_addr,
    input  logic [31:0] bridge_wr_data,
    output logic [31:0] bridge_rd_data, // valid for addresses 0x100000xx
    output logic [255:0] values         // 16 settings x 16 bits, index i at [16*i +: 16]
);
    logic [15:0] value [16];

    // Power-up value 0 = defaults.
    /* verilator lint_off PROCASSINIT */
    initial for (int i = 0; i < 16; ++i) value[i] = 16'd0;
    /* verilator lint_on PROCASSINIT */

    always_ff @(posedge clk) begin
        if (bridge_wr && bridge_addr[31:6] == 26'h400000) value[bridge_addr[5:2]] <= bridge_wr_data[15:0];
    end

    always_comb begin
        bridge_rd_data = {16'd0, value[bridge_addr[5:2]]};
        for (int i = 0; i < 16; ++i) values[16 * i +: 16] = value[i];
    end
endmodule
