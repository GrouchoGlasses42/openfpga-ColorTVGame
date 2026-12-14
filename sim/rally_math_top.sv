// sim-rally-math: the division-free arithmetic functions of rtl/tennis_logic.sv
// and rtl/rally_scene.sv, as written there. The sim/rally.mk recipe copies each
// file's "pure arithmetic" section (between its markers) into an include file,
// so these wrappers evaluate the RTL's own text; sim/rally_math_test.cpp sweeps
// every input value.
module rally_math_tennis (
    input  logic signed [11:0] v12,
    input  logic [23:0]        v24,
    input  logic signed [15:0] v16,
    input  logic signed [12:0] v13,
    output logic signed [11:0] y,
    output logic [1:0]         m3,
    output logic [2:0]         m5,
    output logic signed [15:0] q4, q8,
    output logic signed [12:0] q256
);
`include "rally_math_tennis.svh"
    assign y = hockey_y(v12);
    assign m3 = mod3(v24);
    assign m5 = mod5(v24);
    assign q4 = div4(v16);
    assign q8 = div8(v16);
    assign q256 = div256(v13);
endmodule

module rally_math_scene (
    input  logic signed [11:0] v12,
    input  logic [7:0]         v8,
    output logic signed [11:0] x, y,
    output logic [7:0]         digits
);
`include "rally_math_scene.svh"
    assign x = hockey_x(v12);
    assign y = hockey_y(v12);
    assign digits = score_digits(v8);
endmodule

module rally_math_top (
    input  logic signed [11:0] v12,
    input  logic [23:0]        v24,
    input  logic signed [15:0] v16,
    input  logic signed [12:0] v13,
    input  logic [7:0]         v8,
    output logic signed [11:0] tennis_y,
    output logic [1:0]         mod3_out,
    output logic [2:0]         mod5_out,
    output logic signed [15:0] div4_out, div8_out,
    output logic signed [12:0] div256_out,
    output logic signed [11:0] scene_x, scene_y,
    output logic [7:0]         scene_digits
);
    rally_math_tennis tennis (.v12, .v24, .v16, .v13, .y(tennis_y), .m3(mod3_out), .m5(mod5_out),
                              .q4(div4_out), .q8(div8_out), .q256(div256_out));
    rally_math_scene scene (.v12, .v8, .x(scene_x), .y(scene_y), .digits(scene_digits));
endmodule
