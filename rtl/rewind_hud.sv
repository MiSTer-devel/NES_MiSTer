// =============================================================================
// rewind_hud.sv — Bottom-Center NSO-Style Rewind HUD Overlay (0 M10K, 0 DSP)
// =============================================================================
// Renders a translucent rounded pill overlay in the lower-center CRT-safe
// region of the 256x240 active NES frame (visible ONLY while rewind_active=1):
//
//   scanlines 183..199 (17 px tall, centered at 191), cycles 35..220 (186 px):
//     [  <<  |========128px cyan bar========|  0:51  ]
//
//   - High-contrast dual-stroke rounded border: 1-px solid black outer outline
//     + 1-px bright ice-white inner rim (4-connected corners, never blends into
//     dark, bright, or busy game backgrounds on CRT or HDMI)
//   - Translucent dark-navy pill backdrop inside the rim
//   - Left 9x7 '<<' rewind glyph (bright cyan when buffered, dim at 0:00)
//   - Center 128-px cyan fill bar + white playhead cap + 25/50/75% ticks
//   - Right live M:SS buffered-time readout (4x5 pixel bitmap font)
// =============================================================================

module rewind_hud (
	input        rewind_active,
	input  [8:0] scanline,
	input  [8:0] cycle,
	input  [7:0] rewind_level,  // 0..128 px filled width
	input  [6:0] rewind_secs,   // 0..64 seconds remaining in buffer
	input  [7:0] vid_r,
	input  [7:0] vid_g,
	input  [7:0] vid_b,
	output [7:0] out_r,
	output [7:0] out_g,
	output [7:0] out_b
);

	// Pill bounding box: cycles 35..220 (186 px), scanlines 183..199 (17 px, exact center oy=8 / scanline 191)
	// Placed 24 scanlines (10% of 240p) higher than 208..222 to clear analog CRT bottom overscan.
	wire in_rect = rewind_active &&
	               (scanline >= 9'd183) && (scanline <= 9'd199) &&
	               (cycle    >= 9'd35)  && (cycle    <= 9'd220);

	wire [8:0] ox_full = cycle    - 9'd35;
	wire [8:0] oy_full = scanline - 9'd183;
	wire [7:0] ox      = ox_full[7:0]; // 0..185
	wire [4:0] oy      = oy_full[4:0]; // 0..16

	wire is_corner = ((ox == 8'd0) || (ox == 8'd185)) && ((oy == 5'd0) || (oy == 5'd16));
	wire in_pill   = in_rect && !is_corner;

	// Dual-stroke rounded border: 1-px solid black outer ring shields the 1-px bright
	// ice-white inner rim from game pixels in all 8 directions (including corners).
	wire is_outer_border = in_pill && (
		(oy == 5'd0) || (oy == 5'd16) ||
		(ox == 8'd0) || (ox == 8'd185) ||
		(((ox == 8'd1) || (ox == 8'd184)) && ((oy == 5'd1) || (oy == 5'd15)))
	);

	wire is_inner_border = in_pill && !is_outer_border && (
		(oy == 5'd1) || (oy == 5'd15) ||
		(ox == 8'd1) || (ox == 8'd184) ||
		(((ox == 8'd2) || (ox == 8'd183)) && ((oy == 5'd2) || (oy == 5'd14)))
	);

	// -------------------------------------------------------------------------
	// 1. Left '<<' Rewind Glyph (two 4x7 triangles at ox=9..12 & ox=14..17, oy=5..11)
	// -------------------------------------------------------------------------
	wire       in_glyph_y = (oy >= 5'd5) && (oy <= 5'd11);
	wire [4:0] gy_full    = oy - 5'd5;
	wire [2:0] gy         = gy_full[2:0]; // 0..6
	wire [2:0] g_dy       = (gy >= 3'd3) ? (gy - 3'd3) : (3'd3 - gy); // 0..3

	wire       in_tri1    = in_glyph_y && (ox >= 8'd9)  && (ox <= 8'd12);
	wire       in_tri2    = in_glyph_y && (ox >= 8'd14) && (ox <= 8'd17);
	wire [7:0] tri1_full  = ox - 8'd9;
	wire [7:0] tri2_full  = ox - 8'd14;
	wire [2:0] tri1_x     = tri1_full[2:0];
	wire [2:0] tri2_x     = tri2_full[2:0];
	wire       glyph_px   = in_pill && ((in_tri1 && (tri1_x >= g_dy)) || (in_tri2 && (tri2_x >= g_dy)));
	wire       has_buf    = (rewind_level != 8'd0);

	// -------------------------------------------------------------------------
	// 2. Center 128-px Progress Bar (frame ox=24..153, oy=5..11; fill bx=0..127, oy=6..10)
	// -------------------------------------------------------------------------
	wire       in_bar_box    = in_pill && (ox >= 8'd24) && (ox <= 8'd153) && (oy >= 5'd5) && (oy <= 5'd11);
	wire       bar_frame     = in_bar_box && ((ox == 8'd24) || (ox == 8'd153) || (oy == 5'd5) || (oy == 5'd11));
	wire       in_bar_inner  = in_bar_box && !bar_frame;
	wire [7:0] bx            = ox - 8'd25; // 0..127

	wire       bar_filled    = in_bar_inner && (bx < rewind_level);
	wire       bar_hi_row    = bar_filled && (oy == 5'd6);
	wire       bar_head      = in_bar_inner && has_buf &&
	                           ({1'b0, bx} + 9'd2 >= {1'b0, rewind_level}) &&
	                           ({1'b0, bx} < {1'b0, rewind_level});
	wire       bar_tick      = in_bar_inner && !bar_filled && (oy >= 5'd9) &&
	                           ((bx == 8'd32) || (bx == 8'd64) || (bx == 8'd96));

	// -------------------------------------------------------------------------
	// 3. Right Live M:SS Readout (ox=160..175, oy=6..10, 4x5 bitmap font)
	// -------------------------------------------------------------------------
	wire       over_60  = (rewind_secs >= 7'd60);
	wire [6:0] rem_sec  = over_60 ? (rewind_secs - 7'd60) : rewind_secs;
	wire [3:0] dig_min  = over_60 ? 4'd1 : 4'd0;

	reg  [3:0] dig_tens;
	reg  [3:0] dig_ones;
	reg  [6:0] ones_tmp;
	always @* begin
		if (rem_sec >= 7'd50) begin
			dig_tens = 4'd5;
			ones_tmp = rem_sec - 7'd50;
		end else if (rem_sec >= 7'd40) begin
			dig_tens = 4'd4;
			ones_tmp = rem_sec - 7'd40;
		end else if (rem_sec >= 7'd30) begin
			dig_tens = 4'd3;
			ones_tmp = rem_sec - 7'd30;
		end else if (rem_sec >= 7'd20) begin
			dig_tens = 4'd2;
			ones_tmp = rem_sec - 7'd20;
		end else if (rem_sec >= 7'd10) begin
			dig_tens = 4'd1;
			ones_tmp = rem_sec - 7'd10;
		end else begin
			dig_tens = 4'd0;
			ones_tmp = rem_sec;
		end
		dig_ones = ones_tmp[3:0];
	end

	wire       in_txt_y = in_pill && (oy >= 5'd6) && (oy <= 5'd10);
	wire [4:0] ty_full  = oy - 5'd6;
	wire [2:0] ty       = ty_full[2:0]; // 0..4

	wire       in_min   = in_txt_y && (ox >= 8'd160) && (ox <= 8'd163);
	wire       in_colon = in_txt_y && (ox == 8'd165) && ((ty == 3'd1) || (ty == 3'd3));
	wire       in_tens  = in_txt_y && (ox >= 8'd167) && (ox <= 8'd170);
	wire       in_ones  = in_txt_y && (ox >= 8'd172) && (ox <= 8'd175);

	wire [7:0] min_off  = ox - 8'd160;
	wire [7:0] tens_off = ox - 8'd167;
	wire [7:0] ones_off = ox - 8'd172;
	wire [1:0] min_col  = 2'd3 - min_off[1:0];
	wire [1:0] tens_col = 2'd3 - tens_off[1:0];
	wire [1:0] ones_col = 2'd3 - ones_off[1:0];

	wire       in_digit  = in_min || in_tens || in_ones;
	wire [3:0] cur_digit = in_min  ? dig_min  :
	                       in_tens ? dig_tens :
	                                 dig_ones;
	wire [1:0] cur_col   = in_min  ? min_col  :
	                       in_tens ? tens_col :
	                                 ones_col;

	reg [3:0] font_bits;
	always @* begin
		case ({cur_digit, ty})
			// 0
			{4'd0, 3'd0}: font_bits = 4'b0110;
			{4'd0, 3'd1}: font_bits = 4'b1001;
			{4'd0, 3'd2}: font_bits = 4'b1001;
			{4'd0, 3'd3}: font_bits = 4'b1001;
			{4'd0, 3'd4}: font_bits = 4'b0110;
			// 1
			{4'd1, 3'd0}: font_bits = 4'b0010;
			{4'd1, 3'd1}: font_bits = 4'b0110;
			{4'd1, 3'd2}: font_bits = 4'b0010;
			{4'd1, 3'd3}: font_bits = 4'b0010;
			{4'd1, 3'd4}: font_bits = 4'b0111;
			// 2
			{4'd2, 3'd0}: font_bits = 4'b0110;
			{4'd2, 3'd1}: font_bits = 4'b1001;
			{4'd2, 3'd2}: font_bits = 4'b0010;
			{4'd2, 3'd3}: font_bits = 4'b0100;
			{4'd2, 3'd4}: font_bits = 4'b1111;
			// 3
			{4'd3, 3'd0}: font_bits = 4'b1110;
			{4'd3, 3'd1}: font_bits = 4'b0001;
			{4'd3, 3'd2}: font_bits = 4'b0110;
			{4'd3, 3'd3}: font_bits = 4'b0001;
			{4'd3, 3'd4}: font_bits = 4'b1110;
			// 4
			{4'd4, 3'd0}: font_bits = 4'b1001;
			{4'd4, 3'd1}: font_bits = 4'b1001;
			{4'd4, 3'd2}: font_bits = 4'b1111;
			{4'd4, 3'd3}: font_bits = 4'b0001;
			{4'd4, 3'd4}: font_bits = 4'b0001;
			// 5
			{4'd5, 3'd0}: font_bits = 4'b1111;
			{4'd5, 3'd1}: font_bits = 4'b1000;
			{4'd5, 3'd2}: font_bits = 4'b1110;
			{4'd5, 3'd3}: font_bits = 4'b0001;
			{4'd5, 3'd4}: font_bits = 4'b1110;
			// 6
			{4'd6, 3'd0}: font_bits = 4'b0111;
			{4'd6, 3'd1}: font_bits = 4'b1000;
			{4'd6, 3'd2}: font_bits = 4'b1110;
			{4'd6, 3'd3}: font_bits = 4'b1001;
			{4'd6, 3'd4}: font_bits = 4'b0110;
			// 7
			{4'd7, 3'd0}: font_bits = 4'b1111;
			{4'd7, 3'd1}: font_bits = 4'b0001;
			{4'd7, 3'd2}: font_bits = 4'b0010;
			{4'd7, 3'd3}: font_bits = 4'b0100;
			{4'd7, 3'd4}: font_bits = 4'b0100;
			// 8
			{4'd8, 3'd0}: font_bits = 4'b0110;
			{4'd8, 3'd1}: font_bits = 4'b1001;
			{4'd8, 3'd2}: font_bits = 4'b0110;
			{4'd8, 3'd3}: font_bits = 4'b1001;
			{4'd8, 3'd4}: font_bits = 4'b0110;
			// 9
			{4'd9, 3'd0}: font_bits = 4'b0110;
			{4'd9, 3'd1}: font_bits = 4'b1001;
			{4'd9, 3'd2}: font_bits = 4'b0111;
			{4'd9, 3'd3}: font_bits = 4'b0001;
			{4'd9, 3'd4}: font_bits = 4'b1110;
			default:      font_bits = 4'b0000;
		endcase
	end

	wire text_px = in_colon || (in_digit && font_bits[cur_col]);

	// -------------------------------------------------------------------------
	// 4. Color Compositing (translucent dark-navy pill + vibrant cyan/white HUD)
	// -------------------------------------------------------------------------
	wire [7:0] bg_r = {2'b00, vid_r[7:2]};
	wire [7:0] bg_g = {2'b00, vid_g[7:2]} + 8'h08;
	wire [7:0] bg_b = {2'b00, vid_b[7:2]} + 8'h12;

	reg [7:0] r_mux, g_mux, b_mux;
	always @* begin
		if (!in_pill) begin
			r_mux = vid_r;
			g_mux = vid_g;
			b_mux = vid_b;
		end else if (is_outer_border) begin
			r_mux = 8'h00; g_mux = 8'h00; b_mux = 8'h00; // Crisp black outer outline
		end else if (is_inner_border) begin
			r_mux = 8'hF0; g_mux = 8'hF8; b_mux = 8'hFF; // High-contrast ice-white inner rim
		end else if (bar_head) begin
			r_mux = 8'hFF; g_mux = 8'hFF; b_mux = 8'hFF; // Crisp white playhead
		end else if (bar_hi_row) begin
			r_mux = 8'h68; g_mux = 8'hEC; b_mux = 8'hFF; // Bright cyan top edge
		end else if (bar_filled) begin
			r_mux = 8'h20; g_mux = 8'hD4; b_mux = 8'hFF; // Vibrant NSO cyan fill
		end else if (glyph_px) begin
			r_mux = 8'h58;
			g_mux = has_buf ? 8'hE8 : 8'h68;
			b_mux = has_buf ? 8'hFF : 8'h78;
		end else if (text_px) begin
			r_mux = has_buf ? 8'hE8 : 8'h88;
			g_mux = has_buf ? 8'hF4 : 8'h98;
			b_mux = has_buf ? 8'hFF : 8'hA8;
		end else if (bar_frame || bar_tick) begin
			r_mux = 8'h48; g_mux = 8'h64; b_mux = 8'h78; // Track outline & 25/50/75% ticks
		end else if (in_bar_inner) begin
			r_mux = 8'h10; g_mux = 8'h1C; b_mux = 8'h28; // Deep unfilled groove
		end else begin
			r_mux = bg_r;  g_mux = bg_g;  b_mux = bg_b;  // Translucent dark-navy pill
		end
	end

	assign out_r = r_mux;
	assign out_g = g_mux;
	assign out_b = b_mux;

endmodule
