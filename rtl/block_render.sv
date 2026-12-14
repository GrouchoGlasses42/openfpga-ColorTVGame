// Pixel colour of the Block Kuzushi screen (simulator content ID 16), matching
// the simulator's Renderer::render_block (renderer.cpp): every shape there is a
// filled rectangle painted in order, so here each pixel takes the colour of the
// last shape that covers it. Pure function of position and scene; the scene
// comes straight from block_logic (scores already in BCD).
//
// Paint order: ink background, black field, bricks, score digits (ink),
// paddle (ink), ball (ink, hidden while serving).
module block_render (
    input  logic [8:0]         x,              // 0..319
    input  logic [7:0]         y,              // 0..239

    input  logic [83:0]        bricks,         // block_logic: bit row * 14 + col
    input  logic [11:0]        score_bcd,      // score % 1000, BCD
    input  logic [11:0]        previous_bcd,   // previous_score % 1000, BCD
    input  logic [2:0]         balls_remaining,
    input  logic signed [10:0] paddle_x,
    input  logic [4:0]         paddle_width,
    input  logic signed [10:0] ball_x,
    input  logic signed [10:0] ball_y,
    input  logic               serving,        // ball hidden
    input  logic               show_score,     // render_block(game, show_score); 1 in play

    output logic [23:0]        rgb
);
    localparam logic [23:0] Ink    = 24'hbdaaaa;   // block_ink
    localparam logic [23:0] Field  = 24'h000000;
    localparam logic [23:0] Green  = 24'h8bd36d;   // rows 4, 5
    localparam logic [23:0] Orange = 24'he9bc55;   // rows 2, 3
    localparam logic [23:0] Red    = 24'hef6157;   // rows 0, 1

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

    always_comb begin
        logic signed [10:0] sx, sy;
        logic               in_column, in_row, brick_lit, digit_lit, in_digit;
        logic [3:0]         column, digit_value;
        logic [2:0]         row, digit_y;
        logic [8:0]         digit_x;
        logic [1:0]         digit_column;
        logic [3:0]         bits;
        sx = 11'(x);
        sy = 11'(y);

        // Bricks: rect(36 + col * 18, 42 + row * 8, 14, 6)
        in_column = 1'b0;
        column = '0;
        for (int c = 0; c < 14; ++c)
            if (x >= 9'(36 + 18 * c) && x < 9'(50 + 18 * c)) begin
                in_column = 1'b1;
                column = 4'(c);
            end
        in_row = 1'b0;
        row = '0;
        for (int r = 0; r < 6; ++r)
            if (y >= 8'(42 + 8 * r) && y < 8'(48 + 8 * r)) begin
                in_row = 1'b1;
                row = 3'(r);
            end
        brick_lit = in_column && in_row && bricks[7'(row) * 7'd14 + 7'(column)];

        // Score digits: 4 x 8 cells of 2 x 2 pixels at y = 18; three-digit
        // numbers at x = 60 (score) and 156 (previous score), cells 16 pixels
        // apart; the balls digit at x = 240.
        in_digit = 1'b1;
        digit_x = '0;
        digit_value = '0;
        if (x >= 9'd60 && x < 9'd68) begin digit_x = 9'd60; digit_value = score_bcd[11:8]; end
        else if (x >= 9'd76 && x < 9'd84) begin digit_x = 9'd76; digit_value = score_bcd[7:4]; end
        else if (x >= 9'd92 && x < 9'd100) begin digit_x = 9'd92; digit_value = score_bcd[3:0]; end
        else if (x >= 9'd156 && x < 9'd164) begin digit_x = 9'd156; digit_value = previous_bcd[11:8]; end
        else if (x >= 9'd172 && x < 9'd180) begin digit_x = 9'd172; digit_value = previous_bcd[7:4]; end
        else if (x >= 9'd188 && x < 9'd196) begin digit_x = 9'd188; digit_value = previous_bcd[3:0]; end
        else if (x >= 9'd240 && x < 9'd248) begin digit_x = 9'd240; digit_value = 4'(balls_remaining); end
        else in_digit = 1'b0;
        digit_y = 3'((y - 8'd18) >> 1);
        digit_column = 2'((x - digit_x) >> 1);
        bits = digit_row(digit_value, digit_y);
        digit_lit = show_score && in_digit && y >= 8'd18 && y < 8'd34 && bits[2'd3 - digit_column];

        rgb = Ink;
        if (x >= 9'd32 && x < 9'd288 && y >= 8'd16) rgb = Field;
        if (brick_lit) rgb = row < 3'd2 ? Red : row < 3'd4 ? Orange : Green;
        if (digit_lit) rgb = Ink;
        // Paddle: rect(paddle_x, 218, paddle_width, 4)
        if (sx >= paddle_x && sx < paddle_x + $signed({6'd0, paddle_width}) && y >= 8'd218 && y < 8'd222) rgb = Ink;
        // Ball: rect(ball_x, ball_y, 6, 4) unless serving
        if (!serving && sx >= ball_x && sx < ball_x + 11'sd6 && sy >= ball_y && sy < ball_y + 11'sd4) rgb = Ink;
    end
endmodule
