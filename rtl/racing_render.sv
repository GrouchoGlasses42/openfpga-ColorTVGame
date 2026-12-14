// Pixel colour of the Racing 112 screen, matching the simulator's
// Renderer::render_racing(racing, show_score, player_visible) and
// render_racing_score (renderer.cpp), for the three pictures core.cpp draws:
//   - the game (play, pause): render_racing(game, true, racing_player_visible);
//   - the preview (launch menu): render_racing(demo.racing, false): no score,
//     players always drawn (racing_logic drives player_visible high);
//   - the result screen: the preview, then render_racing_score(game.state()).
// show_score draws the game's score digits (score2 when score_two_players);
// racing_logic provides both. Every shape there is a filled rectangle
// painted in order, so each pixel takes the colour of the last shape covering
// it: background, road, dirt rows, border dashes, traffic, players, scores.
// Pure function of position and the scene registers of racing_logic.
//
// Geometry (racing.h): road x 54..265, cells 4 x 5 pixels, racing_x(col) =
// 54 + 4 * col; divider at racing_x(26) = 158..161 in narrow and 2P modes.
module racing_render (
    input  logic [8:0]         x,              // 0..319
    input  logic [7:0]         y,              // 0..239

    input  logic               st_two_players, st_narrow, st_more_cars,
    input  logic [8:0]         road_scroll,    // 0..269
    input  logic               dirt_top, dirt_bottom,
    input  logic [8:0]         dirt_split,     // rows < split use dirt_top
    input  logic [8:0]         player_x, player2_x,
    input  logic               player_visible, player2_visible,
    input  logic [8:0]         car0_x, car1_x, car2_x, car3_x,
    input  logic signed [10:0] car0_y, car1_y, car2_y, car3_y,
    input  logic [3:0]         collided,
    input  logic               show_score,     // draw render_racing_score(game)
    input  logic               score_two_players, // the game's two_players
    input  logic [3:0]         score_tens, score_ones, score2_tens, score2_ones,

    output logic [23:0]        rgb
);
    localparam logic [23:0] Background = 24'h66594a;
    localparam logic [23:0] Dirt       = 24'h965b2c;
    localparam logic [23:0] DirtBorder = 24'hf5b84b;
    localparam logic [23:0] Opponent   = 24'hf5ed48;
    localparam logic [23:0] Collided   = 24'hffc782;
    localparam logic [23:0] Score      = 24'hffffff;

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

    // score_digit(left, 20, digit, white, 4): 4 columns of 4 pixels; row r covers
    // y 20 + r*33/8 .. 20 + (r+1)*33/8, i.e. 4 pixels each, the last one 5.
    function automatic logic digit_pixel(input logic [3:0] digit, input logic [8:0] left,
                                         input logic [8:0] px, input logic [7:0] py);
        logic [8:0] dx;
        logic [7:0] dy;
        logic [2:0] row;
        logic [3:0] bits;
        dx = px - left;
        dy = py - 8'd20;
        if (px < left || dx >= 9'd16 || py < 8'd20 || dy >= 8'd33) return 1'b0;
        row = dy >= 8'd28 ? 3'd7 : 3'(dy >> 2);
        bits = digit_row(digit, row);
        return bits[3 - dx[3:2]];
    endfunction

    // car_shape(): 6 x 6 cells; body in columns 2-3, wheels in columns 0 and 5
    // (rows 1-2 and 4-5), two-pixel bridges in columns 1 and 4. Opponents are
    // clipped to y 9..223.
    function automatic logic car_pixel(input logic [8:0] cx, input logic signed [10:0] cy, input logic opponent,
                                       input logic [8:0] px, input logic [7:0] py);
        logic signed [11:0] dx, dy;
        logic [2:0] col;
        logic wheel_row, bridge_row;
        dx = 12'(px) - 12'(cx);
        dy = 12'(py) - 12'(cy);
        if (dx < 0 || dx >= 12'sd24 || dy < 0 || dy >= 12'sd30) return 1'b0;
        if (opponent && (py < 8'd9 || py >= 8'd224)) return 1'b0;
        col = 3'(dx >> 2);
        wheel_row = (dy >= 12'sd5 && dy < 12'sd15) || dy >= 12'sd20;
        bridge_row = dy == 12'sd9 || dy == 12'sd10 || dy == 12'sd24 || dy == 12'sd25;
        case (col)
            3'd2, 3'd3: return 1'b1;
            3'd0, 3'd5: return wheel_row;
            default:    return bridge_row;
        endcase
    endfunction

    always_comb begin
        logic on_road, dirt, gap, border;
        logic [23:0] road_color, border_color, player_color;
        road_color = st_two_players ? 24'h287b53 : st_narrow ? 24'h6514a4 : 24'h39b800;
        border_color = st_narrow && !st_two_players ? 24'hd9b5f5 : 24'hc3f5df;
        player_color = st_two_players ? 24'h98ff8d : st_narrow ? 24'hffa0cd : 24'heb65e7;
        on_road = x >= 9'd54 && x < 9'd266;
        dirt = {1'b0, y} < dirt_split ? dirt_top : dirt_bottom;
        // Dashes are 240 rows starting at road_scroll - 270 and road_scroll: the
        // 30-row gap is road_scroll - 30 <= y < road_scroll.
        gap = {1'b0, y} < road_scroll && road_scroll - {1'b0, y} <= 9'd30;
        border = (x >= 9'd54 && x < 9'd58) || (x >= 9'd262 && x < 9'd266) ||
                 ((st_narrow || st_two_players) && x >= 9'd158 && x < 9'd162);

        rgb = Background;
        if (on_road) rgb = dirt ? Dirt : road_color;
        if (border && !gap) rgb = dirt ? DirtBorder : border_color;
        if (car_pixel(car0_x, car0_y, 1'b1, x, y)) rgb = collided[0] ? Collided : Opponent;
        if (st_more_cars && car_pixel(car1_x, car1_y, 1'b1, x, y)) rgb = collided[1] ? Collided : Opponent;
        if (st_two_players && car_pixel(car2_x, car2_y, 1'b1, x, y)) rgb = collided[2] ? Collided : Opponent;
        if (st_two_players && st_more_cars && car_pixel(car3_x, car3_y, 1'b1, x, y))
            rgb = collided[3] ? Collided : Opponent;
        if (player_visible && car_pixel(player_x, 11'sd194, 1'b0, x, y)) rgb = player_color;
        if (st_two_players && player2_visible && car_pixel(player2_x, 11'sd194, 1'b0, x, y)) rgb = player_color;
        if (show_score && (digit_pixel(score_tens, 9'd70, x, y) || digit_pixel(score_ones, 9'd102, x, y))) rgb = Score;
        if (show_score && score_two_players && (digit_pixel(score2_tens, 9'd174, x, y) || digit_pixel(score2_ones, 9'd206, x, y)))
            rgb = Score;
    end
endmodule
