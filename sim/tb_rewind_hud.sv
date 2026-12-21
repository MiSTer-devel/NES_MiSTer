`timescale 1ns/1ps
// =============================================================================
// tb_rewind_hud.sv — Self-Checking Icarus Verilog Testbench for rtl/rewind_hud.sv
// =============================================================================
// Verifies:
//   Test 1: Complete passthrough when rewind_active=0 (NTSC/PAL 0..311, pre-render 511)
//   Test 2: Exact bounding box (scanlines 183..199, cycles 35..220 — 24 lines /
//           10% of 240p higher than 208..222), rounded corners, wraparound guard
//           (439..455), and passthrough everywhere outside (including old 200..222)
//   Test 3: High-contrast dual-stroke border (1-px #000000 outer + 1-px #F0F8FF
//           inner rim), exact pixel counts, 4-connected corner continuity, and
//           0-contact 8-neighbor isolation between inner rim and game video
//           across black, white, SMB sky-blue, bright cyan, and level=0/128
//   Test 4: Interior HUD elements across edge cases (backdrop math, 270-px bar
//           frame, rewind_level=0,1,2,64,127,128,255, dim text at level=0, and
//           exact 16x5 M:SS bitmap verification covering all digits 0..9)
// =============================================================================

module tb_rewind_hud;

	reg        rewind_active = 1'b0;
	reg  [8:0] scanline      = 9'd0;
	reg  [8:0] cycle         = 9'd0;
	reg  [7:0] rewind_level  = 8'd0;
	reg  [6:0] rewind_secs   = 7'd0;
	reg  [7:0] vid_r         = 8'd0;
	reg  [7:0] vid_g         = 8'd0;
	reg  [7:0] vid_b         = 8'd0;

	wire [7:0] out_r;
	wire [7:0] out_g;
	wire [7:0] out_b;

	rewind_hud dut (
		.rewind_active (rewind_active),
		.scanline      (scanline),
		.cycle         (cycle),
		.rewind_level  (rewind_level),
		.rewind_secs   (rewind_secs),
		.vid_r         (vid_r),
		.vid_g         (vid_g),
		.vid_b         (vid_b),
		.out_r         (out_r),
		.out_g         (out_g),
		.out_b         (out_b)
	);

	// 19x188 flattened grid (scanlines 182..200, cycles 34..221) storing pixel classes:
	//   0 = game video (passthrough)
	//   1 = outer black border (#000000)
	//   2 = inner bright rim   (#F0F8FF)
	//   3 = pill interior
	reg [1:0] grid [0:3571];

	integer sl, cyc, gx, gy, dx, dy, nx, ny;
	integer bg_idx, lvl_idx, sec_idx;
	integer outer_cnt, inner_cnt, interior_cnt, pass_cnt;
	integer glyph_cnt, frame_cnt, fill_cnt, head_cnt, hi_cnt, tick_cnt, text_cnt;
	integer err_cnt;
	integer row_i, col_i, s_min, s_rem, s_tens, s_ones;

	reg [23:0] test_bg [0:3];
	reg [23:0] cur_bg;
	reg  [7:0] test_lvl [0:6];
	reg  [6:0] test_sec [0:7];
	reg [15:0] got_row_bits;
	reg [15:0] exp_row_bits;

	// Expected 4x5 font bitmap lookup for exact M:SS verification (all digits 0..9)
	reg [3:0] exp_font [0:49];

	task automatic eval_px(
		input       act,
		input [8:0] s,
		input [8:0] c,
		input [7:0] lvl,
		input [6:0] sec,
		input [7:0] r,
		input [7:0] g,
		input [7:0] b
	);
		begin
			rewind_active = act;
			scanline      = s;
			cycle         = c;
			rewind_level  = lvl;
			rewind_secs   = sec;
			vid_r         = r;
			vid_g         = g;
			vid_b         = b;
			#1;
		end
	endtask

	task automatic check_rgb(
		input [7:0] er,
		input [7:0] eg,
		input [7:0] eb,
		input integer tag
	);
		begin
			if (out_r !== er || out_g !== eg || out_b !== eb) begin
				$display("FAIL [tag=%0d sl=%0d cyc=%0d]: got #%02x%02x%02x, expected #%02x%02x%02x",
					tag, scanline, cycle, out_r, out_g, out_b, er, eg, eb);
				err_cnt = err_cnt + 1;
				if (err_cnt >= 20) $fatal(1);
			end
		end
	endtask

	initial begin
		err_cnt = 0;

		test_bg[0] = 24'h000000; // Pure black (caves/space)
		test_bg[1] = 24'hFFFFFF; // Pure white (clouds/snow)
		test_bg[2] = 24'h5C94FC; // SMB sky blue
		test_bg[3] = 24'hA4E4FC; // Bright ice cyan

		test_lvl[0] = 8'd0;
		test_lvl[1] = 8'd1;
		test_lvl[2] = 8'd2;
		test_lvl[3] = 8'd64;
		test_lvl[4] = 8'd127;
		test_lvl[5] = 8'd128;
		test_lvl[6] = 8'd255;

		test_sec[0] = 7'd0;  // 0:00
		test_sec[1] = 7'd12; // 0:12
		test_sec[2] = 7'd27; // 0:27
		test_sec[3] = 7'd34; // 0:34
		test_sec[4] = 7'd48; // 0:48
		test_sec[5] = 7'd56; // 0:56
		test_sec[6] = 7'd59; // 0:59
		test_sec[7] = 7'd64; // 1:04

		// Golden 4x5 digit bitmaps (index = digit*5 + row)
		// 0
		exp_font[0]  = 4'b0110; exp_font[1]  = 4'b1001; exp_font[2]  = 4'b1001; exp_font[3]  = 4'b1001; exp_font[4]  = 4'b0110;
		// 1
		exp_font[5]  = 4'b0010; exp_font[6]  = 4'b0110; exp_font[7]  = 4'b0010; exp_font[8]  = 4'b0010; exp_font[9]  = 4'b0111;
		// 2
		exp_font[10] = 4'b0110; exp_font[11] = 4'b1001; exp_font[12] = 4'b0010; exp_font[13] = 4'b0100; exp_font[14] = 4'b1111;
		// 3
		exp_font[15] = 4'b1110; exp_font[16] = 4'b0001; exp_font[17] = 4'b0110; exp_font[18] = 4'b0001; exp_font[19] = 4'b1110;
		// 4
		exp_font[20] = 4'b1001; exp_font[21] = 4'b1001; exp_font[22] = 4'b1111; exp_font[23] = 4'b0001; exp_font[24] = 4'b0001;
		// 5
		exp_font[25] = 4'b1111; exp_font[26] = 4'b1000; exp_font[27] = 4'b1110; exp_font[28] = 4'b0001; exp_font[29] = 4'b1110;
		// 6
		exp_font[30] = 4'b0111; exp_font[31] = 4'b1000; exp_font[32] = 4'b1110; exp_font[33] = 4'b1001; exp_font[34] = 4'b0110;
		// 7
		exp_font[35] = 4'b1111; exp_font[36] = 4'b0001; exp_font[37] = 4'b0010; exp_font[38] = 4'b0100; exp_font[39] = 4'b0100;
		// 8
		exp_font[40] = 4'b0110; exp_font[41] = 4'b1001; exp_font[42] = 4'b0110; exp_font[43] = 4'b1001; exp_font[44] = 4'b0110;
		// 9
		exp_font[45] = 4'b0110; exp_font[46] = 4'b1001; exp_font[47] = 4'b0111; exp_font[48] = 4'b0001; exp_font[49] = 4'b1110;

		// =====================================================================
		// TEST 1: Full passthrough when rewind_active = 0 (NTSC + PAL + 511)
		// =====================================================================
		for (sl = 0; sl <= 311; sl = sl + 1) begin
			for (cyc = 0; cyc <= 340; cyc = cyc + 1) begin
				eval_px(1'b0, sl[8:0], cyc[8:0], 8'd96, 7'd42, 8'hAA, 8'h55, 8'hCC);
				check_rgb(8'hAA, 8'h55, 8'hCC, 100);
			end
		end
		// Pre-render scanline 511 (both rewind_active=0 and 1)
		for (cyc = 0; cyc <= 340; cyc = cyc + 1) begin
			eval_px(1'b0, 9'd511, cyc[8:0], 8'd96, 7'd42, 8'h33, 8'h77, 8'hBB);
			check_rgb(8'h33, 8'h77, 8'hBB, 101);
			eval_px(1'b1, 9'd511, cyc[8:0], 8'd96, 7'd42, 8'h33, 8'h77, 8'hBB);
			check_rgb(8'h33, 8'h77, 8'hBB, 102);
		end
		if (err_cnt !== 0) $fatal(1);
		$display("PASS Test 1: Passthrough when rewind_active=0 (NTSC/PAL 0..311) and on pre-render scanline 511");

		// =====================================================================
		// TEST 2: Bounding box, 10% upward shift, wraparound guard & passthrough
		// =====================================================================
		for (sl = 0; sl <= 311; sl = sl + 1) begin
			for (cyc = 0; cyc <= 340; cyc = cyc + 1) begin
				if (sl < 183 || sl > 199 || cyc < 35 || cyc > 220) begin
					eval_px(1'b1, sl[8:0], cyc[8:0], 8'd96, 7'd42, 8'hA5, 8'h5A, 8'hC3);
					check_rgb(8'hA5, 8'h5A, 8'hC3, 200);
				end
			end
		end
		// Verify no 8-bit scanline wraparound aliasing at sl = 183+256..199+256 (439..455)
		for (sl = 439; sl <= 455; sl = sl + 1) begin
			for (cyc = 35; cyc <= 220; cyc = cyc + 1) begin
				eval_px(1'b1, sl[8:0], cyc[8:0], 8'd96, 7'd42, 8'hA5, 8'h5A, 8'hC3);
				check_rgb(8'hA5, 8'h5A, 8'hC3, 205);
			end
		end
		// Explicitly verify 4 extreme rounded corners pass through game video
		eval_px(1'b1, 9'd183, 9'd35,  8'd96, 7'd42, 8'hDE, 8'hAD, 8'hBE); check_rgb(8'hDE, 8'hAD, 8'hBE, 201);
		eval_px(1'b1, 9'd183, 9'd220, 8'd96, 7'd42, 8'hDE, 8'hAD, 8'hBE); check_rgb(8'hDE, 8'hAD, 8'hBE, 202);
		eval_px(1'b1, 9'd199, 9'd35,  8'd96, 7'd42, 8'hDE, 8'hAD, 8'hBE); check_rgb(8'hDE, 8'hAD, 8'hBE, 203);
		eval_px(1'b1, 9'd199, 9'd220, 8'd96, 7'd42, 8'hDE, 8'hAD, 8'hBE); check_rgb(8'hDE, 8'hAD, 8'hBE, 204);
		if (err_cnt !== 0) $fatal(1);
		$display("PASS Test 2: Exact bounding box (183..199 x 35..220), corners, wraparound guard, and external passthrough");

		// =====================================================================
		// TEST 3: Dual-stroke border colors, counts, continuity, and isolation
		// =====================================================================
		// Use a unique non-HUD background color (#AA55CC) first to classify pixels cleanly
		outer_cnt    = 0;
		inner_cnt    = 0;
		interior_cnt = 0;
		pass_cnt     = 0;
		for (gy = 0; gy <= 18; gy = gy + 1) begin
			for (gx = 0; gx <= 187; gx = gx + 1) begin
				sl  = 182 + gy;
				cyc = 34  + gx;
				eval_px(1'b1, sl[8:0], cyc[8:0], 8'd64, 7'd30, 8'hAA, 8'h55, 8'hCC);
				if (out_r === 8'hAA && out_g === 8'h55 && out_b === 8'hCC) begin
					grid[gy * 188 + gx] = 2'd0;
					pass_cnt = pass_cnt + 1;
				end else if (out_r === 8'h00 && out_g === 8'h00 && out_b === 8'h00) begin
					grid[gy * 188 + gx] = 2'd1;
					outer_cnt = outer_cnt + 1;
				end else if (out_r === 8'hF0 && out_g === 8'hF8 && out_b === 8'hFF) begin
					grid[gy * 188 + gx] = 2'd2;
					inner_cnt = inner_cnt + 1;
				end else begin
					grid[gy * 188 + gx] = 2'd3;
					interior_cnt = interior_cnt + 1;
				end
			end
		end

		// Exact expected geometry counts:
		//   Outer black ring: 2*184 + 2*15 + 4 corner notches = 402
		//   Inner ice-white rim: 2*182 + 2*13 + 4 corner notches = 394
		//   Total pill pixels: 186*17 - 4 = 3158 -> interior = 3158 - 402 - 394 = 2362
		if (outer_cnt !== 402 || inner_cnt !== 394 || interior_cnt !== 2362) begin
			$display("FAIL Test 3: Unexpected border counts! outer=%0d (exp 402), inner=%0d (exp 394), interior=%0d (exp 2362)",
				outer_cnt, inner_cnt, interior_cnt);
			$fatal(1);
		end

		// Verify 8-neighbor isolation: NO inner rim pixel (2) may touch ANY game pixel (0),
		// and NO pill interior pixel (3) may touch ANY game pixel (0).
		for (gy = 1; gy <= 17; gy = gy + 1) begin
			for (gx = 1; gx <= 186; gx = gx + 1) begin
				if (grid[gy * 188 + gx] == 2'd2) begin
					for (dy = -1; dy <= 1; dy = dy + 1) begin
						for (dx = -1; dx <= 1; dx = dx + 1) begin
							ny = gy + dy;
							nx = gx + dx;
							if (grid[ny * 188 + nx] == 2'd0) begin
								$display("FAIL Test 3: Inner rim at (%0d,%0d) touches game pixel at (%0d,%0d)!",
									182 + gy, 34 + gx, 182 + ny, 34 + nx);
								$fatal(1);
							end
						end
					end
				end
				if (grid[gy * 188 + gx] == 2'd3) begin
					for (dy = -1; dy <= 1; dy = dy + 1) begin
						for (dx = -1; dx <= 1; dx = dx + 1) begin
							ny = gy + dy;
							nx = gx + dx;
							if (grid[ny * 188 + nx] == 2'd0) begin
								$display("FAIL Test 3: Pill interior at (%0d,%0d) leaks to game pixel at (%0d,%0d)!",
									182 + gy, 34 + gx, 182 + ny, 34 + nx);
								$fatal(1);
							end
						end
					end
				end
			end
		end

		// Verify 4-connected continuity of both rings at all 4 corners
		// Top-left: outer=(1,2)-(2,2)-(2,1), inner=(2,3)-(3,3)-(3,2) in grid coords (gy=sl-182, gx=cyc-34)
		if (grid[1 * 188 + 2] !== 2'd1 || grid[2 * 188 + 2] !== 2'd1 || grid[2 * 188 + 1] !== 2'd1 ||
		    grid[2 * 188 + 3] !== 2'd2 || grid[3 * 188 + 3] !== 2'd2 || grid[3 * 188 + 2] !== 2'd2) begin
			$display("FAIL Test 3: Top-left corner continuity broken!");
			$fatal(1);
		end
		// Top-right: outer=(1,185)-(2,185)-(2,186), inner=(2,184)-(3,184)-(3,185)
		if (grid[1 * 188 + 185] !== 2'd1 || grid[2 * 188 + 185] !== 2'd1 || grid[2 * 188 + 186] !== 2'd1 ||
		    grid[2 * 188 + 184] !== 2'd2 || grid[3 * 188 + 184] !== 2'd2 || grid[3 * 188 + 185] !== 2'd2) begin
			$display("FAIL Test 3: Top-right corner continuity broken!");
			$fatal(1);
		end
		// Bottom-left: outer=(17,2)-(16,2)-(16,1), inner=(16,3)-(15,3)-(15,2)
		if (grid[17 * 188 + 2] !== 2'd1 || grid[16 * 188 + 2] !== 2'd1 || grid[16 * 188 + 1] !== 2'd1 ||
		    grid[16 * 188 + 3] !== 2'd2 || grid[15 * 188 + 3] !== 2'd2 || grid[15 * 188 + 2] !== 2'd2) begin
			$display("FAIL Test 3: Bottom-left corner continuity broken!");
			$fatal(1);
		end
		// Bottom-right: outer=(17,185)-(16,185)-(16,186), inner=(16,184)-(15,184)-(15,185)
		if (grid[17 * 188 + 185] !== 2'd1 || grid[16 * 188 + 185] !== 2'd1 || grid[16 * 188 + 186] !== 2'd1 ||
		    grid[16 * 188 + 184] !== 2'd2 || grid[15 * 188 + 184] !== 2'd2 || grid[15 * 188 + 185] !== 2'd2) begin
			$display("FAIL Test 3: Bottom-right corner continuity broken!");
			$fatal(1);
		end

		// Verify border colors are invariant across backgrounds AND extreme rewind levels (0 and 128)
		for (bg_idx = 0; bg_idx < 4; bg_idx = bg_idx + 1) begin
			cur_bg = test_bg[bg_idx];
			for (gy = 1; gy <= 17; gy = gy + 1) begin
				for (gx = 1; gx <= 186; gx = gx + 1) begin
					sl  = 182 + gy;
					cyc = 34  + gx;
					eval_px(1'b1, sl[8:0], cyc[8:0], (bg_idx == 0) ? 8'd0 : (bg_idx == 1) ? 8'd128 : 8'd64,
						(bg_idx == 1) ? 7'd64 : 7'd30,
						cur_bg[23:16], cur_bg[15:8], cur_bg[7:0]);
					if (grid[gy * 188 + gx] == 2'd1)
						check_rgb(8'h00, 8'h00, 8'h00, 300 + bg_idx);
					else if (grid[gy * 188 + gx] == 2'd2)
						check_rgb(8'hF0, 8'hF8, 8'hFF, 310 + bg_idx);
				end
			end
		end
		if (err_cnt !== 0) $fatal(1);
		$display("PASS Test 3: Dual-stroke border (402 outer #000000 + 394 inner #F0F8FF), 4-connected corners, 0-contact isolation");

		// =====================================================================
		// TEST 4: Interior HUD elements & boundary values
		// =====================================================================
		// 4a. Translucent pill backdrop math (ox=5, oy=8 -> sl=191, cyc=40)
		eval_px(1'b1, 9'd191, 9'd40, 8'd64, 7'd30, 8'h00, 8'h00, 8'h00);
		check_rgb(8'h00, 8'h08, 8'h12, 400);
		eval_px(1'b1, 9'd191, 9'd40, 8'd64, 7'd30, 8'hFF, 8'hFF, 8'hFF);
		check_rgb(8'h3F, 8'h47, 8'h51, 401);
		if (err_cnt !== 0) $fatal(1);

		// 4b. Progress bar frame (270 px), fill, highlight, playhead, ticks, and '<<' glyph
		frame_cnt = 0;
		for (sl = 188; sl <= 194; sl = sl + 1) begin
			for (cyc = 59; cyc <= 188; cyc = cyc + 1) begin
				if (sl == 188 || sl == 194 || cyc == 59 || cyc == 188) begin
					eval_px(1'b1, sl[8:0], cyc[8:0], 8'd64, 7'd30, 8'h00, 8'h00, 8'h00);
					check_rgb(8'h48, 8'h64, 8'h78, 402);
					frame_cnt = frame_cnt + 1;
				end
			end
		end
		if (frame_cnt !== 270 || err_cnt !== 0) begin
			$display("FAIL Test 4b: bar_frame count=%0d (exp 270) errs=%0d", frame_cnt, err_cnt);
			$fatal(1);
		end
		for (lvl_idx = 0; lvl_idx < 7; lvl_idx = lvl_idx + 1) begin
			glyph_cnt = 0;
			fill_cnt  = 0;
			head_cnt  = 0;
			hi_cnt    = 0;
			tick_cnt  = 0;

			// Scan '<<' glyph box (ox=9..17 -> cyc=44..52, oy=5..11 -> sl=188..194)
			for (sl = 188; sl <= 194; sl = sl + 1) begin
				for (cyc = 44; cyc <= 52; cyc = cyc + 1) begin
					eval_px(1'b1, sl[8:0], cyc[8:0], test_lvl[lvl_idx], 7'd30, 8'h00, 8'h00, 8'h00);
					if (test_lvl[lvl_idx] != 8'd0 && out_r === 8'h58 && out_g === 8'hE8 && out_b === 8'hFF)
						glyph_cnt = glyph_cnt + 1;
					else if (test_lvl[lvl_idx] == 8'd0 && out_r === 8'h58 && out_g === 8'h68 && out_b === 8'h78)
						glyph_cnt = glyph_cnt + 1;
				end
			end
			if (glyph_cnt !== 32) begin
				$display("FAIL Test 4b: lvl=%0d glyph_cnt=%0d (exp 32)", test_lvl[lvl_idx], glyph_cnt);
				$fatal(1);
			end

			// Scan bar inner area (bx=0..127 -> cyc=60..187, oy=6..10 -> sl=189..193)
			for (sl = 189; sl <= 193; sl = sl + 1) begin
				for (cyc = 60; cyc <= 187; cyc = cyc + 1) begin
					eval_px(1'b1, sl[8:0], cyc[8:0], test_lvl[lvl_idx], 7'd30, 8'h00, 8'h00, 8'h00);
					if (out_r === 8'hFF && out_g === 8'hFF && out_b === 8'hFF)
						head_cnt = head_cnt + 1;
					else if (out_r === 8'h68 && out_g === 8'hEC && out_b === 8'hFF)
						hi_cnt = hi_cnt + 1;
					else if (out_r === 8'h20 && out_g === 8'hD4 && out_b === 8'hFF)
						fill_cnt = fill_cnt + 1;
					else if (out_r === 8'h48 && out_g === 8'h64 && out_b === 8'h78)
						tick_cnt = tick_cnt + 1;
				end
			end

			// Check exact pixel counts per level edge case
			if (test_lvl[lvl_idx] == 8'd0) begin
				if (head_cnt !== 0 || hi_cnt !== 0 || fill_cnt !== 0 || tick_cnt !== 6) begin
					$display("FAIL Test 4b (lvl=0): head=%0d hi=%0d fill=%0d tick=%0d", head_cnt, hi_cnt, fill_cnt, tick_cnt);
					$fatal(1);
				end
			end else if (test_lvl[lvl_idx] == 8'd1) begin
				if (head_cnt !== 5 || hi_cnt !== 0 || fill_cnt !== 0 || tick_cnt !== 6) begin
					$display("FAIL Test 4b (lvl=1): head=%0d hi=%0d fill=%0d tick=%0d", head_cnt, hi_cnt, fill_cnt, tick_cnt);
					$fatal(1);
				end
			end else if (test_lvl[lvl_idx] == 8'd2) begin
				if (head_cnt !== 10 || hi_cnt !== 0 || fill_cnt !== 0 || tick_cnt !== 6) begin
					$display("FAIL Test 4b (lvl=2): head=%0d hi=%0d fill=%0d tick=%0d", head_cnt, hi_cnt, fill_cnt, tick_cnt);
					$fatal(1);
				end
			end else if (test_lvl[lvl_idx] == 8'd64) begin
				// 62 non-head cols * (1 hi + 4 fill) = 62 hi, 248 fill; 2 head cols * 5 = 10 head; 2 ticks (64,96) * 2 rows = 4
				if (head_cnt !== 10 || hi_cnt !== 62 || fill_cnt !== 248 || tick_cnt !== 4) begin
					$display("FAIL Test 4b (lvl=64): head=%0d hi=%0d fill=%0d tick=%0d", head_cnt, hi_cnt, fill_cnt, tick_cnt);
					$fatal(1);
				end
			end else if (test_lvl[lvl_idx] == 8'd127) begin
				if (head_cnt !== 10 || hi_cnt !== 125 || fill_cnt !== 500 || tick_cnt !== 0) begin
					$display("FAIL Test 4b (lvl=127): head=%0d hi=%0d fill=%0d tick=%0d", head_cnt, hi_cnt, fill_cnt, tick_cnt);
					$fatal(1);
				end
			end else if (test_lvl[lvl_idx] == 8'd128) begin
				if (head_cnt !== 10 || hi_cnt !== 126 || fill_cnt !== 504 || tick_cnt !== 0) begin
					$display("FAIL Test 4b (lvl=128): head=%0d hi=%0d fill=%0d tick=%0d", head_cnt, hi_cnt, fill_cnt, tick_cnt);
					$fatal(1);
				end
			end else if (test_lvl[lvl_idx] == 8'd255) begin
				// Clamped above 128: all 128 cols filled, no playhead, no ticks
				if (head_cnt !== 0 || hi_cnt !== 128 || fill_cnt !== 512 || tick_cnt !== 0) begin
					$display("FAIL Test 4b (lvl=255): head=%0d hi=%0d fill=%0d tick=%0d", head_cnt, hi_cnt, fill_cnt, tick_cnt);
					$fatal(1);
				end
			end
		end

		// 4c. Exact 16x5 bitmap verification of M:SS readout covering ALL digits 0..9
		//     (0:00, 0:12, 0:27, 0:34, 0:48, 0:56, 0:59, 1:04) + dim text at level=0
		for (sec_idx = 0; sec_idx < 8; sec_idx = sec_idx + 1) begin
			s_min  = (test_sec[sec_idx] >= 7'd60) ? 1 : 0;
			s_rem  = (test_sec[sec_idx] >= 7'd60) ? (test_sec[sec_idx] - 7'd60) : test_sec[sec_idx];
			s_tens = s_rem / 10;
			s_ones = s_rem % 10;
			for (row_i = 0; row_i < 5; row_i = row_i + 1) begin
				got_row_bits = 16'd0;
				for (col_i = 0; col_i < 16; col_i = col_i + 1) begin
					sl  = 189 + row_i;
					cyc = 195 + col_i;
					eval_px(1'b1, sl[8:0], cyc[8:0], 8'd64, test_sec[sec_idx], 8'h00, 8'h00, 8'h00);
					if (out_r === 8'hE8 && out_g === 8'hF4 && out_b === 8'hFF)
						got_row_bits[15 - col_i] = 1'b1;
				end
				// Expected 16-bit row: [min(4), gap(1), colon(1), gap(1), tens(4), gap(1), ones(4)]
				exp_row_bits = {
					exp_font[s_min * 5 + row_i],
					1'b0,
					(row_i == 1 || row_i == 3) ? 1'b1 : 1'b0,
					1'b0,
					exp_font[s_tens * 5 + row_i],
					1'b0,
					exp_font[s_ones * 5 + row_i]
				};
				if (got_row_bits !== exp_row_bits) begin
					$display("FAIL Test 4c: secs=%0d row=%0d got=%016b exp=%016b",
						test_sec[sec_idx], row_i, got_row_bits, exp_row_bits);
					$fatal(1);
				end
			end
		end

		// Verify dim text color (#8898A8) when rewind_level=0 (0:00 -> 32 text pixels)
		text_cnt = 0;
		for (sl = 189; sl <= 193; sl = sl + 1) begin
			for (cyc = 195; cyc <= 210; cyc = cyc + 1) begin
				eval_px(1'b1, sl[8:0], cyc[8:0], 8'd0, 7'd0, 8'h00, 8'h00, 8'h00);
				if (out_r === 8'h88 && out_g === 8'h98 && out_b === 8'hA8)
					text_cnt = text_cnt + 1;
			end
		end
		if (text_cnt !== 32) begin
			$display("FAIL Test 4c: dim text count at level=0 secs=0 was %0d (exp 32)", text_cnt);
			$fatal(1);
		end

		if (err_cnt !== 0) begin
			$display("FAIL: %0d errors detected", err_cnt);
			$fatal(1);
		end
		$display("PASS Test 4: Interior HUD (backdrop, 270-px frame, << glyph, 128-px bar/playhead/ticks, exact M:SS 0..9 + dim text)");
		$display("ALL REWIND HUD TESTS PASSED!");
		$finish;
	end

endmodule
