`timescale 1ns/1ps
// =============================================================================
// tb_rewind_crt_sync.sv — Self-Checking CRT Sync-Continuity & Relock Testbench
// =============================================================================
// Verifies the Option 1 zero-jitter rewind shadow capture clockgen architecture
// (rtl/rewind_shadow.sv + rtl/nes.v clockgen/catch-up + ClockGen + video.sv):
//
//   Test 1: NTSC (sys_type=2'b00, dejitter on & off) — 0-jitter ce_pix/HSync/
//           VSync/HBlank/VBlank vs golden rewind-OFF reference across odd/even
//           frames, exact 288-clock freeze + 864-clock /3-PPU /9-CPU catch-up,
//           100% completion inside scanline 240, exact divider & odd_or_even
//           relock, and bus/SDRAM margin verification during catch-up.
//   Test 2: PAL (sys_type=2'b01) — both scanline 240 primary window AND
//           scanline 258 fallback window (crossing 258->259 HSync), exact
//           18 PAL super-cycles (90 CPU cycles / 288 PPU dots) relock.
//   Test 3: Dendy (2'b10) and Vs. (2'b11) — 0-jitter sync & exact relock.
//   Test 4: Edge cases — pausecore contention during snap_hold & catch-up,
//           skip_pause_ce guard right after corepause exit, reset_nes mid-
//           catch-up & mid-snap_hold (divider realignment + follow-up capture),
//           sys_type change mid-catch-up, rewind_on drop on exact entry clock,
//           and NTSC dejitter_timing=1 (real odd-frame dot skip).
// =============================================================================

// Exact mirror of rtl/ppu.sv ClockGen (USE_SAVESTATE=0) for iverilog -g2012
module tb_clockgen (
	input            clk,
	input            ce,
	input            reset,
	input      [1:0] sys_type,
	input            is_rendering,
	output reg [8:0] scanline,
	output reg [8:0] cycle,
	output reg       is_in_vblank,
	output           end_of_line,
	output           short_frame,
	output           evenframe,
	output reg       hsync,
	output reg       vsync,
	output reg       hblank,
	output reg       vblank
);
	reg       is_even_frame;
	reg       is_pre_render;
	reg       skip_next;
	wire [8:0] vblank_start_sl = (sys_type == 2'b10) ? 9'd291 : 9'd241;
	wire [8:0] vblank_end_sl   = (sys_type == 2'b00 || sys_type == 2'b11) ? 9'd260 : 9'd310;
	wire [8:0] vsync_start_sl  = (sys_type == 2'b00 || sys_type == 2'b11) ? 9'd244 : 9'd269;
	wire       skip_en         = (sys_type == 2'b00);

	assign evenframe = is_even_frame;

	wire at_last_cycle_group = (cycle[8:3] == 6'd42);
	wire skip_pixel          = skip_next && skip_en;
	assign end_of_line       = at_last_cycle_group && (cycle[3:0] == (skip_pixel ? 4'd3 : 4'd4));
	assign short_frame       = end_of_line & skip_pixel;

	wire entering_vblank     = (cycle == 9'd0) && (scanline == vblank_start_sl);
	wire exiting_vblank      = (cycle == 9'd0) && is_pre_render;
	wire new_is_in_vblank    = entering_vblank ? 1'b1 : exiting_vblank ? 1'b0 : is_in_vblank;

	wire hsync_period        = (cycle >= 9'd278 && cycle <= 9'd302);
	wire hblank_period       = (cycle >= 9'd269 && cycle <= 9'd326);

	always @(posedge clk) begin
		if (reset) begin
			cycle         <= 9'd0;
			scanline      <= 9'd0;
			is_in_vblank  <= 1'b0;
			is_pre_render <= 1'b0;
			is_even_frame <= 1'b0;
			skip_next     <= 1'b0;
			vblank        <= 1'b0;
			hblank        <= 1'b0;
			vsync         <= 1'b0;
			hsync         <= 1'b0;
		end else if (ce) begin
			if (cycle == 9'd338)
				skip_next <= is_pre_render && ~is_even_frame && is_rendering && skip_en;
			cycle        <= end_of_line ? 9'd0 : (cycle + 9'd1);
			is_in_vblank <= new_is_in_vblank;

			hsync  <= hsync_period;
			hblank <= hblank_period;

			if (scanline == vsync_start_sl && hsync_period)
				vsync <= 1'b1;
			if (scanline == (vsync_start_sl + 9'd3) && hsync_period)
				vsync <= 1'b0;

			if (scanline == 9'd241 && hblank_period)
				vblank <= 1'b1;
			if (is_pre_render && hblank_period)
				vblank <= 1'b0;

			if (end_of_line) begin
				scanline      <= (scanline == vblank_end_sl) ? 9'b111111111 : (scanline + 9'd1);
				is_pre_render <= (scanline == vblank_end_sl);
				if (scanline == 9'd255)
					is_even_frame <= ~is_even_frame;
			end
		end
	end
endmodule

// Exact mirror of rtl/video.sv sync/blanking & pix_ce pipeline
module tb_video_sync (
	input        clk,
	input        reset,
	input  [1:0] cnt,
	input  [8:0] count_h,
	input  [8:0] count_v,
	input  [1:0] hide_overscan,
	input  [1:0] sys_type,
	input        nes_hblank,
	input        nes_hsync,
	input        nes_vsync,
	input        nes_vblank,
	output       ce_pix,
	output       HSync,
	output       VSync,
	output       HBlank,
	output       VBlank
);
	reg        pix_ce;
	reg        hsync_reg, vsync_reg, hblank_reg, vblank_reg;
	reg  [1:0] hsync_shift, vsync_shift, hblank_shift, vblank_shift;

	assign ce_pix = pix_ce;
	assign HSync  = hsync_shift[1];
	assign VSync  = vsync_shift[1];
	assign HBlank = hblank_shift[1];
	assign VBlank = vblank_shift[1];

	wire hsync_out  = hsync_reg  | nes_hsync;
	wire vsync_out  = vsync_reg  | nes_vsync;
	wire hblank_out = hblank_reg | nes_hblank;
	wire vblank_out = vblank_reg | nes_vblank;

	wire [8:0] hc = count_h;
	wire [8:0] vc = count_v;
	wire hsync_period = (hc >= 9'd278 && hc <= 9'd302);

	wire [8:0] vblank_start_sl = 9'd241;
	wire [8:0] vsync_start_sl  = (sys_type == 2'b00 || sys_type == 2'b11) ? 9'd244 : 9'd269;
	wire       hblank_period   = (hide_overscan == 2'b00 || hide_overscan == 2'b01) ? (hc >= 9'd257 || hc <= 9'd0) :
	                             (hide_overscan == 2'b10)                           ? (hc >= 9'd270 && hc <= 9'd327) :
	                                                                                  (hc >= 9'd270 && hc <= 9'd326);
	wire [8:0] vblank_start    = (hide_overscan == 2'b00) ? (vblank_start_sl - 9'd10) :
	                             (hide_overscan == 2'b11) ? vblank_start_sl :
	                                                        (vblank_start_sl - 9'd2);
	wire [8:0] vblank_end      = (hide_overscan == 2'b00) ? 9'd7 : 9'd511;

	always @(posedge clk) begin
		if (reset) begin
			pix_ce       <= 1'b0;
			hsync_reg    <= 1'b0;
			vsync_reg    <= 1'b0;
			hblank_reg   <= 1'b0;
			vblank_reg   <= 1'b0;
			hsync_shift  <= 2'b00;
			vsync_shift  <= 2'b00;
			hblank_shift <= 2'b00;
			vblank_shift <= 2'b00;
		end else begin
			pix_ce <= ~cnt[1] & ~cnt[0];
			if (pix_ce) begin
				hsync_shift  <= {hsync_shift[0],  hsync_out};
				vsync_shift  <= {vsync_shift[0],  vsync_out};
				hblank_shift <= {hblank_shift[0], hblank_out};
				vblank_shift <= {vblank_shift[0], vblank_out};

				hsync_reg  <= hsync_period;
				hblank_reg <= hblank_period;

				if (vc == vsync_start_sl && hsync_period)
					vsync_reg <= 1'b1;
				if (vc == (vsync_start_sl + 9'd3) && hsync_period)
					vsync_reg <= 1'b0;

				if (vc == vblank_start && hsync_period)
					vblank_reg <= 1'b1;
				if (vc == vblank_end && hsync_period)
					vblank_reg <= 1'b0;
			end
		end
	end
endmodule

module tb_rewind_crt_sync;

	reg clk = 1'b0;
	always #23 clk = ~clk;

	// Shared stimulus
	reg       reset_nes       = 1'b1;
	reg       tb_init_div     = 1'b1;
	reg [1:0] sys_type        = 2'b00;
	reg       dejitter_timing = 1'b0;
	reg       render_ena      = 1'b1;
	reg [1:0] hide_overscan   = 2'b00;
	reg       pausecore       = 1'b0;
	reg       pause_cpu       = 1'b0;
	reg       cpu_Instrnew    = 1'b1;

	// Shadow capture stimulus
	reg       save_req        = 1'b0;
	reg       rewind_on       = 1'b1;
	wire      shadow_busy;
	wire      shadow_snap_req;
	wire      shadow_snap_hold;
	wire      shadow_snap_can_enter;

	reg       ddram_done      = 1'b0;
	wire      ddram_ena;
	always @(posedge clk) ddram_done <= ddram_ena;

	reg [1:0] last_sys_type   = 2'b00;

	// Instantiate the REAL rtl/rewind_shadow.sv
	rewind_shadow u_shadow (
		.clk            (clk),
		.reset          (reset_nes || (last_sys_type != sys_type)),
		.save_req       (save_req),
		.rewind_on      (rewind_on),
		.savestate_addr (26'd0),
		.rewind_has_chr (1'b0),
		.rewind_chr_32k (1'b0),
		.busy           (shadow_busy),
		.snap_can_enter (shadow_snap_can_enter),
		.snap_req       (shadow_snap_req),
		.snap_hold      (shadow_snap_hold),
		.bus_adr        (),
		.bus_active     (),
		.bus_dout       (64'd0),
		.oam_addr       (),
		.oam_rden       (),
		.oam_rdata      (8'd0),
		.ch0_addr       (25'd0),
		.ch0_wr         (1'b0),
		.ch0_din        (8'd0),
		.ch1_addr       (25'd0),
		.ch1_wr         (1'b0),
		.ch1_din        (8'd0),
		.ch2_addr       (25'd0),
		.ch2_wr         (1'b0),
		.ch2_din        (8'd0),
		.ddram_din      (),
		.ddram_adr      (),
		.ddram_ena      (ddram_ena),
		.ddram_be       (),
		.ddram_done     (ddram_done)
	);

	// =========================================================================
	// DUT: Exact mirror of rtl/nes.v clockgen + Option 1 catch-up & sync mux
	// =========================================================================
	localparam [2:0] div_ppu_norm = 3'd4;

	reg        shadow_catchup     = 1'b0;
	reg  [8:0] shadow_catchup_cnt = 9'd0;
	wire       shadow_snap_enter  = shadow_snap_req && shadow_snap_can_enter;
	wire       shadow_video_hold  = shadow_snap_hold || shadow_snap_enter || shadow_catchup;

	wire [4:0] div_cpu_n = shadow_catchup ? 5'd9 : 5'd12;
	wire [2:0] div_ppu_n = shadow_catchup ? 3'd3 : 3'd4;

	reg  [4:0] div_cpu        = 5'd1;
	reg  [2:0] div_ppu        = 3'd1;
	reg  [1:0] div_sys        = 2'd0;
	wire [1:0] div_sys_next   = div_sys + 2'd1;
	reg  [1:0] ppu_tick       = 2'd0;
	reg  [2:0] cpu_tick_count = 3'd0;
	reg        odd_or_even    = 1'b1;
	reg        freeze_clocks  = 1'b0;
	reg  [4:0] faux_pixel_cnt = 5'd0;

	reg        corepause_active = 1'b0;
	reg        skip_pause_ce    = 1'b0;
	reg  [2:0] div_ppu_pause    = 3'd0;

	wire cpu_ce    = (div_cpu == div_cpu_n);
	wire ppu_ce    = (div_ppu == div_ppu_n);
	wire cart_ce   = (div_cpu == div_cpu_n - 5'd2);
	wire cart_pre  = (div_cpu >= div_cpu_n - 5'd6) && (div_cpu <= div_cpu_n - 5'd2);
	wire ppu_rw    = (ppu_tick == 2'd1);
	wire phi2      = (div_cpu > 5'd4 && div_cpu < div_cpu_n);
	wire use_fake_h = freeze_clocks && (faux_pixel_cnt < 5'd6);
	wire skip_ppu_cycle = (cpu_tick_count == 3'd4) && (ppu_tick == 2'd0);

	wire ppu_ce_pause = corepause_active  ? (div_ppu_pause == div_ppu_norm) :
	                    shadow_video_hold ? (div_sys == 2'd3) :
	                                        ppu_ce;

	wire [8:0] ppu_cycle, scanline_ppu;
	wire       ppu_hsync, ppu_vsync, ppu_hblank, ppu_vblank;
	wire       skip_pixel, evenframe;

	wire [8:0] cycle_paused, scanline_paused;
	wire       hsync_paused, vsync_paused, hblank_paused, vblank_paused;
	wire       is_in_vblank_paused, skip_pixel_pause, evenframe_paused;

	assign shadow_snap_can_enter = rewind_on &&
	                               (div_cpu == 5'd1) && (div_ppu == 3'd1) && (div_sys == 2'd0) &&
	                               (cpu_tick_count == 3'd0) && ~freeze_clocks && ~corepause_active &&
	                               ~skip_pause_ce && ~shadow_catchup &&
	                               ~pausecore && ~pause_cpu && cpu_Instrnew &&
	                               (((scanline_ppu == 9'd240) && (ppu_cycle >= 9'd2) && (ppu_cycle <= 9'd52)) ||
	                                ((sys_type == 2'b01) && (scanline_ppu == 9'd258) && (ppu_cycle < 9'd250)));

	wire use_paused_video = corepause_active || shadow_video_hold;
	wire [8:0] dut_cycle    = use_fake_h ? 9'd340 : use_paused_video ? cycle_paused    : ppu_cycle;
	wire [8:0] dut_scanline =                       use_paused_video ? scanline_paused : scanline_ppu;
	wire       dut_hsync    =                       use_paused_video ? hsync_paused    : ppu_hsync;
	wire       dut_vsync    =                       use_paused_video ? vsync_paused    : ppu_vsync;
	wire       dut_hblank   =                       use_paused_video ? hblank_paused   : ppu_hblank;
	wire       dut_vblank   =                       use_paused_video ? vblank_paused   : ppu_vblank;

	always @(posedge clk) begin
		if (tb_init_div) begin
			div_cpu            <= 5'd1;
			div_ppu            <= 3'd1;
			div_sys            <= 2'd0;
			ppu_tick           <= 2'd0;
			cpu_tick_count     <= 3'd0;
			odd_or_even        <= 1'b1;
			freeze_clocks      <= 1'b0;
			faux_pixel_cnt     <= 5'd0;
			last_sys_type      <= sys_type;
			corepause_active   <= 1'b0;
			skip_pause_ce      <= 1'b0;
			div_ppu_pause      <= 3'd0;
			shadow_catchup     <= 1'b0;
			shadow_catchup_cnt <= 9'd0;
		end else begin
			if (~freeze_clocks | ~(div_ppu == (div_ppu_n - 3'd1))) begin
				if (~skip_ppu_cycle)
					div_cpu <= (cpu_ce || (ppu_ce && div_cpu > div_cpu_n)) ? 5'd1 : (div_cpu + 5'd1);
				div_ppu <= ppu_ce ? 3'd1 : (div_ppu + 3'd1);
				if (cpu_ce)
					ppu_tick <= 2'd0;
				else if (ppu_ce)
					ppu_tick <= ppu_tick + 2'd1;
			end

			if (cpu_ce && (sys_type == 2'b01))
				cpu_tick_count <= cpu_tick_count[2] ? 3'd0 : (cpu_tick_count + 3'd1);

			div_sys <= div_sys + 2'd1;

			if (faux_pixel_cnt == 5'd3)
				freeze_clocks <= 1'b0;
			if (|faux_pixel_cnt)
				faux_pixel_cnt <= faux_pixel_cnt - 5'd1;
			if ((((skip_pixel && ~corepause_active) || (skip_pixel_pause && corepause_active)) && (faux_pixel_cnt == 5'd0)) && !dejitter_timing) begin
				freeze_clocks  <= 1'b1;
				faux_pixel_cnt <= {div_ppu_norm - 3'd1, 1'b0} + 5'd1;
			end

			if (reset_nes)
				odd_or_even <= 1'b1;
			else if (cpu_ce)
				odd_or_even <= ~odd_or_even;

			if (ppu_ce_pause) skip_pause_ce <= 1'b0;

			if (reset_nes) begin
				corepause_active   <= 1'b0;
				skip_pause_ce      <= 1'b0;
				shadow_catchup     <= 1'b0;
				shadow_catchup_cnt <= 9'd0;
				if (shadow_catchup || shadow_snap_hold || shadow_snap_enter) begin
					div_cpu        <= {3'd0, div_sys_next} + 5'd1;
					div_ppu        <= {1'b0, div_sys_next} + 3'd1;
					ppu_tick       <= 2'd0;
					cpu_tick_count <= 3'd0;
				end
			end else begin
				if (corepause_active || (pausecore && div_cpu == 5'd1 && div_ppu == 3'd1 && div_sys == 2'd0 && cpu_tick_count == 3'd0 && ~freeze_clocks && is_in_vblank_paused && ~pause_cpu && cpu_Instrnew && ~shadow_snap_hold && ~shadow_catchup && ~shadow_snap_enter)) begin
					div_cpu          <= 5'd1;
					div_ppu          <= 3'd1;
					div_sys          <= 2'd0;
					cpu_tick_count   <= 3'd0;
					corepause_active <= 1'b1;
					div_ppu_pause    <= div_ppu + 3'd1;
				end else if (shadow_snap_hold || shadow_snap_enter) begin
					div_cpu            <= 5'd1;
					div_ppu            <= 3'd1;
					ppu_tick           <= 2'd0;
					cpu_tick_count     <= 3'd0;
					shadow_catchup     <= 1'b1;
					shadow_catchup_cnt <= 9'd0;
				end else if (shadow_catchup && ppu_ce) begin
					if (shadow_catchup_cnt == 9'd287) begin
						shadow_catchup     <= 1'b0;
						shadow_catchup_cnt <= 9'd0;
					end else begin
						shadow_catchup_cnt <= shadow_catchup_cnt + 9'd1;
					end
				end

				if (corepause_active) begin
					if (~freeze_clocks | ~(div_ppu_pause == (div_ppu_norm - 3'd1))) begin
						div_ppu_pause <= ppu_ce_pause ? 3'd1 : (div_ppu_pause + 3'd1);
						if (~pausecore && ppu_ce_pause && (cycle_paused == ppu_cycle) && (scanline_paused == scanline_ppu) && (evenframe == evenframe_paused)) begin
							corepause_active <= 1'b0;
							skip_pause_ce    <= 1'b1;
						end
					end
				end
			end

			last_sys_type <= sys_type;
			if (last_sys_type != sys_type) begin
				div_cpu            <= 5'd1;
				div_ppu            <= 3'd1;
				div_sys            <= 2'd0;
				cpu_tick_count     <= 3'd0;
				ppu_tick           <= 2'd0;
				shadow_catchup     <= 1'b0;
				shadow_catchup_cnt <= 9'd0;
			end
		end
	end

	tb_clockgen u_dut_ppu_cg (
		.clk          (clk),
		.ce           (ppu_ce),
		.reset        (reset_nes),
		.sys_type     (sys_type),
		.is_rendering (render_ena),
		.scanline     (scanline_ppu),
		.cycle        (ppu_cycle),
		.is_in_vblank (),
		.end_of_line  (),
		.short_frame  (skip_pixel),
		.evenframe    (evenframe),
		.hsync        (ppu_hsync),
		.vsync        (ppu_vsync),
		.hblank       (ppu_hblank),
		.vblank       (ppu_vblank)
	);

	tb_clockgen u_dut_pause_cg (
		.clk          (clk),
		.ce           (ppu_ce_pause && ~skip_pause_ce),
		.reset        (reset_nes),
		.sys_type     (sys_type),
		.is_rendering (render_ena),
		.scanline     (scanline_paused),
		.cycle        (cycle_paused),
		.is_in_vblank (is_in_vblank_paused),
		.end_of_line  (),
		.short_frame  (skip_pixel_pause),
		.evenframe    (evenframe_paused),
		.hsync        (hsync_paused),
		.vsync        (vsync_paused),
		.hblank       (hblank_paused),
		.vblank       (vblank_paused)
	);

	wire dut_ce_pix, dut_HSync, dut_VSync, dut_HBlank, dut_VBlank;
	tb_video_sync u_dut_vid (
		.clk           (clk),
		.reset         (reset_nes),
		.cnt           (div_sys),
		.count_h       (dut_cycle),
		.count_v       (dut_scanline),
		.hide_overscan (hide_overscan),
		.sys_type      (sys_type),
		.nes_hblank    (corepause_active ? 1'b0 : dut_hblank),
		.nes_hsync     (corepause_active ? 1'b0 : dut_hsync),
		.nes_vsync     (corepause_active ? 1'b0 : dut_vsync),
		.nes_vblank    (corepause_active ? 1'b0 : dut_vblank),
		.ce_pix        (dut_ce_pix),
		.HSync         (dut_HSync),
		.VSync         (dut_VSync),
		.HBlank        (dut_HBlank),
		.VBlank        (dut_VBlank)
	);

	// =========================================================================
	// GOLDEN REFERENCE: Rewind-OFF NES clockgen + ClockGen + video.sv
	// =========================================================================
	reg  [4:0] ref_div_cpu        = 5'd1;
	reg  [2:0] ref_div_ppu        = 3'd1;
	reg  [1:0] ref_div_sys        = 2'd0;
	reg  [1:0] ref_ppu_tick       = 2'd0;
	reg  [2:0] ref_cpu_tick_count = 3'd0;
	reg        ref_odd_or_even    = 1'b1;
	reg        ref_freeze_clocks  = 1'b0;
	reg  [4:0] ref_faux_pixel_cnt = 5'd0;
	reg  [1:0] ref_last_sys_type  = 2'b00;

	wire ref_cpu_ce         = (ref_div_cpu == 5'd12);
	wire ref_ppu_ce         = (ref_div_ppu == 3'd4);
	wire ref_use_fake_h     = ref_freeze_clocks && (ref_faux_pixel_cnt < 5'd6);
	wire ref_skip_ppu_cycle = (ref_cpu_tick_count == 3'd4) && (ref_ppu_tick == 2'd0);

	wire [8:0] ref_ppu_cycle, ref_scanline_ppu;
	wire       ref_hsync, ref_vsync, ref_hblank, ref_vblank;
	wire       ref_skip_pixel, ref_evenframe;
	wire [8:0] ref_cycle    = ref_use_fake_h ? 9'd340 : ref_ppu_cycle;
	wire [8:0] ref_scanline = ref_scanline_ppu;

	always @(posedge clk) begin
		if (tb_init_div) begin
			ref_div_cpu        <= 5'd1;
			ref_div_ppu        <= 3'd1;
			ref_div_sys        <= 2'd0;
			ref_ppu_tick       <= 2'd0;
			ref_cpu_tick_count <= 3'd0;
			ref_odd_or_even    <= 1'b1;
			ref_freeze_clocks  <= 1'b0;
			ref_faux_pixel_cnt <= 5'd0;
			ref_last_sys_type  <= sys_type;
		end else begin
			if (~ref_freeze_clocks | ~(ref_div_ppu == 3'd3)) begin
				if (~ref_skip_ppu_cycle)
					ref_div_cpu <= (ref_cpu_ce || (ref_ppu_ce && ref_div_cpu > 5'd12)) ? 5'd1 : (ref_div_cpu + 5'd1);
				ref_div_ppu <= ref_ppu_ce ? 3'd1 : (ref_div_ppu + 3'd1);
				if (ref_cpu_ce)
					ref_ppu_tick <= 2'd0;
				else if (ref_ppu_ce)
					ref_ppu_tick <= ref_ppu_tick + 2'd1;
			end

			if (ref_cpu_ce && (sys_type == 2'b01))
				ref_cpu_tick_count <= ref_cpu_tick_count[2] ? 3'd0 : (ref_cpu_tick_count + 3'd1);

			ref_div_sys <= ref_div_sys + 2'd1;

			if (ref_faux_pixel_cnt == 5'd3)
				ref_freeze_clocks <= 1'b0;
			if (|ref_faux_pixel_cnt)
				ref_faux_pixel_cnt <= ref_faux_pixel_cnt - 5'd1;
			if (ref_skip_pixel && (ref_faux_pixel_cnt == 5'd0) && !dejitter_timing) begin
				ref_freeze_clocks  <= 1'b1;
				ref_faux_pixel_cnt <= 5'd7;
			end

			if (reset_nes)
				ref_odd_or_even <= 1'b1;
			else if (ref_cpu_ce)
				ref_odd_or_even <= ~ref_odd_or_even;

			ref_last_sys_type <= sys_type;
			if (ref_last_sys_type != sys_type) begin
				ref_div_cpu        <= 5'd1;
				ref_div_ppu        <= 3'd1;
				ref_div_sys        <= 2'd0;
				ref_cpu_tick_count <= 3'd0;
				ref_ppu_tick       <= 2'd0;
			end
		end
	end

	tb_clockgen u_ref_ppu_cg (
		.clk          (clk),
		.ce           (ref_ppu_ce),
		.reset        (reset_nes),
		.sys_type     (sys_type),
		.is_rendering (render_ena),
		.scanline     (ref_scanline_ppu),
		.cycle        (ref_ppu_cycle),
		.is_in_vblank (),
		.end_of_line  (),
		.short_frame  (ref_skip_pixel),
		.evenframe    (ref_evenframe),
		.hsync        (ref_hsync),
		.vsync        (ref_vsync),
		.hblank       (ref_hblank),
		.vblank       (ref_vblank)
	);

	wire ref_ce_pix, ref_HSync, ref_VSync, ref_HBlank, ref_VBlank;
	tb_video_sync u_ref_vid (
		.clk           (clk),
		.reset         (reset_nes),
		.cnt           (ref_div_sys),
		.count_h       (ref_cycle),
		.count_v       (ref_scanline),
		.hide_overscan (hide_overscan),
		.sys_type      (sys_type),
		.nes_hblank    (ref_hblank),
		.nes_hsync     (ref_hsync),
		.nes_vsync     (ref_vsync),
		.nes_vblank    (ref_vblank),
		.ce_pix        (ref_ce_pix),
		.HSync         (ref_HSync),
		.VSync         (ref_VSync),
		.HBlank        (ref_HBlank),
		.VBlank        (ref_VBlank)
	);

	// =========================================================================
	// Continuous Cycle-Accurate Watchdog & Telemetry Monitors
	// =========================================================================
	reg     check_sync_lock = 1'b0;
	reg     check_relock    = 1'b0;
	integer dut_ppu_ticks   = 0;
	integer dut_cpu_ticks   = 0;
	integer ref_ppu_ticks   = 0;
	integer ref_cpu_ticks   = 0;
	integer sync_errs       = 0;
	integer bus_errs        = 0;

	// Track per-capture metrics
	integer cap_freeze_clks  = 0;
	integer cap_catchup_clks = 0;
	integer cap_count        = 0;
	reg     in_cap_window    = 1'b0;
	reg     prev_catchup     = 1'b0;
	reg [8:0] cap_enter_sl   = 9'd0;
	reg [8:0] cap_enter_cyc  = 9'd0;
	reg [8:0] cap_exit_sl    = 9'd0;
	reg [8:0] cap_exit_cyc   = 9'd0;

	// Track HSync period & pulse width
	reg     prev_HSync       = 1'b0;
	integer hsync_rise_clk   = 0;
	integer clk_num          = 0;
	integer min_hsync_period = 999999;
	integer max_hsync_period = 0;
	integer min_hsync_width  = 999999;
	integer max_hsync_width  = 0;

	always @(posedge clk) begin
		clk_num <= clk_num + 1;

		if (tb_init_div) begin
			dut_ppu_ticks    <= 0;
			dut_cpu_ticks    <= 0;
			ref_ppu_ticks    <= 0;
			ref_cpu_ticks    <= 0;
			sync_errs        <= 0;
			bus_errs         <= 0;
			cap_count        <= 0;
			in_cap_window    <= 1'b0;
			prev_catchup     <= 1'b0;
			prev_HSync       <= 1'b0;
			hsync_rise_clk   <= 0;
			min_hsync_period <= 999999;
			max_hsync_period <= 0;
			min_hsync_width  <= 999999;
			max_hsync_width  <= 0;
		end else if (reset_nes) begin
			in_cap_window <= 1'b0;
			prev_catchup  <= 1'b0;
		end else begin
			if (ppu_ce)     dut_ppu_ticks <= dut_ppu_ticks + 1;
			if (cpu_ce)     dut_cpu_ticks <= dut_cpu_ticks + 1;
			if (ref_ppu_ce) ref_ppu_ticks <= ref_ppu_ticks + 1;
			if (ref_cpu_ce) ref_cpu_ticks <= ref_cpu_ticks + 1;

			if (check_sync_lock) begin
				if (^dut_scanline === 1'bx || ^dut_cycle === 1'bx ||
				    ^ref_scanline === 1'bx || ^ref_cycle === 1'bx ||
				    dut_HSync === 1'bx || dut_VSync === 1'bx ||
				    dut_HBlank === 1'bx || dut_VBlank === 1'bx) begin
					$display("FAIL [clk %0d]: X detected in video timing! sl=%b/%b cyc=%b/%b HS=%b VS=%b HB=%b VB=%b",
						clk_num, dut_scanline, ref_scanline, dut_cycle, ref_cycle, dut_HSync, dut_VSync, dut_HBlank, dut_VBlank);
					$fatal(1);
				end
				if (dut_ce_pix   !== ref_ce_pix   ||
				    dut_HSync    !== ref_HSync    ||
				    dut_VSync    !== ref_VSync    ||
				    dut_HBlank   !== ref_HBlank   ||
				    dut_VBlank   !== ref_VBlank   ||
				    dut_cycle    !== ref_cycle    ||
				    dut_scanline !== ref_scanline ||
				    div_sys      !== ref_div_sys) begin
					if (sync_errs < 10) begin
						$display("FAIL [clk %0d]: Video sync mismatch! ce_pix=%b/%b HS=%b/%b VS=%b/%b HB=%b/%b VB=%b/%b cyc=%0d/%0d sl=%0d/%0d div_sys=%0d/%0d hold=%b catchup=%b",
							clk_num, dut_ce_pix, ref_ce_pix, dut_HSync, ref_HSync, dut_VSync, ref_VSync,
							dut_HBlank, ref_HBlank, dut_VBlank, ref_VBlank,
							dut_cycle, ref_cycle, dut_scanline, ref_scanline,
							div_sys, ref_div_sys, shadow_snap_hold, shadow_catchup);
					end
					sync_errs <= sync_errs + 1;
				end

				// HSync period & width measurement
				prev_HSync <= dut_HSync;
				if (dut_HSync && !prev_HSync) begin
					if (hsync_rise_clk > 0) begin
						if ((clk_num - hsync_rise_clk) < min_hsync_period)
							min_hsync_period <= (clk_num - hsync_rise_clk);
						if ((clk_num - hsync_rise_clk) > max_hsync_period)
							max_hsync_period <= (clk_num - hsync_rise_clk);
					end
					hsync_rise_clk <= clk_num;
				end
				if (!dut_HSync && prev_HSync) begin
					if (hsync_rise_clk > 0) begin
						if ((clk_num - hsync_rise_clk) < min_hsync_width)
							min_hsync_width <= (clk_num - hsync_rise_clk);
						if ((clk_num - hsync_rise_clk) > max_hsync_width)
							max_hsync_width <= (clk_num - hsync_rise_clk);
					end
				end
			end

			// Track freeze + catch-up phase durations and bus invariants
			if (shadow_snap_enter) begin
				in_cap_window    <= 1'b1;
				cap_freeze_clks  <= 1;
				cap_catchup_clks <= 0;
				cap_enter_sl     <= scanline_ppu;
				cap_enter_cyc    <= ppu_cycle;
			end else if (shadow_snap_hold) begin
				cap_freeze_clks <= cap_freeze_clks + 1;
				// Verify clocks stay strictly quiet during freeze
				if (cpu_ce || ppu_ce || cart_ce || cart_pre || phi2 || ppu_rw) begin
					$display("FAIL [clk %0d]: Bus activity during shadow_snap_hold!", clk_num);
					bus_errs <= bus_errs + 1;
				end
			end else if (shadow_catchup) begin
				cap_catchup_clks <= cap_catchup_clks + 1;
				// Verify cart_ce falls inside cart_pre and phi2 during catch-up
				if (cart_ce && (!cart_pre || !phi2)) begin
					$display("FAIL [clk %0d]: cart_ce outside cart_pre/phi2 during catch-up! div_cpu=%0d", clk_num, div_cpu);
					bus_errs <= bus_errs + 1;
				end
			end

			// On the exact clock right after shadow_catchup deasserts, verify bit-exact relock!
			prev_catchup <= shadow_catchup && !shadow_snap_hold;
			if (prev_catchup && !shadow_catchup && in_cap_window) begin
				in_cap_window <= 1'b0;
				cap_count     <= cap_count + 1;
				cap_exit_sl   <= scanline_ppu;
				cap_exit_cyc  <= ppu_cycle;

				if (check_relock) begin
					if (cap_freeze_clks !== 288) begin
						$display("FAIL: Expected 288 frozen clocks, got %0d", cap_freeze_clks);
						$fatal(1);
					end
					if (cap_catchup_clks !== 864) begin
						$display("FAIL: Expected 864 catch-up clocks, got %0d", cap_catchup_clks);
						$fatal(1);
					end
					if (div_cpu !== 5'd1 || div_ppu !== 3'd1 || div_sys !== 2'd0 ||
					    ppu_tick !== 2'd0 || cpu_tick_count !== 3'd0) begin
						$display("FAIL: Dividers did not relock! div_cpu=%0d div_ppu=%0d div_sys=%0d ppu_tick=%0d cpu_tick_count=%0d",
							div_cpu, div_ppu, div_sys, ppu_tick, cpu_tick_count);
						$fatal(1);
					end
					if (ppu_cycle !== cycle_paused || scanline_ppu !== scanline_paused ||
					    evenframe !== evenframe_paused ||
					    ppu_hsync !== hsync_paused || ppu_vsync !== vsync_paused ||
					    ppu_hblank !== hblank_paused || ppu_vblank !== vblank_paused) begin
						$display("FAIL: PPU ClockGen did not relock to clockgen_pause! ppu=(%0d,%0d) pause=(%0d,%0d)",
							scanline_ppu, ppu_cycle, scanline_paused, cycle_paused);
						$fatal(1);
					end
					if (check_sync_lock && (odd_or_even !== ref_odd_or_even ||
					    ppu_cycle !== ref_ppu_cycle || scanline_ppu !== ref_scanline_ppu ||
					    evenframe !== ref_evenframe)) begin
						$display("FAIL: Relock state diverged from golden rewind-OFF reference! odd=%b/%b ppu=(%0d,%0d) ref=(%0d,%0d)",
							odd_or_even, ref_odd_or_even, scanline_ppu, ppu_cycle, ref_scanline_ppu, ref_ppu_cycle);
						$fatal(1);
					end
				end
			end
		end
	end

	task automatic tick(input integer n);
		integer k;
		begin
			for (k = 0; k < n; k = k + 1)
				@(posedge clk);
		end
	endtask

	task automatic reset_mode(input [1:0] st, input dj, input [1:0] ov);
		begin
			check_sync_lock  <= 1'b0;
			check_relock     <= 1'b0;
			sys_type         <= st;
			dejitter_timing  <= dj;
			hide_overscan    <= ov;
			pausecore        <= 1'b0;
			pause_cpu        <= 1'b0;
			cpu_Instrnew     <= 1'b1;
			save_req         <= 1'b0;
			rewind_on        <= 1'b1;
			reset_nes        <= 1'b1;
			tb_init_div      <= 1'b1;
			tick(4);
			tb_init_div      <= 1'b0;
			reset_nes        <= 1'b0;
			tick(1);
			check_sync_lock  <= 1'b1;
			check_relock     <= 1'b1;
		end
	endtask

	task automatic trigger_and_verify_capture(input integer timeout_clks);
		integer w, start_caps;
		begin
			start_caps = cap_count;
			save_req <= 1'b1;
			tick(1);
			save_req <= 1'b0;
			w = 0;
			while ((cap_count == start_caps || shadow_busy) && w < timeout_clks) begin
				tick(1);
				w = w + 1;
			end
			if (cap_count != start_caps + 1) begin
				$display("FAIL: Shadow capture did not complete relock within %0d clocks!", timeout_clks);
				$fatal(1);
			end
			if (shadow_busy) begin
				$display("FAIL: rewind_shadow still busy after %0d clocks!", timeout_clks);
				$fatal(1);
			end
		end
	endtask

	integer k;

	initial begin
		$display("=== [tb_rewind_crt_sync] Starting CRT Sync-Continuity & Relock Verification ===");

		// ---------------------------------------------------------------------
		// TEST 1: NTSC (sys_type=2'b00), dejitter enabled (0), default overscan
		//         Run 3 captures across odd & even frames!
		// ---------------------------------------------------------------------
		$display("[TEST 1] NTSC (dejitter=0, overscan=Normal): 3 captures across odd/even frames...");
		reset_mode(2'b00, 1'b0, 2'b00);
		for (k = 0; k < 3; k = k + 1) begin
			trigger_and_verify_capture(500000);
			if (cap_enter_sl !== 9'd240 || cap_exit_sl !== 9'd240) begin
				$display("FAIL: NTSC capture #%0d did not stay inside scanline 240! enter=(%0d,%0d) exit=(%0d,%0d)",
					k, cap_enter_sl, cap_enter_cyc, cap_exit_sl, cap_exit_cyc);
				$fatal(1);
			end
			// Run another half-frame between captures to cross pre-render / odd-even boundary
			tick(200000);
		end
		if (sync_errs != 0 || bus_errs != 0) begin
			$display("FAIL: TEST 1 had sync_errs=%0d bus_errs=%0d!", sync_errs, bus_errs);
			$fatal(1);
		end
		if (dut_ppu_ticks !== ref_ppu_ticks || dut_cpu_ticks !== ref_cpu_ticks) begin
			$display("FAIL: TEST 1 tick mismatch! ppu=%0d/%0d cpu=%0d/%0d",
				dut_ppu_ticks, ref_ppu_ticks, dut_cpu_ticks, ref_cpu_ticks);
			$fatal(1);
		end
		if (min_hsync_period !== 1364 || max_hsync_period !== 1364 ||
		    min_hsync_width  !== 100  || max_hsync_width  !== 100) begin
			$display("FAIL: TEST 1 HSync geometry jitter! period=[%0d..%0d] width=[%0d..%0d]",
				min_hsync_period, max_hsync_period, min_hsync_width, max_hsync_width);
			$fatal(1);
		end
		$display("  [OK] NTSC 3 captures: 0 sync errors, HSync period=1364..1364, width=100..100, exact tick lock (%0d PPU, %0d CPU)",
			dut_ppu_ticks, dut_cpu_ticks);

		// ---------------------------------------------------------------------
		// TEST 2A: PAL (sys_type=2'b01) primary scanline 240 window
		// ---------------------------------------------------------------------
		$display("[TEST 2A] PAL (sys_type=2'b01) primary scanline 240 capture...");
		reset_mode(2'b01, 1'b0, 2'b01);
		trigger_and_verify_capture(600000);
		tick(200000);
		if (sync_errs != 0 || bus_errs != 0 ||
		    dut_ppu_ticks !== ref_ppu_ticks || dut_cpu_ticks !== ref_cpu_ticks) begin
			$display("FAIL: TEST 2A PAL failed! sync_errs=%0d bus_errs=%0d ppu=%0d/%0d cpu=%0d/%0d",
				sync_errs, bus_errs, dut_ppu_ticks, ref_ppu_ticks, dut_cpu_ticks, ref_cpu_ticks);
			$fatal(1);
		end
		if (min_hsync_period !== 1364 || max_hsync_period !== 1364) begin
			$display("FAIL: TEST 2A PAL HSync jitter! period=[%0d..%0d]", min_hsync_period, max_hsync_period);
			$fatal(1);
		end
		$display("  [OK] PAL primary: enter=(%0d,%0d) exit=(%0d,%0d), 0 sync errors, exact PAL 18-supercycle relock",
			cap_enter_sl, cap_enter_cyc, cap_exit_sl, cap_exit_cyc);

		// ---------------------------------------------------------------------
		// TEST 2B: PAL fallback scanline 258 window (force pause_cpu on sl 240
		//          and early sl 258 so entry happens near cycle ~200 -> wraps
		//          across scanline 258 -> 259 HSync!)
		// ---------------------------------------------------------------------
		$display("[TEST 2B] PAL fallback scanline 258 -> 259 HSync-crossing capture...");
		reset_mode(2'b01, 1'b0, 2'b01);
		save_req <= 1'b1;
		tick(1);
		save_req <= 1'b0;
		// Block entry until scanline 258, cycle >= 200 to stress wrap across 258->259
		pause_cpu <= 1'b1;
		while (!(scanline_ppu == 9'd258 && ppu_cycle >= 9'd200)) tick(1);
		pause_cpu <= 1'b0;
		while (cap_count == 0 || shadow_busy) tick(1);
		tick(50000);
		if (cap_enter_sl !== 9'd258 || cap_exit_sl !== 9'd259) begin
			$display("FAIL: TEST 2B expected 258->259 crossing, got (%0d,%0d)->(%0d,%0d)",
				cap_enter_sl, cap_enter_cyc, cap_exit_sl, cap_exit_cyc);
			$fatal(1);
		end
		if (sync_errs != 0 || bus_errs != 0 ||
		    dut_ppu_ticks !== ref_ppu_ticks || dut_cpu_ticks !== ref_cpu_ticks ||
		    min_hsync_period !== 1364 || max_hsync_period !== 1364) begin
			$display("FAIL: TEST 2B PAL 258->259 failed! sync_errs=%0d period=[%0d..%0d]",
				sync_errs, min_hsync_period, max_hsync_period);
			$fatal(1);
		end
		$display("  [OK] PAL 258->259 wrap: enter=(%0d,%0d) exit=(%0d,%0d), 0 sync errors, HSync=1364..1364",
			cap_enter_sl, cap_enter_cyc, cap_exit_sl, cap_exit_cyc);

		// ---------------------------------------------------------------------
		// TEST 3: Dendy (2'b10) and Vs. (2'b11) + Overscan=Everything (2'b11)
		// ---------------------------------------------------------------------
		$display("[TEST 3] Dendy (2'b10) and Vs. (2'b11) zero-jitter sync...");
		reset_mode(2'b10, 1'b1, 2'b11);
		trigger_and_verify_capture(600000);
		tick(50000);
		if (sync_errs != 0 || bus_errs != 0 || cap_enter_sl !== 9'd240 || cap_exit_sl !== 9'd240 ||
		    dut_ppu_ticks !== ref_ppu_ticks || dut_cpu_ticks !== ref_cpu_ticks) begin
			$display("FAIL: Dendy test failed! sync_errs=%0d", sync_errs);
			$fatal(1);
		end
		$display("  [OK] Dendy: enter=(%0d,%0d) exit=(%0d,%0d), 0 sync errors",
			cap_enter_sl, cap_enter_cyc, cap_exit_sl, cap_exit_cyc);

		reset_mode(2'b11, 1'b1, 2'b10);
		trigger_and_verify_capture(500000);
		tick(50000);
		if (sync_errs != 0 || bus_errs != 0 || cap_enter_sl !== 9'd240 || cap_exit_sl !== 9'd240 ||
		    dut_ppu_ticks !== ref_ppu_ticks || dut_cpu_ticks !== ref_cpu_ticks) begin
			$display("FAIL: Vs. test failed! sync_errs=%0d", sync_errs);
			$fatal(1);
		end
		$display("  [OK] Vs.:   enter=(%0d,%0d) exit=(%0d,%0d), 0 sync errors",
			cap_enter_sl, cap_enter_cyc, cap_exit_sl, cap_exit_cyc);

		// ---------------------------------------------------------------------
		// TEST 4: Contention & Reset/SysType Edge Cases
		// ---------------------------------------------------------------------
		$display("[TEST 4] Edge cases: pausecore contention, skip_pause_ce guard, reset/sys_type abort...");

		// 4A: Assert pausecore right in the middle of PAL scanline 258 shadow_snap_hold
		//     (where is_in_vblank_paused == 1 so an unguarded corepause WOULD hijack!)
		reset_mode(2'b01, 1'b0, 2'b01);
		check_sync_lock <= 1'b0;
		save_req <= 1'b1; tick(1); save_req <= 1'b0;
		pause_cpu <= 1'b1;
		while (!(scanline_ppu == 9'd258 && ppu_cycle >= 9'd10)) tick(1);
		pause_cpu <= 1'b0;
		while (!shadow_snap_hold) tick(1);
		tick(20);
		pausecore <= 1'b1; // Contend during snap_hold AND catch-up!
		while (shadow_snap_hold || shadow_catchup) begin
			if (corepause_active) begin
				$display("FAIL: corepause_active hijacked mid-shadow_snap_hold/catchup!");
				$fatal(1);
			end
			tick(1);
		end
		// Now corepause_active should enter cleanly!
		k = 0;
		while (!corepause_active && k < 5000) begin
			tick(1);
			k = k + 1;
		end
		if (!corepause_active) begin
			$display("FAIL: corepause_active failed to enter after shadow_catchup finished!");
			$fatal(1);
		end
		pausecore <= 1'b0;
		$display("  [OK] 4A: pausecore cleanly deferred during PAL VBlank freeze/catch-up, then entered cleanly");

		// 4B: Direct skip_pause_ce guard test on PAL scanline 258, ppu_cycle < 250
		//     (every other condition of shadow_snap_can_enter is 1 on exit!)
		reset_mode(2'b01, 1'b0, 2'b01);
		check_sync_lock <= 1'b0;
		while (!(scanline_ppu == 9'd258 && ppu_cycle == 9'd10)) tick(1);
		pausecore <= 1'b1;
		while (!corepause_active) tick(1);
		tick(16);
		pausecore <= 1'b0;
		while (corepause_active) tick(1);
		if (!skip_pause_ce) begin
			$display("FAIL: Expected skip_pause_ce=1 immediately on corepause exit!");
			$fatal(1);
		end
		if (scanline_ppu !== 9'd258 || ppu_cycle >= 9'd250 ||
		    div_cpu !== 5'd1 || div_ppu !== 3'd1 || div_sys !== 2'd0 || cpu_tick_count !== 3'd0) begin
			$display("FAIL: Unexpected state on corepause exit: sl=%0d cyc=%0d div=%0d/%0d/%0d",
				scanline_ppu, ppu_cycle, div_cpu, div_ppu, div_sys);
			$fatal(1);
		end
		if (shadow_snap_can_enter) begin
			$display("FAIL: shadow_snap_can_enter was NOT blocked by skip_pause_ce!");
			$fatal(1);
		end
		$display("  [OK] 4B: skip_pause_ce solely blocked premature shadow entry on corepause exit");

		// 4C: reset_nes mid-shadow_catchup clears shadow_catchup, keeps div_sys
		//     free-running, realigns dividers to div_sys, and allows follow-up capture!
		reset_mode(2'b00, 1'b0, 2'b00);
		check_sync_lock <= 1'b0;
		check_relock    <= 1'b0;
		save_req <= 1'b1; tick(1); save_req <= 1'b0;
		while (!shadow_snap_hold) tick(1);
		while (shadow_snap_hold) tick(1);
		tick(50);
		if (!shadow_catchup) begin
			$display("FAIL: Expected shadow_catchup=1 before reset test!");
			$fatal(1);
		end
		reset_nes <= 1'b1;
		tick(2);
		reset_nes <= 1'b0;
		tick(1);
		if (shadow_catchup || shadow_catchup_cnt !== 9'd0) begin
			$display("FAIL: reset_nes did not clear shadow_catchup!");
			$fatal(1);
		end
		// Verify dividers realigned to div_sys so (1,1,0,0,0) hits within 16 clocks
		k = 0;
		while (!(div_cpu == 5'd1 && div_ppu == 3'd1 && div_sys == 2'd0 && ppu_tick == 2'd0 && cpu_tick_count == 3'd0) && k < 16) begin
			tick(1);
			k = k + 1;
		end
		if (k >= 16) begin
			$display("FAIL: 4C dividers stayed misaligned after reset_nes mid-catchup! div=%0d/%0d/%0d", div_cpu, div_ppu, div_sys);
			$fatal(1);
		end
		check_relock <= 1'b1;
		trigger_and_verify_capture(500000);
		$display("  [OK] 4C: reset_nes mid-catchup cleared catchup, realigned dividers, and follow-up capture relocked exact");

		// 4D: sys_type change mid-shadow_catchup clears shadow_catchup and realigns cleanly
		reset_mode(2'b00, 1'b0, 2'b00);
		check_sync_lock <= 1'b0;
		check_relock    <= 1'b0;
		save_req <= 1'b1; tick(1); save_req <= 1'b0;
		while (!shadow_snap_hold) tick(1);
		while (shadow_snap_hold) tick(1);
		tick(50);
		if (!shadow_catchup) begin
			$display("FAIL: Expected shadow_catchup=1 before sys_type switch test!");
			$fatal(1);
		end
		sys_type <= 2'b01;
		tick(2);
		if (shadow_catchup || shadow_catchup_cnt !== 9'd0) begin
			$display("FAIL: sys_type change did not clear shadow_catchup!");
			$fatal(1);
		end
		k = 0;
		while (!(div_cpu == 5'd1 && div_ppu == 3'd1 && div_sys == 2'd0 && ppu_tick == 2'd0 && cpu_tick_count == 3'd0) && k < 80) begin
			tick(1);
			k = k + 1;
		end
		if (k >= 80) begin
			$display("FAIL: 4D dividers stayed misaligned after sys_type switch mid-catchup!");
			$fatal(1);
		end
		$display("  [OK] 4D: sys_type change mid-catchup cleanly cleared shadow_catchup and realigned dividers");

		// 4E: reset_nes mid-shadow_snap_hold (on non-zero div_sys) realigns dividers cleanly
		reset_mode(2'b00, 1'b0, 2'b00);
		check_sync_lock <= 1'b0;
		check_relock    <= 1'b0;
		save_req <= 1'b1; tick(1); save_req <= 1'b0;
		while (!shadow_snap_hold) tick(1);
		tick(17); // div_sys != 0
		if (!shadow_snap_hold || div_sys == 2'd0) begin
			$display("FAIL: 4E expected shadow_snap_hold=1 with div_sys!=0, got hold=%b div_sys=%0d", shadow_snap_hold, div_sys);
			$fatal(1);
		end
		reset_nes <= 1'b1;
		tick(2);
		reset_nes <= 1'b0;
		tick(1);
		if (shadow_snap_hold || shadow_catchup) begin
			$display("FAIL: 4E reset_nes mid-snap_hold did not abort cleanly!");
			$fatal(1);
		end
		k = 0;
		while (!(div_cpu == 5'd1 && div_ppu == 3'd1 && div_sys == 2'd0 && ppu_tick == 2'd0 && cpu_tick_count == 3'd0) && k < 16) begin
			tick(1);
			k = k + 1;
		end
		if (k >= 16) begin
			$display("FAIL: 4E dividers stayed misaligned after reset_nes mid-snap_hold! div=%0d/%0d/%0d", div_cpu, div_ppu, div_sys);
			$fatal(1);
		end
		check_relock <= 1'b1;
		trigger_and_verify_capture(500000);
		$display("  [OK] 4E: reset_nes mid-snap_hold (div_sys!=0) realigned dividers and follow-up capture relocked exact");

		// 4F: rewind_on drops to 0 on the EXACT shadow_snap_can_enter clock!
		//     Must abort cleanly with 0 sync errors, no spurious shadow_catchup,
		//     and no div_sys/div_ppu phase slip!
		reset_mode(2'b00, 1'b0, 2'b00);
		save_req <= 1'b1; tick(1); save_req <= 1'b0;
		while (!shadow_snap_req) tick(1);
		// Wait until 1 clock BEFORE the exact entry dot (scanline 240, div_cpu==12, div_ppu==4, div_sys==3)
		while (!(scanline_ppu == 9'd240 && ppu_cycle >= 9'd1 && ppu_cycle <= 9'd50 && div_cpu == 5'd12 && div_ppu == 3'd4 && div_sys == 2'd3))
			tick(1);
		// Drop rewind_on right for the next edge (where all other shadow_snap_can_enter terms are 1!)
		rewind_on <= 1'b0;
		tick(1);
		if (shadow_snap_enter || shadow_snap_hold || shadow_catchup) begin
			$display("FAIL: 4F spurious entry/catchup when rewind_on dropped on entry edge!");
			$fatal(1);
		end
		tick(1000);
		if (shadow_busy || shadow_snap_hold || shadow_catchup || sync_errs != 0 || bus_errs != 0 ||
		    dut_ppu_ticks !== ref_ppu_ticks || dut_cpu_ticks !== ref_cpu_ticks) begin
			$display("FAIL: 4F rewind_on drop race caused desync! busy=%b catchup=%b sync_errs=%0d", shadow_busy, shadow_catchup, sync_errs);
			$fatal(1);
		end
		// Re-enable rewind_on and verify a full capture still works with 0 sync errors!
		rewind_on <= 1'b1;
		trigger_and_verify_capture(500000);
		if (sync_errs != 0 || bus_errs != 0) begin
			$display("FAIL: 4F follow-up capture after rewind_on drop had sync_errs=%0d!", sync_errs);
			$fatal(1);
		end
		$display("  [OK] 4F: rewind_on drop on exact entry clock aborted with 0 sync errors and intact phase lock");

		// 4G: NTSC with dejitter_timing=1 (real odd-frame dot skip, 0 diffs vs golden ref)
		reset_mode(2'b00, 1'b1, 2'b00);
		for (k = 0; k < 2; k = k + 1) begin
			trigger_and_verify_capture(500000);
			tick(200000);
		end
		if (sync_errs != 0 || bus_errs != 0 ||
		    dut_ppu_ticks !== ref_ppu_ticks || dut_cpu_ticks !== ref_cpu_ticks) begin
			$display("FAIL: 4G NTSC dejitter=1 failed! sync_errs=%0d bus_errs=%0d", sync_errs, bus_errs);
			$fatal(1);
		end
		$display("  [OK] 4G: NTSC dejitter_timing=1 (real odd-frame dot skip) 2 captures, 0 sync errors vs golden ref");

		$display("=== [tb_rewind_crt_sync] ALL TESTS PASSED! ===");
		$finish;
	end

endmodule
