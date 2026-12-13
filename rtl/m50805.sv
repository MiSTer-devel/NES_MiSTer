// Mitsubishi M50805 PARCOR speech synthesizer, 22-pin package.
//
// XIN is the enable pair ce_f / ce_r (falling and rising CLK). The part's mask contents come from
// outside: the 960-byte parameter ROM behind rom_addr / rom_data, the 312-byte decoding ROM through
// drom_wr, and the phrase start bytes of the preset matrix on start_bytes.
//
// Timing, in XIN clocks from the first DREQ of a phrase (a falling CLK edge):
//   frame f starts at 12800 f; fields at 0, 120, 252, ..., 1160, one bit every 4 clocks
//   DREQ is high 1.5 clocks per bit; PWM sample n starts at 16.5 + 64 n
//   the sample for PWM slot n+1 is computed at clocks 17 + 64 n to 46 + 64 n
//   BUSY falls 90 clocks before the end of the end frame

module m50805
	import m50805_pkg::*;
#(
	parameter int START_DELAY = 13400, // BUSY rise to first DREQ
	parameter int BUSY_DELAY  = 5      // /SYNC fall to BUSY rise
) (
	input  logic       clk,
	input  logic       ce_f,      // XIN falling edge
	input  logic       ce_r,      // XIN rising edge

	input  logic       reset_n,   // /RESET
	input  logic       ce_n,      // /CE
	input  logic       ms0,
	input  logic       ms1,
	input  logic       sync_n,    // /SYNC
	input  logic       d0_n,      // /D0
	input  logic       d1_n,      // /D1
	input  logic       d2_dtin,   // /D2 in microcomputer mode, DTIN in external memory mode
	output logic       busy,
	output logic       dreq_test,
	output logic       da0,       // low for the positive sample width
	output logic       da1,       // low for the negative sample width

	output logic [9:0] rom_addr,  // parameter ROM
	input  logic [7:0] rom_data,
	input  logic       drom_wr,   // decoding ROM contents
	input  logic [8:0] drom_waddr,
	input  logic [7:0] drom_wdata,
	input  logic [79:0] start_bytes, // start byte of phrases 7..0, phrase = ~{/D2, /D1, /D0}

	input  logic       ss_load,   // take ss_din as the whole chip state
	input  logic [SS_BITS-1:0] ss_din,
	output logic [SS_BITS-1:0] ss_dout
);

// ---------------------------------------------------------------------------------------------
// Synthesis constants

// Noise register at the first synthesis slot, internal and external playback
localparam logic [12:0] NOISE_SEED_INT = 13'b1011010001101;
localparam logic [12:0] NOISE_SEED_EXT = 13'b1111111111101;
localparam int NOISE_GAIN_POS = 2;    // noise input is E times the gain for the noise bit
localparam int NOISE_GAIN_NEG = -14;
localparam int PULSE_GAIN     = 4;     // voiced impulse is E times this

// K codes whose table value is zero; every phrase starts from E = 0, P = 0 and K = 0
localparam logic [7:0][5:0] K_ZERO = {6'd3, 6'd7, 6'd6, 6'd8, 6'd7, 6'd8, 6'd14, 6'd38};

// Slot within each 25-slot step at which E, P and K1..K8 move
function automatic logic [4:0] update_phase(input logic [3:0] j);
	case (j)
		4'd0:    update_phase = 5'd3;
		4'd1:    update_phase = 5'd16;
		default: update_phase = {j[3:0], 1'b0} + 5'd2;   // K1..K8 at 6, 8, ..., 20
	endcase
endfunction

// Shift toward the target at steps 1..7; step 0 loads the previous row exactly
function automatic logic [1:0] step_shift(input logic [2:0] step);
	case (step)
		3'd1, 3'd2, 3'd3: step_shift = 2'd3;
		3'd4, 3'd5, 3'd6: step_shift = 2'd2;
		default:          step_shift = 2'd1;
	endcase
endfunction

// Lattice products: floor shift after a bias of -1, on forward products only when K is negative
// and on every backward product
function automatic logic signed [12:0] kmul_fwd(input logic signed [7:0] k, input logic signed [11:0] v);
	logic signed [20:0] p;
	p = 21'(k * v) - 21'(k < 0);
	kmul_fwd = 13'(p >>> 7);
endfunction

function automatic logic signed [12:0] kmul_back(input logic signed [7:0] k, input logic signed [11:0] v);
	logic signed [20:0] p;
	p = 21'(k * v) - 21'sd1;
	kmul_back = 13'(p >>> 7);
endfunction

// Stage sums wrap to 12 bits
/* verilator lint_off UNUSEDSIGNAL */
function automatic logic signed [11:0] wrap12(input logic signed [13:0] v);
	wrap12 = 12'(v);
endfunction
/* verilator lint_on UNUSEDSIGNAL */

// PWM width is the sample magnitude shifted down by 3, limited to 63
function automatic logic signed [6:0] pwm_width(input logic signed [11:0] v);
	logic [11:0] mag;
	mag = v < 0 ? 12'(13'sd0 - 13'(v)) >> 3 : 12'(v) >> 3;
	if (mag > 12'd63) mag = 12'd63;
	pwm_width = v < 0 ? 7'sd0 - 7'(mag) : 7'(mag);
endfunction

regs_t r;
assign ss_dout  = r;
assign rom_addr = r.rom_a;

// ---------------------------------------------------------------------------------------------
// Control: mode, start, frame timer, BUSY

wire mode_mcu = ~ms0 & ~ms1;    // microcomputer control
wire mode_ext = ~ms0 &  ms1;    // external memory
wire run_ok   = reset_n & ~ce_n & (mode_mcu | mode_ext);


assign busy = r.busy_r | ce_n;

// ---------------------------------------------------------------------------------------------
// Serial input: field sequencer and parameter RAM

// Field start offsets and widths: energy, short flag + pitch, K1..K8
function automatic logic [10:0] field_offset(input logic [3:0] f);
	case (f)
		4'd0: field_offset = 11'd0;    4'd1: field_offset = 11'd120;
		4'd2: field_offset = 11'd252;  4'd3: field_offset = 11'd380;
		4'd4: field_offset = 11'd516;  4'd5: field_offset = 11'd644;
		4'd6: field_offset = 11'd772;  4'd7: field_offset = 11'd900;
		4'd8: field_offset = 11'd1028; default: field_offset = 11'd1160;
	endcase
endfunction

function automatic logic [2:0] field_width(input logic [3:0] f);
	case (f)
		4'd0:             field_width = 3'd5;
		4'd1:             field_width = 3'd7;
		4'd2, 4'd3:       field_width = 3'd6;
		4'd9:             field_width = 3'd3;
		default:          field_width = 3'd4;
	endcase
endfunction



wire [10:0] cell_at = field_offset(r.fld) + {6'd0, r.fbit, 2'b00};
wire        cell_due = r.state == S_PLAY && r.reading && r.fc == {3'd0, cell_at};
wire        in_bit = r.ext ? d2_dtin : rom_data[3'd7 - r.ptr[2:0]];
wire [6:0]  field_val = {r.fsr, in_bit};

assign dreq_test = r.dreq;

// ---------------------------------------------------------------------------------------------
// Synthesis: interpolator, excitation, lattice

wire  [5:0]  st = r.fc[5:0] - 6'd17;


// Decoding ROM, 312 x 8, one clk_sys of read latency
logic [7:0]  drom_q;
spram #(.addr_width(9), .data_width(8), .mem_name("M50805")) decode_rom (
	.clock   (clk),
	.address (drom_wr ? drom_waddr : r.drom_addr),
	.data    (drom_wdata),
	.wren    (drom_wr),
	.q       (drom_q)
);

function automatic logic [8:0] table_base(input logic [3:0] j);
	case (j)
		4'd0: table_base = 9'd0;    4'd1: table_base = 9'd32;
		4'd2: table_base = 9'd96;   4'd3: table_base = 9'd160;
		4'd4: table_base = 9'd224;  4'd5: table_base = 9'd240;
		4'd6: table_base = 9'd256;  4'd7: table_base = 9'd272;
		4'd8: table_base = 9'd288;  default: table_base = 9'd304;
	endcase
endfunction

wire        use_prev = r.step == 3'd0;
wire [3:0]  pj = 4'(st - 6'd1);           // parameter addressed at st 1..10
wire [3:0]  uj = 4'(st - 6'd2);           // parameter updated at st 2..11
wire [5:0]  code_prev = pj == 4'd0 ? {1'b0, r.prev_e} : pj == 4'd1 ? r.prev_p : r.prev_k[3'(pj - 4'd2)];
wire [5:0]  code_next = pj == 4'd0 ? {1'b0, r.next_e} : pj == 4'd1 ? r.next_p : r.next_k[3'(pj - 4'd2)];
wire        hold = r.prev_e_zero || ((r.prev_p != 6'd0) != (r.next_p != 6'd0));
wire signed [8:0] table_val = (uj >= 4'd2) ? 9'(signed'(drom_q)) : {1'b0, drom_q};
wire signed [9:0] diff = 10'(table_val) - 10'($signed(r.cur[uj]));
wire        voiced_now = r.slot == 8'd2 ? r.prev_p != 6'd0 : r.voiced;
wire        exc_now = r.exc_on || r.slot == 8'd2;
wire        fire = r.have_last ? r.elapsed > 8'(r.cur[1]) : r.slot == 8'd15;
wire [3:0]  lt = 4'(st - 6'd13);             // lattice tick for st 13..28
wire [2:0]  li = 3'd7 - lt[3:1];             // stage index, two products per stage
wire signed [12:0] lat_a = kmul_fwd(8'(r.cur[4'd2 + {1'b0, li}]), r.b[li]);
wire signed [12:0] lat_b = kmul_back(8'(r.cur[4'd2 + {1'b0, li}]), r.u);
wire signed [8:0]  e_val = $signed(r.cur[0]);

// ---------------------------------------------------------------------------------------------
// PWM D-A

assign da0 = ce_n | ~(r.pwm_cnt != 6'd0 && !r.pwm_neg);
assign da1 = ce_n | ~(r.pwm_cnt != 6'd0 &&  r.pwm_neg);

// ---------------------------------------------------------------------------------------------

always_ff @(posedge clk) begin
	if (ss_load) begin
		r <= ss_din;
	end else if (!run_ok) begin
		r.state     <= S_IDLE;
		r.busy_r    <= 1'b0;
		r.reading   <= 1'b0;
		r.dreq      <= 1'b0;
		r.syn_on    <= 1'b0;
		r.sample_ok <= 1'b0;
		r.pwm_cnt   <= 6'd0;
		r.sync_l    <= 1'b1;
	end else begin
		// Bit cell: DREQ rises on a falling edge, data is taken as it falls 1.5 clocks later
		if (ce_f && cell_due) begin
			r.dreq     <= 1'b1;
			r.dreq_cnt <= 2'd2;
			r.rom_a  <= r.ptr[12:3];
		end
		if (ce_r && r.dreq) begin
			r.dreq_cnt <= r.dreq_cnt - 2'd1;
			if (r.dreq_cnt == 2'd1) begin
				r.dreq <= 1'b0;
				r.ptr  <= r.ptr + 13'd1;
				r.fsr  <= field_val[5:0];
				if (3'(r.fbit + 3'd1) != field_width(r.fld)) begin
					r.fbit <= r.fbit + 3'd1;
				end else begin
					r.fbit <= 3'd0;
					r.fld  <= r.fld + 4'd1;
					case (r.fld)
						4'd0: begin
							r.next_e <= field_val[4:0];
							if (field_val[4:0] == 5'd0 || field_val[4:0] == 5'd31) r.reading <= 1'b0;
							if (field_val[4:0] == 5'd31) begin
								r.end_seen <= 1'b1;
							end
						end
						4'd1: begin
							r.next_p <= field_val[5:0];
							if (field_val[6]) r.reading <= 1'b0;
						end
						default: begin
							r.next_k[3'(r.fld - 4'd2)] <= r.fld == 4'd9 ? {3'd0, field_val[2:0]} :
								r.fld <= 4'd3 ? field_val[5:0] : {2'd0, field_val[3:0]};
							if (r.fld == 4'd9) r.reading <= 1'b0;
						end
					endcase
				end
			end
		end

		if (ce_f) begin
			r.sync_l <= sync_n;
			case (r.state)
				S_IDLE: if (r.sync_l && !sync_n) begin
					r.phrase <= ~{d2_dtin, d1_n, d0_n};
					r.ext    <= mode_ext;
					r.delay  <= 14'(BUSY_DELAY);
					r.state  <= S_ARM;
				end
				S_ARM: begin
					r.delay <= r.delay - 14'd1;
					if (r.delay == 14'd1) begin
						r.busy_r <= 1'b1;
						r.delay  <= 14'(START_DELAY);
						r.state  <= S_WAIT;
					end
				end
				S_WAIT: begin
					r.delay <= r.delay - 14'd1;
					r.ptr   <= {start_bytes[{r.phrase, 3'b000} + {3'b000, r.phrase, 1'b0} +: 10], 3'b000};
					if (r.delay == 14'd2) begin
						r.state    <= S_PLAY;
						r.fc       <= 14'd0;
						r.syn_started <= 1'b0;
						r.reading  <= 1'b1;
						r.fld      <= 4'd0;
						r.fbit     <= 3'd0;
						r.end_seen <= 1'b0;
						r.next_e   <= 5'd0;
						r.next_p   <= 6'd0;
						r.next_k   <= K_ZERO;
					end
				end
				S_PLAY: begin
					if (r.fc == 14'd12799) begin
						r.fc <= 14'd0;
						if (!r.end_seen) begin
							r.reading <= 1'b1;
							r.fld     <= 4'd0;
							r.fbit    <= 3'd0;
						end
					end else begin
						r.fc <= r.fc + 14'd1;
					end
					if (r.end_seen && r.fc == 14'd12710) begin
						r.busy_r <= 1'b0;
						r.state  <= S_IDLE;
					end
				end
				default: r.state <= S_IDLE;
			endcase

			// Window start and stop, both on the slot computed at clock 12689 of a frame
			if (r.state == S_PLAY && r.fc == 14'd12689) begin
				if (r.end_seen) begin
					r.syn_on <= 1'b0;
				end else if (!r.syn_started) begin
					r.syn_on       <= 1'b1;
					r.syn_started  <= 1'b1;
					r.cur          <= '0;
					r.exc_on       <= 1'b0;
					r.have_last    <= 1'b0;
					r.lfsr         <= r.ext ? NOISE_SEED_EXT : NOISE_SEED_INT;
					r.b            <= '0;
				end
			end

			if (r.state == S_PLAY && (r.syn_on || r.fc == 14'd12689 && !r.syn_started && !r.end_seen)) begin
				// st 0: advance the slot; at slot 0 the arriving row becomes the previous row
				if (st == 6'd0) begin
					if (!r.syn_on || r.slot == 8'd199) begin
						r.slot  <= 8'd0;
						r.step  <= 3'd0;
						r.phase <= 5'd0;
						r.prev_e <= r.next_e;
						r.prev_p <= r.next_p;
						r.prev_k <= r.next_k;
					end else begin
						r.slot  <= r.slot + 8'd1;
						r.phase <= r.phase == 5'd24 ? 5'd0 : r.phase + 5'd1;
						if (r.phase == 5'd24) r.step <= r.step + 3'd1;
					end
				end

				// st 1..10: decoding ROM address for E, P, K1..K8
				if (st >= 6'd1 && st <= 6'd10)
					r.drom_addr <= table_base(pj) + {3'd0, use_prev ? code_prev : code_next};

				// st 2..11: interpolate the addressed parameter at its phase
				if (st >= 6'd2 && st <= 6'd11) begin
					if (r.phase == update_phase(uj) && r.step == 3'd0) begin
						r.cur[uj] <= table_val;
						if (uj == 4'd0) r.prev_e_zero <= drom_q == 8'd0;
					end else if (r.phase == update_phase(uj) && !hold) begin
						r.cur[uj] <= 9'(r.cur[uj] + 9'(diff >>> step_shift(r.step)));
					end
				end

				// st 12: excitation
				if (st == 6'd12) begin
					if (r.slot == 8'd2) begin
						r.voiced <= r.prev_p != 6'd0;
						r.exc_on <= 1'b1;
					end
					r.u <= 12'sd0;
					if (exc_now && !voiced_now) begin
						r.have_last <= 1'b0;
						r.u <= 12'(12'(e_val) * 12'(r.lfsr[12] ? NOISE_GAIN_NEG : NOISE_GAIN_POS));
					end else if (exc_now) begin
						r.elapsed <= r.elapsed == 8'd255 ? r.elapsed : r.elapsed + 8'd1;
						if (fire) begin
							r.u         <= 12'(12'(e_val) * 12'(PULSE_GAIN));
							r.have_last <= 1'b1;
							r.elapsed   <= 8'd1;
						end
					end
					r.lfsr <= {r.lfsr[11:0], r.lfsr[0] ^ r.lfsr[2] ^ r.lfsr[3] ^ r.lfsr[12]};
				end

				// st 13..28: lattice, stage 8 down to 1; one product per clock
				if (st >= 6'd13 && st <= 6'd28) begin
					if (!lt[0])
						r.u <= wrap12(14'(r.u) - 14'(lat_a));
					else if (li != 3'd7)
						r.b[li + 3'd1] <= wrap12(14'($signed(r.b[li])) + 14'(lat_b));
				end

				// st 29: store the output sample
				if (st == 6'd29) begin
					r.b[0]      <= r.u;
					r.sample    <= pwm_width(r.u);
					r.sample_ok <= 1'b1;
				end
			end
		end

		// PWM: each sample starts at clock 16.5 of its slot and lasts its magnitude in clocks
		if (ce_r) begin
			// the counter already reads 17 at the rising edge after clock 16
			if (r.state == S_PLAY && r.fc[5:0] == 6'd17) begin
				r.pwm_cnt   <= r.sample_ok ? (r.sample[6] ? 6'(-r.sample) : r.sample[5:0]) : 6'd0;
				r.pwm_neg   <= r.sample[6];
				r.sample_ok <= 1'b0;
			end else if (r.pwm_cnt != 6'd0) begin
				r.pwm_cnt <= r.pwm_cnt - 6'd1;
			end
		end
	end
end

endmodule
