// Rewritten 6/4/2020 by Kitrinx
// This code is GPLv3.

module LenCounterUnit (
	input  logic       clk,
	input  logic       reset,
	input  logic       cold_reset,
	input  logic       len_clk,
	input  logic       aclk1,
	input  logic       aclk1_d,
	input  logic [7:0] load_value,
	input  logic       halt_in,
	input  logic       addr,
	input  logic       is_triangle,
	input  logic       write,
	input  logic       enabled,
	output logic       lc_on,
	input  logic        ss_load,
	input  logic [19:0] ss_in,
	output logic [19:0] ss_out
);

	logic [7:0] len_counter_int;
	logic halt;
	logic [7:0] len_counter_next;
	logic lc_on_1;
	logic clear_next;

	assign ss_out = {clear_next, lc_on_1, halt, len_counter_next, len_counter_int, lc_on};

	always_ff @(posedge clk) begin : lenunit
		if (aclk1) begin
			lc_on_1 <= lc_on;
			len_counter_next <= halt || ~|len_counter_int ? len_counter_int : len_counter_int - 1'd1;
			clear_next <= ~halt && ~|len_counter_int;
		end

		if (write) begin
			if (~addr) begin
				halt <= halt_in;
			end else begin
				lc_on <= 1;
				len_counter_int <= load_value;
			end
		end

		// A load in the same cycle loses to the disable
		if (aclk1_d)
			if (~enabled)
				lc_on <= 0;

		// This deliberately can overwrite being loaded from writes
		if (len_clk && lc_on_1) begin
			len_counter_int <= len_counter_next;
			if (clear_next)
				lc_on <= 0;
		end

		if (reset) begin
			lc_on            <= ss_in[0];
			len_counter_int  <= ss_in[8:1];
			len_counter_next <= ss_in[16:9];
			if (ss_load) begin
				halt       <= ss_in[17];
				lc_on_1    <= ss_in[18];
				clear_next <= ss_in[19];
			end
		end
	end

endmodule

module EnvelopeUnit (
	input  logic       clk,
	input  logic       reset,
	input  logic       aclk1,
	input  logic       env_clk,
	input  logic [5:0] din,
	input  logic       addr,
	input  logic       write,
	output logic [3:0] envelope,
	input  logic        ss_load,
	input  logic [14:0] ss_in,
	output logic [14:0] ss_out
);

	logic [3:0] env_count, env_vol;
	logic env_disabled;
	logic [3:0] env_div;
	logic env_reload, env_reload_l;
	logic env_loop;

	assign envelope = env_disabled ? env_vol : env_count;
	assign ss_out = {env_disabled, env_reload, env_count, env_vol, env_div, env_loop};

	always_ff @(posedge clk) begin : envunit
		if (aclk1)
			env_reload_l <= env_reload;

		if (env_clk) begin
			if (~env_reload_l) begin
				env_div <= env_div - 1'd1;
				if (~|env_div) begin
					env_div <= env_vol;
					if (|env_count || env_loop)
						env_count <= env_count - 1'd1;
				end
			end else begin
				env_div <= env_vol;
				env_count <= 4'hF;
			end
		end

		if (write) begin
			if (~addr) {env_loop, env_disabled, env_vol} <= din;
			if (addr) env_reload <= 1;
		end

		// The restart clears over a write in the same cycle
		if (env_clk && env_reload_l)
			env_reload <= 1'b0;

		if (reset) begin
			env_div    <= ss_in[4:1];
			env_count  <= ss_in[12:9];
			if (ss_load) begin
				env_loop     <= ss_in[0];
				env_vol      <= ss_in[8:5];
				env_reload   <= ss_in[13];
				env_disabled <= ss_in[14];
			end else if (env_clk) begin
				// A frame clock during reset loads the cleared divider back into the volume
				env_vol      <= 4'd0;
			end
		end
	end

endmodule

module SquareChan (
	input  logic       MMC5,
	input  logic       clk,
	input  logic       ce,
	input  logic       aclk1,
	input  logic       aclk1_d,
	input  logic       reset,
	input  logic       cold_reset,
	input  logic       allow_us,
	input  logic       sq2,
	input  logic [1:0] Addr,
	input  logic [7:0] DIN,
	input  logic       write,
	input  logic [7:0] lc_load,
	input  logic       LenCtr_Clock,
	input  logic       Env_Clock,
	input  logic       get_or_put,
	input  logic       Enabled,
	input  logic       lock,         // test mode: output the volume
	output logic [3:0] Sample,
	output logic       IsNonZero,
	input  logic        ss_load,
	input  logic [74:0] ss_in,
	output wire  [74:0] ss_out
);

	// Register 1
	logic [1:0] Duty;

	// Register 2
	logic SweepEnable, SweepNegate, SweepReset;
	logic [2:0] SweepPeriod, SweepDivider, SweepShift;

	logic [10:0] Period;
	logic [11:0] TimerCtr;
	logic [2:0] SeqPos;
	logic [10:0] ShiftedPeriod;
	logic [10:0] PeriodRhs;
	logic [11:0] NewSweepPeriod;

	// Taken at aclk1 and used one cycle later, before that cycle's register write
	logic [2:0] SeqNext;
	logic [10:0] SweepSum;
	logic SweepReset_l, OutGate;
	logic Gate, DoSweep;

	logic ValidFreq;
	logic subunit_write;
	logic [3:0] Envelope;
	logic lc;
	logic DutyEnabledUsed;
	logic DutyEnabled;

	assign DutyEnabledUsed = MMC5 ^ DutyEnabled;
	assign ShiftedPeriod = (Period >> SweepShift);
	assign PeriodRhs = (SweepNegate ? (~ShiftedPeriod + {10'b0, sq2}) : ShiftedPeriod);
	assign NewSweepPeriod = Period + PeriodRhs;
	assign subunit_write = (Addr == 0 || Addr == 3) & write;
	assign IsNonZero = lc;

	// The MMC5 has no sweep unit, so nothing mutes its low notes.
	assign ValidFreq = (MMC5 && allow_us) || ((|Period[10:3]) && (MMC5 || SweepNegate || ~NewSweepPeriod[11]));
	assign Gate = lc & ValidFreq & DutyEnabledUsed;
	assign Sample = ((MMC5 ? Gate : OutGate) | lock) ? Envelope : 4'd0;
	assign DoSweep = LenCtr_Clock && SweepDivider == 0 && SweepEnable && SweepShift != 0 && ValidFreq && lc;

	assign ss_out[39:0] = {SeqPos, TimerCtr, Period, SweepShift, SweepDivider, SweepPeriod, SweepReset, SweepNegate, SweepEnable, Duty};

	LenCounterUnit LenSq (
		.clk            (clk),
		.reset          (reset),
		.cold_reset     (cold_reset),
		.aclk1          (aclk1),
		.aclk1_d        (aclk1_d),
		.len_clk        (MMC5 ? Env_Clock : LenCtr_Clock),
		.load_value     (lc_load),
		.halt_in        (DIN[5]),
		.addr           (Addr[0]),
		.is_triangle    (1'b0),
		.write          (subunit_write),
		.enabled        (Enabled),
		.lc_on          (lc),
		.ss_load        (ss_load),
		.ss_in          (ss_in[59:40]),
		.ss_out         (ss_out[59:40])
	);

	EnvelopeUnit EnvSq (
		.clk            (clk),
		.reset          (reset),
		.aclk1          (aclk1),
		.env_clk        (Env_Clock),
		.din            (DIN[5:0]),
		.addr           (Addr[0]),
		.write          (subunit_write),
		.envelope       (Envelope),
		.ss_load        (ss_load),
		.ss_in          (ss_in[74:60]),
		.ss_out         (ss_out[74:60])
	);

	always_comb begin
		// The wave forms nad barrel shifter are abstracted simply here
		case (Duty)
			0: DutyEnabled = (SeqPos == 7);
			1: DutyEnabled = (SeqPos >= 6);
			2: DutyEnabled = (SeqPos >= 4);
			3: DutyEnabled = (SeqPos < 6);
		endcase
	end

	always_ff @(posedge clk) begin : sqblock
		// Unusual to APU design, the square timers are clocked overlapping two phi2. This
		// means that writes can impact this operation as they happen, however because of the way
		// the results are presented, we can simply delay it rather than adding complexity for
		// the same results.

		if (aclk1) begin
			SeqNext      <= SeqPos - 1'd1;
			SweepSum     <= NewSweepPeriod[10:0];
			SweepReset_l <= SweepReset;
			OutGate      <= Gate;
		end

		if (aclk1_d) begin
			if (TimerCtr == 0)
				TimerCtr <= {1'b0, DoSweep ? SweepSum : Period};
			else
				TimerCtr <= TimerCtr - 1'd1;
		end

		// Sweep Unit
		if (LenCtr_Clock) begin
			if (SweepDivider == 0 || SweepReset_l)
				SweepDivider <= SweepPeriod;
			else
				SweepDivider <= SweepDivider - 1'd1;
		end

		if (write) begin
			case (Addr)
				0: Duty <= DIN[7:6];
				1: if (~MMC5) begin
					{SweepEnable, SweepPeriod, SweepNegate, SweepShift} <= DIN;
					SweepReset <= 1;
				end
				2: Period[7:0] <= DIN;
				3: begin
					Period[10:8] <= DIN[2:0];
					SeqPos <= 0;
				end
			endcase
		end

		// These win over a register write in the same cycle
		if (aclk1_d && TimerCtr == 0)
			SeqPos <= SeqNext;
		if (DoSweep)
			Period <= SweepSum;
		if (LenCtr_Clock && SweepReset_l)
			SweepReset <= 0;

		if (reset) begin
			SweepDivider <= ss_in[10:8];
			Period       <= ss_in[24:14];
			TimerCtr     <= ss_in[36:25];
			SeqPos       <= ss_in[39:37];
			SeqNext      <= ss_in[39:37] - 1'd1;
			OutGate      <= 1'b0;
			if (ss_load) begin
				Duty         <= ss_in[1:0];
				SweepEnable  <= ss_in[2];
				SweepNegate  <= ss_in[3];
				SweepReset   <= ss_in[4];
				SweepPeriod  <= ss_in[7:5];
				SweepShift   <= ss_in[13:11];
			end else if (LenCtr_Clock) begin
				// A frame clock during reset clears the sweep period through the divider load
				SweepPeriod  <= 3'd0;
			end
		end
	end

endmodule

module TriangleChan (
	input  logic       clk,
	input  logic       phi2,
	input  logic       aclk1,
	input  logic       aclk1_d,
	input  logic       reset,
	input  logic       cold_reset,
	input  logic       allow_us,
	input  logic [1:0] Addr,
	input  logic [7:0] DIN,
	input  logic       write,
	input  logic [7:0] lc_load,
	input  logic       LenCtr_Clock,
	input  logic       LinCtr_Clock,
	input  logic       Enabled,
	input  logic       lock,         // test mode: hold the step
	input  logic       step_load,    // test mode $401A write: load the step from DIN
	output logic [3:0] Sample,
	output logic [3:0] Level,        // step output, before the ultrasonic hold
	output logic       IsNonZero,
	input  logic        ss_load,
	input  logic [84:0] ss_in,
	output wire  [84:0] ss_out
);
	logic [10:0] Period, applied_period, TimerCtr;
	logic [4:0] SeqPos;
	logic [6:0] LinCtrPeriod, LinCtr;
	logic LinCtrl, line_reload, reload_seen;
	logic LinCtrZero;
	logic lc;

	logic LenCtrZero;
	logic subunit_write;
	logic [3:0] sample_latch;

	assign LinCtrZero = ~|LinCtr;
	assign IsNonZero = lc;
	assign subunit_write = (Addr == 0 || Addr == 3) & write;

	assign Level = SeqPos[3:0] ^ {4{~SeqPos[4]}};
	assign Sample = (applied_period > 1 || allow_us) ? Level : sample_latch;

	assign ss_out[64:0] = {sample_latch, line_reload, LinCtrl, LinCtr, 6'd0, reload_seen, LinCtrPeriod, SeqPos, TimerCtr, applied_period, Period};

	LenCounterUnit LenTri (
		.clk            (clk),
		.reset          (reset),
		.cold_reset     (cold_reset),
		.aclk1          (aclk1),
		.aclk1_d        (aclk1_d),
		.len_clk        (LenCtr_Clock),
		.load_value     (lc_load),
		.halt_in        (DIN[7]),
		.addr           (Addr[0]),
		.is_triangle    (1'b1),
		.write          (subunit_write),
		.enabled        (Enabled),
		.lc_on          (lc),
		.ss_load        (ss_load),
		.ss_in          (ss_in[84:65]),
		.ss_out         (ss_out[84:65])
	);

	always_ff @(posedge clk) begin
		if (phi2) begin
			if (TimerCtr == 0) begin
				TimerCtr <= Period;
				applied_period <= Period;
				if (IsNonZero & ~LinCtrZero & ~lock)
					SeqPos <= SeqPos + 1'd1;
			end else begin
				TimerCtr <= TimerCtr - 1'd1;
			end
		end

		// A $400B write only takes effect once the next aclk1 has seen it.
		if (aclk1)
			reload_seen <= line_reload;

		if (LinCtr_Clock) begin
			if (reload_seen)
				LinCtr <= LinCtrPeriod;
			else if (!LinCtrZero)
				LinCtr <= LinCtr - 1'd1;

			if (!LinCtrl && reload_seen)
				line_reload <= 0;
		end

		if (write) begin
			case (Addr)
				0: begin
					LinCtrl <= DIN[7];
					LinCtrPeriod <= DIN[6:0];
				end
				2: begin
					Period[7:0] <= DIN;
				end
				3: begin
					Period[10:8] <= DIN[2:0];
					line_reload <= 1;
				end
			endcase
		end

		if (step_load)
			SeqPos <= DIN[4:0];

		if (cold_reset) begin
			sample_latch <= 4'hF;
			Period <= 0;
			TimerCtr <= 0;
			SeqPos <= 0;
			LinCtrPeriod <= 0;
			LinCtr <= 0;
			LinCtrl <= 0;
			line_reload <= 0;
		end

		if (applied_period > 1) sample_latch <= Sample;

		// Reset clears the counters. A load into a counter held clear also wipes its
		// source: the period always, the reload value on a quarter clock with a reload due.
		if (reset && !ss_load) begin
			sample_latch <= 4'hF;
			Period <= 0;
			TimerCtr <= 0;
			SeqPos <= 0;
			LinCtr <= 0;
			if (LinCtr_Clock && reload_seen)
				LinCtrPeriod <= 0;
		end

		if (reset && ss_load) begin
			Period         <= ss_in[10:0];
			applied_period <= ss_in[21:11];
			TimerCtr       <= ss_in[32:22];
			SeqPos         <= ss_in[37:33];
			LinCtrPeriod   <= ss_in[44:38];
			reload_seen    <= ss_in[45];
			LinCtr         <= ss_in[58:52];
			LinCtrl        <= ss_in[59];
			line_reload    <= ss_in[60];
			sample_latch   <= ss_in[64:61];
		end
	end

endmodule

module NoiseChan (
	input  logic       clk,
	input  logic       ce,
	input  logic       aclk1,
	input  logic       aclk1_d,
	input  logic       reset,
	input  logic       cold_reset,
	input  logic       aclk_overlap,
	input  logic [1:0] Addr,
	input  logic [7:0] DIN,
	input  logic       PAL,
	input  logic       write,
	input  logic [7:0] lc_load,
	input  logic       LenCtr_Clock,
	input  logic       Env_Clock,
	input  logic       Enabled,
	input  logic       lock,         // test mode: output the volume, shift in zeros
	output logic [3:0] Sample,
	output logic       IsNonZero,
	input  logic        ss_load,
	input  logic [66:0] ss_in,
	output wire  [66:0] ss_out
);
	logic ShortMode;
	logic [14:0] Shift;
	logic [3:0] Period;
	logic [11:0] NoisePeriod, TimerCtr;
	logic [3:0] Envelope;
	logic subunit_write;
	logic lc;

	assign IsNonZero = lc;
	assign subunit_write = (Addr == 0 || Addr == 3) & write;

	// Produce the output signal
	assign Sample = ((~lc || noise_out) && ~lock) ? 4'd0 : Envelope;

	LenCounterUnit LenNoi (
		.clk            (clk),
		.reset          (reset),
		.cold_reset     (cold_reset),
		.aclk1          (aclk1),
		.aclk1_d        (aclk1_d),
		.len_clk        (LenCtr_Clock),
		.load_value     (lc_load),
		.halt_in        (DIN[5]),
		.addr           (Addr[0]),
		.is_triangle    (1'b0),
		.write          (subunit_write),
		.enabled        (Enabled),
		.lc_on          (lc),
		.ss_load        (ss_load),
		.ss_in          (ss_in[51:32]),
		.ss_out         (ss_out[51:32])
	);

	EnvelopeUnit EnvNoi (
		.clk            (clk),
		.reset          (reset),
		.aclk1          (aclk1),
		.env_clk        (Env_Clock),
		.din            (DIN[5:0]),
		.addr           (Addr[0]),
		.write          (subunit_write),
		.envelope       (Envelope),
		.ss_load        (ss_load),
		.ss_in          (ss_in[66:52]),
		.ss_out         (ss_out[66:52])
	);

	logic [10:0] noise_pal_lut[16];
	assign noise_pal_lut = '{
		11'h200, 11'h280, 11'h550, 11'h5D5,
		11'h393, 11'h74F, 11'h61B, 11'h41F,
		11'h661, 11'h1C5, 11'h6AE, 11'h093,
		11'h4FE, 11'h12D, 11'h679, 11'h392
	};

	// Values read directly from the netlist
	logic [10:0] noise_ntsc_lut[16];
	assign noise_ntsc_lut = '{
		11'h200, 11'h280, 11'h2A8, 11'h6EA,
		11'h4E4, 11'h674, 11'h630, 11'h730,
		11'h4AC, 11'h304, 11'h722, 11'h230,
		11'h213, 11'h782, 11'h006, 11'h014
	};

	logic [10:0] noise_timer;
	logic noise_clock;
	logic noise_out;

	assign ss_out[31:0] = {noise_clock, noise_timer, Period, Shift, ShortMode};

	always_ff @(posedge clk) begin
		if (aclk1_d) begin
			noise_timer <= {noise_timer[9:0], (noise_timer[10] ^ noise_timer[8]) | ~|noise_timer};

			if (noise_clock) begin
				noise_clock <= 0;
				noise_timer <= PAL ? noise_pal_lut[Period] : noise_ntsc_lut[Period];
				Shift <= {Shift[13:0], ~lock & ((Shift[14] ^ (ShortMode ? Shift[8] : Shift[13])) | ~|Shift)};
			end
		end

		if (aclk1) begin
			noise_out <= Shift[14];
			if (noise_timer == 'h400)
				noise_clock <= 1;
		end

		if (write && Addr == 2) begin
			ShortMode <= DIN[7];
			Period <= DIN[3:0];
		end

		// Reset clears the rate and the timer but keeps the mode and the shift register.
		if (reset) begin
			if (ss_load) begin
				ShortMode   <= ss_in[0];
				Shift       <= ss_in[15:1];
				noise_out   <= ss_in[15];
				Period      <= ss_in[19:16];
				noise_timer <= ss_in[30:20];
				noise_clock <= ss_in[31];
			end else begin
				Period      <= 0;
				noise_timer <= {8'd0, {3{aclk_overlap}}};
				noise_clock <= 0;
			end
		end

		if (cold_reset) begin
			ShortMode <= 0;
			Shift     <= 15'h7FFE;
		end
	end
endmodule

module DmcChan #(parameter [9:0] SSREG_INDEX_DMC1, parameter [9:0] SSREG_INDEX_DMC2)  (
	input  logic        MMC5,
	input  logic        clk,
	input  logic        aclk1,
	input  logic        aclk1_d,
	input  logic        step_ce,      // phase 1 that ends a fetch
	input  logic        reset,
	input  logic        cold_reset,
	input  logic        aclk_overlap,
	input  logic  [2:0] ain,
	input  logic  [7:0] DIN,
	input  logic        write,
	input  logic        dma_ack,      // 1 when DMC byte is on DmcData. DmcDmaRequested should go low.
	input  logic  [7:0] dma_data,     // Input data to DMC from memory.
	input  logic        PAL,
	input  logic        lock,         // test mode: hold the output counter
	output logic [15:0] dma_address,     // Address DMC wants to read
	output logic        irq,
	output logic  [6:0] Sample,
	output logic        dma_req,      // 1 when DMC wants DMA
	output logic  [7:0] buffer,       // sample buffer
	output logic        enable,
	// savestates
	input       [63:0]  SaveStateBus_Din,
	input       [ 9:0]  SaveStateBus_Adr,
	input               SaveStateBus_wren,
	input               SaveStateBus_rst,
	input               SaveStateBus_load,
	output      [63:0]  SaveStateBus_Dout
);
	// Savestates
	localparam SAVESTATE_MODULES    = 2;
	wire [63:0] SaveStateBus_wired_or[0:SAVESTATE_MODULES-1];
	assign SaveStateBus_Dout = SaveStateBus_wired_or[0] | SaveStateBus_wired_or[1];

	wire [63:0] SS_DMC1;
	wire [63:0] SS_DMC1_BACK;
	wire [63:0] SS_DMC2;
	wire [63:0] SS_DMC2_BACK;
	eReg_SavestateV #(SSREG_INDEX_DMC1, SSREG_DEFAULT_APU_DMC1) iREG_SAVESTATE_APU_DMC1 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[0], SS_DMC1_BACK, SS_DMC1);
	eReg_SavestateV #(SSREG_INDEX_DMC2, SSREG_DEFAULT_APU_DMC2) iREG_SAVESTATE_APU_DMC2 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[1], SS_DMC2_BACK, SS_DMC2);

	logic irq_enable;
	logic loop;                 // Looping enabled
	logic [3:0] frequency;           // Current value of frequency register
	logic [7:0] sample_address;  // Base address of sample
	logic [7:0] sample_length;      // Length of sample
	logic [11:0] bytes_remaining;      // 12 bits bytes left counter 0 - 4081.
	logic [7:0] sample_buffer;    // Next value to be loaded into shift reg

	logic [8:0] dmc_lsfr;
	logic [7:0] dmc_volume, dmc_volume_next;
	logic dmc_silence;
	logic have_buffer;
	logic [7:0] sample_shift;
	logic [2:0] dmc_bits; // Simply an 8 cycle counter.
	logic enable_1, enable_2, enable_3;

	logic [8:0] pal_pitch_lut[16];
	assign pal_pitch_lut = '{
		9'h1D7, 9'h067, 9'h0D9, 9'h143,
		9'h1E1, 9'h07B, 9'h05C, 9'h132,
		9'h04A, 9'h1A3, 9'h1CF, 9'h1CD,
		9'h02A, 9'h11C, 9'h11B, 9'h157
	};

	logic [8:0] ntsc_pitch_lut[16];
	assign ntsc_pitch_lut = '{
		9'h19D, 9'h0A2, 9'h185, 9'h1B6,
		9'h0EF, 9'h1F8, 9'h17C, 9'h117,
		9'h120, 9'h076, 9'h11E, 9'h13E,
		9'h162, 9'h123, 9'h0E3, 9'h0D5
	};

	assign Sample = dmc_volume[6:0];
	assign dma_req = ~have_buffer & enable_3;
	assign buffer = sample_buffer;
	logic dmc_clock;

	assign dma_address[15] = 1;

	logic reload_next;
	always_ff @(posedge clk) begin
		if (write) begin
			case (ain)
				0: begin  // $4010
						irq_enable <= DIN[7];
						loop <= DIN[6];
						frequency <= DIN[3:0];
						if (~DIN[7]) irq <= 0;
					end
				1: begin  // $4011 Applies immediately, can be overwritten before aclk1
						dmc_volume <= {MMC5 & DIN[7], DIN[6:0]};
					end
				2: begin  // $4012
						sample_address <= MMC5 ? 8'h00 : DIN[7:0];
					end
				3: begin  // $4013
						sample_length <= MMC5 ? 8'h00 : DIN[7:0];
					end
				5: begin // $4015
						irq <= 0;
						enable <= DIN[4];

						if (DIN[4] && ~enable) begin
							dma_address[14:0] <= {1'b1, sample_address[7:0], 6'h00};
							bytes_remaining <= {sample_length, 4'h0};
						end
					end
			endcase
		end

		if (aclk1_d) begin // Put cycle
			enable_1 <= enable;
			enable_2 <= enable_1;
			dmc_lsfr <= {dmc_lsfr[7:0], (dmc_lsfr[8] ^ dmc_lsfr[4]) | ~|dmc_lsfr};

			if (dmc_clock) begin
				dmc_clock <= 0;
				dmc_lsfr <= PAL ? pal_pitch_lut[frequency] : ntsc_pitch_lut[frequency];
				sample_shift <= {1'b0, sample_shift[7:1]};
				dmc_bits <= dmc_bits + 1'd1;

				// A byte fetched in the same cycle goes straight to the shift register and leaves
				// the buffer empty, so the channel asks for the next byte at once.
				if (&dmc_bits) begin
					dmc_silence <= ~(have_buffer | (dma_ack & ~MMC5));
					sample_shift <= (dma_ack & ~MMC5) ? dma_data : sample_buffer;
					have_buffer <= 0;
				end

				if (~dmc_silence && ~lock) begin
					if (~sample_shift[0]) begin
						if (|dmc_volume_next[6:1])
							dmc_volume[6:1] <= dmc_volume_next[6:1] - 1'd1;
					end else begin
						if(~&dmc_volume_next[6:1])
							dmc_volume[6:1] <= dmc_volume_next[6:1] + 1'd1;
					end
				end
			end

			// The data is technically clocked at phi2, but because of our implementation, to
			// ensure the right data is latched, we do it on the falling edge of phi2.
			if (dma_ack) begin
				have_buffer <= MMC5 | ~(dmc_clock & &dmc_bits);
				sample_buffer <= dma_data;
			end
		end

		// The address moves at the phase 1 that ends the fetch, never while it is still on the pins.
		if (step_ce && dma_ack) begin
			dma_address[14:0] <= dma_address[14:0] + 1'd1;
			if (|bytes_remaining)
				bytes_remaining <= bytes_remaining - 1'd1;
			else begin
				dma_address[14:0] <= {1'b1, sample_address[7:0], 6'h0};
				bytes_remaining <= {sample_length, 4'h0};
				// Looping only keeps the channel from stopping; it never re-enables it.
				if (~loop)
					enable <= 0;
				if (~loop & irq_enable)
					irq <= 1;
			end
		end

		// Volume adjustment is done on aclk1. Technically, the value written to 4011 is immediately
		// applied, but won't "stick" if it conflicts with a lsfr clocked do-adjust.
		if (aclk1) begin // Get cycle
			enable_1 <= enable;
			enable_3 <= enable_2;

			dmc_volume_next <= dmc_volume;

			if (dmc_lsfr == 9'h100) begin
				dmc_clock <= 1;
			end
		end

		if (reset) begin
			irq                     <= SS_DMC1[    0]; // 0;
			dmc_volume              <= SaveStateBus_load ? SS_DMC1[8:1] : {7'h0, dmc_volume[0]};
			dmc_volume_next         <= SS_DMC1[16: 9]; // {7'h0, dmc_volume[0]};
			sample_shift            <= SS_DMC1[24:17]; // 8'h0;
			bytes_remaining         <= SS_DMC1[36:25]; // 0;
			dmc_bits                <= SS_DMC1[39:37]; // 0;
			sample_buffer           <= SS_DMC1[47:40]; // 0;
			have_buffer             <= SS_DMC1[   48]; // 0;
			enable                  <= SS_DMC1[   49]; // 0;
			enable_1                <= SS_DMC1[   50]; // 0;
			enable_2                <= SS_DMC1[   51]; // 0;
			enable_3                <= SS_DMC1[   52]; // 0;
			dma_address[14:0]       <= SS_DMC2[14: 0]; // 15'h0000;
			if (SaveStateBus_load) begin
				dmc_lsfr       <= SS_DMC2[23:15]; // reset value handled seperate below
				loop           <= SS_DMC2[   24];
				frequency      <= SS_DMC2[28:25];
				irq_enable     <= SS_DMC2[   29];
				sample_address <= SS_DMC2[37:30];
				sample_length  <= SS_DMC2[45:38];
				dmc_clock      <= SS_DMC2[   46];
				dmc_silence    <= SS_DMC2[   47];
			end else begin
				dmc_lsfr <= {6'd0, {3{aclk_overlap}}};   // the overlap ripples three ones in
				dmc_clock <= 0;
				dmc_silence <= 1;
			end
		end

		if (cold_reset) begin
			dmc_lsfr <= 0;
			loop <= 0;
			frequency <= 0;
			irq_enable <= 0;
			dmc_volume <= 0;
			dmc_volume_next <= 0;
			sample_address <= 0;
			sample_length <= 0;
		end

	end

	assign SS_DMC1_BACK[    0] = irq;
	assign SS_DMC1_BACK[ 8: 1] = dmc_volume;
	assign SS_DMC1_BACK[16: 9] = dmc_volume_next;
	assign SS_DMC1_BACK[24:17] = sample_shift;
	assign SS_DMC1_BACK[36:25] = bytes_remaining;
	assign SS_DMC1_BACK[39:37] = dmc_bits;
	assign SS_DMC1_BACK[47:40] = sample_buffer;
	assign SS_DMC1_BACK[   48] = have_buffer;
	assign SS_DMC1_BACK[   49] = enable;
	assign SS_DMC1_BACK[   50] = enable_1;
	assign SS_DMC1_BACK[   51] = enable_2;
	assign SS_DMC1_BACK[   52] = enable_3;
	assign SS_DMC1_BACK[63:53] = 11'b0; // free to be used

	assign SS_DMC2_BACK[14: 0] = dma_address[14:0];
	assign SS_DMC2_BACK[23:15] = dmc_lsfr;
	assign SS_DMC2_BACK[   24] = loop;
	assign SS_DMC2_BACK[28:25] = frequency;
	assign SS_DMC2_BACK[   29] = irq_enable;
	assign SS_DMC2_BACK[37:30] = sample_address;
	assign SS_DMC2_BACK[45:38] = sample_length;
	assign SS_DMC2_BACK[   46] = dmc_clock;
	assign SS_DMC2_BACK[   47] = dmc_silence;
	assign SS_DMC2_BACK[63:48] = 16'b0; // free to be used

endmodule

module FrameCtr #(parameter [9:0] SSREG_INDEX_FCT) (
	input  logic clk,
	input  logic aclk1,
	input  logic aclk2,
	input  logic reset,
	input  logic cold_reset,
	input  logic aclk_overlap,
	input  logic write,
	input  logic read,
	input  logic write_ce,
	input  logic [7:0] din,
	input  logic [1:0] addr,
	input  logic PAL,
	input  logic MMC5,
	output logic irq,
	output logic irq_flag,
	output logic frame_half,
	output logic frame_quarter,
	// savestates
	input       [63:0]  SaveStateBus_Din,
	input       [ 9:0]  SaveStateBus_Adr,
	input               SaveStateBus_wren,
	input               SaveStateBus_rst,
	input               SaveStateBus_load,
	output      [63:0]  SaveStateBus_Dout
);

	// Savestates
	wire [63:0] SS_FCT;
	wire [63:0] SS_FCT_BACK;
	eReg_SavestateV #(SSREG_INDEX_FCT, SSREG_DEFAULT_APU_FCT) iREG_SAVESTATE_APU_FCT (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_Dout, SS_FCT_BACK, SS_FCT);

	// NTSC -- Confirmed
	// Binary Frame Value         Decimal  Cycle
	// 15'b001_0000_0110_0001,    04193    03713 -- Quarter
	// 15'b011_0110_0000_0011,    13827    07441 -- Half
	// 15'b010_1100_1101_0011,    11475    11170 -- 3 quarter
	// 15'b000_1010_0001_1111,    02591    14899 -- Reset w/o Seq/Interrupt
	// 15'b111_0001_1000_0101     29061    18625 -- Reset w/ seq

	// PAL -- from the 2A07 decode
	// Binary Frame Value         Decimal  Cycle
	// 15'b000_1111_1101_0010     04050    04156
	// 15'b110_0010_0001_1000     25112    08313
	// 15'b010_1100_0000_1010     11274    12469
	// 15'b000_1011_1110_1000     03048    16626
	// 15'b000_0010_0111_1101     00637    20782

	logic frame_reset;
	logic frame_interrupt_buffer;
	logic frame_int_disabled;
	logic FrameInterrupt;
	logic frame_irq, set_irq;
	logic FrameSeqMode_2;
	logic frame_reset_2;
	logic w4017_1, w4017_2;
	logic [14:0] frame;

	// Register 4017
	logic DisableFrameInterrupt;
	logic FrameSeqMode;

	assign frame_int_disabled = DisableFrameInterrupt | (write_ce && addr == 2'h3 && ~MMC5 && din[6]);
	// A $4015 read holds the line low for its cycle, even while the flag is being set.
	assign irq = FrameInterrupt && ~DisableFrameInterrupt && ~(addr == 2'h1 && read);
	assign irq_flag = frame_interrupt_buffer;

	// This is implemented from the original LSFR frame counter logic taken from the 2A03 netlists. The
	// PAL values are the 2A07's own PLA, decoded from its die.

	logic seq_mode;
	assign seq_mode = aclk1 ? FrameSeqMode : FrameSeqMode_2;

	logic frm_a, frm_b, frm_c, frm_d, frm_e;
	assign frm_a = (PAL ? 15'b000_1111_1101_0010 : 15'b001_0000_0110_0001) == frame;
	assign frm_b = (PAL ? 15'b110_0010_0001_1000 : 15'b011_0110_0000_0011) == frame;
	assign frm_c = (PAL ? 15'b010_1100_0000_1010 : 15'b010_1100_1101_0011) == frame;
	assign frm_d = (PAL ? 15'b000_1011_1110_1000 : 15'b000_1010_0001_1111) == frame && ~FrameSeqMode_2;
	assign frm_e = (PAL ? 15'b000_0010_0111_1101 : 15'b111_0001_1000_0101) == frame;

	assign set_irq = frm_d & ~FrameSeqMode;
	assign frame_reset = frm_d | frm_e | w4017_2;
	// In 5-step mode the counter clocks every cycle while reset is held.
	assign frame_half = (frm_b | frm_d | frm_e | (w4017_2 & seq_mode) | (reset & FrameSeqMode));
	assign frame_quarter = (frm_a | frm_b | frm_c | frm_d | frm_e | (w4017_2 & seq_mode) | (reset & FrameSeqMode));

	logic frame_interrupt_clear_pending;

	logic ripple;   // the overlap moves the first reload after reset one LFSR step on
	always_ff @(posedge clk) begin : apu_block
		// The priority of all these statements is important in which takes precident
		if (addr == 2'h1 && read)
			FrameInterrupt <= 0;

		if (set_irq) begin
			FrameInterrupt <= 1;
			frame_interrupt_buffer <= 1;
		end

		if (aclk1) begin // Get cycle
			frame <= frame_reset_2 ? {14'h3FFF, ~ripple} : {frame[13:0], ((frame[14] ^ frame[13]) | ~|frame)};
			if (~frame_reset_2) ripple <= 0;
			w4017_2 <= w4017_1;
			w4017_1 <= 0;
			FrameSeqMode_2 <= FrameSeqMode;
			frame_reset_2 <= 0;
			if (~FrameInterrupt) frame_interrupt_buffer <= 0;
		end

		if (aclk2 & frame_reset)
			frame_reset_2 <= 1;

		if (frame_int_disabled) begin
			FrameInterrupt <= 0;
		end

		if (write_ce && addr == 3 && ~MMC5) begin  // Register $4017
			FrameSeqMode <= din[7];
			DisableFrameInterrupt <= din[6];
			// A write in the cycle after a reset was queued is absorbed by that reset.
			if (~(w4017_2 & aclk2))
				w4017_1 <= 1;
		end

		if (reset) begin
			ripple                 <= aclk_overlap & ~SaveStateBus_load;
			frame                  <= SS_FCT[14:0]; // 15'h7FFF;
			FrameInterrupt         <= SS_FCT[  15]; // 0;
			frame_interrupt_buffer <= SS_FCT[  16]; // 0;
			w4017_1                <= SS_FCT[  17]; // 0;
			w4017_2                <= SS_FCT[  18]; // 0;
			if (SaveStateBus_load) begin
				FrameSeqMode <= SS_FCT[20];
				DisableFrameInterrupt <= SS_FCT[19];
			end else begin
				w4017_2 <= 1; // Reset restarts the sequence every cycle, as a $4017 write would
			end
			FrameSeqMode_2         <= SS_FCT[  21]; // 0;
			frame_reset_2          <= SS_FCT[  22]; // 0;

			if (cold_reset) begin
				FrameSeqMode <= 0; // Don't reset these on warm reset
				DisableFrameInterrupt <= 0;
			end
		end
	end

	assign SS_FCT_BACK[14: 0] = frame;
	assign SS_FCT_BACK[   15] = FrameInterrupt;
	assign SS_FCT_BACK[   16] = frame_interrupt_buffer;
	assign SS_FCT_BACK[   17] = w4017_1;
	assign SS_FCT_BACK[   18] = w4017_2;
	assign SS_FCT_BACK[   19] = DisableFrameInterrupt;
	assign SS_FCT_BACK[   20] = FrameSeqMode;
	assign SS_FCT_BACK[   21] = FrameSeqMode_2;
	assign SS_FCT_BACK[   22] = frame_reset_2;
	assign SS_FCT_BACK[63:23] = 41'b0; // free to be used

endmodule

module APU #(parameter [9:0] SSREG_INDEX_TOP, parameter [9:0] SSREG_INDEX_DMC1, parameter [9:0] SSREG_INDEX_DMC2, parameter [9:0] SSREG_INDEX_FCT,
	parameter [9:0] SSREG_INDEX_CH1, parameter [9:0] SSREG_INDEX_CH2, parameter [9:0] SSREG_INDEX_CH3, parameter [9:0] SSREG_INDEX_CH4, parameter [9:0] SSREG_INDEX_CH5)
(
	input  logic        MMC5,
	input  logic        clk,
	input  logic        PHI2,
	input  logic        ce,
	input  logic        cpu_phi1,       // CPU core phase 1
	input  logic        reset,
	input  logic        cold_reset,
	input  logic        aclk_overlap,   // a PHI1 release cut ACLK2 short while ACLK1 was high
	input  logic        allow_us,       // Set to 1 to allow ultrasonic frequencies
	input  logic        PAL,
	input  logic  [4:0] ADDR,           // APU Address Line
	input  logic  [7:0] DIN,            // Data to APU
	input  logic        RW,
	input  logic        CS,
	input  logic        DBG,            // 2A03G test mode: $4018-$401A readers and $401A writes
	input  logic  [4:0] audio_channels, // Enabled audio channels
	input  logic  [7:0] DmaData,        // Input data to DMC from memory.
	input  logic        get_or_put,
	input  logic        DmaAck,         // 1 when DMC byte is on DmcData. DmcDmaRequested should go low.
	output logic  [7:0] DOUT,           // Data from APU
	output logic [15:0] Sample,
	output logic        DmaReq,         // 1 when DMC wants DMA
	output logic  [7:0] DmcBuffer,      // DMC sample buffer
	output logic [15:0] DmaAddr,        // Address DMC wants to read
	output logic        IRQ,            // IRQ asserted high == asserted
	output logic        get_ce,         // Clock enable for a get cycle
	output logic        put_ce,         // Clock enable for a put cycle
	// savestates
	input       [63:0]  SaveStateBus_Din,
	input       [ 9:0]  SaveStateBus_Adr,
	input               SaveStateBus_wren,
	input               SaveStateBus_rst,
	input               SaveStateBus_load,
	output      [63:0]  SaveStateBus_Dout
);


	// Savestates
	localparam SAVESTATE_MODULES    = 8;
	wire [63:0] SaveStateBus_wired_or[0:SAVESTATE_MODULES-1];
	assign SaveStateBus_Dout = SaveStateBus_wired_or[0] | SaveStateBus_wired_or[1] | SaveStateBus_wired_or[2] | SaveStateBus_wired_or[3] |
		SaveStateBus_wired_or[4] | SaveStateBus_wired_or[5] | SaveStateBus_wired_or[6] | SaveStateBus_wired_or[7];

	wire [63:0] SS_APU;
	wire [63:0] SS_APU_BACK;
	eReg_SavestateV #(SSREG_INDEX_TOP, SSREG_DEFAULT_APU_TOP) iREG_SAVESTATE_APU_TOP (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[0], SS_APU_BACK, SS_APU);

	// Square, triangle and noise state, packed back to back across five registers
	logic [74:0] sq1_ss, sq2_ss;
	logic [84:0] tri_ss;
	logic [66:0] noi_ss;
	wire [319:0] SS_CHAN;
	// The MMC5 has no triangle, noise or sweep; their saved bits stay zero there so they trim away
	localparam [74:0] SQ_NO_SWEEP = {{61{1'b1}}, 12'd0, 2'b11};
	wire [319:0] chan_keep    = MMC5 ? {170'd0, SQ_NO_SWEEP, SQ_NO_SWEEP} : {320{1'b1}};
	wire [319:0] SS_CHAN_BACK = {18'd0, noi_ss, tri_ss, sq2_ss, sq1_ss} & chan_keep;
	wire [319:0] SS_CHAN_IN   = SS_CHAN & chan_keep;
	eReg_SavestateV #(SSREG_INDEX_CH1, SSREG_DEFAULT_APU_CH1) iREG_SAVESTATE_APU_CH1 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[3], SS_CHAN_BACK[ 63:  0], SS_CHAN[ 63:  0]);
	eReg_SavestateV #(SSREG_INDEX_CH2, SSREG_DEFAULT_APU_CH2) iREG_SAVESTATE_APU_CH2 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[4], SS_CHAN_BACK[127: 64], SS_CHAN[127: 64]);
	eReg_SavestateV #(SSREG_INDEX_CH3, SSREG_DEFAULT_APU_CH3) iREG_SAVESTATE_APU_CH3 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[5], SS_CHAN_BACK[191:128], SS_CHAN[191:128]);
	eReg_SavestateV #(SSREG_INDEX_CH4, SSREG_DEFAULT_APU_CH4) iREG_SAVESTATE_APU_CH4 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[6], SS_CHAN_BACK[255:192], SS_CHAN[255:192]);
	eReg_SavestateV #(SSREG_INDEX_CH5, SSREG_DEFAULT_APU_CH5) iREG_SAVESTATE_APU_CH5 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[7], SS_CHAN_BACK[319:256], SS_CHAN[319:256]);


	logic [7:0] len_counter_lut[32];
	assign len_counter_lut = '{
		8'h09, 8'hFD, 8'h13, 8'h01,
		8'h27, 8'h03, 8'h4F, 8'h05,
		8'h9F, 8'h07, 8'h3B, 8'h09,
		8'h0D, 8'h0B, 8'h19, 8'h0D,
		8'h0B, 8'h0F, 8'h17, 8'h11,
		8'h2F, 8'h13, 8'h5F, 8'h15,
		8'hBF, 8'h17, 8'h47, 8'h19,
		8'h0F, 8'h1B, 8'h1F, 8'h1D
	};

	logic [7:0] lc_load;
	assign lc_load = len_counter_lut[DIN[7:3]];

	// APU reads and writes happen at Phi2 of the 6502 core. Note: Not M2.
	logic read, read_old;
	logic write, write_ce, write_old;
	logic phi2_old, phi2_ce;

	assign read = RW & CS;
	assign write = ~RW & CS;
	assign phi2_ce = PHI2 & ~phi2_old;
	assign write_ce = write & phi2_ce;

	// The APU has four primary clocking events that take place:
	// aclk1    -- Aligned with CPU phi1, but every other cpu tick. This drives the majority of the APU
	// aclk1_d  -- Aclk1, except delayed by 1 cpu cycle exactly. Drives he half/quarter signals and len counter
	// aclk2    -- Aligned with CPU phi2, also every other frame
	// write    -- Happens on CPU phi2 (Not M2!). Most of these are latched by one of the above clocks.
	logic aclk1, aclk2, aclk1_delayed, phi1;
	assign aclk1 = ce & get_or_put;          // Defined as the cpu tick when the frame counter increases
	assign aclk2 = phi2_ce & ~get_or_put;    // Tick on odd cycles, not 50% duty cycle so it covers 2 cpu cycles
	assign aclk1_delayed = ce & ~get_or_put; // Ticks 1 cpu cycle after frame counter
	assign phi1 = ce;

	assign get_ce = aclk1;
	assign put_ce = aclk1_delayed;

	logic [4:0] Enabled;
	logic [3:0] Sq1Sample,Sq2Sample,TriSample,NoiSample;
	logic [6:0] DmcSample;
	logic DmcIrq;
	logic IsDmcActive;

	logic irq_flag;
	logic frame_irq;
	logic lock, w401a;

	// Generate internal memory write signals
	logic ApuMW0, ApuMW1, ApuMW2, ApuMW3, ApuMW4, ApuMW5;
	assign ApuMW0 = ADDR[4:2]==0; // SQ1
	assign ApuMW1 = ADDR[4:2]==1; // SQ2
	assign ApuMW2 = ADDR[4:2]==2; // TRI
	assign ApuMW3 = ADDR[4:2]==3; // NOI
	assign ApuMW4 = ADDR[4:2]==4 || ADDR[4:0]==5'b10101; // DMC
	assign ApuMW5 = ADDR[4:2]==5; // Control registers

	logic Sq1NonZero, Sq2NonZero, TriNonZero, NoiNonZero;
	logic ClkE, ClkL;

	logic [4:0] enabled_buffer, enabled_buffer_1;
	assign Enabled = aclk1 ? enabled_buffer : enabled_buffer_1;

	assign SS_APU_BACK[ 4: 0]    = enabled_buffer;
	assign SS_APU_BACK[ 9: 5]    = enabled_buffer_1;
	assign SS_APU_BACK[   10]    = phi2_old;
	assign SS_APU_BACK[   11]    = lock;
	assign SS_APU_BACK[63:12]     = 52'b0; // free to be used

	always_ff @(posedge clk) begin
		phi2_old <= PHI2;

		if (aclk1) begin
			enabled_buffer_1 <= enabled_buffer;
		end

		if (ApuMW5 && write && ADDR[1:0] == 1) begin
			enabled_buffer <= DIN[4:0]; // Register $4015
		end

		if (reset) begin
			enabled_buffer   <= SS_APU[ 4: 0]; // 0;
			enabled_buffer_1 <= SS_APU[ 9: 5]; // 0;
			phi2_old         <= SS_APU[   10]; // 0;
		end
	end

	// Test mode $401A write: D7 locks every channel's output, D4-D0 load the triangle step.
	// Only reset clears the lock.
	assign w401a = DBG && write && ADDR == 5'h1A;

	always_ff @(posedge clk) begin
		if (reset)
			lock <= SS_APU[11] & ~MMC5;
		else if (w401a)
			lock <= DIN[7];
	end

	logic frame_quarter, frame_half;
	assign ClkE = (frame_quarter & aclk1_delayed);
	assign ClkL = (frame_half & aclk1_delayed);

	// Generate bus output. Test mode reads $4018-$401A as the channel outputs; $401A D7 is undriven.
	logic [3:0] TriLevel;
	logic [7:0] status, test_out;
	assign status = {DmcIrq, irq_flag, 1'b0, IsDmcActive, NoiNonZero, TriNonZero, Sq2NonZero, Sq1NonZero};
	assign test_out = ADDR[1:0] == 2'd0 ? {Sq2Sample, Sq1Sample} :
		ADDR[1:0] == 2'd1 ? {NoiSample, TriLevel} : {1'b0, DmcSample};
	assign DOUT = (DBG && ADDR[4:3] == 2'b11) ? test_out : status;

	assign IRQ = frame_irq || DmcIrq;

	// Generate each channel
	SquareChan Squ1 (
		.MMC5         (MMC5),
		.clk          (clk),
		.ce           (ce),
		.aclk1        (aclk1),
		.aclk1_d      (aclk1_delayed),
		.reset        (reset),
		.cold_reset   (cold_reset),
		.allow_us     (allow_us),
		.sq2          (1'b0),
		.Addr         (ADDR[1:0]),
		.DIN          (DIN),
		.write        (ApuMW0 && write),
		.lc_load      (lc_load),
		.LenCtr_Clock (ClkL),
		.Env_Clock    (ClkE),
		.get_or_put   (get_or_put),
		.Enabled      (Enabled[0]),
		.lock         (lock),
		.Sample       (Sq1Sample),
		.IsNonZero    (Sq1NonZero),
		.ss_load      (SaveStateBus_load),
		.ss_in        (SS_CHAN_IN[74:0]),
		.ss_out       (sq1_ss)
	);

	SquareChan Squ2 (
		.MMC5         (MMC5),
		.clk          (clk),
		.ce           (ce),
		.aclk1        (aclk1),
		.aclk1_d      (aclk1_delayed),
		.reset        (reset),
		.cold_reset   (cold_reset),
		.sq2          (1'b1),
		.Addr         (ADDR[1:0]),
		.DIN          (DIN),
		.write        (ApuMW1 && write),
		.lc_load      (lc_load),
		.LenCtr_Clock (ClkL),
		.Env_Clock    (ClkE),
		.get_or_put   (get_or_put),
		.Enabled      (Enabled[1]),
		.lock         (lock),
		.Sample       (Sq2Sample),
		.IsNonZero    (Sq2NonZero),
		.ss_load      (SaveStateBus_load),
		.ss_in        (SS_CHAN_IN[149:75]),
		.ss_out       (sq2_ss)
	);

	TriangleChan Tri (
		.clk          (clk),
		.phi2         (phi2_ce),
		.aclk1        (aclk1),
		.aclk1_d      (aclk1_delayed),
		.reset        (reset),
		.cold_reset   (cold_reset),
		.allow_us     (allow_us),
		.Addr         (ADDR[1:0]),
		.DIN          (DIN),
		.write        (ApuMW2 && write),
		.lc_load      (lc_load),
		.LenCtr_Clock (ClkL),
		.LinCtr_Clock (ClkE),
		.Enabled      (Enabled[2]),
		.lock         (lock),
		.step_load    (w401a),
		.Sample       (TriSample),
		.Level        (TriLevel),
		.IsNonZero    (TriNonZero),
		.ss_load      (SaveStateBus_load & ~MMC5),
		.ss_in        (SS_CHAN_IN[234:150]),
		.ss_out       (tri_ss)
	);

	NoiseChan Noi (
		.clk          (clk),
		.ce           (ce),
		.aclk1        (aclk1),
		.aclk1_d      (aclk1_delayed),
		.reset        (reset),
		.cold_reset   (cold_reset),
		.aclk_overlap   (aclk_overlap),
		.Addr         (ADDR[1:0]),
		.DIN          (DIN),
		.PAL          (PAL),
		.write        (ApuMW3 && write),
		.lc_load      (lc_load),
		.LenCtr_Clock (ClkL),
		.Env_Clock    (ClkE),
		.Enabled      (Enabled[3]),
		.lock         (lock),
		.Sample       (NoiSample),
		.IsNonZero    (NoiNonZero),
		.ss_load      (SaveStateBus_load & ~MMC5),
		.ss_in        (SS_CHAN_IN[301:235]),
		.ss_out       (noi_ss)
	);

	DmcChan Dmc (
		.MMC5        (MMC5),
		.clk         (clk),
		.aclk1       (aclk1),
		.aclk1_d     (aclk1_delayed),
		.step_ce     (MMC5 ? aclk1_delayed : cpu_phi1),
		.reset       (reset),
		.cold_reset  (cold_reset),
		.aclk_overlap  (aclk_overlap),
		.ain         (ADDR[2:0]),
		.DIN         (DIN),
		.write       (write & ApuMW4),
		.dma_ack     (DmaAck),
		.dma_data    (DmaData),
		.PAL         (PAL),
		.lock        (lock),
		.dma_address (DmaAddr),
		.irq         (DmcIrq),
		.Sample      (DmcSample),
		.dma_req     (DmaReq),
		.buffer      (DmcBuffer),
		.enable      (IsDmcActive),
		// savestates
		.SaveStateBus_Din  (SaveStateBus_Din ),
		.SaveStateBus_Adr  (SaveStateBus_Adr ),
		.SaveStateBus_wren (SaveStateBus_wren),
		.SaveStateBus_rst  (SaveStateBus_rst ),
		.SaveStateBus_load (SaveStateBus_load ),
		.SaveStateBus_Dout (SaveStateBus_wired_or[1])
	);
	defparam Dmc.SSREG_INDEX_DMC1 = SSREG_INDEX_DMC1;
	defparam Dmc.SSREG_INDEX_DMC2 = SSREG_INDEX_DMC2;

	APUMixer mixer (
		.square1      (Sq1Sample),
		.square2      (Sq2Sample),
		.noise        (NoiSample),
		.triangle     (TriSample),
		.dmc          (DmcSample),
		.sample       (Sample)
	);

	FrameCtr frame_counter (
		.clk          (clk),
		.aclk1        (aclk1),
		.aclk2        (aclk2),
		.reset        (reset),
		.cold_reset   (cold_reset),
		.aclk_overlap   (aclk_overlap),
		.write        (ApuMW5 & write),
		.read         (ApuMW5 & read),
		.write_ce     (ApuMW5 & write_ce),
		.addr         (ADDR[1:0]),
		.din          (DIN),
		.PAL          (PAL),
		.MMC5         (MMC5),
		.irq          (frame_irq),
		.irq_flag     (irq_flag),
		.frame_half   (frame_half),
		.frame_quarter(frame_quarter),
		// savestates
		.SaveStateBus_Din  (SaveStateBus_Din ),
		.SaveStateBus_Adr  (SaveStateBus_Adr ),
		.SaveStateBus_wren (SaveStateBus_wren),
		.SaveStateBus_rst  (SaveStateBus_rst ),
		.SaveStateBus_load (SaveStateBus_load ),
		.SaveStateBus_Dout (SaveStateBus_wired_or[2])
	);
	defparam frame_counter.SSREG_INDEX_FCT = SSREG_INDEX_FCT;

endmodule

// Mixer tables follow the nonlinear DAC formula. The triangle, noise and DMC sum is
// indexed at two steps per DMC level, so every DMC step is equal. Checked against the
// apu_mixer tests, which cancel each channel with an inverted DMC wave.

module APUMixer (
	input  logic  [3:0] square1,
	input  logic  [3:0] square2,
	input  logic  [3:0] triangle,
	input  logic  [3:0] noise,
	input  logic  [6:0] dmc,
	output logic [15:0] sample
);

logic [15:0] pulse_lut[32];
assign pulse_lut = '{
	16'h0000, 16'h02C7, 16'h057C, 16'h0821, 16'h0AB6, 16'h0D3C, 16'h0FB3, 16'h121C,
	16'h1477, 16'h16C5, 16'h1905, 16'h1B3A, 16'h1D62, 16'h1F7E, 16'h218F, 16'h2395,
	16'h2591, 16'h2782, 16'h2969, 16'h2B46, 16'h2D1A, 16'h2EE5, 16'h30A7, 16'h3260,
	16'h3411, 16'h35BA, 16'h375A, 16'h38F4, 16'h3A85, 16'h3C10, 16'h3D93, 16'h0000
};

logic [6:0] tri_lut[16];
assign tri_lut = '{
	7'h00, 7'h06, 7'h0B, 7'h11, 7'h16, 7'h1C, 7'h21, 7'h27,
	7'h2C, 7'h32, 7'h37, 7'h3D, 7'h42, 7'h48, 7'h4D, 7'h53
};

logic [5:0] noise_lut[16];
assign noise_lut = '{
	6'h00, 6'h04, 6'h07, 6'h0B, 6'h0F, 6'h12, 6'h16, 6'h1A,
	6'h1E, 6'h21, 6'h25, 6'h29, 6'h2C, 6'h30, 6'h34, 6'h37
};

logic [15:0] mix_lut[512];
assign mix_lut = '{
	16'h0000, 16'h00D7, 16'h01AD, 16'h0281, 16'h0355, 16'h0428, 16'h04FA, 16'h05CC,
	16'h069C, 16'h076B, 16'h083A, 16'h0907, 16'h09D4, 16'h0AA0, 16'h0B6B, 16'h0C35,
	16'h0CFE, 16'h0DC6, 16'h0E8E, 16'h0F55, 16'h101A, 16'h10DF, 16'h11A3, 16'h1267,
	16'h1329, 16'h13EB, 16'h14AC, 16'h156C, 16'h162B, 16'h16EA, 16'h17A7, 16'h1864,
	16'h1920, 16'h19DC, 16'h1A96, 16'h1B50, 16'h1C09, 16'h1CC2, 16'h1D79, 16'h1E30,
	16'h1EE6, 16'h1F9B, 16'h2050, 16'h2104, 16'h21B7, 16'h2269, 16'h231B, 16'h23CC,
	16'h247C, 16'h252C, 16'h25DB, 16'h2689, 16'h2737, 16'h27E3, 16'h2890, 16'h293B,
	16'h29E6, 16'h2A90, 16'h2B39, 16'h2BE2, 16'h2C8A, 16'h2D32, 16'h2DD9, 16'h2E7F,
	16'h2F24, 16'h2FC9, 16'h306D, 16'h3111, 16'h31B4, 16'h3256, 16'h32F8, 16'h3399,
	16'h343A, 16'h34DA, 16'h3579, 16'h3618, 16'h36B6, 16'h3753, 16'h37F0, 16'h388D,
	16'h3928, 16'h39C3, 16'h3A5E, 16'h3AF8, 16'h3B91, 16'h3C2A, 16'h3CC3, 16'h3D5A,
	16'h3DF1, 16'h3E88, 16'h3F1E, 16'h3FB4, 16'h4048, 16'h40DD, 16'h4171, 16'h4204,
	16'h4297, 16'h4329, 16'h43BB, 16'h444C, 16'h44DD, 16'h456D, 16'h45FC, 16'h468B,
	16'h471A, 16'h47A8, 16'h4836, 16'h48C3, 16'h494F, 16'h49DB, 16'h4A67, 16'h4AF2,
	16'h4B7D, 16'h4C07, 16'h4C90, 16'h4D19, 16'h4DA2, 16'h4E2A, 16'h4EB2, 16'h4F39,
	16'h4FC0, 16'h5046, 16'h50CC, 16'h5151, 16'h51D6, 16'h525A, 16'h52DE, 16'h5362,
	16'h53E5, 16'h5467, 16'h54E9, 16'h556B, 16'h55EC, 16'h566D, 16'h56EE, 16'h576D,
	16'h57ED, 16'h586C, 16'h58EB, 16'h5969, 16'h59E7, 16'h5A64, 16'h5AE1, 16'h5B5D,
	16'h5BD9, 16'h5C55, 16'h5CD0, 16'h5D4B, 16'h5DC6, 16'h5E40, 16'h5EB9, 16'h5F33,
	16'h5FAB, 16'h6024, 16'h609C, 16'h6114, 16'h618B, 16'h6202, 16'h6278, 16'h62EE,
	16'h6364, 16'h63D9, 16'h644E, 16'h64C3, 16'h6537, 16'h65AB, 16'h661E, 16'h6691,
	16'h6704, 16'h6776, 16'h67E8, 16'h685A, 16'h68CB, 16'h693C, 16'h69AC, 16'h6A1C,
	16'h6A8C, 16'h6AFC, 16'h6B6B, 16'h6BD9, 16'h6C48, 16'h6CB6, 16'h6D23, 16'h6D91,
	16'h6DFE, 16'h6E6A, 16'h6ED7, 16'h6F43, 16'h6FAE, 16'h7019, 16'h7084, 16'h70EF,
	16'h7159, 16'h71C3, 16'h722D, 16'h7296, 16'h72FF, 16'h7368, 16'h73D0, 16'h7438,
	16'h74A0, 16'h7507, 16'h756E, 16'h75D5, 16'h763C, 16'h76A2, 16'h7708, 16'h776D,
	16'h77D2, 16'h7837, 16'h789C, 16'h7900, 16'h7964, 16'h79C8, 16'h7A2B, 16'h7A8E,
	16'h7AF1, 16'h7B53, 16'h7BB6, 16'h7C18, 16'h7C79, 16'h7CDB, 16'h7D3C, 16'h7D9C,
	16'h7DFD, 16'h7E5D, 16'h7EBD, 16'h7F1D, 16'h7F7C, 16'h7FDB, 16'h803A, 16'h8098,
	16'h80F6, 16'h8154, 16'h81B2, 16'h820F, 16'h826D, 16'h82C9, 16'h8326, 16'h8382,
	16'h83DE, 16'h843A, 16'h8496, 16'h84F1, 16'h854C, 16'h85A7, 16'h8601, 16'h865C,
	16'h86B6, 16'h870F, 16'h8769, 16'h87C2, 16'h881B, 16'h8874, 16'h88CC, 16'h8924,
	16'h897C, 16'h89D4, 16'h8A2B, 16'h8A83, 16'h8AD9, 16'h8B30, 16'h8B87, 16'h8BDD,
	16'h8C33, 16'h8C89, 16'h8CDE, 16'h8D33, 16'h8D89, 16'h8DDD, 16'h8E32, 16'h8E86,
	16'h8EDA, 16'h8F2E, 16'h8F82, 16'h8FD5, 16'h9028, 16'h907B, 16'h90CE, 16'h9121,
	16'h9173, 16'h91C5, 16'h9217, 16'h9268, 16'h92BA, 16'h930B, 16'h935C, 16'h93AD,
	16'h93FD, 16'h944D, 16'h949E, 16'h94ED, 16'h953D, 16'h958C, 16'h95DC, 16'h962B,
	16'h967A, 16'h96C8, 16'h9716, 16'h9765, 16'h97B3, 16'h9800, 16'h984E, 16'h989B,
	16'h98E8, 16'h9935, 16'h9982, 16'h99CF, 16'h9A1B, 16'h9A67, 16'h9AB3, 16'h9AFF,
	16'h9B4A, 16'h9B96, 16'h9BE1, 16'h9C2C, 16'h9C76, 16'h9CC1, 16'h9D0B, 16'h9D56,
	16'h9DA0, 16'h9DE9, 16'h9E33, 16'h9E7C, 16'h9EC6, 16'h9F0F, 16'h9F57, 16'h9FA0,
	16'h9FE8, 16'hA031, 16'hA079, 16'hA0C1, 16'hA109, 16'hA150, 16'hA197, 16'hA1DF,
	16'hA226, 16'hA26C, 16'hA2B3, 16'hA2FA, 16'hA340, 16'hA386, 16'hA3CC, 16'hA412,
	16'hA457, 16'hA49D, 16'hA4E2, 16'hA527, 16'hA56C, 16'hA5B1, 16'hA5F5, 16'hA639,
	16'hA67E, 16'hA6C2, 16'hA706, 16'hA749, 16'hA78D, 16'hA7D0, 16'hA813, 16'hA856,
	16'hA899, 16'hA8DC, 16'hA91F, 16'hA961, 16'hA9A3, 16'hA9E5, 16'hAA27, 16'hAA69,
	16'hAAAA, 16'hAAEC, 16'hAB2D, 16'hAB6E, 16'hABAF, 16'hABF0, 16'hAC31, 16'hAC71,
	16'hACB1, 16'hACF1, 16'hAD31, 16'hAD71, 16'hADB1, 16'hADF1, 16'hAE30, 16'hAE6F,
	16'hAEAE, 16'hAEED, 16'hAF2C, 16'hAF6B, 16'hAFA9, 16'hAFE7, 16'hB026, 16'hB064,
	16'hB0A2, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000,
	16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000, 16'h0000
};

wire [4:0] squares = square1 + square2;
wire [15:0] ch1 = pulse_lut[squares];
wire [8:0] mix = tri_lut[triangle] + noise_lut[noise] + {1'b0, dmc, 1'b0};
wire [15:0] ch2 = mix_lut[mix];

assign sample = ch1 + ch2;

endmodule
