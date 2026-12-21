// Speech section of the Bandai PT-554 board (Family Trainer 3: Aerobics Studio, mapper 3):
// the $6000-$7FFF latch, the 640 kHz resonator, the M50805 and its output filter.
//
// Latch, written by the CPU:  D6 = /SYNC, D2..0 = /D2../D0. The game writes $FF at reset and
// starts phrase 7 - n with a falling edge of D6 while D2..0 hold n.
//
// The chip's mask contents arrive as the game file's NES 2.0 misc ROM, 1288 bytes:
//   0-311 decoding ROM, 312-1271 parameter ROM, 1272-1287 start byte of phrases 0..7 (16-bit LE)

module pt554_speech
	import m50805_pkg::*;
(
	input               clk,
	input               reset,          // cold start; the cart sees no console reset
	input               enable,         // a mapper 3 game with the speech ROM
	input               mclk_ce,
	input               pal_master,     // clk is the 26.6 MHz master instead of 21.48 MHz
	input               ce,             // mapper strobe
	input        [15:0] prg_ain,
	input               prg_write,
	input         [7:0] prg_din,

	input               rom_wr,         // misc ROM bytes from the loader
	input        [10:0] rom_waddr,
	input         [7:0] rom_wdata,

	output logic signed [15:0] audio,   // filtered speech, 8192 for a full-width PWM pulse train

	input        [63:0] SaveStateBus_Din,
	input         [9:0] SaveStateBus_Adr,
	input               SaveStateBus_wren,
	input               SaveStateBus_rst,
	input               SaveStateBus_load,
	output       [63:0] SaveStateBus_Dout
);

// Resonator: 640 kHz from the master clock, one enable per CLK edge
localparam logic [23:0] XIN_INC_NTSC = 24'd999887;   // 2^24 * 1.28 MHz / 21.477 MHz
localparam logic [23:0] XIN_INC_PAL  = 24'd807273;   // 2^24 * 1.28 MHz / 26.602 MHz

logic [23:0] xin_acc;
logic        xin_hi;                 // next edge is the falling one when set
logic        ce_f, ce_r;
wire  [24:0] xin_sum = {1'b0, xin_acc} + {1'b0, pal_master ? XIN_INC_PAL : XIN_INC_NTSC};

logic  [3:0] latch;                  // {/SYNC, /D2, /D1, /D0}

// Misc ROM split by offset
wire        drom_wr  = rom_wr && rom_waddr < 11'd312;
wire        prom_wr  = rom_wr && rom_waddr >= 11'd312 && rom_waddr < 11'd1272;
wire        start_wr = rom_wr && rom_waddr >= 11'd1272 && rom_waddr < 11'd1288;
wire [10:0] prom_waddr = rom_waddr - 11'd312;
wire [10:0] start_idx  = rom_waddr - 11'd1272;

// Mask contents, loaded while the cart is held in reset
logic [7:0] start_tbl [16];
logic [79:0] start_bytes;
always_ff @(posedge clk) if (start_wr) start_tbl[start_idx[3:0]] <= rom_wdata;
always_comb
	for (int k = 0; k < 8; k++) start_bytes[k*10 +: 10] = {start_tbl[2*k + 1][1:0], start_tbl[2*k]};

// Parameter ROM: written while the game loads, read by the chip
logic  [9:0] rom_addr;
logic  [7:0] rom_data;
dpram #(.widthad_a(10)) speech_rom (
	.clock_a   (clk),
	.address_a (prom_waddr[9:0]),
	.wren_a    (prom_wr),
	.byteena_a (1'b1),
	.data_a    (rom_wdata),
	.q_a       (),

	.clock_b   (clk),
	.address_b (rom_addr),
	.wren_b    (1'b0),
	.byteena_b (1'b1),
	.data_b    (8'h00),
	.q_b       (rom_data)
);

logic busy, dreq_test, da0, da1;
logic                ss_load;
logic [SS_BITS-1:0]  chip_ss_din, chip_ss_dout;

m50805 speech (
	.clk       (clk),
	.ce_f      (ce_f),
	.ce_r      (ce_r),
	.reset_n   (~reset),
	.ce_n      (1'b0),
	.ms0       (1'b0),
	.ms1       (1'b0),
	.sync_n    (latch[3]),
	.d0_n      (latch[0]),
	.d1_n      (latch[1]),
	.d2_dtin   (latch[2]),
	.busy      (busy),
	.dreq_test (dreq_test),
	.da0       (da0),
	.da1       (da1),
	.rom_addr  (rom_addr),
	.rom_data  (rom_data),
	.drom_wr   (drom_wr),
	.drom_waddr(rom_waddr[8:0]),
	.drom_wdata(rom_wdata),
	.start_bytes(start_bytes),
	.ss_load   (ss_load),
	.ss_din    (chip_ss_din),
	.ss_dout   (chip_ss_dout)
);

// Output filter, as the board's transistor stages: DA0 low steps the summing node up and DA1 low
// steps it down (unity = 1 << 16), then an RC pole (15 k, 3.3 nF) and a Sallen-Key pair (2 x 15 k,
// 6.8 nF, 1.5 nF), stepped on every XIN rising edge. Third-order Butterworth near 3.3 kHz.
logic signed [23:0] f_rc, f_lp, f_bp;
wire  signed [23:0] f_in = !da0 ? 24'sd65536 : !da1 ? -24'sd65536 : 24'sd0;

function automatic logic signed [23:0] svf_f(input logic signed [23:0] v);  // 2 sin(pi 3.33 kHz / fs)
	svf_f = (v >>> 5) + (v >>> 10) + (v >>> 11);
endfunction

wire signed [23:0] f_rc_n = f_rc + ((f_in - f_rc) >>> 5);
wire signed [23:0] f_lp_n = f_lp + svf_f(f_bp);
wire signed [23:0] f_hp   = f_rc_n - f_lp_n - (f_bp - (f_bp >>> 4));       // damping 15/16
wire signed [23:0] f_bp_n = f_bp + svf_f(f_hp);
wire signed [20:0] f_out  = 21'(f_lp >>> 3);

// Savestate: chip registers, then this board's, across SNDMAP registers. The resonator phase and
// the filter settle within a frame, so they are not kept.
localparam int BOARD_BITS = 1 + 4;
localparam int SS_REGS    = (SS_BITS + BOARD_BITS + 63) / 64;
localparam int SS_PAD     = SS_REGS * 64 - SS_BITS - BOARD_BITS;

wire [SS_REGS*64-1:0] ss_live = {{SS_PAD{1'b0}}, xin_hi, latch, chip_ss_dout};
wire [SS_REGS*64-1:0] ss_saved;
wire [SS_REGS*64-1:0] ss_bus;

genvar i;
generate
	for (i = 0; i < SS_REGS; i++) begin : ss_reg
		eReg_SavestateV #(regs_savestates::SSREG_INDEX_SNDMAP1 + 10'(i), 64'h0000000000000000) r (
			clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst,
			ss_bus[i*64 +: 64], enable ? ss_live[i*64 +: 64] : 64'd0, ss_saved[i*64 +: 64]);
	end
endgenerate

always_comb begin
	SaveStateBus_Dout = 64'd0;
	for (int j = 0; j < SS_REGS; j++) SaveStateBus_Dout = SaveStateBus_Dout | ss_bus[j*64 +: 64];
end

assign ss_load     = SaveStateBus_load & enable;
assign chip_ss_din = ss_saved[SS_BITS-1:0];

always_ff @(posedge clk) begin
	ce_f <= 1'b0;
	ce_r <= 1'b0;
	if (ss_load) begin
		{xin_hi, latch} <= ss_saved[SS_BITS +: BOARD_BITS];
	end else if (reset) begin
		latch <= 4'hF;
		f_rc  <= 24'sd0;
		f_lp  <= 24'sd0;
		f_bp  <= 24'sd0;
	end else begin
		if (mclk_ce) begin
			xin_acc <= xin_sum[23:0];
			if (xin_sum[24]) begin
				ce_f   <= xin_hi;
				ce_r   <= ~xin_hi;
				xin_hi <= ~xin_hi;
			end
		end

		if (ce && prg_write && prg_ain[15:13] == 3'b011)
			latch <= {prg_din[6], prg_din[2:0]};

		if (ce_r) begin
			f_rc <= f_rc_n;
			f_lp <= f_lp_n;
			f_bp <= f_bp_n;
		end
	end
end

assign audio = f_out > 21'sd32767 ? 16'sh7FFF : f_out < -21'sd32768 ? -16'sh8000 : 16'(f_out);

endmodule
