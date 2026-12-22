// Core pause for savestates and the OSD. The chips stop at a point a divider restart can
// reproduce, while a second timing generator keeps the video running. The pause ends on a dot
// where that generator matches the held PPU again.

module core_pause (
	input        clk,
	input        reset,
	input        gen_reset,       // timing generator reset
	input        request,
	input        can_stop,        // dividers at their restart point, no DMA halt, no freeze
	input  [1:0] sys_type,
	input  [2:0] dot_len,         // master clocks per dot
	input        dot_ce,          // PPU dot strobe
	input        freeze,          // de-jitter freeze
	input        rendering,       // for the odd-frame skip
	input  [8:0] ppu_cycle,
	input  [8:0] ppu_scanline,
	input        ppu_evenframe,
	input  [2:0] div_sys,

	output       active,
	output       hold,            // keep the dividers at their restart point
	output       settled,         // paused for 256 clocks, so savestate memory access may start
	output       pause_dot_ce,    // the paused dot strobe, or the PPU's when running
	output [8:0] cycle,           // video counters
	output [8:0] scanline,
	output       short_frame,
	output [2:0] video_div        // div_sys, kept running through a pause
);

wire [8:0] gen_cycle, gen_scanline;
wire       gen_vblank, gen_evenframe;

reg        paused = 0;
reg  [2:0] dot = 3'd0;
reg  [8:0] settle = 9'd0;
reg        skip_ce = 0;           // the generator ran one dot ahead at the resume
reg  [2:0] video_div_r = 3'd0;

assign active       = paused;
assign pause_dot_ce = active ? (dot == dot_len) : dot_ce;
assign hold         = active || (request && can_stop && gen_vblank);
assign settled      = active && settle[8];
assign cycle        = active ? gen_cycle : ppu_cycle;
assign scanline     = active ? gen_scanline : ppu_scanline;

// The paused dot counter stops for a de-jitter freeze where the chips would.
wire dot_run = ~freeze | ~(dot == dot_len - 3'd1);
wire resume  = ~request && pause_dot_ce && (gen_cycle == ppu_cycle) &&
	(gen_scanline == ppu_scanline) && (gen_evenframe == ppu_evenframe);

always @(posedge clk) begin
	if (pause_dot_ce)
		skip_ce <= 0;

	if (reset) begin
		paused <= 0;
	end else begin
		settle <= active ? settle + {8'd0, ~settle[8]} : 9'd0;

		if (hold) begin
			paused <= 1;
			if (~active)
				dot <= 3'd2;  // one past the held PPU divider
		end

		if (active && dot_run) begin
			dot <= pause_dot_ce ? 3'd1 : dot + 3'd1;
			if (resume) begin
				paused  <= 0;
				skip_ce <= 1;
			end
		end
	end
end

wire [2:0] div_now = active ? video_div_r : div_sys;
always @(posedge clk)
	video_div_r <= (div_now == dot_len - 3'd1) ? 3'd0 : div_now + 3'd1;
assign video_div = div_now;

ClockGen gen(
	.clk          (clk),
	.ce           (pause_dot_ce && ~skip_ce),
	.skip_late    (1'b0),
	.reset        (gen_reset),
	.sys_type     (sys_type),
	.is_rendering (rendering),
	.scanline     (gen_scanline),
	.cycle        (gen_cycle),
	.is_in_vblank (gen_vblank),
	.short_frame  (short_frame),
	.evenframe    (gen_evenframe)
);

endmodule
