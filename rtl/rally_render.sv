// Pixel colour of a rally game screen (content IDs 0-13), matching the
// simulator's Renderer::render_tennis (renderer.cpp): every shape there is a
// filled rectangle painted in order, so here each pixel takes the colour of the
// last shape that covers it. Pure function of position and scene; the scene
// (colours, shapes, score digits) is precomputed and registered by rally_scene.
//
// Paint order: background, court, game layer (boundary rows, dashed net or
// blocks, ping-pong net, hockey walls and barrier), scores, outer paddles,
// inner (doubles) paddles, ball.
//
// Layout constants come from renderer.h: rally_x(col) = 37 + 6*col,
// rally_y(row) = 20 + 4*row; most shapes sit on that 6x4-pixel grid.
module rally_render (
    input  logic [8:0]         x,              // 0..319
    input  logic [7:0]         y,              // 0..239

    // from rally_scene
    input  logic [23:0]        background, court, line_colour, net_colour, score_colour,
    input  logic [23:0]        paddle0_colour, paddle1_colour, ball_colour,
    input  logic               top_line, bottom_line, dashed_net, barrier, blocks, ping_pong_net,
    input  logic               hockey_walls, ice, hockey_ball, doubles, hockey_inner,
    input  logic [7:0]         paddle0_top, paddle0_bottom, paddle1_top, paddle1_bottom,
    input  logic signed [11:0] ball_left, ball_top,
    input  logic               ball_visible, score_visible,
    input  logic [3:0]         score0_ones, score0_tens, score1_ones, score1_tens,
    input  logic               score0_has_tens, score1_has_tens, score0_wide,

    output logic [23:0]        rgb
);
    localparam logic [23:0] BlockRed = 24'hc84458, BlockGreen = 24'h53c178;
    localparam logic [23:0] IceWall = 24'h285c9c, IceBall = 24'h243e70;
    localparam logic [23:0] Puck = 24'h98ff8d, ExteriorPuck = 24'ha098ac;   // hockey_ball.h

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

    // Hockey wall gradient: progress = min(x - rally_x(0), 25);
    // colour = ((153 + 24 * progress / 25) << 16) | 0xff00 | (142 + 49 * progress / 25).
    function automatic logic [23:0] wall_colour(input logic [8:0] px);
        logic [4:0] progress;
        logic [7:0] red, blue;
        progress = px - 9'd37 > 9'd25 ? 5'd25 : 5'(px - 9'd37);
        case (progress)
            5'd0:  {red, blue} = {8'd153, 8'd142};
            5'd1:  {red, blue} = {8'd153, 8'd143};
            5'd2:  {red, blue} = {8'd154, 8'd145};
            5'd3:  {red, blue} = {8'd155, 8'd147};
            5'd4:  {red, blue} = {8'd156, 8'd149};
            5'd5:  {red, blue} = {8'd157, 8'd151};
            5'd6:  {red, blue} = {8'd158, 8'd153};
            5'd7:  {red, blue} = {8'd159, 8'd155};
            5'd8:  {red, blue} = {8'd160, 8'd157};
            5'd9:  {red, blue} = {8'd161, 8'd159};
            5'd10: {red, blue} = {8'd162, 8'd161};
            5'd11: {red, blue} = {8'd163, 8'd163};
            5'd12: {red, blue} = {8'd164, 8'd165};
            5'd13: {red, blue} = {8'd165, 8'd167};
            5'd14: {red, blue} = {8'd166, 8'd169};
            5'd15: {red, blue} = {8'd167, 8'd171};
            5'd16: {red, blue} = {8'd168, 8'd173};
            5'd17: {red, blue} = {8'd169, 8'd175};
            5'd18: {red, blue} = {8'd170, 8'd177};
            5'd19: {red, blue} = {8'd171, 8'd179};
            5'd20: {red, blue} = {8'd172, 8'd181};
            5'd21: {red, blue} = {8'd173, 8'd183};
            5'd22: {red, blue} = {8'd174, 8'd185};
            5'd23: {red, blue} = {8'd175, 8'd187};
            5'd24: {red, blue} = {8'd176, 8'd189};
            default: {red, blue} = {8'd177, 8'd191};
        endcase
        return {red, 8'hff, blue};
    endfunction

    // Rally grid position of this pixel (only meaningful where in_grid_x/y).
    logic        in_grid_x, in_grid_y;
    logic [5:0]  gx;          // (x - 37) / 6
    logic [5:0]  gy;          // (y - 20) / 4

    // Is grid cell (cx, cy) lit by digit `value` whose leftmost column is `col`?
    function automatic logic digit_cell(input logic [3:0] value, input logic [5:0] col,
                                        input logic [5:0] cx, input logic [5:0] cy);
        logic [5:0] column, row;
        logic [3:0] bits;
        column = cx - col;
        row = cy - 6'd6;
        if (cx < col || column > 6'd3 || cy < 6'd6 || row > 6'd7) return 1'b0;
        bits = digit_row(value, row[2:0]);
        return bits[3 - column[1:0]];
    endfunction

    always_comb begin
        logic signed [11:0] sx, sy;
        logic               in_court, on_paddle0, on_paddle1, dash_row, side_column;
        logic [5:0]         ones0, ones1;
        in_grid_x = x >= 9'd37;
        in_grid_y = y >= 8'd20;
        gx = 6'((x - 9'd37) / 6);
        gy = 6'((y - 8'd20) >> 2);
        sx = 12'(x);
        sy = 12'(y);
        in_court = in_grid_x && in_grid_y && x < 9'd283 && y < 8'd220;
        // rows 2, 10, ..., 42, four grid rows (16 pixels) each
        dash_row = in_grid_y && gy >= 6'd2 && gy < 6'd46 && ((gy - 6'd2) % 8) < 4;

        rgb = background;
        // Court: rect(rally_x(0), rally_y(0), 246, 200)
        if (in_court) rgb = court;
        // Boundaries: rows 0 and 49, 246 wide
        if (in_court && ((top_line && gy == 6'd0) || (bottom_line && gy == 6'd49))) rgb = line_colour;
        // Tennis / Volleyball Original net: rect(rally_x(20), rally_y(row), 6, 16), row = 2, 10, ..., 42;
        // Hockey Variant barrier: the same rows, the middle two (18, 26) only while closed.
        if (in_grid_x && gx == 6'd20 && dash_row &&
            (dashed_net || (barrier && (gy < 6'd18 || gy >= 6'd34)))) rgb = net_colour;
        // Variant blocks: red at columns 17 and 21, rows 6 + 8r; green at columns 19 and 23, rows 2 + 8r.
        if (blocks && in_grid_x && in_grid_y) begin
            if ((gx == 6'd17 || gx == 6'd21) && gy <= 6'd46 && gy[2:0] == 3'd6) rgb = BlockRed;
            if ((gx == 6'd19 || gx == 6'd23) && gy <= 6'd42 && gy[2:0] == 3'd2) rgb = BlockGreen;
        end
        // Ping-pong net: rect(rally_x(20), rally_y(34), 6, 16) and rect(rally_x(20), rally_y(42), 6, 16)
        if (ping_pong_net && in_grid_x && in_grid_y && gx == 6'd20 &&
            ((gy >= 6'd34 && gy < 6'd38) || (gy >= 6'd42 && gy < 6'd46))) rgb = 24'hffffff;
        // Hockey walls: rows 0 and 49 across, and beside the goals in columns 0 and 40.
        side_column = x < 9'd43 || x >= 9'd277;
        if (hockey_walls && in_court &&
            (gy == 6'd0 || gy == 6'd49 || (side_column && ((y >= 8'd24 && y < 8'd79) || y >= 8'd150))))
            rgb = ice ? IceWall : wall_colour(x);

        // Scores (Renderer::rally_score_value): ones digit at column 5 (8 from 20 up) on the
        // left, 34 on the right; tens digit five columns further left when >= 10.
        ones0 = score0_wide ? 6'd8 : 6'd5;
        ones1 = 6'd34;
        if (score_visible && in_grid_x && in_grid_y &&
            (digit_cell(score0_ones, ones0, gx, gy) || (score0_has_tens && digit_cell(score0_tens, ones0 - 6'd5, gx, gy)) ||
             digit_cell(score1_ones, ones1, gx, gy) || (score1_has_tens && digit_cell(score1_tens, ones1 - 6'd5, gx, gy))))
            rgb = score_colour;

        // Paddles: rally_x(2) and rally_x(38), 6 wide; doubles inner paddles at
        // columns 12 / 28 (players 1 / 2), or in hockey 14 / 26 (players 2 / 1).
        on_paddle0 = y >= paddle0_top && y < paddle0_bottom;
        on_paddle1 = y >= paddle1_top && y < paddle1_bottom;
        if (in_grid_x && gx == 6'd2 && on_paddle0) rgb = paddle0_colour;
        if (in_grid_x && gx == 6'd38 && on_paddle1) rgb = paddle1_colour;
        if (doubles && in_grid_x) begin
            if (gx == (hockey_inner ? 6'd26 : 6'd12) && on_paddle0) rgb = paddle0_colour;
            if (gx == (hockey_inner ? 6'd14 : 6'd28) && on_paddle1) rgb = paddle1_colour;
        end

        // Ball: rect(ball_x - 3, ball_y - 2, 7, 5); draw_hockey_ball changes colour
        // at the court's horizontal edges (35 <= x < 285).
        if (ball_visible && sx >= ball_left && sx < ball_left + 12'sd7 && sy >= ball_top && sy < ball_top + 12'sd5)
            rgb = !hockey_ball ? ball_colour : ice ? IceBall : (x >= 9'd35 && x < 9'd285) ? Puck : ExteriorPuck;
    end
endmodule
