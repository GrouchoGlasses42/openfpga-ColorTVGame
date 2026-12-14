// Pixel colour of the Shooting Game screen, matching the simulator's
// Renderer::render_shooting (renderer.cpp) and the Renderer::rally_score_value
// it uses. Every shape there is a filled rectangle painted in order, so each
// pixel takes the colour of the last shape that covers it. Pure function of
// position and scene; the scene inputs come straight from shooting_logic and
// only change between frames.
//
// Layout (renderer.h): rally_x(col) = 37 + 6*col, rally_y(row) = 20 + 4*row.
module shooting_render (
    input  logic [8:0]         x,              // 0..319
    input  logic [7:0]         y,              // 0..239

    input  logic               show_score,     // render_shooting(show_score); 1 in gameplay
    input  logic               hit,            // ShootingState::hit
    input  logic signed [11:0] shooter_y,      // ShootingState::shooter_y
    input  logic               small_shooter,  // paddle_height(0) == 16
    input  logic signed [11:0] target_y,       // ShootingState::target_y
    input  logic               small_target,   // paddle_height(1) == 16
    input  logic               target_visible, // Shooting::target_visible()
    input  logic [11:0]        shot_x,         // ShootingState::shot_x
    input  logic signed [11:0] shot_y,         // ShootingState::shot_y
    input  logic               shot_visible,   // Shooting::shot_visible()
    input  logic [3:0]         shots_tens,     // left score: shots / 10 % 10
    input  logic [3:0]         shots_ones,     //             shots % 10
    input  logic               shots_ge10,     //             shots >= 10
    input  logic               shots_ge20,     //             shots >= 20
    input  logic [3:0]         hits_tens,      // right score: hits
    input  logic [3:0]         hits_ones,
    input  logic               hits_ge10,

    output logic [23:0]        rgb
);
    localparam logic [23:0] Background    = 24'h46a79a;
    localparam logic [23:0] HitBackground = 24'hcb4042;
    localparam logic [23:0] Objects       = 24'hf3d66b;
    localparam logic [23:0] HitObjects    = 24'hffd5ff;
    localparam logic [23:0] Boundary      = 24'h86ffff;
    localparam logic [23:0] Score         = 24'hffc9fa;
    localparam logic [23:0] ShotColor     = 24'h8ddade;
    localparam logic [23:0] HitShot       = 24'hffd5ff;

    // score_digits.h: four columns by eight rows, bit 3 is the leftmost column.
    function automatic logic [3:0] digit_row(input logic [3:0] digit, input logic [2:0] row);
        logic [31:0] rows; // eight 4-bit rows, row 0 in the top nibble
        case (digit)
            4'd0: rows = 32'hf999999f;
            4'd1: rows = 32'h11111111;
            4'd2: rows = 32'hf11f888f;
            4'd3: rows = 32'hf11f111f;
            4'd4: rows = 32'h999f1111;
            4'd5: rows = 32'hf88f111f;
            4'd6: rows = 32'hf88f999f;
            4'd7: rows = 32'hf9991111;
            4'd8: rows = 32'hf99f999f;
            default: rows = 32'hf99f111f; // 9
        endcase
        return rows[31 - 4 * row -: 4];
    endfunction

    // Is grid cell (cx, cy) lit by `digit` whose leftmost column is `col`?
    // rect(rally_x(col + cell), rally_y(6 + row), 6, 4) for each lit cell.
    function automatic logic digit_cell(input logic [3:0] digit, input logic [5:0] col,
                                        input logic [5:0] cx, input logic [5:0] cy);
        logic [5:0] column, row;
        logic [3:0] bits;
        column = cx - col;
        row = cy - 6'd6;
        if (cx < col || column > 6'd3 || cy < 6'd6 || row > 6'd7) return 1'b0;
        bits = digit_row(digit, row[2:0]);
        return bits[3 - column[1:0]];
    endfunction

    logic       in_grid;
    logic [5:0] gx, gy;     // rally grid cell of this pixel: (x - 37) / 6, (y - 20) / 4

    always_comb begin
        logic signed [11:0] sx, sy, shooter_half, target_top, target_bottom;
        logic [5:0]         left_ones;
        logic               score_lit;
        sx = 12'(x);
        sy = 12'(y);
        in_grid = x >= 9'd37 && y >= 8'd20;
        gx = 6'((x - 9'd37) / 6);
        gy = 6'((y - 8'd20) >> 2);

        // Renderer::rally_score_value: ones digit at column 5 (8 from 20 up) on
        // the left, 34 on the right; tens digit five columns further left.
        left_ones = shots_ge20 ? 6'd8 : 6'd5;
        score_lit = digit_cell(shots_ones, left_ones, gx, gy) ||
                    (shots_ge10 && digit_cell(shots_tens, left_ones - 6'd5, gx, gy)) ||
                    digit_cell(hits_ones, 6'd34, gx, gy) ||
                    (hits_ge10 && digit_cell(hits_tens, 6'd29, gx, gy));

        // Paddles: drawn 16 or 32 rows high, centred like the C++ expressions
        // shooter_top() + h0/2 - height/2 = shooter_y - height/2 and
        // target_top() + h1/2 - height/2 = target_y (+8 when small), clipped to rows 20..219.
        shooter_half = small_shooter ? 12'sd8 : 12'sd16;
        target_top = target_y + (small_target ? 12'sd8 : 12'sd0);
        target_bottom = target_top + (small_target ? 12'sd16 : 12'sd32);

        rgb = hit ? HitBackground : Background;
        // Boundaries: rect(rally_x(0), rally_y(0 or 49), 246, 4)
        if (x >= 9'd37 && x < 9'd283 && ((y >= 8'd20 && y < 8'd24) || (y >= 8'd216 && y < 8'd220))) rgb = Boundary;
        if (show_score && in_grid && score_lit) rgb = Score;
        if (x >= 9'd49 && x < 9'd55 && y >= 8'd20 && y < 8'd220 &&
            sy >= shooter_y - shooter_half && sy < shooter_y + shooter_half) rgb = hit ? HitObjects : Objects;
        if (target_visible && x >= 9'd265 && x < 9'd271 && y >= 8'd20 && y < 8'd220 &&
            sy >= target_top && sy < target_bottom) rgb = hit ? HitObjects : Objects;
        // Shot: rect(shot_x, shot_y - 2, 7, 5)
        if (shot_visible && sx >= $signed(shot_x) && sx < $signed(shot_x) + 12'sd7 &&
            sy >= shot_y - 12'sd2 && sy < shot_y + 12'sd3) rgb = hit ? HitShot : ShotColor;
    end
endmodule
