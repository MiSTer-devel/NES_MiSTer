// Copyright (c) 2012-2013 Ludvig Strigeus
// This program is GPL Licensed. See COPYING for the full license.

// altera message_off 10935
// altera message_off 10027

import regs_savestates::*;

// Module handles updating the vram scroll register
module VramAddressGen (
	input clk,
	input clear,
	input ce,
	input reset,
	input is_rendering,
	input [2:0] ain,     // input address from CPU
	input [7:0] din,     // data input
	input read,          // read
	input mclk_ce,
	input wr_strobe,     // $2005/$2006 latches open
	input x_open,        // the fine X latch is open
	input nt_open,       // the $2000 nametable latch is open
	input toggle_w,      // a $2005/$2006 write ended
	input copy_w,        // a $2006 write ended long enough ago to copy t to v
	input incr_w,        // a $2000 write ended
	input is_pre_render, // Is this the pre-render scanline
	input trigger_2007,
	input [8:0] cycle,
	output [14:0] vram,
	output [2:0] fine_x_scroll,  // Current vram value
	// savestates
	input [63:0]  SaveStateBus_Din,
	input [ 9:0]  SaveStateBus_Adr,
	input         SaveStateBus_wren,
	input         SaveStateBus_rst,
	output [63:0] SaveStateBus_Dout
);

wire [63:0] SS_vram;
wire [63:0] SS_vram_BACK;
eReg_SavestateV #(SSREG_INDEX_LOOPY, SSREG_DEFAULT_LOOPY) iREG_SAVESTATE (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_Dout, SS_vram_BACK, SS_vram);

// Controls how much to increment on each write
reg ppu_incr; // 0 = 1, 1 = 32
// Current VRAM address
reg [14:0] vram_v;
// Temporary VRAM address
reg [14:0] vram_t;
// Fine X scroll (3 bits)
reg [2:0] vram_x;
// Latch
reg ppu_address_latch;
// The second $2006 write copies t to v at the first dot strobe once the copy is due.
reg copy_second, copy_pend;
wire copy_due = copy_pend | (copy_w & copy_second);
// $2000's nametable bits reach t a master after their latch takes D, so a dot-257 copy can take
// the stale byte only at leads 2 and 3.
reg       nt_load = 0;
reg [1:0] nt_d = 0;
// The dot-257 copy follows the dot-255 rendering decision of the vertical increment.
reg copy_h_ok;

assign SS_vram_BACK[    0] = ppu_incr;
assign SS_vram_BACK[15: 1] = vram_v;
assign SS_vram_BACK[30:16] = vram_t;
assign SS_vram_BACK[33:31] = vram_x;
assign SS_vram_BACK[   34] = ppu_address_latch;
assign SS_vram_BACK[52:51] = {copy_second, copy_pend};
assign SS_vram_BACK[   55] = copy_h_ok;
assign SS_vram_BACK[58:56] = {nt_d, nt_load};
assign SS_vram_BACK[63:59] = 5'b0; // free to be used

wire write_2006b = copy_due;

wire inc_horizontal = (cycle[2:0] == 7 && ((cycle <= 255) || (cycle >= 320 && cycle <= 335)) && is_rendering);
wire inc_vertical = (cycle == 255) && is_rendering;
wire copy_hscroll = ((cycle == 257) && copy_h_ok) || write_2006b;
wire copy_vscroll = ((cycle >= 279 && cycle <= 303) && is_pre_render && is_rendering) || write_2006b;

wire  [14:0] vram_t_mask;
assign {vram_t_mask[10], vram_t_mask[4:0]} = (write_2006b || copy_hscroll) ? {vram_t[10], vram_t[4:0]} : 6'b11_1111;
assign {vram_t_mask[14:11], vram_t_mask[9:5]} = (write_2006b || copy_vscroll) ? {vram_t[14:11], vram_t[9:5]} : 9'b1_1111_1111;

// Handle updating vram_t and vram_v
always @(posedge clk) begin
	if (reset) begin
		ppu_incr          <= SS_vram[    0]; //0;
		vram_v           <= SS_vram[15: 1]; //0;
		vram_t           <= SS_vram[30:16]; //0;
		vram_x           <= SS_vram[33:31]; //0;
		ppu_address_latch <= SS_vram[   34]; //0;
		{copy_second, copy_pend} <= SS_vram[52:51];
		copy_h_ok        <= SS_vram[   55];
		{nt_d, nt_load}  <= SS_vram[58:56];
	end else if (ce) begin
		if (cycle == 255)
			copy_h_ok <= is_rendering;

		// Horizontal copy at cycle 256 and rendering OR if delayed 2006 write
		if (copy_hscroll)
			{vram_v[10], vram_v[4:0]} <= {vram_t[10], vram_t[4:0]};

		// Vertical copy at Cycles 279 to 303 and rendering OR delayed 2006 write
		if (copy_vscroll)
			{vram_v[14:11], vram_v[9:5]} <= {vram_t[14:11], vram_t[9:5]};

		// Increment course X scroll from (cycle 0-255 or 320-335) and cycle[2:0] == 7
		if (inc_horizontal || (trigger_2007 && is_rendering)) begin
			vram_v[4:0] <= (vram_v[4:0] + 1'd1) & vram_t_mask[4:0];
			vram_v[10] <= (vram_v[10] ^ &vram_v[4:0]) & vram_t_mask[10];
			if (copy_hscroll) begin // vram_t will also get corrupted
				vram_t[4:0] <= (vram_v[4:0] + 1'd1) & vram_t_mask[4:0];
				vram_t[10] <= (vram_v[10] ^ &vram_v[4:0]) & vram_t_mask[10];
			end
		end

		// Vertical Increment at 255 and rendering
		if (inc_vertical || (trigger_2007 && is_rendering)) begin
			vram_v[14:12] <= (vram_v[14:12] + 1'd1) & vram_t_mask[14:12];
			vram_v[9:5] <= vram_v[9:5] & vram_t_mask[9:5];
			vram_v[11] <= vram_v[11] & vram_t_mask[11];
			if (vram_v[14:12] == 7) begin
				if (vram_v[9:5] == 29) begin
					vram_v[9:5] <= 0;
					vram_v[11] <= ~vram_v[11] & vram_t_mask[11];
				end else begin
					vram_v[9:5] <= (vram_v[9:5] + 1'd1) & vram_t_mask[9:5];
				end
			end
			if (copy_vscroll) begin // vram_t will also get corrupted
				vram_t[14:12] <= (vram_v[14:12] + 1'd1) & vram_t_mask[14:12];
				vram_t[9:5] <= vram_v[9:5] & vram_t_mask[9:5];
				vram_t[11] <= vram_v[11] & vram_t_mask[11];
				if (vram_v[14:12] == 7) begin
					if (vram_v[9:5] == 29) begin
						vram_t[9:5] <= 0;
						vram_t[11] <= ~vram_v[11] & vram_t_mask[11];
					end else begin
						vram_t[9:5] <= (vram_v[9:5] + 1'd1) & vram_t_mask[9:5];
					end
				end
			end
		end

		if (~is_rendering && trigger_2007 && !clear)
			vram_v <= vram_v + (ppu_incr ? 15'd32 : 15'd1);

		if (read && ain == 2) begin
			ppu_address_latch <= 0; //Reset PPU address latch
		end

		if (clear) begin
			vram_t <= 0;
			vram_x <= 0;
			ppu_address_latch <= 0;
		end
	end

	// t and fine X follow D while the write strobe is open; w flips when the write ends.
	if (!reset && mclk_ce && !clear) begin
		nt_load <= nt_open && ain == 0;
		nt_d    <= din[1:0];
		if (nt_load)
			vram_t[11:10] <= nt_d;
		if (wr_strobe && ain == 5) begin
			if (!ppu_address_latch) begin
				vram_t[4:0] <= din[7:3];
				if (x_open)
					vram_x <= din[2:0];
			end else begin
				vram_t[9:5] <= din[7:3];
				vram_t[14:12] <= din[2:0];
			end
		end else if (wr_strobe && ain == 6) begin
			if (!ppu_address_latch) begin
				vram_t[13:8] <= din[5:0];
				vram_t[14] <= 0;
			end else begin
				vram_t[7:0] <= din;
			end
		end
		if (toggle_w) begin
			ppu_address_latch <= !ppu_address_latch;
			copy_second <= ppu_address_latch;
		end
		copy_pend <= copy_due & ~ce;
		if (incr_w)
			ppu_incr <= din[2];
	end
end

assign vram = vram_v;
assign fine_x_scroll = vram_x;

endmodule


// Generates the current scanline / cycle counters
module ClockGen #(parameter USE_SAVESTATE = 0) (
	input clk,
	input ce,
	input skip_late,     // master before the dot strobe; 0 keeps the cycle-338 decision
	input reset,
	input [1:0] sys_type,
	input is_rendering,
	output reg [8:0] scanline,
	output reg [8:0] cycle,
	output reg is_in_vblank,
	output end_of_line,
	output at_last_cycle_group,
	output exiting_vblank,
	output entering_vblank,
	output reg is_pre_render,
	output short_frame,
	output evenframe,
	output reg hsync,
	output reg vsync,
	output reg hblank,
	output reg vblank,
	output wire video_sync,
	output wire video_burst,
	output wire video_picture_n,
	// savestates
	input [63:0]  SaveStateBus_Din,
	input [ 9:0]  SaveStateBus_Adr,
	input         SaveStateBus_wren,
	input         SaveStateBus_rst,
	output [63:0] SaveStateBus_Dout
);

reg is_even_frame = 0; // 1 indicates even frame.
assign evenframe = is_even_frame;

// Dendy is 291 to 310
wire [8:0] vblank_start_sl;
wire [8:0] vblank_end_sl;
wire [8:0] vsync_start_sl;
wire [8:0] last_sl;
wire skip_en;
reg [3:0] rendering_sr;

always_comb begin
	case (sys_type)
		2'b00,2'b11: begin // NTSC/Vs.
			vblank_start_sl = 9'd241;
			vblank_end_sl   = 9'd260;
			vsync_start_sl  = 9'd244;
			// Consumer 2C02 skips a rendered odd-frame dot; Vs. RGB PPUs do not.
			skip_en         = (sys_type == 2'b00);
		end

		2'b01: begin       // PAL
			vblank_start_sl = 9'd241;
			vblank_end_sl   = 9'd310;
			vsync_start_sl  = 9'd269;
			skip_en         = 1'b0;
		end

		2'b10: begin       // Dendy
			vblank_start_sl = 9'd291; // FIXME vblank doesn't ACTUALLY start here, just the nmi
			vblank_end_sl   = 9'd310;
			vsync_start_sl  = 9'd269; // Guessing it's the same as PAL
			skip_en         = 1'b0;
		end
	endcase
end

assign at_last_cycle_group = (cycle[8:3] == 42);

// For NTSC only, the *last* cycle of odd frames is skipped.
// In Visual 2C02, the counter starts at zero and flips at scanline 256.
assign short_frame = end_of_line & skip_pixel;
reg skip_next = 0;
wire skip_pixel = skip_next && skip_en;
assign end_of_line = at_last_cycle_group && (cycle[3:0] == (skip_pixel ? 3 : 4));

// Confimed with Visual 2C02
// All vblank clocked registers should have changed and be readable by cycle 1 of 241/261
assign entering_vblank = (cycle == 0) && scanline == vblank_start_sl;
assign exiting_vblank = (cycle == 0) && is_pre_render;

// New value for is_in_vblank flag
wire new_is_in_vblank = entering_vblank ? 1'b1 : exiting_vblank ? 1'b0 : is_in_vblank;

// Savestates
wire [63:0] SS_CLKGEN;
generate
	if (USE_SAVESTATE) begin
		wire [63:0] SS_CLKGEN_BACK;
		wire [63:0] SS_CLKGEN_OUT;
		eReg_SavestateV #(SSREG_INDEX_CLOCKGEN, SSREG_DEFAULT_CLOCKGEN) iREG_SAVESTATE (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SS_CLKGEN_OUT, SS_CLKGEN_BACK, SS_CLKGEN);
		assign SaveStateBus_Dout = SS_CLKGEN_OUT;

		assign SS_CLKGEN_BACK[  8:0] = cycle;
		assign SS_CLKGEN_BACK[    9] = is_in_vblank;
		assign SS_CLKGEN_BACK[13:10] = rendering_sr;
		assign SS_CLKGEN_BACK[22:14] = scanline;
		assign SS_CLKGEN_BACK[   23] = is_pre_render;
		assign SS_CLKGEN_BACK[   24] = is_even_frame;
		assign SS_CLKGEN_BACK[   25] = skip_next;
		assign SS_CLKGEN_BACK[   26] = vblank;
		assign SS_CLKGEN_BACK[   27] = hblank;
		assign SS_CLKGEN_BACK[   28] = vsync;
		assign SS_CLKGEN_BACK[   29] = hsync;
		assign SS_CLKGEN_BACK[63:30] = 34'b0; // free to be used
	end else begin
		assign SS_CLKGEN         = 64'b0;
		assign SaveStateBus_Dout = SS_CLKGEN;
	end
endgenerate

wire hsync_period = (cycle >= 278 && cycle <= 302);
wire hblank_period = (cycle >= 269 && cycle <= 326);

reg video_front, video_burst_inhibit;
reg [3:0] video_timing;

// Transfer the timing windows to the output phase.
always @(posedge clk) if (ce && !reset) begin
	video_timing <= {hsync, vsync, hblank, vblank};
	if (cycle == 9'd256) video_front <= 1'b0;
	if (cycle == 9'd279) video_front <= 1'b1;
	if (cycle == 9'd308) video_burst_inhibit <= 1'b0;
	if (cycle == 9'd323) video_burst_inhibit <= 1'b1;
end

assign video_sync = video_front & (video_timing[3] | video_timing[2]);
assign video_burst = ~(video_sync | video_burst_inhibit);
assign video_picture_n = video_timing[1] | video_timing[0];

// Set if the current line is line 0..239
always @(posedge clk) if (reset) begin
	skip_next <= 0;
	if (USE_SAVESTATE) begin
		cycle        <= SS_CLKGEN[  8:0]; // 338;
		is_in_vblank <= SS_CLKGEN[    9]; // 0;
		rendering_sr <= SS_CLKGEN[13:10]; // no reset before => 0 should be ok;
		skip_next    <= SS_CLKGEN[   25]; // 0;
		vblank       <= SS_CLKGEN[   26]; // 0;
		hblank       <= SS_CLKGEN[   27]; // 0;
		vsync        <= SS_CLKGEN[   28]; // 0;
		hsync        <= SS_CLKGEN[   29]; // 0;
	end else begin
		cycle        <= 0;
		is_in_vblank <= 0;
		rendering_sr <= '0;
		skip_next    <= 0;
		vblank       <= 0;
		hblank       <= 0;
		vsync        <= 0;
		hsync        <= 0;
	end
end else if (ce) begin
	if (cycle == 338) begin
		skip_next <= is_pre_render && ~is_even_frame && is_rendering && skip_en;
	end
	rendering_sr <= {rendering_sr[2:0], is_rendering};
	cycle <= end_of_line ? 9'd0 : cycle + 9'd1;
	is_in_vblank <= new_is_in_vblank;

	hsync <= hsync_period;
	hblank <= hblank_period;

	if (scanline == vsync_start_sl && hsync_period)
		vsync <= 1;
	if (scanline == (vsync_start_sl + 3'd3) && hsync_period)
		vsync <= 0;

	if (scanline == 9'd241 && hblank_period)
		vblank <= 1;
	if (is_pre_render && hblank_period)
		vblank <= 0;
end else if (skip_late && cycle == 9'd339) begin
	// The skip latch closes as dot 339 ends, but its decode sits a few gates behind the other
	// rendering decodes, so an enable change in the dot's last master misses it, and rendering
	// turning off arrives two masters later still. The cycle-338 value gives short_frame its early
	// warning.
	skip_next <= is_pre_render && ~is_even_frame && is_rendering && skip_en;
end

always @(posedge clk) if (reset) begin
	if (USE_SAVESTATE) begin
		scanline          <= SS_CLKGEN[22:14]; // 0;
		is_pre_render     <= SS_CLKGEN[   23]; // 0;
		is_even_frame      <= SS_CLKGEN[   24]; // 0; // Resets to 0, the first frame will always end with 341 pixels.
	end else begin
		scanline          <= 0;
		is_pre_render     <= 0;
		is_even_frame      <= 0; // Resets to 0, the first frame will always end with 341 pixels.
	end
end else if (ce && end_of_line) begin
	// Once the scanline counter reaches end of 260, it gets reset to -1.
	scanline <= (scanline == vblank_end_sl) ? 9'b111111111 : scanline + 1'd1;
	// The pre render flag is set while we're on scanline -1.
	is_pre_render <= (scanline == vblank_end_sl);

	if (scanline == 255)
		is_even_frame <= ~is_even_frame;
end

endmodule // ClockGen

// 8 of these exist, they are used to output sprites.
module Sprite(
	input clk,
	input ce,
	input enable,
	input counting,
	input rendering,
	input [3:0] load,
	input [26:0] load_in,
	output [26:0] load_out,
	output [4:0] bits // Low 4 bits = pixel, high bit = prio
);

reg [1:0] upper_color; // Upper 2 bits of color
reg [7:0] x_coord;     // X coordinate where we want things
reg [7:0] pix1, pix2;  // Shift registers, output when x_coord == 0
reg aprio;             // Current prio
wire active = (x_coord == 0) || (enable && !counting); // Set to 1 when x_coord is zero

always @(posedge clk) if (ce) begin
	if (!active && counting) begin
		// Decrease until x_coord is zero.
		x_coord <= x_coord - 8'h01;
	end else if (rendering && enable) begin
		pix1 <= pix1 >> 1;
		pix2 <= pix2 >> 1;
	end
	if (load[3]) pix1 <= load_in[26:19];
	if (load[2]) pix2 <= load_in[18:11];
	if (load[1]) x_coord <= load_in[10:3];
	if (load[0]) {upper_color, aprio} <= load_in[2:0];
end
assign bits = {aprio, upper_color, active && pix2[0], active && pix1[0]};
assign load_out = {pix1, pix2, x_coord, upper_color, aprio};

endmodule  // SpriteGen

// This contains all sprites. Will return the pixel value of the highest prioritized sprite.
// When load is set, and clocked, load_in is loaded into sprite 15 and all others are shifted down.
// Sprite 0 has highest prio.
module SpriteSet(
	input clk,
	input ce,               // Input clock
	input enable,           // Enable pixel generation
	input counting,         // Set to 1 if counting is enabled
	input rendering,        // Set to 1 if rendering is enabled
	input [3:0] load,       // Which parts of the state to load/shift.
	input [3:0] load_ex,    // Which parts of the state to load/shift for extra sprites.
	input [26:0] load_in,   // State to load with
	input [26:0] load_in_ex,// Extra spirtes
	output [4:0] bits,      // Output bits
	output is_sprite0,       // Set to true if sprite #0 was output
	input extra_sprites
);

wire [26:0] load_out7, load_out6, load_out5, load_out4, load_out3, load_out2, load_out1, load_out0,
	load_out15, load_out14, load_out13, load_out12, load_out11, load_out10, load_out9, load_out8;
wire [4:0] bits7, bits6, bits5, bits4, bits3, bits2, bits1, bits0,
	bits15, bits14, bits13, bits12, bits11, bits10, bits9, bits8;

wire [26:0] load_head    = rendering ? load_in    : load_out0;
wire [26:0] load_head_ex = rendering ? load_in_ex : load_out8;

// Extra sprites
Sprite sprite15(clk, ce, enable, counting, rendering, load_ex, load_head_ex, load_out15, bits15);
Sprite sprite14(clk, ce, enable, counting, rendering, load_ex, load_out15, load_out14, bits14);
Sprite sprite13(clk, ce, enable, counting, rendering, load_ex, load_out14, load_out13, bits13);
Sprite sprite12(clk, ce, enable, counting, rendering, load_ex, load_out13, load_out12, bits12);
Sprite sprite11(clk, ce, enable, counting, rendering, load_ex, load_out12, load_out11, bits11);
Sprite sprite10(clk, ce, enable, counting, rendering, load_ex, load_out11, load_out10, bits10);
Sprite sprite9( clk, ce, enable, counting, rendering, load_ex, load_out10, load_out9,  bits9);
Sprite sprite8( clk, ce, enable, counting, rendering, load_ex, load_out9,  load_out8,  bits8);

// Basic Sprites
Sprite sprite7( clk, ce, enable, counting, rendering, load, load_head,  load_out7,  bits7);
Sprite sprite6( clk, ce, enable, counting, rendering, load, load_out7,  load_out6,  bits6);
Sprite sprite5( clk, ce, enable, counting, rendering, load, load_out6,  load_out5,  bits5);
Sprite sprite4( clk, ce, enable, counting, rendering, load, load_out5,  load_out4,  bits4);
Sprite sprite3( clk, ce, enable, counting, rendering, load, load_out4,  load_out3,  bits3);
Sprite sprite2( clk, ce, enable, counting, rendering, load, load_out3,  load_out2,  bits2);
Sprite sprite1( clk, ce, enable, counting, rendering, load, load_out2,  load_out1,  bits1);
Sprite sprite0( clk, ce, enable, counting, rendering, load, load_out1,  load_out0,  bits0);

// Determine which sprite is visible on this pixel.
assign bits = bits_orig;
wire [4:0] bits_orig =
	bits0[1:0]  != 0 ? bits0 :
	bits1[1:0]  != 0 ? bits1 :
	bits2[1:0]  != 0 ? bits2 :
	bits3[1:0]  != 0 ? bits3 :
	bits4[1:0]  != 0 ? bits4 :
	bits5[1:0]  != 0 ? bits5 :
	bits6[1:0]  != 0 ? bits6 :
	bits7[1:0]  != 0 || ~extra_sprites ? bits7 :
	bits_ex;

wire [4:0] bits_ex =
	bits8[1:0]  != 0 ? bits8 :
	bits9[1:0]  != 0 ? bits9 :
	bits10[1:0] != 0 ? bits10 :
	bits11[1:0] != 0 ? bits11 :
	bits12[1:0] != 0 ? bits12 :
	bits13[1:0] != 0 ? bits13 :
	bits14[1:0] != 0 ? bits14 :
	bits15;

assign is_sprite0 = bits0[1:0] != 0;

endmodule  // SpriteSet

module OAMEval(
	input clk,
	input ce,
	input reset,
	input clear_signal,
	input end_of_line,
	input rendering_enabled,   // Set to 1 if evaluations are enabled
	input obj_size,            // Set to 1 if objects are 16 pixels.
	input [8:0] scanline,      // Current scan line (compared against Y)
	input [8:0] cycle,         // Current cycle.
	output [7:0] oam_bus,      // Current value on the OAM bus, returned to NES through $2004.
	output reg [31:0] oam_bus_ex,
	input oam_addr_write,      // Load oam with specified value, when writing to NES $2003.
	input oam_data_write,      // Load oam_ptr with specified value, when writing to NES $2004.
	input [7:0] oam_din,       // New value for oam or oam_ptr
	input [7:0] oam_din_next,  // oam_din as it will be next clock
	input oam_refill,          // The last $2004 write's dot ends with a new write's byte on D
	input [7:0] refill_din,
	output reg overflow,   // Set to true if we had more than 8 objects on a scan line. Reset when exiting vblank.
	output reg sprite0,        // True if sprite#0 is included on the scan line currently being painted.
	input PAL,
	input mclk_ce,
	input oam_open,            // pclk1, the half of the dot when one OAM row is open
	input rendering_row,       // Rendering enable as the row select sees it
	input rendering_fetch,     // Rendering enable as the sprite fetch's OAM2 read sees it
	input oam_corrupt,         // Copy OAM rows when the row select changes mid-access
	input oam_addr_bus,        // $2003 latch holds a byte OAMADDR has not loaded yet
	input [4:0] oam_bus_row,   // that byte's row
	input [2:0] oam_bus_col,   // and column
	output in_range,
	output masked_sprites,     // If the game is trying to mask extra sprites
	input is_pre_render,
	// savestates
	input [63:0]  SaveStateBus_Din,
	input [ 9:0]  SaveStateBus_Adr,
	input         SaveStateBus_wren,
	input         SaveStateBus_rst,
	output [63:0] SaveStateBus_Dout,

	input  [7:0]  Savestate_OAMAddr,
	input         Savestate_OAMRdEn,
	input         Savestate_OAMWrEn,
	input  [7:0]  Savestate_OAMWriteData,
	output [7:0]  Savestate_OAMReadData
);

wire [63:0] SS_OAMEVAL;
wire [63:0] SS_OAMEVAL_BACK;
eReg_SavestateV #(SSREG_INDEX_OAMEVAL, SSREG_DEFAULT_OAMEVAL) iREG_SAVESTATE (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_Dout, SS_OAMEVAL_BACK, SS_OAMEVAL);


// https://wiki.nesdev.com/w/index.php/PPU_sprite_evaluation
// NOTE: At the time of this writing, much information on the wiki is off by one, as mentioned here:
// https://forums.nesdev.com/viewtopic.php?f=3&t=19005

assign oam_bus = oam_data;
wire [7:0] oam_dbus = oam_data_write ? oam_din : oam_data;

enum {
	STATE_IDLE,
	STATE_CLEAR,
	STATE_EVAL,
	STATE_FETCH,
	STATE_REFRESH
} oam_state = STATE_IDLE;

reg [7:0] oam_temp[64];    // OAM Temporary buffer, normally 32 bytes, 64 for extra sprites
reg [7:0] oam_addr;        // OAM Address Register 2003
reg [2:0] oam_secondary_row;   // Pointer to oam_temp;
reg [7:0] oam_data;        // OAM Data Register 2004
reg oam_secondary_ovr;         // Write enable for OAM temp, disabled if full

// Extra Registers
reg [5:0] oam_addr_ex;     // OAM pointer for use with extra sprites
reg [3:0] oam_secondary_row_ex;
reg [2:0] spr_counter;     // Count sprites

wire visible = (scanline < 240);
wire rendering = (is_pre_render || visible) && rendering_enabled;
wire evaluating = visible && rendering_enabled;
wire secondary_write = cycle[0];

// 2C07: lines 265-310 step OAMADDR at every even dot (2-340) to refresh OAM. The step loads an
// incremented copy taken while no $2003 write is under way, so a $2003 write never sticks here.
// A $2004 write lands after the step and its own increment waits a dot, merging with a step.
wire       refresh_line = PAL && scanline >= 9'd265 && scanline <= 9'd310;
wire       refresh_step = refresh_line && cycle[0];

wire [7:0] oam_read_addr = (oam_addr_write && ~refresh_step) ? oam_din : oam_addr;
wire is_attr_byte = oam_read_addr[1:0] == 2'b10;

reg        w3_dot, refresh_inc;
reg  [7:0] refill_addr;
reg  [7:0] refresh_hold;
wire [7:0] refresh_addr = w3_dot ? refresh_hold : oam_addr + 8'd1;
wire [7:0] oam_wr_addr  = refresh_step ? refresh_addr : oam_read_addr;

// OAM row select, every master clock, with cycle equal to the 2C02 dot. Odd dots 1-255 of a
// rendered visible line use the OAMADDR row; other rendered dots, the whole pre-render line
// included, use the secondary row. The visible-dot term is taken in pclk0, so rendering turned
// on mid-access always lands on the secondary row.
wire       line_on     = is_pre_render || visible;
wire       row_render  = rendering_row && line_on;
wire [4:0] oamaddr_row = oam_addr_bus ? oam_bus_row : oam_addr[7:3];
wire [2:0] oamaddr_col = oam_addr_bus ? oam_bus_col : oam_addr[2:0];
reg        parity_on;
wire       addr_sel    = ~(row_render && (~parity_on || ~cycle[0]));
wire [4:0] row_sel     = addr_sel ? oamaddr_row : oam_secondary_addr;

// A row change while a row is open copies the old row (8 OAM bytes and its secondary byte)
// into the new one; a change in the master the row opens is not a copy. Rendering also starts
// at pre-render dot 0 and stops at 240:0 just as the row opens, and the row the old select had
// open is copied over the new one.
reg  [4:0] row_open;
reg        was_open;
wire       row_moved   = oam_open && was_open && row_sel != row_open;
wire       auto_start  = oam_open && ~was_open && cycle == 9'd0 && is_pre_render && rendering_row;
wire       auto_stop   = oam_open && ~was_open && cycle == 9'd0 && scanline == 9'd240 && rendering_row;

wire       row_copy    = oam_corrupt && (row_moved || auto_start || auto_stop);
wire [4:0] copy_src    = row_moved ? row_open : auto_start ? oamaddr_row : oam_secondary_addr;

// An OAMADDR move also moves the column. The new column's bit lines meet the data lines, still
// carrying the old column's byte, so its bits copy only where the source bytes in the two columns
// agree; elsewhere the swings cancel and the target keeps its bit. An attribute column has no
// bits 2-4, so those data lines stay precharged and the new column copies them unopposed.
reg  [2:0] col_open;
reg        sel_open;
wire       col_moved   = row_moved && addr_sel && sel_open && oamaddr_col != col_open;

always @(posedge clk) if (mclk_ce) begin
	was_open <= oam_open;
	row_open <= row_sel;
	col_open <= oamaddr_col;
	sel_open <= addr_sel;
	if (~oam_open)
		parity_on <= rendering_row && visible && cycle < 9'd256;
end

// OAM: 32 rows of 8 bytes in three copies of one block RAM, one per pair of read ports. Each port
// reads every clock, so a dot's reads are taken the clock before its strobe and a row copy's source
// and target the clock the copy happens. The copy is written a clock later and forwarded meanwhile;
// a byte write waits for the first clock after its strobe that no copy uses.
wire [4:0] rd1_row = oam_addr[7:3];
wire [4:0] rd2_row = refresh_step ? refresh_addr[7:3] : oam_din_next[7:3];
wire [4:0] rd3_row = Savestate_OAMRdEn ? Savestate_OAMAddr[7:3] : oam_addr_ex[5:1];
wire [63:0] q1a, q1b, q2a, q2b, q3b;

reg        cp_wr = 0;
reg  [4:0] cp_row, src_rd, tgt_rd;
reg  [2:0] cp_col, cp_col_open;
reg        cp_masked;
reg        pw_cp = 0;
reg  [4:0] pw_row;
reg [63:0] pw_data;
wire [63:0] src_row = (pw_cp && pw_row == src_rd) ? pw_data : q1b;
wire [63:0] tgt_row = (pw_cp && pw_row == tgt_rd) ? pw_data : q2b;
wire  [7:0] agree   = ~(src_row[{cp_col, 3'd0} +: 8] ^ src_row[{cp_col_open, 3'd0} +: 8])
                      | {3'b000, {3{cp_col_open[1:0] == 2'b10}}, 2'b00};
reg  [63:0] cp_data;
always @* begin
	cp_data = src_row;
	if (cp_masked)
		cp_data[{cp_col, 3'd0} +: 8] = (src_row[{cp_col, 3'd0} +: 8] & agree) | (tgt_row[{cp_col, 3'd0} +: 8] & ~agree);
end

wire       ref_set = ~reset && ce && oam_refill && ~rendering;
wire       cpu_set = ~reset && ce && oam_data_write && ~rendering;
reg        ref_pend = 0, cpu_pend = 0;
reg  [7:0] ref_addr, ref_byte, cpu_addr, cpu_byte;
wire       wr_ss   = Savestate_OAMWrEn;
wire       wr_cp   = cp_wr && ~wr_ss;
wire       wr_ref  = ref_pend && ~wr_ss && ~cp_wr;
wire       wr_any  = wr_ss || cp_wr || ref_pend || cpu_pend;
wire [7:0] wr_addr = wr_ss ? Savestate_OAMAddr : wr_ref ? ref_addr : cpu_addr;
wire [7:0] wr_byte = wr_ss ? Savestate_OAMWriteData : wr_ref ? ref_byte : cpu_byte;
wire [4:0] wr_row  = wr_cp ? cp_row : wr_addr[7:3];
wire [63:0] wr_data = wr_cp ? cp_data : {8{wr_byte}};
wire [7:0] wr_be   = wr_cp ? 8'hFF : 8'd1 << wr_addr[2:0];
wire [4:0] a1_row  = wr_any ? wr_row : rd1_row;
wire [4:0] a2_row  = wr_any ? wr_row : rd2_row;

reg  [4:0] rd1_last, rd2_last, rd3_last;
reg        ss_rd;
reg  [2:0] ss_col;
always @(posedge clk) begin
	cp_wr       <= mclk_ce && row_copy && ~reset;
	cp_row      <= row_sel;
	cp_col      <= oamaddr_col;
	cp_col_open <= col_open;
	cp_masked   <= col_moved;
	src_rd      <= copy_src;
	tgt_rd      <= row_sel;
	pw_cp       <= wr_cp;
	pw_row      <= cp_row;
	pw_data     <= cp_data;
	rd1_last    <= a1_row;
	rd2_last    <= a2_row;
	rd3_last    <= rd3_row;

	if (wr_ref)
		ref_pend <= 0;
	else if (cpu_pend && ~wr_ss && ~cp_wr && ~ref_pend)
		cpu_pend <= 0;
	if (ref_set) begin
		ref_pend <= 1;
		ref_addr <= refill_addr;
		ref_byte <= (refill_addr[1:0] == 2'b10) ? (refill_din & 8'hE3) : refill_din;
	end
	if (cpu_set) begin
		cpu_pend <= 1;
		cpu_addr <= oam_wr_addr;
		cpu_byte <= (oam_wr_addr[1:0] == 2'b10) ? (oam_din & 8'hE3) : oam_din; // attr has no bits 2-4
	end

	ss_rd  <= Savestate_OAMRdEn;
	ss_col <= Savestate_OAMAddr[2:0];
	if (ss_rd)
		Savestate_OAMReadData <= q3b[{ss_col, 3'd0} +: 8];
end

dpram #(.widthad_a(5), .width_a(64)) oam_ram1 (
	.clock_a(clk), .address_a(a1_row), .data_a(wr_data), .wren_a(wr_any), .byteena_a(wr_be), .q_a(q1a),
	.clock_b(clk), .address_b(copy_src), .q_b(q1b)
);
dpram #(.widthad_a(5), .width_a(64)) oam_ram2 (
	.clock_a(clk), .address_a(a2_row), .data_a(wr_data), .wren_a(wr_any), .byteena_a(wr_be), .q_a(q2a),
	.clock_b(clk), .address_b(row_sel), .q_b(q2b)
);
dpram #(.widthad_a(5), .width_a(64)) oam_ram3 (
	.clock_a(clk), .address_a(wr_row), .data_a(wr_data), .wren_a(wr_any), .byteena_a(wr_be), .q_a(),
	.clock_b(clk), .address_b(rd3_row), .q_b(q3b)
);

// The rows as the dot strobe sees them, with a copy being written this clock already in place.
wire [63:0] row1 = (wr_cp && cp_row == rd1_last) ? cp_data : q1a;
wire [63:0] row2 = (wr_cp && cp_row == rd2_last) ? cp_data : q2a;
wire [63:0] row3 = (wr_cp && cp_row == rd3_last) ? cp_data : q3b;
wire  [7:0] oam_rd      = (oam_addr_write && ~refresh_step) ? row2[{oam_din[2:0], 3'd0} +: 8] : row1[{oam_addr[2:0], 3'd0} +: 8];
wire  [7:0] oam_refresh = row2[{refresh_addr[2:0], 3'd0} +: 8];
wire [31:0] oam_spr     = oam_addr[2] ? row1[63:32] : row1[31:0];
wire [31:0] oam_spr_ex  = oam_addr_ex[0] ? row3[63:32] : row3[31:0];

assign in_range = scanline[7:0] >= oam_dbus && scanline[7:0] < oam_dbus + (obj_size ? 16 : 8);

wire clear_secondary_addr = ((cycle == 63) || (cycle == 255) || (cycle == 339)) && rendering;

reg [4:0] oam_secondary_addr;

reg sprite0_curr;
reg [2:0] repeat_count;

assign masked_sprites = &repeat_count;

reg n_ovr, ex_ovr;
reg [1:0] oam_secondary_column;

assign SS_OAMEVAL_BACK[ 7: 0] = oam_data;
assign SS_OAMEVAL_BACK[    8] = ~oam_secondary_ovr;
assign SS_OAMEVAL_BACK[14: 9] = oam_secondary_addr;
assign SS_OAMEVAL_BACK[17:15] = oam_secondary_row;
assign SS_OAMEVAL_BACK[21:18] = oam_secondary_row_ex;
assign SS_OAMEVAL_BACK[   22] = n_ovr;
assign SS_OAMEVAL_BACK[25:23] = spr_counter;
assign SS_OAMEVAL_BACK[28:26] = repeat_count;
assign SS_OAMEVAL_BACK[   29] = sprite0;
assign SS_OAMEVAL_BACK[   30] = sprite0_curr;
assign SS_OAMEVAL_BACK[   38] = overflow;
assign SS_OAMEVAL_BACK[40:39] = oam_secondary_column;
assign SS_OAMEVAL_BACK[   41] = ex_ovr;
assign SS_OAMEVAL_BACK[47:42] = oam_addr_ex;
assign SS_OAMEVAL_BACK[55:48] = oam_addr;
assign SS_OAMEVAL_BACK[58:56] = (oam_state == STATE_IDLE)  ? 3'd0 :
	(oam_state == STATE_CLEAR) ? 3'd1 :
	(oam_state == STATE_EVAL)  ? 3'd2 :
	(oam_state == STATE_FETCH) ? 3'd3 :
	3'd4;
assign SS_OAMEVAL_BACK[34:31] = '0; // free to be used
assign {SS_OAMEVAL_BACK[63:59], SS_OAMEVAL_BACK[37:35]} = refill_addr;

wire oam_wr_enabled = ~oam_secondary_ovr && ~is_pre_render;

always @(posedge clk) begin :oam_eval

reg [8:0] last_y, last_tile, last_attr; // unused?
reg [1:0] eval_count;
reg sec_ovr;


if (reset) begin
	oam_temp <= '{64{8'hFF}};

	oam_data         <= SS_OAMEVAL[ 7: 0]; //oam_temp[0] == 8'hFF
	oam_secondary_ovr    <= ~SS_OAMEVAL[    8]; //1;
	oam_secondary_addr    <= SS_OAMEVAL[13: 9]; //0;
	oam_secondary_row    <= SS_OAMEVAL[17:15]; //0;
	oam_secondary_row_ex <= SS_OAMEVAL[21:18]; //0;
	n_ovr            <= SS_OAMEVAL[   22]; //0;
	spr_counter      <= SS_OAMEVAL[25:23]; //0;
	repeat_count     <= SS_OAMEVAL[28:26]; //0;
	sprite0          <= SS_OAMEVAL[   29]; //0;
	sprite0_curr     <= SS_OAMEVAL[   30]; //0;
	overflow         <= SS_OAMEVAL[   38]; //0;
	oam_secondary_column     <= SS_OAMEVAL[40:39]; //0;
	ex_ovr           <= SS_OAMEVAL[   41]; //0;
	oam_addr_ex      <= SS_OAMEVAL[47:42]; //0;
	oam_addr         <= SS_OAMEVAL[55:48]; //0;
	refill_addr      <= {SS_OAMEVAL[63:59], SS_OAMEVAL[37:35]};
	case (SS_OAMEVAL[58:56])
		0: oam_state <= STATE_IDLE;
		1: oam_state <= STATE_CLEAR;
		2: oam_state <= STATE_EVAL;
		3: oam_state <= STATE_FETCH;
		4: oam_state <= STATE_REFRESH;
	endcase
end else if (ce) begin

	// State machine. Remember these will be one ppu cycle early.
	case (cycle)
		340: oam_state <= STATE_CLEAR;   // 64 cycles
		63:  oam_state <= STATE_EVAL;    // 192 cycles
		255: oam_state <= STATE_FETCH;   // 64 cycles
		319: oam_state <= STATE_REFRESH; // 19 cycles
	endcase
	if (end_of_line)
		oam_state <= STATE_CLEAR;


	// XXX this is outside the "evaluating" block because of timing issues
	if (end_of_line) begin
		oam_secondary_row_ex <= 0;
		oam_addr_ex <= 0;
		ex_ovr <= 0;
		spr_counter <= 0;
		repeat_count <= 0;
		oam_bus_ex <= 32'hFFFFFFFF;
	end

	if (rendering) begin
		if (cycle < 64) begin               // Initialization state
			oam_data <= 8'hFF;
			n_ovr <= 0;

			if (secondary_write) begin
				if (oam_wr_enabled) begin // If this overflows due to rendering status corrupting the addr, oamdata will still be FF
					oam_temp[oam_secondary_addr] <= 8'hFF;

					// Clear extra sprite space too
					oam_temp[{1'b1, oam_secondary_addr}] <= 8'hFF;
				end

				{oam_secondary_ovr, oam_secondary_addr} <= {1'b0, oam_secondary_addr} + 6'd1;
			end

			// During init, we hunt for the 8th sprite in OAM, so we know where to start for extra sprites
			if (~&spr_counter) begin
				oam_addr_ex <= oam_addr_ex + 1'd1;
				if (scanline[7:0] >= oam_spr_ex[7:0] && scanline[7:0] < oam_spr_ex[7:0] + (obj_size ? 16 : 8))
					spr_counter <= spr_counter + 1'b1;
			end
		end else if (cycle < 256) begin             // Evaluation State
			if (evaluating) begin
				// This phase has exactly enough cycles to evaluate all 64 sprites if 8 are on the current line,
				// so extra sprite evaluation has to be done seperately.
				if (&spr_counter && ~ex_ovr) begin
					{ex_ovr, oam_addr_ex} <= oam_addr_ex + 7'd1;
					if (scanline[7:0] >= oam_spr_ex[7:0] &&
						scanline[7:0] < oam_spr_ex[7:0] + (obj_size ? 16 : 8)) begin
						if (oam_secondary_row_ex < 8) begin // Turbo style.
							oam_secondary_row_ex <= oam_secondary_row_ex + 1'b1;
							oam_temp[{oam_secondary_row_ex, 2'b00} + 6'd32] <= oam_spr_ex[7:0];
							oam_temp[{oam_secondary_row_ex, 2'b01} + 6'd32] <= oam_spr_ex[15:8];
							oam_temp[{oam_secondary_row_ex, 2'b10} + 6'd32] <= oam_spr_ex[23:16];
							oam_temp[{oam_secondary_row_ex, 2'b11} + 6'd32] <= oam_spr_ex[31:24];
						end
					end
				end

				//On even cycles, data is read from (primary) OAM
				if (!secondary_write) begin
					oam_data <= is_pre_render ? oam_temp[oam_secondary_addr] : (oam_rd & (is_attr_byte ? 8'hE3 : 8'hFF));
				end else begin
					if (oam_wr_enabled && ~n_ovr) // The Attr byte of secondary OAM is NOT missing bits 4:2
						oam_temp[oam_secondary_addr] <= oam_dbus;
					else
						oam_data <= oam_temp[oam_secondary_addr];

					if (cycle == 65)
						sprite0_curr <= in_range && ~is_pre_render;

					if (eval_count == 2'd0) begin // Evaluate Y for in_range
						if (in_range && ~is_pre_render && ~n_ovr) begin
							eval_count <= 2'd1; // is good, start copy
							{n_ovr, oam_addr} <= {1'b0, oam_addr} + 9'd1;

							if (~oam_secondary_ovr) begin
								{oam_secondary_ovr, oam_secondary_addr} <= {1'b0, oam_secondary_addr} + 6'd1;
							end else begin
								overflow <= 1; // Overflow is set when Y is in range, oam_secondary_ovr is set, n_ovr is not set
							end

						end else begin
							if (~is_pre_render) begin
								if (oam_secondary_ovr & ~n_ovr) begin // Not in range but due to the secondary oam read, it buggily triggers a +1 increment too
									{n_ovr, oam_addr[7:2]} <= {1'b0, oam_addr[7:2]} + 6'd1;
									oam_addr[1:0] <= oam_addr[1:0] + 2'd1;
								end else begin // Normal and proper advance to the next Y position "slot"
									{n_ovr, oam_addr} <= ({1'b0, oam_addr} + 9'd4) & 9'h1FC;
								end
							end
						end
					end else if (eval_count == 2'd3) begin // end of copy
						// Due to a hardware bug, X is evaluated with the same logic as Y,
						// under normal circumstances regardless of if true or false, the outcome is the same
						// but if the oamaddress is misaligned, the oamaddress increments differently in practice.
						if (in_range && ~n_ovr) begin
							{n_ovr, oam_addr} <= {1'b0, oam_addr} + 9'd1;
						end else begin
							{n_ovr, oam_addr} <= ({1'b0, oam_addr} + 9'd1) & 9'h1FC;
						end

						// Some kludgy stuff for extra sprite evaluation
						if (~oam_secondary_ovr) begin
							last_y <= oam_spr[7:0];
							last_tile <= oam_spr[15:8];
							last_attr <= oam_spr[23:16];
							// Check for repeats to see if the game is trying to mask sprites
							if (|oam_secondary_addr[4:2] &&
								last_y == oam_spr[7:0] &&
								last_tile == oam_spr[15:8] &&
								last_attr == oam_spr[23:16]) begin
								repeat_count <= repeat_count + 3'd1;
							end
						end else begin
							// The reason this flag is set is because to get here, overflow must have been set and it sets this flag
							n_ovr <= 1;
						end
					end else begin
						{n_ovr, oam_addr} <= {1'b0, oam_addr} + 9'd1;
					end
				end
				// Check if the 9th sprite is a repeat
				if (last_y    == oam_temp[6'd32] &&
					last_tile == oam_temp[6'd33] &&
					last_attr == oam_temp[6'd34] &&
					cycle == 9'd255 && repeat_count < 7)
					repeat_count <= repeat_count + 3'd1;
			end

			if (n_ovr) n_ovr <= 1;// Prevent this from being cleared by oam primary rollover

		end else if (cycle < 320) begin
			oam_addr <= '0;
			sprite0 <= sprite0_curr;
			oam_data <= oam_temp[oam_secondary_addr];

			if ((cycle[2:0] < 4'd3 || cycle[2:0] == 3'd7) && ~oam_secondary_ovr)
				{oam_secondary_ovr, oam_secondary_addr} <= {1'b0, oam_secondary_addr} + 6'd1;

			if (cycle[2:0] == 3'd0) begin
				oam_bus_ex <= {
					oam_temp[{1'b1, oam_secondary_addr[4:2], 2'b11}],
					oam_temp[{1'b1, oam_secondary_addr[4:2], 2'b10}],
					oam_temp[{1'b1, oam_secondary_addr[4:2], 2'b01}],
					oam_temp[{1'b1, oam_secondary_addr[4:2], 2'b00}]
				};
			end
		end else begin // STATE_REFRESH
			oam_data <= oam_temp[oam_secondary_addr];
		end
	end else begin
		oam_data <= oam_rd; // Keep it available in case it's read
	end

	// The sprite fetch reads OAM2 through the row select; its read sees the enables at /CS rise.
	if ((is_pre_render || visible) && cycle >= 9'd256 && cycle < 9'd320)
		oam_data <= rendering_fetch ? oam_temp[{1'b0, oam_secondary_addr}] : oam_rd;

	// Once started, this continues regardless of rendering status.
	if (|eval_count && secondary_write) begin // The evaluation counter and it's subsequent increment of the oam_secondary_address seems to increment even when not rendering
		eval_count <= eval_count + 2'd1;
		if (~oam_secondary_ovr) begin
			{oam_secondary_ovr, oam_secondary_addr} <= {1'b0, oam_secondary_addr} + 6'd1;
		end else begin
			overflow <= 1; // Overflow is set each tick of the eval SR
		end
	end

	if (clear_signal) begin
		overflow <= 0;
	end

	// Writes to OAMDATA during rendering (on the pre-render line and the visible lines 0-239,
	// provided either sprite or background rendering is enabled) do not modify values in OAM,
	// but do perform a glitchy increment of OAMADDR, bumping only the high 6 bits (i.e., it bumps
	// the [n] value in PPU sprite evaluation - it's plausible that it could bump the low bits instead
	// depending on the current status of sprite evaluation). This extends to DMA transfers via OAMDMA,
	// since that uses writes to $2004. For emulation purposes, it is probably best to completely ignore
	// writes during rendering.
	if (oam_data_write) begin
		refill_addr <= oam_wr_addr;
		if (~rendering) begin
			oam_data <= oam_din;
			if (~refresh_line)
				oam_addr <= oam_addr + 1'b1;
		end else begin
			oam_addr <= {oam_addr[7:2] + 6'd1, 2'b00};
		end
	end

	if (oam_addr_write) begin
		oam_addr <= oam_din;
		refresh_hold <= oam_addr + 8'd1;
	end

	w3_dot      <= oam_addr_write;
	refresh_inc <= oam_data_write && ~rendering && refresh_line;
	if (refresh_step)
		oam_addr <= refresh_addr;
	else if (refresh_inc)
		oam_addr <= oam_addr + 8'd1;

	// OAMADDR leads the 2C07's by a dot everywhere else; the refresh step does not, so the OAM bus
	// takes the stepped row at once.
	if (refresh_step)
		oam_data <= oam_refresh;

	// Clearing takes precedence over setting
	if (clear_secondary_addr) begin
		oam_secondary_addr <= 0;
		oam_secondary_ovr <= 0;
	end

end

if (mclk_ce && row_copy && ~reset)
	oam_temp[{1'b0, row_sel}] <= oam_temp[{1'b0, copy_src}];
end // End Always

endmodule


// Generates addresses in VRAM where we'll fetch sprite graphics from,
// and populates load, load_in so the SpriteGen can be loaded.
// 10 LUT, 4 Slices
module SpriteAddressGen(
	input clk,
	input ce,
	input rendering,
	input enabled,          // If unset, |load| will be all zeros.
	input obj_size,         // 0: Sprite Height 8, 1: Sprite Height 16.
	input obj_patt,         // Object pattern table selection
	input in_range,         // If a y byte is in scanline range
	input [8:0] scanline,
	input [7:0] temp,       // Input temp data from SpriteTemp. #0 = Y Coord, #1 = Tile, #2 = Attribs, #3 = X Coord
	output [12:0] vram_addr,// Low bits of address in VRAM that we'd like to read.
	input [7:0] vram_data,  // Byte of VRAM in the specified address
	output [3:0] load,      // Which subset of load_in that is now valid, will be loaded into SpritesGen.
	output [26:0] load_in   // Bits to load into SpritesGen.
);
reg [2:0] count;
reg [7:0] temp_tile;    // Holds the tile that we will get
reg [3:0] temp_y;       // Holds the Y coord (will be swapped based on FlipY).
reg flip_x, flip_y;     // If incoming bitmap data needs to be flipped in the X or Y direction.
wire load_y =    (count == 0) && enabled;
wire load_tile = (count == 1) && enabled;
wire load_attr = (count == 2) && enabled;
wire load_x =    (count == 3) && enabled;
wire load_pix1 = (count == 5) && enabled;
wire load_pix2 = (count == 7) && enabled;
reg dummy_sprite; // Set if attrib indicates the sprite is invalid.

// Flip incoming vram data based on flipx. Zero out the sprite if it's invalid. The bits are already flipped once.
wire [7:0] vram_f =
	dummy_sprite ? 8'd0 :
	!flip_x ? {vram_data[0], vram_data[1], vram_data[2], vram_data[3], vram_data[4], vram_data[5], vram_data[6], vram_data[7]} :
	vram_data;

wire [3:0] y_f = temp_y ^ {flip_y, flip_y, flip_y, flip_y};
assign load = {load_pix1, load_pix2, load_x, load_attr};
assign load_in = {vram_f, vram_f, temp, temp[1:0], temp[5]};

// If $2000.5 = 0, the tile index data is used as usual, and $2000.3
// selects the pattern table to use. If $2000.5 = 1, the MSB of the range
// result value become the LSB of the indexed tile, and the LSB of the tile
// index value determines pattern table selection. The lower 3 bits of the
// range result value are always used as the fine vertical offset into the
// selected pattern.
assign vram_addr = {obj_size ? temp_tile[0] : obj_patt, temp_tile[7:1], obj_size ? y_f[3] : temp_tile[0], count[1], y_f[2:0]};
wire [7:0] scanline_y = scanline[7:0] - temp;
always @(posedge clk) if (ce) begin
	if (!enabled)
		count <= 3'd0;
	else
		count <= count + 3'd1;

	if (load_y) begin temp_y <= scanline_y[3:0]; dummy_sprite <= ~in_range; end
	if (load_tile) temp_tile <= temp;
	if (load_attr) {flip_y, flip_x} <= {temp[7:6]};
	end

endmodule  // SpriteAddressGen


// Condensed sprite address generator for extra sprites
module SpriteAddressGenEx(
	input clk,
	input ce,
	input rendering,
	input enabled,          // If unset, |load| will be all zeros.
	input obj_size,         // 0: Sprite Height 8, 1: Sprite Height 16.
	input obj_patt,         // Object pattern table selection
	input [7:0] scanline,
	input [31:0] temp,      // Input temp data from SpriteTemp. #0 = Y Coord, #1 = Tile, #2 = Attribs, #3 = X Coord
	input [7:0] vram_data,  // Byte of VRAM in the specified address
	output [12:0] vram_addr,// Low bits of address in VRAM that we'd like to read.
	output [3:0] load,      // Which subset of load_in that is now valid, will be loaded into SpritesGen.
	output [26:0] load_in,  // Bits to load into SpritesGen.
	output use_ex,          // If extra sprite address should be used
	input masked_sprites
);
reg [2:0] count;

// We keep an odd structure here to maintain compatibility with the existing sprite modules
// which are constrained by the behavior of the original system.
wire load_tile = (count == 1);
wire load_attr = (count == 2) && enabled;
wire load_x =    (count == 3) && enabled;
wire load_pix1 = (count == 5) && enabled;
wire load_pix2 = (count == 7) && enabled;

reg [7:0] pix1_latch, pix2_latch;

wire [7:0] temp_y = scanline[7:0] - temp[7:0];
wire [7:0] tile   = temp[15:8];
wire [7:0] attr   = temp[23:16];
wire [7:0] temp_x = temp[31:24];

wire flip_x = attr[6];
wire flip_y = attr[7];
wire dummy_sprite = attr[4];

assign use_ex = ~dummy_sprite && ~count[2] && ~masked_sprites;

// Flip incoming vram data based on flipx. Zero out the sprite if it's invalid. The bits are already flipped once.
wire [7:0] vram_f =
	(dummy_sprite || masked_sprites || ~rendering) ? 8'd0 :
	!flip_x ? {vram_data[0], vram_data[1], vram_data[2], vram_data[3], vram_data[4], vram_data[5], vram_data[6], vram_data[7]} :
	vram_data;

wire [3:0] y_f = temp_y[3:0] ^ {flip_y, flip_y, flip_y, flip_y};
assign load = {load_pix1, load_pix2, load_x, load_attr};
assign load_in = {pix1_latch, pix2_latch, load_temp, load_temp[1:0], load_temp[5]};

wire [7:0] load_temp;
always_comb begin
	case (count)
		0: load_temp = temp_y;
		1: load_temp = tile;
		2: load_temp = attr;
		3,4,5,6,7: load_temp = temp_x;
	endcase
end

// If $2000.5 = 0, the tile index data is used as usual, and $2000.3
// selects the pattern table to use. If $2000.5 = 1, the MSB of the range
// result value become the LSB of the indexed tile, and the LSB of the tile
// index value determines pattern table selection. The lower 3 bits of the
// range result value are always used as the fine vertical offset into the
// selected pattern.
assign vram_addr = {obj_size ? tile[0] : obj_patt, tile[7:1], obj_size ? y_f[3] : tile[0], count[1], y_f[2:0]};
always @(posedge clk) if (ce) begin
	if (!enabled)
		count <= 3'd0;
	else
		count <= count + 3'd1;
	if (load_tile) pix1_latch <= vram_f;
	if (load_x) pix2_latch <= vram_f;
end

endmodule  // SpriteAddressGen

module BgPainter(
	input clk,
	input pclk0,
	input clear,
	input enable,             // Shift registers activated
	input latch_nametable,
	input latch_attrtable,
	input latch_pattern1,
	input latch_pattern2,
	input [2:0] fine_x_scroll,
	input [14:0] vram_v,
	output [7:0] name_table,  // VRAM name table to read next.
	input [7:0] vram_data,
	output [3:0] pixel
);

reg [15:0] playfield_pipe_1;       // Name table pixel pipeline #1
reg [15:0] playfield_pipe_2;       // Name table pixel pipeline #2
reg [8:0]  playfield_pipe_3;       // Attribute table pixel pipe #1
reg [8:0]  playfield_pipe_4;       // Attribute table pixel pipe #2
reg [7:0] current_name_table;      // Holds the current name table byte
reg [1:0] current_attribute_table; // Holds the 2 current attribute table bits
reg [7:0] bg0;                     // Pixel data for last loaded background
wire [7:0] bg1 =  vram_data;

initial begin
	playfield_pipe_1 = 0;
	playfield_pipe_2 = 0;
	playfield_pipe_3 = 0;
	playfield_pipe_4 = 0;
	current_name_table = 0;
	current_attribute_table = 0;
	bg0 = 0;
end

always @(posedge clk) if (pclk0) begin
	if (latch_nametable)
		current_name_table <= vram_data;

	if (enable) begin
		if (latch_attrtable) begin
			current_attribute_table <=
				(!vram_v[1] && !vram_v[6]) ? vram_data[1:0] :
				( vram_v[1] && !vram_v[6]) ? vram_data[3:2] :
				(!vram_v[1] &&  vram_v[6]) ? vram_data[5:4] :
				vram_data[7:6];
		end

		if (latch_pattern1)
			bg0 <= vram_data; // Pattern table bitmap #0

		playfield_pipe_1[15:0] <= {1'b1, playfield_pipe_1[15:1]};
		playfield_pipe_2[15:0] <= {1'b0, playfield_pipe_2[15:1]};
		playfield_pipe_3[7:0] <= playfield_pipe_3[8:1];
		playfield_pipe_4[7:0] <= playfield_pipe_4[8:1];

		if (latch_pattern2) begin // This should be the cycle that horizontal v increment is seen
			playfield_pipe_1[15:8] <= {bg0[0], bg0[1], bg0[2], bg0[3], bg0[4], bg0[5], bg0[6], bg0[7]};
			playfield_pipe_2[15:8] <= {bg1[0], bg1[1], bg1[2], bg1[3], bg1[4], bg1[5], bg1[6], bg1[7]};
			playfield_pipe_3[8] <= current_attribute_table[0];
			playfield_pipe_4[8] <= current_attribute_table[1];
		end
	end

	if (clear) begin
		playfield_pipe_1 <= 0;
		playfield_pipe_2 <= 0;
		playfield_pipe_3 <= 0;
		playfield_pipe_4 <= 0;
		current_name_table <= 0;
		current_attribute_table <= 0;
		bg0 <= 0;
	end

end

assign name_table = current_name_table;

wire [3:0] i = {1'b0, fine_x_scroll};

assign pixel = {playfield_pipe_4[i], playfield_pipe_3[i], playfield_pipe_2[i], playfield_pipe_1[i]};

endmodule  // BgPainter


module PixelMuxer(
	input  logic [3:0] bg,
	input  logic [3:0] obj,
	input  logic       obj_prio,
	output logic [4:0] out,
	output logic       is_obj
);

wire bg_valid = |bg[1:0];
wire obj_valid = |obj[1:0];

assign is_obj = obj_valid && ~(obj_prio && bg_valid);
assign out = (bg_valid | obj_valid) ? (is_obj ? {1'b1, obj} : {1'b0, bg}) : 5'd0;

endmodule


module PaletteRam
(
	input clk,
	input ce,
	input [4:0] addr,
	input [5:0] din,
	output [5:0] dout,
	input write,
	input [1:0] extra_bits,
	input reset,
	input corrupt,          // the read address changed from src to dst after this dot's row opened
	input [4:0] src,
	input [4:0] dst,
	// savestates
	input [63:0]  SaveStateBus_Din,
	input [ 9:0]  SaveStateBus_Adr,
	input         SaveStateBus_wren,
	input         SaveStateBus_rst,
	output [63:0] SaveStateBus_Dout
);

// savestates
localparam SAVESTATE_MODULES    = 4;
wire [63:0] SaveStateBus_wired_or[0:SAVESTATE_MODULES-1];
assign SaveStateBus_Dout  = SaveStateBus_wired_or[ 0] | SaveStateBus_wired_or[ 1] | SaveStateBus_wired_or[ 2] | SaveStateBus_wired_or[ 3];

wire [63:0] SS_PAL [3:0];
wire [63:0] SS_PAL_BACK [3:0];
eReg_SavestateV #(SSREG_INDEX_PAL0, SSREG_DEFAULT_PAL0) iREG_SAVESTATE_PAL0 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[0], SS_PAL_BACK[0], SS_PAL[0]);
eReg_SavestateV #(SSREG_INDEX_PAL1, SSREG_DEFAULT_PAL1) iREG_SAVESTATE_PAL1 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[1], SS_PAL_BACK[1], SS_PAL[1]);
eReg_SavestateV #(SSREG_INDEX_PAL2, SSREG_DEFAULT_PAL2) iREG_SAVESTATE_PAL2 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[2], SS_PAL_BACK[2], SS_PAL[2]);
eReg_SavestateV #(SSREG_INDEX_PAL3, SSREG_DEFAULT_PAL3) iREG_SAVESTATE_PAL3 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[3], SS_PAL_BACK[3], SS_PAL[3]);

reg [5:0] palette [32];
// = '{
//	6'h00, 6'h01, 6'h00, 6'h01,
//	6'h00, 6'h02, 6'h02, 6'h0D,
//	6'h08, 6'h10, 6'h08, 6'h24,
//	6'h00, 6'h00, 6'h04, 6'h2C,
//	6'h09, 6'h01, 6'h34, 6'h03,
//	6'h00, 6'h04, 6'h00, 6'h14,
//	6'h08, 6'h3A, 6'h00, 6'h02,
//	6'h00, 6'h20, 6'h2C, 6'h08
//};

// If 0x0,4,8,C: mirror every 0x10
wire [4:0] addr2 = (addr[1:0] == 0) ? {1'b0, addr[3:0]} : addr;

assign dout = palette[addr2];

// A row line selects bits 4, 1 and 0 and holds every column; bits 3-2 pick the column on the data
// line. When the row changes mid-read, the data line copies src into dst. With no address bit
// rising, the old row stays open long enough to copy into dst's whole row, column by column.
wire [4:0] src2 = (src[1:0] == 0) ? {1'b0, src[3:0]} : src;
wire [4:0] dst2 = (dst[1:0] == 0) ? {1'b0, dst[3:0]} : dst;
wire       row_copy = ~|({dst2[4], dst2[1:0]} & ~{src2[4], src2[1:0]});

assign SS_PAL_BACK[0][ 5: 0] = palette[ 0]; assign SS_PAL_BACK[1][ 5: 0] = palette[1 ]; assign SS_PAL_BACK[2][ 5: 0] = palette[2 ]; assign SS_PAL_BACK[3][ 5: 0] = palette[3 ];
assign SS_PAL_BACK[0][13: 8] = palette[ 4]; assign SS_PAL_BACK[1][13: 8] = palette[5 ]; assign SS_PAL_BACK[2][13: 8] = palette[6 ]; assign SS_PAL_BACK[3][13: 8] = palette[7 ];
assign SS_PAL_BACK[0][21:16] = palette[ 8]; assign SS_PAL_BACK[1][21:16] = palette[9 ]; assign SS_PAL_BACK[2][21:16] = palette[10]; assign SS_PAL_BACK[3][21:16] = palette[11];
assign SS_PAL_BACK[0][29:24] = palette[12]; assign SS_PAL_BACK[1][29:24] = palette[13]; assign SS_PAL_BACK[2][29:24] = palette[14]; assign SS_PAL_BACK[3][29:24] = palette[15];
assign SS_PAL_BACK[0][37:32] = palette[16]; assign SS_PAL_BACK[1][37:32] = palette[17]; assign SS_PAL_BACK[2][37:32] = palette[18]; assign SS_PAL_BACK[3][37:32] = palette[19];
assign SS_PAL_BACK[0][45:40] = palette[20]; assign SS_PAL_BACK[1][45:40] = palette[21]; assign SS_PAL_BACK[2][45:40] = palette[22]; assign SS_PAL_BACK[3][45:40] = palette[23];
assign SS_PAL_BACK[0][53:48] = palette[24]; assign SS_PAL_BACK[1][53:48] = palette[25]; assign SS_PAL_BACK[2][53:48] = palette[26]; assign SS_PAL_BACK[3][53:48] = palette[27];
assign SS_PAL_BACK[0][61:56] = palette[28]; assign SS_PAL_BACK[1][61:56] = palette[29]; assign SS_PAL_BACK[2][61:56] = palette[30]; assign SS_PAL_BACK[3][61:56] = palette[31];

integer c;

always @(posedge clk) if (reset) begin
	palette[ 0] <= SS_PAL[0][ 5: 0]; palette[1 ] <= SS_PAL[1][ 5: 0]; palette[2 ] <= SS_PAL[2][ 5: 0]; palette[3 ] <= SS_PAL[3][ 5: 0];
	palette[ 4] <= SS_PAL[0][13: 8]; palette[5 ] <= SS_PAL[1][13: 8]; palette[6 ] <= SS_PAL[2][13: 8]; palette[7 ] <= SS_PAL[3][13: 8];
	palette[ 8] <= SS_PAL[0][21:16]; palette[9 ] <= SS_PAL[1][21:16]; palette[10] <= SS_PAL[2][21:16]; palette[11] <= SS_PAL[3][21:16];
	palette[12] <= SS_PAL[0][29:24]; palette[13] <= SS_PAL[1][29:24]; palette[14] <= SS_PAL[2][29:24]; palette[15] <= SS_PAL[3][29:24];
	palette[16] <= SS_PAL[0][37:32]; palette[17] <= SS_PAL[1][37:32]; palette[18] <= SS_PAL[2][37:32]; palette[19] <= SS_PAL[3][37:32];
	palette[20] <= SS_PAL[0][45:40]; palette[21] <= SS_PAL[1][45:40]; palette[22] <= SS_PAL[2][45:40]; palette[23] <= SS_PAL[3][45:40];
	palette[24] <= SS_PAL[0][53:48]; palette[25] <= SS_PAL[1][53:48]; palette[26] <= SS_PAL[2][53:48]; palette[27] <= SS_PAL[3][53:48];
	palette[28] <= SS_PAL[0][61:56]; palette[29] <= SS_PAL[1][61:56]; palette[30] <= SS_PAL[2][61:56]; palette[31] <= SS_PAL[3][61:56];
end else if (ce) begin
	if (write) begin
		palette[addr2] <= din;
	end

	if (corrupt) begin
		if (row_copy)
			for (c = 0; c < 4; c = c + 1)
				palette[{dst2[4] & |dst2[1:0], c[1:0], dst2[1:0]}] <= palette[{src2[4] & |src2[1:0], c[1:0], src2[1:0]}];
		palette[dst2] <= palette[src2];
	end
end

endmodule  // PaletteRam

module debug_dots(
	input enable,
	input [5:0] color,
	input custom1,
	input custom2,
	input w2000,
	input w2001,
	input r2002,
	input w2003,
	input r2004,
	input w2004,
	input w2005,
	input w2006,
	input r2007,
	input w2007,
	output [5:0] new_color
);

always_comb begin
	new_color = color;
	if (enable) begin
		if (custom1)
			new_color = 6'h31;
		else if (custom2)
			new_color = 6'h34;
		else if (w2000)
			new_color = 6'h16;
		else if (w2001)
			new_color = 6'h03;
		else if (r2002)
			new_color = 6'h17;
		else if (w2003)
			new_color = 6'h15;
		else if (r2004)
			new_color = 6'h09;
		else if (w2004)
			new_color = 6'h28;
		else if (w2005)
			new_color = 6'h1A;
		else if (w2006)
			new_color = 6'h12;
		else if (r2007)
			new_color = 6'h21;
		else if (w2007)
			new_color = 6'h06;
	end
end

endmodule


module vs_edge_mask_color
(
	input        enable,
	input  [3:0] ppu_type,
	output reg [5:0] color_out
);

always @* begin
	color_out = 6'h0E;

	if(enable) begin
		case(ppu_type)
			4'd2: color_out = 6'h1A; // RP2C04-0001 -> ordered black $2E
			4'd3: color_out = 6'h00; // RP2C04-0002 -> ordered black $2E
			4'd4: color_out = 6'h09; // RP2C04-0003 -> ordered black $2E
			4'd5: color_out = 6'h04; // RP2C04-0004 -> ordered black $2E
			default: color_out = 6'h0E;
		endcase
	end
end

endmodule


// RC2C05 CPU-register protection. The four official Vs. variants exchange
// PPUCTRL/PPUMASK and drive a fixed subtype signature on PPUSTATUS.
module vs_ppu_register_decode
(
	input        enable,
	input  [3:0] ppu_type,
	input  [2:0] cpu_ain,
	input  [2:0] status_flags,
	input  [4:0] status_open_bus,
	output [2:0] ppu_ain,
	output reg [7:0] status_data
);

wire is_2c05 = enable && ppu_type[3] && !ppu_type[2];

assign ppu_ain = (is_2c05 && (cpu_ain[2:1] == 2'b00)) ?
	{2'b00, !cpu_ain[0]} : cpu_ain;

always @* begin
	status_data = {status_flags, status_open_bus};

	if(is_2c05) begin
		case(ppu_type)
			4'd8:  status_data = {status_flags, 5'h1B};
			4'd9:  status_data = {status_flags[2:1], 6'h3D};
			4'd10: status_data = {status_flags, 5'h1C};
			4'd11: status_data = {status_flags, 5'h1B};
			default: status_data = {status_flags, status_open_bus};
		endcase
	end
end

endmodule


module PPU(
	input         clk,
	// Pin 21 voltage, Q2.21 volts, one sample per half master cycle: a then b.
	output signed [23:0] composite_a,
	output signed [23:0] composite_b,
	input         rst_behavior,
	input         mclk_ce,          // master clock enable; low stops the divider
	input         div_sync,         // restart the divider at the first clock of a dot
	output        dot_ce,           // last clock of each dot
	input         debug_dots,
	input         oam_corrupt,      // OAM row copies when the row select changes mid-access
	input         reset_in,         // savestate load, or the core's clear
	input         ss_load,          // savestate load
	input         res,              // /RES pin
	input   [1:0] sys_type,         // System type. 0 = NTSC 1 = PAL 2 = Dendy 3 = Vs.
	input   [3:0] vs_ppu_type,      // NES 2.0 Vs. RGB PPU type
	output  [5:0] color,            // the pixel as it enters the DAC, greyscale and edge masks applied
	input         cs_n,             // /CS pin
	input         rw,               // R/W pin
	input   [2:0] ain,              // A0-A2 pins
	input   [7:0] din,              // D0-D7 pins, input
	output  [7:0] dout,             // D0-D7 pins, output
	output        dout_oe,          // D0-D7 pins driven
	output reg    nmi,              // one while inside vblank
	output        vram_r,           // read from vram active
	output        vram_r_ex,        // use extra sprite address
	output        vram_w,           // write to vram active
	output [13:0] vram_addr,        // vram address
	output [13:0] vram_a_ex,        // vram address for extra sprites
	input   [7:0] vram_dbus_in,     // vram input
	output  [7:0] vram_dout,
	output  [8:0] scanline,
	output  [8:0] cycle,
	output  [2:0] emphasis,         // the emphasis that pixel gets at the DAC
	output        hsync,
	output        vsync,
	output        hblank,
	output        vblank,
	output        short_frame,
	input         extra_sprites,
	input  [1:0]  mask,
	output        render_ena_out,
	output        evenframe,
	// Framework only: clock control and savestates
	output        sync_pos,         // divider sits where div_sync loads it
	output        dot_late,         // next master clock ends the dot
	input [63:0]  SaveStateBus_Din,
	input [ 9:0]  SaveStateBus_Adr,
	input         SaveStateBus_wren,
	input         SaveStateBus_rst,
	input         SaveStateBus_load,
	output [63:0] SaveStateBus_Dout,

	input  [7:0]  Savestate_OAMAddr,
	input         Savestate_OAMRdEn,
	input         Savestate_OAMWrEn,
	input  [7:0]  Savestate_OAMWriteData,
	output [7:0]  Savestate_OAMReadData
);

wire pal_system = (sys_type == 2'b01);
wire pal_or_dendy = pal_system || (sys_type == 2'b10);
wire dendy_system = (sys_type == 2'b10);

// Master clock divider: /4, /5 on PAL and Dendy.
wire [2:0] div_n = pal_or_dendy ? 3'd5 : 3'd4;
reg  [2:0] div = 3'd1;
reg        res_d = 0;
// /RES holds the divider at the end of a dot, so its release is a dot strobe.
(* keep *) wire ce = (div == div_n) | (res_d & ~res);
assign dot_ce   = ce;
assign sync_pos = (div == 3'd1);
assign dot_late = (div == div_n - 3'd1);

// A register access acts at the first dot strobe while /CS is low.
wire [2:0] ppu_ain;
wire sel = ~cs_n;
reg  acc_done;
always @(posedge clk)
	if (ss_load)
		acc_done <= SS_PPU_ACC[28];
	else if (mclk_ce)
		acc_done <= sel & (acc_done | ce);

wire access = sel & ~acc_done;
wire read   = access & rw;
wire write  = access & ~rw;

// Write latches follow D while /CS is low.
// Display enables and the $2006 copy follow /CS rise by DISP_DLY masters, rendering enables by REND_DLY.
localparam       DISP_DLY = 1;
localparam       REND_DLY = 2;
reg  [2:0] wr_ain;
reg        wr_seen, sel_d;
always @(posedge clk)
	if (ss_load) begin
		wr_ain  <= SS_PPU_ACC[8:6];
		wr_seen <= SS_PPU_ACC[26];
		sel_d   <= SS_PPU_ACC[27];
	end else if (mclk_ce) begin
		sel_d   <= sel;
		if (sel) begin
			wr_seen <= ~rw;
			wr_ain  <= ppu_ain;
		end
	end

wire wr_strobe = sel & ~rw;
wire wr_end    = sel_d & ~sel & wr_seen;
wire rd_end    = sel_d & ~sel & ~wr_seen;

// Masters since the last write ended: bit n is high n+1 masters after wr_end.
reg  [2:0] wr_after;
reg  [2:0] rd_after;
always @(posedge clk)
	if (ss_load) begin
		rd_after <= SS_PPU_ACC[2:0];
		wr_after <= SS_PPU_ACC[5:3];
	end else if (mclk_ce) begin
		wr_after <= {wr_after[1:0], wr_end};
		rd_after <= {rd_after[1:0], rd_end};
	end

// The byte on D when /CS rises, and writes waiting for the next dot strobe.
reg  [7:0] wr_data;
reg        wr_pend, rd_pend;
always @(posedge clk)
	if (ss_load) begin
		wr_data <= SS_PPU_ACC[16:9];
		wr_pend <= SS_PPU_ACC[17];
		rd_pend <= SS_PPU_ACC[18];
	end else if (mclk_ce) begin
		if (sel)
			wr_data <= din;
		wr_pend <= (wr_pend | wr_end) & ~ce;
		rd_pend <= (rd_pend | rd_after[2]) & ~ce;
	end

wire wr_at_ce = wr_pend | wr_end;

// $2004, $2007 and the 2C07's $2003 act in the dot after the first pclk1 start after /CS reaches
// the PPU, about 2.3 halves after the RTL's /CS rise: at the next dot strobe if /CS rose on the
// dot's first master, else at the one after.
reg  wr_skip, wr_pend2;
wire wr_late = wr_end & (div >= 3'd2);
always @(posedge clk)
	if (ss_load) begin
		wr_skip  <= SS_PPU_ACC[19];
		wr_pend2 <= SS_PPU_ACC[20];
	end else if (mclk_ce) begin
		wr_skip  <= (wr_skip | wr_late) & ~ce;
		wr_pend2 <= ce ? (wr_skip | wr_late) : (wr_pend2 | (wr_end & ~wr_late));
	end
wire wr_dot = wr_pend2 | (wr_end & ~wr_late);

// A $2007 read starts the data state machine at the first dot strobe 3 masters after /CS rise.
wire rd_at_ce = rd_pend | rd_after[2];

// The PPU keeps driving a read until about 68 ns after the real M2 fall, so D and the I/O latch
// follow the register until the second master after /CS rise, the third on PAL's shorter master.
// $2004 reads a latch of the OAM bus taken at the end of each dot and follows it from /CS fall;
// so does $2002, whose sprite flags reach D without a latch.
reg  [7:0] oam_rd;
wire       rd_late = rd_end | rd_after[0] | (pal_system & rd_after[1]);
wire       rd_open = (sel & rw & (ppu_ain == 3'd4 || ppu_ain == 3'd2)) | rd_late;
assign dout_oe = (sel & rw) | rd_late;
always @(posedge clk)
	if (ss_load)
		oam_rd <= SS_PPU_ACC[38:31];
	else if (ce)
		oam_rd <= oam_bus;

// /RES restarts the divider at its release.
wire   reset   = reset_in | res;

always @(posedge clk) begin
	res_d <= res;
	if (div_sync)
		div <= 3'd1;
	else if (res_d & ~res)
		div <= pal_system ? 3'd1 : 3'd2;    // as if it had sat at 1 through the release; the 2C07 restarts a master later
	else if (mclk_ce)
		div <= ce ? 3'd1 : div + 3'd1;
end

wire [7:0] ppu_status_data;

// Savestates
localparam SAVESTATE_MODULES    = 7;
wire [63:0] SaveStateBus_wired_or[0:SAVESTATE_MODULES-1];
assign SaveStateBus_Dout = SaveStateBus_wired_or[0] | SaveStateBus_wired_or[1] | SaveStateBus_wired_or[2] | SaveStateBus_wired_or[3] | SaveStateBus_wired_or[4] | SaveStateBus_wired_or[5] | SaveStateBus_wired_or[6];

wire [63:0] SS_PPU;
wire [63:0] SS_PPU_BACK;
wire [63:0] SS_PPU_DECAY;
wire [63:0] SS_PPU_DECAY_BACK;
eReg_SavestateV #(SSREG_INDEX_PPU_1, SSREG_DEFAULT_PPU_1) iREG_SAVESTATE_PPU       (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[0], SS_PPU_BACK,       SS_PPU);
eReg_SavestateV #(SSREG_INDEX_PPU_2, SSREG_DEFAULT_PPU_2) iREG_SAVESTATE_PPU_DECAY (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[1], SS_PPU_DECAY_BACK, SS_PPU_DECAY);

// A pause can land inside a register access, or just after /CS rises, before the PPU has acted on
// it. Without these a load would drop that access, or finish one left over from before the load.
wire [63:0] SS_PPU_ACC;
wire [63:0] SS_PPU_ACC_BACK;
eReg_SavestateV #(SSREG_INDEX_PPU_3, SSREG_DEFAULT_PPU_3) iREG_SAVESTATE_PPU_ACC   (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[6], SS_PPU_ACC_BACK,   SS_PPU_ACC);
assign SS_PPU_ACC_BACK[ 2: 0] = rd_after;
assign SS_PPU_ACC_BACK[ 5: 3] = wr_after;
assign SS_PPU_ACC_BACK[ 8: 6] = wr_ain;
assign SS_PPU_ACC_BACK[16: 9] = wr_data;
assign SS_PPU_ACC_BACK[   17] = wr_pend;
assign SS_PPU_ACC_BACK[   18] = rd_pend;
assign SS_PPU_ACC_BACK[   19] = wr_skip;
assign SS_PPU_ACC_BACK[   20] = wr_pend2;
assign SS_PPU_ACC_BACK[22:21] = w4_dot;
assign SS_PPU_ACC_BACK[   23] = w4_lost;
assign SS_PPU_ACC_BACK[   24] = w7_lost;
assign SS_PPU_ACC_BACK[   25] = w7_garble;
assign SS_PPU_ACC_BACK[   26] = wr_seen;
assign SS_PPU_ACC_BACK[   27] = sel_d;
assign SS_PPU_ACC_BACK[   28] = acc_done;
assign SS_PPU_ACC_BACK[   29] = vbl_dot1;
assign SS_PPU_ACC_BACK[   30] = vbl_rd_buf;
assign SS_PPU_ACC_BACK[38:31] = oam_rd;
assign SS_PPU_ACC_BACK[46:39] = vram_pins;
assign SS_PPU_ACC_BACK[63:47] = 17'b0; // free to be used

// wire cs_w = !RWn && cs;
// wire cs_r = RWn && cs;

// wire w2000 = cs_w && (ain == 3'd0);
// wire w2001 = cs_w && (ain == 3'd1);
// wire r2002 = cs_r && (ain == 3'd2);
// wire r2003 = cs_r && (ain == 3'd3);
// wire r2004 = cs_r && (ain == 3'd4);
// wire w2004 = cs_w && (ain == 3'd4);
// wire w2005 = cs_w && (ain == 3'd5);
// wire w2006 = cs_w && (ain == 3'd6);
// wire r2007 = cs_r && (ain == 3'd7);
// wire w2007 = cs_w && (ain == 3'd7);

// These are stored in control register 0
reg obj_patt; // Object pattern table
reg bg_patt;  // Background pattern table
reg obj_size; // 1 if sprites are 16 pixels high, else 0.
reg vbl_enable;  // Enable VBL flag
reg clear; // Enable write after first vblank

// These are stored in control register 1
reg grayscale; // Disable color burst
reg playfield_clip;     // 0: Left side 8 pixels playfield clipping
reg object_clip;        // 0: Left side 8 pixels object clipping

wire in_range;

initial begin
	obj_patt = 0;
	bg_patt = 0;
	obj_size = 0;
	vbl_enable = 0;
	grayscale = 0;
	playfield_clip = 0;
	object_clip = 0;
	enable_playfield = 0;
	enable_objects = 0;
	emph_reg = 0;
	clear = 0;
end

reg nmi_occured = 0;     // True if NMI has occured but not cleared.
reg [7:0] vram_latch;

// Clock generator
wire is_in_vblank;        // True if we're in VBLANK
wire end_of_line;         // At the last pixel of a line
wire at_last_cycle_group; // At the very last cycle group of the scan line.
wire exiting_vblank;      // At the very last cycle of the vblank
wire entering_vblank;     //
wire is_pre_render_line;  // True while we're on the pre render scanline

reg enable_playfield, enable_objects; // display enables
reg render_playfield, render_objects; // rendering enables
reg rendering_cs;                     // either enable, as of /CS rise

// The enables apply after /CS rises (DISP_DLY, REND_DLY). The v increments take rendering_now and the
// background shifters rendering_cs at the strobe that starts their dot; the sprite loads, the 339
// sprite counters and the odd-frame skip take rendering_rows; evaluation uses REND_DLY directly, and
// the VRAM bus and palette take it at the strobe that starts their dot (re_sr[0]).
reg [2:0] re_sr; // rendering enable shift register
wire rendering_regs = render_objects | render_playfield;
// The v increments see the enables from /CS rise, the odd-frame skip a master later.
wire rendering_now = (wr_end && wr_ain == 3'd1) ? (|wr_data[4:3] & ~clear) : rendering_cs;
wire rendering_enabled = re_sr[0];
// Rendering turning off reaches these decoded rows two masters later than turning on.
wire rendering_rows = rendering_cs | rendering_regs;
reg  spr_rendering;
always @(posedge clk) if (ce) spr_rendering <= rendering_rows;
reg  bg_rendering;
always @(posedge clk) if (ce) bg_rendering <= rendering_cs;
wire eval_rendering = rendering_regs;
reg  rendering_v; // rendering_now at the last dot strobe, for the v register
always @(posedge clk)
	if (ce)
		rendering_v <= rendering_now;
assign render_ena_out = rendering_now;

// 2C02 has an "is_vblank" flag that is true from pixel 0 of line 241 to pixel 0 of line 0;
wire is_rendering = rendering_v && (scanline < 240 || is_pre_render_line);
wire is_rendering_d = re_sr[0] && (scanline < 240 || (is_pre_render_line && cycle != 0) || (scanline == 240 && cycle == 0));

wire clear_signal = is_pre_render_line;

wire [13:0] vram_a;
reg [7:0] vram_a_byte;

wire video_sync, video_burst, video_picture_n;

ClockGen clock(
	.clk                 (clk),
	.ce                  (ce),
	.skip_late           (mclk_ce && div == div_n - 3'd1),
	.reset               (reset),
	.sys_type            (sys_type),
	.is_rendering        (rendering_now | enable_playfield | enable_objects), // rendering_rows a master early
	.scanline            (scanline),
	.cycle               (cycle),
	.is_in_vblank        (is_in_vblank),
	.end_of_line         (end_of_line),
	.at_last_cycle_group (at_last_cycle_group),
	.exiting_vblank      (exiting_vblank),
	.entering_vblank     (entering_vblank),
	.is_pre_render       (is_pre_render_line),
	.short_frame         (short_frame),
	.evenframe           (evenframe),
	.hsync               (hsync),
	.vsync               (vsync),
	.hblank              (hblank),
	.vblank              (vblank),
	.video_sync          (video_sync),
	.video_burst         (video_burst),
	.video_picture_n     (video_picture_n),
	// savestates
	.SaveStateBus_Din  (SaveStateBus_Din ),
	.SaveStateBus_Adr  (SaveStateBus_Adr ),
	.SaveStateBus_wren (SaveStateBus_wren),
	.SaveStateBus_rst  (SaveStateBus_rst ),
	.SaveStateBus_Dout (SaveStateBus_wired_or[2])
);
defparam clock.USE_SAVESTATE = 1;

// The vram module handles updating of the vram address
wire [14:0] vram;
wire [2:0] fine_x_scroll;

// Fine X reaches the background capture through a slow, heavily loaded path, 1 master late on the
// 2C02 and 2 on PAL and Dendy. On the NES and PAL boards /CS reaches the PPU about 51 ns after M2
// rises, so a stale byte on D enters its fine X latch a master later.
reg  [2:0] fine_x_d1, fine_x_d2;
always @(posedge clk)
	if (mclk_ce) begin
		fine_x_d1 <= fine_x_scroll;
		fine_x_d2 <= fine_x_d1;
	end

VramAddressGen vram0(
	.clk           (clk),
	.ce            (ce),
	.reset         (reset),
	.clear         (clear),
	.is_rendering  (is_rendering),
	.ain           (ppu_ain),
	.din           (din),
	.read          (read),
	.mclk_ce       (mclk_ce),
	.wr_strobe     (wr_strobe),
	.x_open        (wr_strobe & (sel_d | dendy_system)),
	.nt_open       (wr_strobe & (sel_d | dendy_system)),
	.toggle_w      (wr_end && (wr_ain == 3'd5 || wr_ain == 3'd6)),
	.copy_w        (wr_after[DISP_DLY] && wr_ain == 3'd6),
	.incr_w        (wr_end && wr_ain == 3'd0),
	.is_pre_render (is_pre_render_line),
	.trigger_2007  (vram_w_ppudata || vram_r_ppudata),
	.cycle         (cycle),
	.vram          (vram),
	.fine_x_scroll (fine_x_scroll),
	 // savestates
	.SaveStateBus_Din  (SaveStateBus_Din ),
	.SaveStateBus_Adr  (SaveStateBus_Adr ),
	.SaveStateBus_wren (SaveStateBus_wren),
	.SaveStateBus_rst  (SaveStateBus_rst ),
	.SaveStateBus_Dout (SaveStateBus_wired_or[3])
);

// Set to true if the current ppu_addr pointer points into palette ram.
wire is_pal_address = (vram[13:8] == 6'b111111);

// Paints background
wire [7:0] bg_name_table;
wire [3:0] bg_pixel_noblank;

wire in_visible_frame = (scanline < 240 || is_pre_render_line) && cycle > 0 && cycle < 257;
wire out_of_clip = cycle > 8'd8;

// Cycle 0 is excluded because the H_LT_256R signal is delayed by a pixel, so 0 is missed.
wire bgp_en = ((in_visible_frame || (cycle >= 321 && cycle <= 336))) && bg_rendering;

BgPainter bg_painter(
	.clk            (clk),
	.pclk0          (ce),
	.clear          (reset),
	.latch_nametable(cycle[2:0] == 2 && bg_rendering),
	.latch_attrtable(cycle[2:0] == 4),
	.latch_pattern1 (cycle[2:0] == 6),
	.latch_pattern2 (cycle[2:0] == 0),
	.enable         (bgp_en),
	.fine_x_scroll  (pal_or_dendy ? fine_x_d2 : fine_x_d1),
	.vram_v         (vram),
	.name_table     (bg_name_table),
	.vram_data      (vram_din),
	.pixel          (bg_pixel_noblank)
);

// Blank out BG in the leftmost 8 pixels
wire show_bg_on_pixel = (playfield_clip || out_of_clip) && enable_playfield;
wire [3:0] bg_pixel = {bg_pixel_noblank[3:2], show_bg_on_pixel ? bg_pixel_noblank[1:0] : 2'b00};

wire [31:0] oam_bus_ex;
wire masked_sprites;

wire [8:0] scanline_nopr = is_pre_render_line ? (pal_or_dendy ? 9'd311 : 9'd261) : scanline;

// pclk1 is the last two masters of the dot; on PAL and Dendy the split of the five is a guess.
wire oam_open = (div >= div_n - 3'd1);

// The row select is rendering_3 through two gates and the row predecode, about 75 ns after /CS
// rises at the pin, which itself lags M2: two masters after the RTL's /CS rise.
reg  rendering_row;
always @(posedge clk)
	if (mclk_ce)
		rendering_row <= rendering_cs;

// The $2003 latch follows D while /CS is low and holds the byte until OAMADDR loads it, a dot
// later on PAL and Dendy when /CS rose late in the dot. With the board's /CS lag and the row
// predecode, the select sees it a master later.
wire       oam_latch_open = wr_strobe && ppu_ain == 3'd3;
wire       oam_load_pend  = pal_or_dendy ? (wr_end || wr_skip || wr_pend2) : (wr_end || wr_pend);
reg        oam_latch_on;
reg  [4:0] oam_latch_row;
reg  [2:0] oam_latch_col;
always @(posedge clk)
	if (mclk_ce) begin
		oam_latch_on  <= oam_latch_open || (oam_load_pend && wr_ain == 3'd3);
		oam_latch_row <= oam_latch_open ? din[7:3] : wr_data[7:3];
		oam_latch_col <= oam_latch_open ? din[2:0] : wr_data[2:0];
	end

// RMW on $2004 (NTSC). The OAM cell follows the I/O latch until the write's dot ends, so a second
// write already on D by then overwrites the first write's byte. A second write the PPU first sees
// from pclk1 of that dot is lost, as on $2007.
wire       w4_start = sel & ~sel_d & ~rw & (ppu_ain == 3'd4);
reg  [1:0] w4_dot;
reg        w4_lost;
always @(posedge clk)
	if (ss_load) begin
		w4_dot  <= SS_PPU_ACC[22:21];
		w4_lost <= SS_PPU_ACC[23];
	end else if (mclk_ce) begin
		if (ce)
			w4_dot <= {w4_dot[0], wr_dot && wr_ain == 3'd4 && ~w4_lost && ~pal_or_dendy};
		if (w4_start)
			w4_lost <= (w4_dot[0] && div >= 3'd2) || (w4_dot[1] && div == 3'd1);
		else if (wr_dot && ce)
			w4_lost <= 1'b0;
	end
wire       oam_refill = w4_dot[0] && sel && ~rw;

OAMEval spriteeval (
	.clk               (clk),
	.ce                (ce),
	.reset             (reset),
	.end_of_line       (end_of_line),
	.rendering_enabled (eval_rendering),
	.obj_size          (obj_size),
	.scanline          (scanline_nopr),
	.cycle             (cycle),
	.clear_signal      (clear_signal),
	.oam_bus           (oam_bus),
	.oam_bus_ex        (oam_bus_ex),
	.oam_addr_write    ((pal_or_dendy ? wr_dot : wr_at_ce) && wr_ain == 3'd3),
	.oam_data_write    (wr_dot && wr_ain == 3'd4 && ~w4_lost),
	.oam_din           (wr_data),
	.oam_din_next      ((mclk_ce && sel) ? din : wr_data),
	.oam_refill        (oam_refill),
	.refill_din        (din),
	.in_range          (in_range),
	.overflow          (sprite_overflow),
	.sprite0           (obj0_on_line),
	.is_pre_render     (is_pre_render_line),
	.PAL               (pal_system),
	.mclk_ce           (mclk_ce),
	.oam_open          (oam_open),
	.rendering_row     (rendering_row),
	.rendering_fetch   (rendering_now),
	// The 2C07 and UA6538 apply $2003 and rendering changes at dot boundaries, so they copy no rows.
	.oam_corrupt       (oam_corrupt && ~pal_or_dendy),
	.oam_addr_bus      (oam_latch_on),
	.oam_bus_row       (oam_latch_row),
	.oam_bus_col       (oam_latch_col),
	.masked_sprites    (masked_sprites),
	 // savestates
	.SaveStateBus_Din       (SaveStateBus_Din        ),
	.SaveStateBus_Adr       (SaveStateBus_Adr        ),
	.SaveStateBus_wren      (SaveStateBus_wren       ),
	.SaveStateBus_rst       (SaveStateBus_rst        ),
	.SaveStateBus_Dout      (SaveStateBus_wired_or[4]),
	.Savestate_OAMAddr      (Savestate_OAMAddr       ),
	.Savestate_OAMRdEn      (Savestate_OAMRdEn       ),
	.Savestate_OAMWrEn      (Savestate_OAMWrEn       ),
	.Savestate_OAMWriteData (Savestate_OAMWriteData  ),
	.Savestate_OAMReadData  (Savestate_OAMReadData   )
);


wire [7:0] oam_bus;
wire sprite_overflow;
wire obj0_on_line; // True if sprite#0 is included on the current line

wire [4:0] obj_pixel_noblank;
wire [12:0] sprite_vram_addr;
wire is_obj0_pixel;            // True if obj_pixel originates from sprite0.
wire [3:0] spriteset_load;     // Which subset of the |load_in| to load into SpriteSet
wire [26:0] spriteset_load_in; // Bits to load into SpriteSet
reg [2:0] emph_reg;

// Between 257..320 (64 cycles), fetches bitmap data for the 8 sprites and fills in the SpriteSet
// so that it can start drawing on the next frame.
wire sprite_load_en = (cycle >= 257 && cycle < 321);
SpriteAddressGen address_gen(
	.clk       (clk),
	.ce        (ce),
	.rendering (rendering_enabled),
	.in_range  (in_range & rendering_v),  // the enable its OAM2 byte was read with
	.enabled   (sprite_load_en),  // Load sprites between 257..320
	.obj_size  (obj_size),
	.scanline  (scanline_nopr),
	.obj_patt  (obj_patt),               // Object size and pattern table
	.temp      ((scanline < 240 || is_pre_render_line) ? oam_bus : 8'hFF), // OAM bus, which reads OAMADDR once rendering is off
	.vram_addr (sprite_vram_addr),       // [out] VRAM Address that we want data from
	.vram_data (vram_din),               // [in] Data at the specified address
	.load      (spriteset_load),
	.load_in   (spriteset_load_in)       // Which parts of SpriteGen to load
);

wire [12:0] sprite_vram_addr_ex;
wire [3:0] spriteset_load_ex;
wire [26:0] spriteset_load_in_ex;
wire use_ex;

SpriteAddressGenEx address_gen_ex(
	.clk            (clk),
	.ce             (ce),
	.rendering      (rendering_enabled),
	.enabled        (sprite_load_en),  // Load sprites between 256..319
	.obj_size       (obj_size),
	.scanline       (scanline_nopr[7:0]),
	.obj_patt       (obj_patt),               // Object size and pattern table
	.temp           (~is_rendering ? 32'hFFFFFFFF : oam_bus_ex),                // Info from temp buffer.
	.vram_addr      (sprite_vram_addr_ex),    // [out] VRAM Address that we want data from
	.vram_data      (vram_din),               // [in] Data at the specified address
	.load           (spriteset_load_ex),
	.load_in        (spriteset_load_in_ex),    // Which parts of SpriteGen to load
	.use_ex         (use_ex),
	.masked_sprites (masked_sprites)
);

reg [3:0] sprite_sr;

// Between 1..256 (256 cycles), draws pixels.
// Between 257..320 (64 cycles), will be populated for next line
SpriteSet sprite_gen(
	.clk           (clk),
	.ce            (ce),
	.enable        (in_visible_frame), // Enable between 1..256 if rendering enabled
	.counting      (sprite_sr[2]),
	.rendering     (spr_rendering),
	.load          (spriteset_load),
	.load_in       (spriteset_load_in),
	.load_ex       (spriteset_load_ex),
	.load_in_ex    (spriteset_load_in_ex),
	.bits          (obj_pixel_noblank),
	.is_sprite0    (is_obj0_pixel),
	.extra_sprites (extra_sprites)
);

// Blank out obj in the leftmost 8 pixels?
wire show_obj_on_pixel = (object_clip || out_of_clip) && enable_objects;
wire [4:0] obj_pixel = {obj_pixel_noblank[4:2], show_obj_on_pixel ? obj_pixel_noblank[1:0] : 2'b00};

reg sprite0_hit_bg;            // True if sprite#0 has collided with the BG in the last frame.

assign SS_PPU_BACK[0] = sprite0_hit_bg;

wire spr0_hit = is_rendering        &&    // Object rendering is enabled
			in_visible_frame    &&    // X Pixel 0..255
			cycle[8:0] != 256   &&    // X pixel != 255
			!is_pre_render_line &&    // Y Pixel 0..239
			obj0_on_line        &&    // True if sprite#0 is included on the scan line.
			is_obj0_pixel       &&    // True if the pixel came from tempram #0.
			show_obj_on_pixel   &&
			bg_pixel[1:0] != 0        // Background pixel nonzero
			;

always @(posedge clk) begin
	if (SaveStateBus_load) begin
		sprite0_hit_bg <= SS_PPU[0];
	end else if (ce) begin
		if (!sprite_sr[2])
			sprite_sr <= {sprite_sr[2:0], 1'b0};
		if (cycle == 339 && in_rendering_frame)
			sprite_sr <= {3'b000, rendering_rows};
		if (cycle == 256)
			sprite_sr <= {4'b0000};
		if (clear_signal) begin
			sprite0_hit_bg <= 0;
		end else if (spr0_hit) begin
			sprite0_hit_bg <= 1;
		end
	end
end

// The chip sets sprite 0 hit in pclk1 of the dot after the one that draws the pixel here, sets
// overflow a dot after the evaluation step that finds it, and clears both with vblank at the start
// of pre-render dot 1. Its $2002 flag outputs then take 2 masters longer than a $2004 byte to reach
// the CPU's latch (3 masters on the 2C07's shorter master; Dendy follows its 8-master M2 with 2).
reg  s0_flag, ov_flag;
reg  [2:0] s0_out, ov_out;
wire [2:0] s0_div = pal_or_dendy ? 3'd3 : 3'd2;
always @(posedge clk) begin
	if (reset) begin
		s0_flag <= SS_PPU[0];
		ov_flag <= sprite_overflow;
		s0_out  <= {3{SS_PPU[0]}};
		ov_out  <= {3{sprite_overflow}};
	end else begin
		if (mclk_ce && div == s0_div)
			s0_flag <= sprite0_hit_bg;
		if (ce) begin
			ov_flag <= sprite_overflow & ~clear_signal;
			if (clear_signal)
				s0_flag <= 1'b0;
		end
		if (mclk_ce) begin
			s0_out <= {s0_out[1:0], s0_flag};
			ov_out <= {ov_out[1:0], ov_flag};
		end
	end
end
wire s0_seen = pal_system ? s0_out[2] : s0_out[1];
wire ov_seen = pal_system ? ov_out[2] : ov_out[1];

wire [4:0] pixel;
wire pixel_is_obj;

PixelMuxer pixel_muxer(
	.bg       (bg_pixel),
	.obj      (obj_pixel[3:0]),
	.obj_prio (obj_pixel[4]),
	.out      (pixel),
	.is_obj   (pixel_is_obj)
);

// VRAM Address Assignment

assign vram_a_ex = {1'b0, sprite_vram_addr_ex};

// Vram Address timing:
// cycle 0 *special behavior
// Cycle 1-260 and 321 to 340 the background is fetched
// ON Cycle[2:0] == 1 and 2, Nametable fetch
// ON Cycle[2:0] == 3 and 4, Attribute Fetch
// ON Cycle[2:0] == 5 and 6, Background LSBs
// On Cycle[2:0] == 7 and 0, Background MSBs.
// The reads take two cycles and should begin on the odd cycles setting the address and get the data on the even cycles.

// Between cycles 261 through 320, the sprites are fetched
// ON Cycle[2:0] == 1 and 2, Sprite LSB's
// ON Cycle[2:0] == 3 and 4, Sprite MSB's
// ON Cycle[2:0] == 5 and 6, Dummy Nametable
// On Cycle[2:0] == 7 and 0, Dummy Attributes

// It is important to note that on FPGA's, what happens ON a clock enable is the cycle-1 of when the
// result of the action is observed. So if you do something on (cycle == 0 && ce) that means the action
// is observed on what documentation would call cycle == 1, because cycle increments on CE as well.
// However, combinational logic is instant, not delayed.

// The actual logic for reading vram stuff is as follows, with latching following by one ppu cycle.
// For context, t2 means the signal delayed by 2 half-ppu-cycles (one full ppu cycle).
// wire load_nametable = ~(is_rendering && (((t2[H_LT_256R] || t2[H_EQ_320_TO_335R]) && t2[H_MOD8_2_OR_3R]) || hpos[2][2]));
// wire load_attrtable = t2[H_MOD8_2_OR_3R] && (t2[H_LT_256R] || t2[H_EQ_320_TO_335R]);
// wire load_pattern1 = t2[H_MOD8_4_OR_5R];
// wire load_pattern2 = t2[H_MOD8_6_OR_7R];
// wire load_sprites = t3[H_EQ_256_TO_319R];
// wire load_sprnt = is_rendering && hpos[2][2];

wire special_dot = ~evenframe && cycle == 0 && scanline == 0; // This dot is skipped on even frames

wire nametable_read = cycle[2:0] == 1 || cycle[2:0] == 2 || (sprite_load_en && (cycle[2:0] == 3 || cycle[2:0] == 4)) || cycle > 336 || special_dot;
wire attribute_read = (cycle[2:0] == 3 || cycle[2:0] == 4) && ~nametable_read;
wire pattern_table_upper = cycle[1:0] == 3 || cycle[1:0] == 0;
wire read_cycle = ~cycle[0];

always_comb begin
	if (~is_rendering_d) begin
		vram_a = vram[13:0];
		vram_r_ex = 0;
	end else begin
		// Extra sprite fetch override flag
		if (sprite_load_en) // Fetch Extra sprites during dummy reads of sprite loadout
			vram_r_ex = use_ex && extra_sprites;
		else
			vram_r_ex = 0;

		if (nametable_read)
			vram_a = {2'b10, vram[11:0]};                                 // Name Table
		else if (attribute_read)
			vram_a = {2'b10, vram[11:10], 4'b1111, vram[9:7], vram[4:2]}; // Attribute table
		else if (sprite_load_en)
			vram_a = {1'b0, sprite_vram_addr};                            // Sprite pattern table during sprite loadout
		else
			vram_a = {1'b0, bg_patt, bg_name_table, pattern_table_upper, vram[14:12]}; // Background pattern table otherwise
	end
end

// Read from VRAM, either when user requested a manual read, or when we're generating pixels.
wire vram_r_ppudata = read_2007_delayed[2];
wire vram_w_ppudata = write_2007_delayed[1];

wire ALE = (is_rendering_d && ~read_cycle) | (read_2007_delayed[0] || write_2007_delayed[0]);

wire [7:0] vram_din = vram_r ? vram_dbus_in : (vram_w ? vram_dout : (ALE ? vram_a[7:0] : vram_dbus_in));

// The true and proper logic is that it will read if rendering is enabled and the previous cycle was odd.
// this is important when you go from 340->0 or 339->0.
assign vram_r = vram_r_ppudata | (is_rendering_d && read_cycle && (cycle != 0 || special_dot));
assign vram_w = ~vram_r && vram_w_ppudata && !is_pal_address; // R&W at the same time should yield to read most of the time

// Value currently being written to video ram
assign vram_dout = (ALE || (w7_garble && vram_w_ppudata)) ? vram_a[7:0] : wr_strobe ? din : ppu_dbus;

reg [7:0] vram_pins;

assign SS_PPU_BACK[21:14] = vram_latch;
assign SS_PPU_BACK[   22] = 1'b0; // free to be used
assign SS_PPU_BACK[57:50] = vram_a_byte;

// For any future person who wants to understand what is going on here: the NES PPU multiplexes the
// bottom 8 bits of the address with its ppu vram data bus. This means the data bits alternate between
// vram_addr[7:0] and vram_dout. There is an external latch controlled by the ALE pin which assembles
// the vram_addr into its full form. We do the latching in the PPU here instead for the sake of
// cleanliness, but if you ever wanted to add real hardware compatible pins, you'd change this here.
assign vram_addr = {vram_a[13:8], ALE ? vram_latch_value : vram_a_byte};

wire [7:0] vram_latch_value = vram_r ? vram_pins : vram_a[7:0];

always @(posedge clk) begin
	if (SaveStateBus_load) begin
		vram_latch        <= SS_PPU[21:14];
		vram_a_byte       <= SS_PPU[57:50];
		vram_pins         <= SS_PPU_ACC[46:39];
	end else if (ce) begin
		// If it so happens that ALE and vram_r are both asserted at the same time due to a poorly
		// timed 2007 read, the ppu data bus will not be driven by the PPU and instead driven
		// by the vram itself, so the external latch latches the data byte rather than the lower
		// 8 bits of the address.
		if (ALE) // Simulate the external latch
			vram_a_byte <= vram_latch_value;
		if (vram_r_ppudata)
			vram_latch <= vram_din;
		vram_pins <= vram_din;
	end
end

wire [5:0] color2;
wire pal_writes_valid = is_pal_address && ~is_rendering;
// On a real system if master_mode is set the ext pins would also be used for palette address, but
// we dont have those here.
wire [4:0] pram_addr = is_rendering && in_visible_frame ? pixel : (pal_writes_valid ? vram[4:0] : 5'b00000);

wire in_rendering_frame = scanline < 240 || is_pre_render_line;

// Turning rendering off moves the palette read from the pixel to v[4:0] through a slow select.
// When /CS rises a master before the dot strobe, the select lands after the next dot's row has
// opened, and that row takes the pixel's entry. Bit 4 is latched after the select and keeps the pixel's.
wire pal_in_range = attribute_read ? (&{vram[13:12], vram_a[11:8]}) : (&vram[13:8]);
wire pal_off_wr = wr_end && wr_ain == 3'd1 && rendering_cs && ~(|wr_data[4:3] & ~clear) && sys_type == 2'b00;
reg  pal_off_late, pal_off_dot;
reg  [4:0] pal_pixel;
always @(posedge clk)
	if (reset) begin
		pal_off_late <= 0;
		pal_off_dot  <= 0;
	end else if (mclk_ce) begin
		if (dot_late)
			pal_off_late <= pal_off_wr;
		if (pal_off_wr)
			pal_pixel <= (is_rendering && in_visible_frame) ? pixel : 5'd0;
		if (ce)
			pal_off_dot <= pal_off_late;
	end
wire pal_corrupt = ce && in_rendering_frame && pal_in_range && pal_off_dot;

PaletteRam palette_ram(
	.clk          (clk),
	.reset        (reset),
	.ce           (ce),
	.addr         (pram_addr), // Read addr
	.din          (ppu_dbus[5:0]),  // Value to write
	.dout         (color2),    // Output color
	.write        (vram_w_ppudata && pal_writes_valid), // Condition for writing
	.corrupt      (pal_corrupt),
	.src          (pal_pixel),
	.dst          ({pal_pixel[4], vram[3:0]}),
	// savestates
	.SaveStateBus_Din  (SaveStateBus_Din ),
	.SaveStateBus_Adr  (SaveStateBus_Adr ),
	.SaveStateBus_wren (SaveStateBus_wren),
	.SaveStateBus_rst  (SaveStateBus_rst ),
	.SaveStateBus_Dout (SaveStateBus_wired_or[5])
);

reg [4:0] write_2007_delayed;

// RMW on $2007. The PPU sees /CS about a master late. A second write it sees before pclk1 of the
// first write's ALE dot pulls the first write's /WR into that dot, so the first write stores the
// address byte on AD. One it first sees from that pclk1 until the next is lost, and the first
// write stores the byte the second put on D.
wire w7_start = sel & ~sel_d & ~rw & (ppu_ain == 3'd7);
reg  w7_lost, w7_garble;
always @(posedge clk)
	if (ss_load) begin
		w7_lost   <= SS_PPU_ACC[24];
		w7_garble <= SS_PPU_ACC[25];
	end else if (mclk_ce) begin
		if (w7_start)
			w7_lost <= (write_2007_delayed[0] && div >= 3'd2) || (write_2007_delayed[1] && div == 3'd1);
		else if (wr_dot && ce)
			w7_lost <= 1'b0;
		if (write_2007_delayed[0] && div == 3'd2)
			w7_garble <= sel_d & sel & ~rw & (ppu_ain == 3'd7);
	end
reg [4:0] read_2007_delayed;

wire write_2001 = wr_strobe && ppu_ain == 3'd1;
wire pal_mask = ~|scanline || cycle < 3 || cycle > 254;
wire auto_mask = (mask == 2'b11) && ~object_clip && ~playfield_clip;
wire mask_left = ~out_of_clip && ((|mask && ~&mask) || auto_mask);
wire mask_right = cycle > 248 && mask == 2'b10;

// PAL/Dendy masks scanline 0 and 2 pixels on each side with black.
wire mask_pal = pal_or_dendy && pal_mask;
wire grayscale_bit = (write_2001 && ~pal_system) ? din[0] : grayscale;
wire [5:0] edge_mask_color;

vs_edge_mask_color edge_mask_color_lut
(
	.enable(sys_type == 2'b11),
	.ppu_type(vs_ppu_type),
	.color_out(edge_mask_color)
);

debug_dots debug_d(
	.enable     (debug_dots),
	.color      (dac_color),
	.custom1    (0),
	.custom2    (spr0_hit),
	.w2000      (write && ppu_ain == 0),
	.w2001      (write && ppu_ain == 1),
	.r2002      (read && ppu_ain == 2),
	.w2003      (write && ppu_ain == 3),
	.r2004      (read && ppu_ain == 4),
	.w2004      (write && ppu_ain == 4),
	.w2005      (write && ppu_ain == 5),
	.w2006      (write && ppu_ain == 6),
	.r2007      (read && ppu_ain == 7),
	.w2007      (write && ppu_ain == 7),
	.new_color  (color)
);


// The vblank flag is set during pclk0 of dot 241:1. A $2002 read holds it clear while /CS is low
// and until its rise has reached the flag through the board decode, 45-50 ns: one master past /CS
// rise on NTSC, two on PAL, none on Dendy. So only a set pulse that outlasts that survives. The
// read buffer follows the flag until the read starts and holds until it ends, and a pulse starting
// with the read is caught.
reg  vbl_dot1, vbl_rd_buf;
wire rd2002 = sel & rw & (ppu_ain == 3'd2);
wire clr2002 = rd2002 | (((rd_end & ~dendy_system) | (pal_system & rd_after[0])) & (wr_ain == 3'd2));
wire rd2002_late = rd_late & (wr_ain == 3'd2);
wire vbl_set = vbl_dot1 & (div <= 3'd2);
always @(posedge clk) begin
	if (ss_load) begin
		vbl_dot1   <= SS_PPU_ACC[29];
		vbl_rd_buf <= SS_PPU_ACC[30];
	end else begin
		if (ce)
			vbl_dot1 <= entering_vblank;
		if (mclk_ce && (~rd2002 | ~sel_d) && ~rd2002_late)
			vbl_rd_buf <= nmi_occured | vbl_set;
	end
end

vs_ppu_register_decode vs_register_decode
(
	.enable(sys_type == 2'b11),
	.ppu_type(vs_ppu_type),
	.cpu_ain(ain),
	.status_flags({vbl_rd_buf, s0_seen, ov_seen}),
	.status_open_bus(latched_dout[4:0]),
	.ppu_ain(ppu_ain),
	.status_data(ppu_status_data)
);

// After /CS rise the read value follows the register last read.
wire [2:0] rd_ain = sel ? ppu_ain : wr_ain;
wire [7:0] rd_dbus =
	(rd_ain == 2) ? ppu_status_data : // PPUSTATUS
	(rd_ain == 4) ? oam_rd : // OAMDATA
	(rd_ain == 7) ? (is_pal_address ? {latched_dout[7:6], (grayscale ? {color2[5:4], 4'b0000} : color2)} : vram_latch) : // PPUDATA
	latched_dout;

wire [7:0] ppu_dbus =
	write ? din :
	read ? rd_dbus :
	latched_dout;

wire [2:0] emph_now = {(write_2001 && ~pal_system) ? din[7] : emph_reg[2], emph_reg[1], emph_reg[0]};

assign SS_PPU_BACK[    1] = obj_patt;
assign SS_PPU_BACK[    2] = bg_patt;
assign SS_PPU_BACK[    3] = obj_size;
assign SS_PPU_BACK[    4] = vbl_enable;
assign SS_PPU_BACK[    5] = grayscale;
assign SS_PPU_BACK[    6] = playfield_clip;
assign SS_PPU_BACK[    7] = object_clip;
assign SS_PPU_BACK[    8] = enable_playfield;
assign SS_PPU_BACK[    9] = enable_objects;
assign SS_PPU_BACK[12:10] = emph_reg;
assign SS_PPU_BACK[   13] = nmi_occured;
assign SS_PPU_BACK[36:34] = re_sr;

always @(posedge clk) begin
	if (reset) begin
		obj_patt         <= SS_PPU[    1]; // 0; // 2000 resets to 0
		bg_patt          <= SS_PPU[    2]; // 0; // 2000 resets to 0
		obj_size         <= SS_PPU[    3]; // 0; // 2000 resets to 0
		vbl_enable       <= SS_PPU[    4]; // 0;
		grayscale        <= SS_PPU[    5]; // 0; // 2001 resets to 0
		playfield_clip   <= SS_PPU[    6]; // 0; // 2001 resets to 0
		object_clip      <= SS_PPU[    7]; // 0; // 2001 resets to 0
		enable_playfield <= SS_PPU[    8]; // 0; // 2001 resets to 0
		enable_objects   <= SS_PPU[    9]; // 0; // 2001 resets to 0
		render_playfield <= SS_PPU[    8];
		render_objects   <= SS_PPU[    9];
		rendering_cs     <= SS_PPU[    8] | SS_PPU[    9];
		emph_reg         <= SS_PPU[12:10]; // 0; // 2001 resets to 0
		if (ss_load)                         // /RES leaves the vblank flag alone
			nmi_occured  <= SS_PPU[   13];
		re_sr            <= SS_PPU[36:34]; // 0; // rendering disabled on reset
	end else begin
		if (ce) begin
			re_sr <= {re_sr[1:0], rendering_regs};
			if (clear_signal)
				nmi_occured <= 0;
		end
		if (mclk_ce) begin
			// https://wiki.nesdev.com/w/index.php/NMI
			if (clr2002)
				nmi_occured <= 0;
			else if (vbl_set)
				nmi_occured <= 1;
			// NMI enable follows D while the write strobe is open, and on the 2C02 greyscale and blue
			// emphasis do too. The 2C07 takes them when /CS rises. On NTSC /CS reaches the NMI enable
			// latch a master late. The 2C07 and UA6538 hold the enable's output while the strobe is
			// open, so it changes with the other control bits.
			if (wr_strobe && sel_d && ppu_ain == 3'd0 && ~pal_or_dendy)
				vbl_enable <= din[7] & ~clear;
			if (wr_strobe && ppu_ain == 3'd1 && ~pal_system) begin
				grayscale   <= din[0] & ~clear;
				emph_reg[2] <= din[7] & ~clear;
			end
			// The other control bits take the written byte with the display enables.
			if (wr_after[DISP_DLY - 1] && wr_ain == 3'd0) begin
				if (pal_or_dendy)
					vbl_enable <= wr_data[7] & ~clear;
				obj_patt <= wr_data[3] & ~clear;
				bg_patt  <= wr_data[4] & ~clear;
				obj_size <= wr_data[5] & ~clear;
			end
			if (wr_end && wr_ain == 3'd1) begin
				if (pal_system) begin
					grayscale   <= wr_data[0] & ~clear;
					emph_reg[2] <= wr_data[7] & ~clear;
				end
				emph_reg[1:0] <= (pal_or_dendy ? {wr_data[5], wr_data[6]} : wr_data[6:5]) & {2{~clear}};
				rendering_cs  <= rendering_now;
			end
			if (wr_after[DISP_DLY - 1] && wr_ain == 3'd1) begin
				playfield_clip   <= wr_data[1] & ~clear;
				object_clip      <= wr_data[2] & ~clear;
				enable_playfield <= wr_data[3] & ~clear;
				enable_objects   <= wr_data[4] & ~clear;
			end
			if (wr_after[REND_DLY - 1] && wr_ain == 3'd1) begin
				render_playfield <= wr_data[3] & ~clear;
				render_objects   <= wr_data[4] & ~clear;
			end
		end
	end
end

// If we're triggering a VBLANK NMI
wire flag_on = nmi_occured | (vbl_set & ~clr2002);

// A set flag reaches INT 2 masters late on the 2C02 and 2C07 (about 75 ns before the CPU's phi2
// fall) and 3 on Dendy: the flag latch, _int and the pad driver's gate all rise through loads. The NMI enable is not delayed here, because D
// already reaches it late. Clearing either one releases INT at once. Reset (and a savestate load)
// takes the restored level at once.
reg  [2:0] flag_rise;
always @(posedge clk)
	if (reset)
		flag_rise <= {3{flag_on}};
	else if (mclk_ce)
		flag_rise <= {flag_rise[1:0], flag_on};
wire flag_late = (&flag_rise[1:0]) & (flag_rise[2] | ~dendy_system);
assign nmi = flag_on & flag_late & vbl_enable;

// Last data on bus is persistent
reg [7:0] latched_dout;

reg [23:0] decay_high;
reg [23:0] decay_low;

reg refresh_high, refresh_low;

assign SS_PPU_BACK[   23] = refresh_high;
assign SS_PPU_BACK[   24] = refresh_low;
assign SS_PPU_BACK[32:25] = latched_dout;
assign SS_PPU_BACK[   33] = clear;
assign SS_PPU_BACK[41:37] = read_2007_delayed;
assign SS_PPU_BACK[46:42] = write_2007_delayed;
assign SS_PPU_BACK[63:58] = 'd0; // free to be used

assign SS_PPU_DECAY_BACK[23: 0] = decay_low;
assign SS_PPU_DECAY_BACK[47:24] = decay_high;
assign SS_PPU_DECAY_BACK[63:48] = 'd0; // free to be use

always @(posedge clk) begin
	if (ce && clear_signal)
		clear <= 0;
	if (refresh_high) begin
		decay_high <= 3221590; // aprox 600ms decay rate
		refresh_high <= 0;
	end

	if (refresh_low) begin
		decay_low <= 3221590;
		refresh_low <= 0;
	end

	if (ce) begin
		// 2007 reads/writes are very special. They wait for the read to end, then
		// enter a shift register that is high for 2 cycles 2 full cycle after the end
		// to 3 full cycles after the end.
		read_2007_delayed <= {read_2007_delayed[3:0], (rd_at_ce && (wr_ain == 3'd7))};
		write_2007_delayed <= {write_2007_delayed[3:0], (wr_dot && (wr_ain == 3'd7) && ~w7_lost)};


		latched_dout <= ppu_dbus;

		if (decay_high > 0)
			decay_high <= decay_high - 1'b1;
		else
			latched_dout[7:5] <= 3'b000;

		if (decay_low > 0)
			decay_low <= decay_low - 1'b1;
		else
			latched_dout[4:0] <= 5'b00000;
	end

	// The I/O latch follows D while a write holds /CS low.
	if (mclk_ce && sel && ~rw)
		latched_dout <= din;
	if (mclk_ce && rd_open)
		latched_dout <= rd_dbus;

	if (read) begin
		case (ppu_ain)
			2: begin
				refresh_high <= 1'b1;
			end

			4: begin
				//latched_dout <= oam_bus;
				refresh_high <= 1'b1;
				refresh_low <= 1'b1;
			end

			7: begin
				if (is_pal_address) begin
					refresh_low <= 1'b1;
				end else begin
					refresh_high <= 1'b1;
					refresh_low <= 1'b1;
				end
			end
			default: ;
		endcase

	end else if (write) begin
		refresh_high <= 1'b1;
		refresh_low <= 1'b1;
	end

	if (reset) begin
		latched_dout <= 8'd0;
		clear <= rst_behavior;
	end

	if (SaveStateBus_load) begin
		refresh_high <= SS_PPU[   23];
		refresh_low  <= SS_PPU[   24];
		latched_dout <= SS_PPU[32:25];
		clear        <= SS_PPU[   33];
		read_2007_delayed  <= SS_PPU[41:37];
		write_2007_delayed <= SS_PPU[46:42];
		decay_low    <= SS_PPU_DECAY[23: 0];
		decay_high   <= SS_PPU_DECAY[47:24];
	end
end

// The D pads pull down within a master but pull up slowly (about 55 and 85 ns). D0-D4 also carry
// the controller port buffers, so a bit that rose there in the master before M2 fell misses the
// CPU. The drive ends before the byte after the first post-rise master reaches the pins, so the
// bus keeps that byte; the I/O latch still follows to the end.
wire [7:0] d_val = rd_open ? rd_dbus : latched_dout;
reg  [7:0] d_last, d_last2;
always @(posedge clk)
	if (mclk_ce) begin
		d_last  <= d_val;
		d_last2 <= d_last;
	end
assign dout = dendy_system ? d_val : (pal_system & rd_after[1]) ? d_last2 :
              rd_after[0] ? d_last : (d_val & {3'b111, d_last[4:0]});

////////// COMPOSITE VIDEO GENERATION //////////
// Most of this is in functions because the real system does it on both posedge and negedge of the
// master clock. We don't really want to use negedges, so we just calculate the current and next
// values on the posedge at the same time and output both, so the video clock can consume them at
// its faster rate.

reg [1:0] video_ce_sr;
always @(posedge clk) video_ce_sr <= {video_ce_sr[0], ce};
wire video_pclk0 = video_ce_sr[0] | video_ce_sr[1];
wire video_pclk1 = ~video_pclk0;

// One dot delay
reg [5:0] video_palette;
reg [1:0] video_mask;   // the chip's PAL border, the OSD edge masks
always @(posedge clk) if (ce) begin
	video_palette <= color2;
	video_mask    <= {mask_pal, mask_right | mask_left};
end

wire [5:0] video_phase, video_phase_n_a, video_phase_n_b;
wire [11:0] video_dac_select_a, video_dac_select_b;
wire video_tint;
wire [5:0] video_pixel_index;
wire [1:0] video_pixel_mask;
wire video_pixel_grey;

ppu_video_phase video_carrier(
	.clk              (clk),
	.reset            (reset),
	.phase            (video_phase),
	.phase_n_a        (video_phase_n_a),
	.phase_n_b        (video_phase_n_b)
);

ppu_video_color video_color(
	.clk              (clk),
	.pclk0            (video_pclk0),
	.pclk1            (video_pclk1),
	.palette          (video_palette),
	.monochrome       (grayscale_bit),
	.palette_read_n   (~(vram_r_ppudata && is_pal_address)),
	.sync             (video_sync),
	.burst            (video_burst),
	.picture_n        (video_picture_n),
	.emphasis_n       (~emph_now),
	.phase            (video_phase),
	.phase_n_a        (video_phase_n_a),
	.phase_n_b        (video_phase_n_b),
	.dac_select_a     (video_dac_select_a),
	.dac_select_b     (video_dac_select_b),
	.tint             (video_tint),
	.mask             (video_mask),
	.pixel_index      (video_pixel_index),
	.pixel_mask       (video_pixel_mask),
	.pixel_grey       (video_pixel_grey)
);

// The colour and emphasis outputs, one value per pixel, taken in the last master the pixel spends at
// the DAC, so the emphasis is any that reached the DAC while the pixel was there. The 2C07 blanks
// its border after greyscale; the OSD masks stand in for a pixel and are greyed like one.
reg  [5:0] dac_color;
reg  [2:0] dac_emphasis;
wire [5:0] osd_mask_color = video_pixel_grey ? {edge_mask_color[5:4], 4'd0} : edge_mask_color;
always @(posedge clk)
	if (video_ce_sr[1]) begin
		dac_color    <= video_pixel_mask[1] ? edge_mask_color : video_pixel_mask[0] ? osd_mask_color : video_pixel_index;
		dac_emphasis <= emph_now;
	end
assign emphasis = dac_emphasis;

ppu_video_dac video_dac(
	.clk              (clk),
	.reset            (reset),
	.dac_select_a     (video_dac_select_a),
	.dac_select_b     (video_dac_select_b),
	.tint             (video_tint),
	.voltage_a        (composite_a),
	.voltage_b        (composite_b)
);

endmodule  // PPU

module ppu_video_phase (
	input wire clk,
	input wire reset,
	output wire [5:0] phase,
	output wire [5:0] phase_n_a,
	output wire [5:0] phase_n_b
);

reg [5:0] ring;          // first set, loads on the master high edge
reg [5:0] second_prev;   // what the second set showed last cycle

wire [5:0] carrier = ~(ring | {6{reset}});

wire [5:0] second = {~(carrier[5] | (carrier[4] & ~carrier[3])), ~carrier[4:0]};

always @(posedge clk) begin
	second_prev <= second;
	ring <= {carrier[3], second[5], second[4:1]};
end

assign phase = carrier;
assign phase_n_a = second_prev;
assign phase_n_b = second;

endmodule

module ppu_video_color (
	input wire clk,
	input wire pclk0,
	input wire pclk1,
	input wire [5:0] palette,
	input wire monochrome,
	input wire palette_read_n,
	input wire sync,
	input wire burst,
	input wire picture_n,
	input wire [2:0] emphasis_n,
	input wire [5:0] phase,
	input wire [5:0] phase_n_a,
	input wire [5:0] phase_n_b,
	output wire [11:0] dac_select_a,
	output wire [11:0] dac_select_b,
	output wire tint,
	input wire [1:0] mask,          // the RGB edge masks cover this pixel
	output wire [5:0] pixel_index,  // the pixel at the DAC: luma and hue, greyscale applied
	output wire [1:0] pixel_mask,
	output wire pixel_grey          // its hue was cleared (greyscale or outside the picture)
);

wire hue_pass = ~(monochrome | (palette_read_n & picture_n));
wire [3:0] hue_in = palette[3:0] & {4{hue_pass}};
wire [1:0] luma_in = palette[5:4];

reg [3:0] hue_p1_q, hue_p2_q, hue_p3_q;
reg [1:0] luma_p1_q, luma_p2_q, luma_p3_q;
reg [1:0] mask_p1_q, mask_p2_q, mask_p3_q;
reg grey_p1_q, grey_p2_q, grey_p3_q;
reg burst_q, sync_q, pixel_q;

wire [3:0] hue_p1  = pclk1 ? hue_in  : hue_p1_q;
wire [1:0] luma_p1 = pclk1 ? luma_in : luma_p1_q;
wire [3:0] hue_p2  = pclk0 ? hue_p1  : hue_p2_q;
wire [1:0] luma_p2 = pclk0 ? luma_p1 : luma_p2_q;
wire [3:0] hue_p3  = pclk1 ? hue_p2  : hue_p3_q;
wire [1:0] luma_p3 = pclk1 ? luma_p2 : luma_p3_q;
wire [1:0] mask_p1 = pclk1 ? mask    : mask_p1_q;
wire [1:0] mask_p2 = pclk0 ? mask_p1 : mask_p2_q;
wire [1:0] mask_p3 = pclk1 ? mask_p2 : mask_p3_q;
wire grey_p1 = pclk1 ? ~hue_pass : grey_p1_q;
wire grey_p2 = pclk0 ? grey_p1   : grey_p2_q;
wire grey_p3 = pclk1 ? grey_p2   : grey_p3_q;
assign pixel_index = {luma_p3, hue_p3};
assign pixel_mask  = mask_p3;
assign pixel_grey  = grey_p3;
wire burst_l = pclk1 ? burst : burst_q;
wire sync_l  = pclk1 ? sync  : sync_q;

wire [3:0] hue = {hue_p3[3] | burst_l, hue_p3[2:0]};

// Hues 14 and 15 are forced black; anything else in the picture is a pixel,
// and a dot that is neither pixel, sync nor burst sits at blanking.
wire forced_black = hue[3] & hue[2] & hue[1];
wire pixel_in = ~(forced_black | picture_n);
wire pixel = pclk1 ? pixel_in : pixel_q;
wire blank = ~(sync_l | burst_l | pixel);

wire [3:0] luma_on;
assign luma_on[0] = pixel & (luma_p3 == 2'd0);
assign luma_on[1] = pixel & (luma_p3 == 2'd1);
assign luma_on[2] = pixel & (luma_p3 == 2'd2);
assign luma_on[3] = pixel & (luma_p3 == 2'd3);

// Emphasis dims the picture while the matching carrier is low.
assign tint = pixel & ((~emphasis_n[2] & ~phase[3]) |
					   (~emphasis_n[1] & ~phase[1]) |
					   (~emphasis_n[0] & ~phase[5]));

function automatic carrier_low(input [3:0] h, input [5:0] ph, input [5:0] ph_n);
	case (h)
		4'd0:    carrier_low = 1'b0;
		4'd1:    carrier_low = ph_n[3];
		4'd2:    carrier_low = ph[0];
		4'd3:    carrier_low = ph_n[4];
		4'd4:    carrier_low = ph[1];
		4'd5:    carrier_low = ph_n[5];
		4'd6:    carrier_low = ph[2];
		4'd7:    carrier_low = ph_n[0];
		4'd8:    carrier_low = ph[3];
		4'd9:    carrier_low = ph_n[1];
		4'd10:   carrier_low = ph[4];
		4'd11:   carrier_low = ph_n[2];
		4'd12:   carrier_low = ph[5];
		default: carrier_low = 1'b1;
	endcase
endfunction

function automatic [11:0] switches(input low, input [3:0] lum, input bst, input blk, input syn);
	switches = {lum[3] & ~low, lum[3] & low,
				lum[2] & ~low, lum[2] & low,
				lum[1] & ~low, lum[1] & low,
				lum[0] & ~low, lum[0] & low,
				bst & ~low,    bst & low,
				blk, syn};
endfunction

wire low_a = carrier_low(hue, phase, phase_n_a);
wire low_b = carrier_low(hue, phase, phase_n_b);

assign dac_select_a = switches(low_a, luma_on, burst_l, blank, sync_l);
assign dac_select_b = switches(low_b, luma_on, burst_l, blank, sync_l);

always @(posedge clk) begin
	if (pclk1) begin
		hue_p1_q  <= hue_in;
		luma_p1_q <= luma_in;
		hue_p3_q  <= hue_p2;
		luma_p3_q <= luma_p2;
		mask_p1_q <= mask;
		mask_p3_q <= mask_p2;
		grey_p1_q <= ~hue_pass;
		grey_p3_q <= grey_p2;
		burst_q   <= burst;
		sync_q    <= sync;
		pixel_q   <= pixel_in;
	end
	if (pclk0) begin
		hue_p2_q  <= hue_p1;
		luma_p2_q <= luma_p1;
		mask_p2_q <= mask_p1;
		grey_p2_q <= grey_p1;
	end
end

endmodule

module ppu_video_dac (
	input wire clk,
	input wire reset,
	input wire [11:0] dac_select_a,
	input wire [11:0] dac_select_b,
	input wire tint,
	output reg signed [23:0] voltage_a,
	output reg signed [23:0] voltage_b
);

function automatic [35:0] tap(input [11:0] sel, input tinted);
	case (sel)
		12'h001: tap = {24'sd0,                                 12'd2787}; // sync low
		12'h002: tap = {24'sd1101005,                           12'd1830}; // blank
		12'h004: tap = {24'sd629146,                            12'd2128}; // burst low
		12'h008: tap = {24'sd1763705,                           12'd1560}; // burst high
		12'h010: tap = {tinted ? 24'sd557842  : 24'sd767558,    12'd2028}; // luma 0 low
		12'h020: tap = {tinted ? 24'sd1730150 : 24'sd2287993,   12'd1419}; // luma 0 high
		12'h040: tap = {tinted ? 24'sd819986  : 24'sd1101005,   12'd1830}; // luma 1 low
		12'h080: tap = {tinted ? 24'sd2376073 : 24'sd3145728,   12'd1271}; // luma 1 high
		12'h100: tap = {tinted ? 24'sd1537212 : 24'sd2025849,   12'd1484}; // luma 2 low
		12'h200: tap = {tinted ? 24'sd3074425 : 24'sd4070572,   12'd1185}; // luma 2 high
		12'h400: tap = {tinted ? 24'sd2445279 : 24'sd3267363,   12'd1256}; // luma 3 low
		12'h800: tap = {tinted ? 24'sd3074425 : 24'sd4070572,   12'd1185}; // luma 3 high
		default: tap = 36'd0;
	endcase
endfunction

function automatic onehot(input [11:0] sel);
	onehot = (sel != 12'd0) && ((sel & (sel - 12'd1)) == 12'd0);
endfunction

function automatic signed [23:0] settle(input signed [23:0] v, input signed [23:0] target, input [11:0] gain);
	reg signed [24:0] diff;
	/* verilator lint_off UNUSEDSIGNAL */
	reg signed [37:0] step;
	reg signed [25:0] sum;
	/* verilator lint_on UNUSEDSIGNAL */
	begin
		diff = {target[23], target} - {v[23], v};
		step = diff * $signed({1'b0, gain});
		sum = {{2{v[23]}}, v} + {step[36], step[36:12]};
		settle = sum[23:0];
	end
endfunction

reg signed [23:0] target_a, target_b;
reg [11:0] gain_a, gain_b;

always @(posedge clk) begin
	if (reset) begin
		{target_a, gain_a} <= 36'd0;
		{target_b, gain_b} <= 36'd0;
	end else begin
		if (onehot(dac_select_a)) {target_a, gain_a} <= tap(dac_select_a, tint);
		if (onehot(dac_select_b)) {target_b, gain_b} <= tap(dac_select_b, tint);
	end
end

wire signed [23:0] half_a = settle(voltage_b, target_a, gain_a);
wire signed [23:0] half_b = settle(half_a, target_b, gain_b);

always @(posedge clk) begin
	if (reset) begin
		voltage_a <= 24'sd0;
		voltage_b <= 24'sd0;
	end else begin
		voltage_a <= half_a;
		voltage_b <= half_b;
	end
end

endmodule
