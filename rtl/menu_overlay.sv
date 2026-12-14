// Draws the menus over the game picture and applies the Color option, as
// Renderer::render / Graphics (renderer.cpp, graphics.cpp) and core.cpp do
// after the game is drawn:
//   darken_panel (launch, pause and result menus), the selected row's
//   0x295166 bar, text (5x7 font, 6-pixel advance) and option arrows in the
//   row's colour, the launch menu's scroll arrows, then grayscale() and
//   monochrome_selection_outline() when Color is off.
// The display list (up to 9 text rows) comes from session.sv. The row covering
// the current line is selected before the line's first pixel; per pixel only
// that row is examined.
//
// Pipeline: x/y/game_rgb at stage 0, rgb out 5 clocks later (registered).
module menu_overlay #(
    parameter int ROW_BITS = 68
) (
    input  logic                  clk,
    input  logic [8:0]            x,           // stage 0: visible column (0..319 while active)
    input  logic [7:0]            y,           // visible row
    input  logic                  line_load,   // one pulse before each line's first pixel (x, y of that line)
    input  logic [23:0]           game_rgb,    // stage 0

    input  logic [9*ROW_BITS-1:0] rows,
    input  logic                  darken, hl_valid, up_arrow, down_arrow, gray, outline,
    input  logic [8:0]            hl_x0, hl_x1,
    input  logic [7:0]            hl_y0, hl_y1,

    output logic [23:0]           rgb          // stage 5
);
    // ---------------------------------------------------------------- the line's row
    logic       cur_valid, cur_arrows;
    logic [7:0] cur_ty;
    logic [8:0] cur_ax, cur_aend, cur_bx, cur_bend;
    logic [9:0] cur_abase, cur_bbase;
    logic [1:0] cur_color;
    always_ff @(posedge clk)
        if (line_load) begin
            cur_valid <= 1'b0;
            for (int i = 0; i < 9; i++) begin
                logic [ROW_BITS-1:0] r;
                r = rows[ROW_BITS * i +: ROW_BITS];
                // band [ty - 1, ty + 8): the text and the arrows (centre ty + 3, +-4)
                if (r[ROW_BITS-1] && {1'b0, y} + 9'd1 >= {1'b0, r[ROW_BITS-2 -: 8]} &&
                    {1'b0, y} < {1'b0, r[ROW_BITS-2 -: 8]} + 9'd8) begin
                    cur_valid <= 1'b1;
                    {cur_ty, cur_ax, cur_aend, cur_abase, cur_bx, cur_bend, cur_bbase, cur_arrows, cur_color} <=
                        r[ROW_BITS-2:0];
                end
            end
        end

    // ---------------------------------------------------------------- stage 0
    logic       in_a, in_b, text_band;
    logic [7:0] dx, idx;
    logic [2:0] col;
    logic [3:0] dy;                 // y - ty + 1 (0..8)
    logic [9:0] char_addr;
    assign dy = 4'(y - cur_ty + 8'd1);
    assign text_band = cur_valid && dy >= 4'd1 && dy <= 4'd7;
    assign in_a = x >= cur_ax && x < cur_aend;
    assign in_b = x >= cur_bx && x < cur_bend;
    assign dx = in_a ? 8'(x - cur_ax) : 8'(x - cur_bx);
    assign idx = dx / 8'd6;
    assign col = 3'(dx - idx * 8'd6);
    assign char_addr = (in_a ? cur_abase : cur_bbase) + 10'(idx);

    // Graphics::horizontal_arrow(151, y + 6, left) and (236, y + 6, right): a
    // 5-column triangle (half-height = distance from the tip) and a 2x3 stem.
    logic arrow;
    always_comb begin
        logic [3:0] ady;            // |row - centre|, centre = ty + 3 (dy == 4)
        ady = dy >= 4'd4 ? dy - 4'd4 : 4'd4 - dy;
        arrow = 1'b0;
        if (cur_valid && cur_arrows && dy <= 4'd8) begin
            if (x >= 9'd151 && x <= 9'd155) arrow = {1'b0, ady} <= 5'(x - 9'd151);
            if (x >= 9'd156 && x <= 9'd157) arrow = ady <= 4'd1;
            if (x >= 9'd236 && x <= 9'd240) arrow = {1'b0, ady} <= 5'(9'd240 - x);
            if (x >= 9'd234 && x <= 9'd235) arrow = ady <= 4'd1;
        end
    end
    // Graphics::arrow(87, up) / arrow(181, down): 5-row triangle centred on x = 160, 3x2 stem.
    logic scroll_arrow;
    always_comb begin
        logic [8:0] half, adx;
        adx = x >= 9'd160 ? x - 9'd160 : 9'd160 - x;
        scroll_arrow = 1'b0;
        if (up_arrow) begin
            if (y >= 8'd87 && y <= 8'd91) scroll_arrow = adx <= 9'(y - 8'd87);
            if (y >= 8'd92 && y <= 8'd93 && x >= 9'd159 && x <= 9'd161) scroll_arrow = 1'b1;
        end
        if (down_arrow) begin
            if (y >= 8'd181 && y <= 8'd185) scroll_arrow = adx <= 9'(8'd185 - y);
            if (y >= 8'd179 && y <= 8'd180 && x >= 9'd159 && x <= 9'd161) scroll_arrow = 1'b1;
        end
        half = 9'd0;
    end
    logic in_panel, in_hl, on_border;
    assign in_panel = darken && x >= 9'd48 && x < 9'd272 && y >= 8'd48 && y < 8'd204;
    assign in_hl = hl_valid && x >= hl_x0 && x < hl_x1 && y >= hl_y0 && y < hl_y1;
    assign on_border = in_hl && (x == hl_x0 || x == hl_x1 - 9'd1 || y == hl_y0 || y == hl_y1 - 8'd1);

    // ---------------------------------------------------------------- ROMs (stages 1, 2)
    logic [5:0] char_code;
    logic [4:0] glyph_bits;
    logic [2:0] s1_row;
    menu_rom rom (.clk, .char_addr, .char_code, .glyph_code(char_code), .glyph_row(s1_row), .glyph_bits);

    logic [23:0] s1_rgb, s2_rgb, s3_rgb, s4_rgb;
    logic [2:0]  s1_col, s2_col;
    logic        s1_text, s2_text, s1_arrow, s2_arrow, s1_scroll, s2_scroll, s1_panel, s2_panel, s1_hl, s2_hl;
    logic        s1_border, s2_border, s3_border, s4_border;
    logic [1:0]  s1_color, s2_color;
    always_ff @(posedge clk) begin
        s1_rgb <= game_rgb;
        s1_col <= col;
        s1_row <= 3'(dy - 4'd1);
        s1_text <= text_band && (in_a || in_b);
        s1_arrow <= arrow;
        s1_scroll <= scroll_arrow;
        s1_panel <= in_panel;
        s1_hl <= in_hl;
        s1_border <= on_border && outline;
        s1_color <= cur_color;

        s2_rgb <= s1_rgb;
        s2_col <= s1_col;
        s2_text <= s1_text;
        s2_arrow <= s1_arrow;
        s2_scroll <= s1_scroll;
        s2_panel <= s1_panel;
        s2_hl <= s1_hl;
        s2_border <= s1_border;
        s2_color <= s1_color;
    end

    // ---------------------------------------------------------------- stage 2: compose
    always_ff @(posedge clk) begin
        logic [23:0] c, ink;
        ink = s2_color == 2'd1 ? 24'h70e0ff : s2_color == 2'd2 ? 24'h888888 : 24'hffffff;
        c = s2_rgb;
        if (s2_panel) c = (c & 24'hfefefe) >> 1;
        if (s2_hl) c = 24'h295166;
        // column 5 is the gap (an out-of-range select reads 0 in Verilator but not in Quartus)
        if ((s2_text && s2_col <= 3'd4 && glyph_bits[3'd4 - s2_col]) || s2_arrow) c = ink;
        if (s2_scroll) c = 24'hffffff;
        s3_rgb <= c;
        s3_border <= s2_border;
    end

    // ---------------------------------------------------------------- stages 3, 4: Graphics::grayscale
    // luma = (299 r + 587 g + 114 b + 500) / 1000; / 1000 as * 268436 >> 28 (exact below 2^18).
    logic [17:0] luma_sum;
    always_ff @(posedge clk) begin
        luma_sum <= 18'(10'd299 * s3_rgb[23:16]) + 18'(10'd587 * s3_rgb[15:8]) + 18'(7'd114 * s3_rgb[7:0]) + 18'd500;
        s4_rgb <= s3_rgb;
        s4_border <= s3_border;
    end
    always_ff @(posedge clk) begin
        logic [36:0] product;
        logic [7:0] luma;
        product = 37'(luma_sum) * 37'd268436;
        luma = product[35:28];
        rgb <= s4_border ? 24'hffffff : gray ? {luma, luma, luma} : s4_rgb;
    end
endmodule
