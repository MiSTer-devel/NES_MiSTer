// RP2A03: the NES CPU package. 6502 core, sprite and DMC DMA, APU, register decode and the
// controller port latch, with the internal data bus that never reaches the pins.

import regs_savestates::*;

module rp2a03 (
	input         clk,
	input         mclk_ce,        // master clock enable; low stops the divider
	input         div_sync,       // restart the divider at count 1 + align
	input   [2:0] align,          // master clocks the CPU cycle leads the dot by after a restart
	output        cpu_ce,         // last clock of each CPU cycle, where the bus value is final
	output        m2,
	input         reset,          // reset, including a savestate load
	input         reset_dma,      // reset without a savestate load
	input         res,            // RES line from the board
	input   [3:0] res_point,      // master clock where RES may rise: NTSC 0-5 in PHI2, 6-11 in PHI1; PAL 0-7, 8-15
	input         core_lag,       // the core takes the release a cycle after the APU
	output        res_pos,        // divider sits at the release point
	output        core_res,       // the core holds RES
	input         cold_reset,
	input         pal,            // 2A07
	input         dendy,          // UA6527P
	input   [4:0] audio_channels,

	// Pins
	output [15:0] a,
	output        a_oe,
	output  [7:0] d_out,
	output        d_oe,           // D0-D7 driven
	input   [7:0] d_in,           // external data bus
	output        rnw,
	output        rnw_oe,
	output        m2_oe,
	input         irq,            // external IRQ, active high
	input         nmi,            // active high
	output  [2:0] out,            // OUT0-2
	output  [1:0] oe,             // /OE1-2, active high
	output        io_oe,          // OUT0-2 and /OE1-2 driven
	input         pin30,          // DBG on the 2A03G, RDY2 on the 2A07, unused on the UA6527P
	output [15:0] audio,

	// Framework only: board strobes, pause qualifiers and savestates
	output        cart_ce,        // mapper strobe, two master clocks before M2 falls; off in reset
	output        cart_pre,       // CPU SDRAM prefetch window
	output        halt,           // RDY low
	output        sync_pos,       // divider sits where div_sync loads it
	input  [63:0] SaveStateBus_Din,
	input   [9:0] SaveStateBus_Adr,
	input         SaveStateBus_wren,
	input         SaveStateBus_rst,
	input         SaveStateBus_load,
	input         ss_cpu_load,    // restore the core's flops
	output [63:0] SaveStateBus_Dout
);

// Master clock divider: /12, /16 on the 2A07 and /15 on the UA6527P. M2 is high for 7, 9 and 8
// master clocks, ending one clock before the cycle does. cpu_ce waits out a stopped divider so
// it fires once per cycle.
wire [4:0] div_n = pal ? 5'd16 : dendy ? 5'd15 : 5'd12;
wire [4:0] m2_on = (pal | dendy) ? 5'd7 : 5'd5;
reg  [4:0] div = 5'd1;
(* keep *) wire cpu_ce_k = (div == div_n) && mclk_ce;
assign cpu_ce  = cpu_ce_k;
assign m2       = (div >= m2_on) && (div < div_n);
assign sync_pos = (div == 5'd1 + align);
// PHI2 starts at count 8 (10 on PAL) and PHI1 at count 2. Dendy releases at the end of the cycle.
wire [4:0] res_div = pal ? ((res_point < 4'd8) ? {1'b0, res_point} + 5'd9 : {1'b0, res_point} - 5'd7)
                         : ((res_point < 4'd6) ? {1'b0, res_point} + 5'd7 : {1'b0, res_point} - 5'd5);
assign res_pos  = mclk_ce && (div == (dendy ? div_n : res_div));
wire   phi2     = m2;

// Pin 30 high puts the 2A03G in test mode and halts the 2A07.
wire test_mode = pin30 & ~pal & ~dendy;
wire rdy2_halt = pin30 & pal;

// PAL and Dendy open the prefetch window two clocks earlier, ahead of a PPU access. Test mode
// keeps M2 running through reset.
(* keep *) wire cart_ce_k = (div == div_n - 5'd2) && mclk_ce && (~reset_dma | test_mode);
assign cart_ce  = cart_ce_k;
assign cart_pre = (div >= div_n - ((pal | dendy) ? 5'd8 : 5'd6)) && (div <= div_n - 5'd2);

always @(posedge clk) begin
	if (div_sync)
		div <= 5'd1 + align;
	else if (mclk_ce)
		div <= cpu_ce ? 5'd1 : div + 5'd1;
end

wire [15:0] cpu_addr;
wire cpu_rnw;
wire cpu_sync;
wire [7:0] cpu_dout;
wire pause_cpu;
wire apu_irq;
wire [7:0] apu_dout;
wire [7:0] dmc_buffer;
reg  [7:0] internal_bus_data;
wire [7:0] from_data_bus = d_in;
wire [63:0] apu_ss_dout;
wire [63:0] SS_IO;
reg         put = 1;          // APU put/get phase, one CPU cycle each

// Bus outgoing from the CPU chip, after the DMA address mux
wire [15:0] addr;
wire [7:0] dbus;
wire mr_int;
wire dma_aout_enable;
wire dma_rdy;
wire apu_dma_request, apu_dma_ack;
wire [15:0] apu_dma_addr;
wire put_ce;

// Data and interrupt lines are sampled at cpu_ce, where the bus value is final. The core takes
// the read byte one clock later (phase 2 latch) and puts out the next address one clock after
// that, so RDY reflects the halt for the cycle it is starting.
reg [1:0] cpu_ce_d = 2'd0;
reg       cpu_phase2 = 0;
reg [7:0] cpu_din = 8'd0;
reg       cpu_irq_n = 1;
reg       cpu_nmi_n = 1;
reg       cpu_bus_valid = 0;
reg       res_hold = 1;       // RES as the core latches it, at the end of PHI2
reg       apu_hold = 1;       // RES as the APU clock generator latches it, at the end of PHI1
reg       aclk_overlap = 0;   // the APU left reset in the PHI1 where RES rose, with ACLK1 and ACLK2 both high

// The APU is part of the 2A03 and parts of it are not exposed to external busses.
wire apu_cs = cpu_bus_valid && cpu_addr[15:5] == 11'b0100_0000_000;

// Joypads are mapped into the APU's range.
wire joypad1_cs = apu_cs && addr[4:0] == 5'h16;
// Register read decode: core A15-5 and muxed A4-0, with no phase gate. /OE1, /OE2 and the
// $4015 driver follow it, so back-to-back reads and DMA aliases keep them selected.
wire reg_rd = cpu_rnw && cpu_addr[15:5] == 11'b0100_0000_000;

// A $4015 read cuts the pads off the internal bus, so the external bus cannot reach it.
wire apu_reg_cs = reg_rd && addr[4:0] == 5'h15;
wire [7:0] apu_reg_value = {apu_dout[7:6], internal_bus_data[5], apu_dout[4:0]}; // Fill in the undriven bit with bus.
// In test mode every $4000-$401F read cuts the pads off. $4018-$401A drive the channel outputs
// (bit 7 of $401A undriven); other registers leave the bus holding its last byte.
wire dbg_rd = test_mode & reg_rd;
wire dbg_reader = addr[4:0] >= 5'h18 && addr[4:0] <= 5'h1A;
// A cut DMC fetch opens the sample buffer onto the floating bus, and its set bits carry over.
wire [7:0] dbg_value = dbg_reader ? {addr[1] ? internal_bus_data[7] : apu_dout[7], apu_dout[6:0]} :
	apu_dma_ack ? internal_bus_data | dmc_buffer : internal_bus_data;
wire [7:0] internal_data_bus = apu_reg_cs ? apu_reg_value : dbg_rd ? dbg_value : from_data_bus;
// DMA reads see the internal bus, so a fetch that selects $4015 gets the status.
wire [7:0] dma_din = internal_data_bus;

// Phases must alternate; a stray pulse would wedge the core.
(* keep *) wire cpu_phi2 = cpu_ce_d[0] & ~cpu_phase2;
(* keep *) wire cpu_phi1 = cpu_ce_d[1] & cpu_phase2;

always @(posedge clk) begin
	cpu_ce_d <= {cpu_ce_d[0], cpu_ce};
	if (cpu_phi1)
		cpu_phase2 <= 0;
	else if (cpu_phi2)
		cpu_phase2 <= 1;

	// The new address appears two clocks into the cycle; until then the APU must not see the last one.
	if (cpu_ce)
		cpu_bus_valid <= 0;
	else if (cpu_phi1)
		cpu_bus_valid <= 1;

	if (cpu_ce) begin
		cpu_din   <= cpu_rnw ? internal_data_bus : cpu_dout;
		cpu_irq_n <= ~(apu_irq | irq);
		cpu_nmi_n <= ~nmi;
	end

	// A lagging core holds RES until the end of the cycle after the APU's release.
	res_hold <= (res & ~cpu_ce) | (res_hold & (div != 5'd1)) | (core_lag & apu_hold);
	apu_hold <= res | (apu_hold & (div != (pal ? 5'd9 : 5'd7)));
	// A PHI1 release reaches the APU while the core still holds RES.
	if (apu_hold)
		aclk_overlap <= res_hold & ~core_lag;
end

wire [259:0] cpu_ss_out;
wire [63:0]  SS_CPU_1, SS_CPU_2, SS_CPU_3, SS_CPU_4, SS_CPU_5;
wire [63:0]  cpu_ss_dout [0:4];
wire [63:0]  io_ss_dout;

eReg_SavestateV #(SSREG_INDEX_CPU_1, SSREG_DEFAULT_CPU_1) iREG_SAVESTATE_CPU_1 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, cpu_ss_dout[0], cpu_ss_out[63:0], SS_CPU_1);
eReg_SavestateV #(SSREG_INDEX_CPU_2, SSREG_DEFAULT_CPU_2) iREG_SAVESTATE_CPU_2 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, cpu_ss_dout[1], {10'd0, cpu_ss_out[117:64]}, SS_CPU_2);
eReg_SavestateV #(SSREG_INDEX_CPU_3, SSREG_DEFAULT_CPU_3) iREG_SAVESTATE_CPU_3 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, cpu_ss_dout[2], cpu_ss_out[181:118], SS_CPU_3);
eReg_SavestateV #(SSREG_INDEX_CPU_4, SSREG_DEFAULT_CPU_4) iREG_SAVESTATE_CPU_4 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, cpu_ss_dout[3], cpu_ss_out[245:182], SS_CPU_4);
eReg_SavestateV #(SSREG_INDEX_CPU_5, SSREG_DEFAULT_CPU_5) iREG_SAVESTATE_CPU_5 (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, cpu_ss_dout[4], {50'd0, cpu_ss_out[259:246]}, SS_CPU_5);

assign SaveStateBus_Dout = cpu_ss_dout[0] | cpu_ss_dout[1] | cpu_ss_dout[2] | cpu_ss_dout[3] | cpu_ss_dout[4] | apu_ss_dout | io_ss_dout;

mos6502 #(.BCD_EN(1'b0), .MAGIC(8'hFF)) core (
	.clk_sys  (clk),
	.phi1_en  (cpu_phi1),
	.phi2_en  (cpu_phi2),

	.res_n    (~res_hold),
	.rdy      (~pause_cpu & ~rdy2_halt),
	.irq_n    (cpu_irq_n),
	.nmi_n    (cpu_nmi_n),
	.so_n     (1'b1),

	.data_in  (cpu_din),
	.data_out (cpu_dout),
	.data_oe  (),
	.addr_out (cpu_addr),
	.rw_n     (cpu_rnw),
	.sync     (cpu_sync),
	.phi1_out (),
	.phi2_out (),
	.jammed   (),

	.dbg_a(), .dbg_x(), .dbg_y(), .dbg_s(), .dbg_p(), .dbg_ir(), .dbg_pc(), .dbg_t(),
	.dbg_hold(), .dbg_int_active(), .dbg_take_int(), .dbg_res_active(), .dbg_tg(),

	.ss_load  (ss_cpu_load),
	.ss_in    ({SS_CPU_5[13:0], SS_CPU_4, SS_CPU_3, SS_CPU_2[53:0], SS_CPU_1}),
	.ss_out   (cpu_ss_out)
);

assign pause_cpu = ~dma_rdy;

rp2a03_dma dma(
	.clk      (clk),
	.reset    (reset_dma),
	.phi1     (cpu_phi1),
	.phi2_end (cpu_ce),
	.put      (put),
	.cpu_addr (cpu_addr),
	.cpu_rnw  (cpu_rnw),
	.cpu_read (pal ? cpu_sync : cpu_rnw), // the 2A07 halts only on an opcode fetch
	.cpu_dout (cpu_dout),
	.rdy      (dma_rdy),
	.dmc_req  (apu_dma_request),
	.dmc_addr (apu_dma_addr),
	.dmc_ack  (apu_dma_ack),
	.din      (dma_din),
	.aout     (addr),
	.rnw      (mr_int),
	.dout     (dbus),
	.dma_bus  (dma_aout_enable)
);

APU apu(
	.MMC5           (1'b0),
	.clk            (clk),
	.PHI2           (phi2),
	.CS             (apu_cs),
	.PAL            (pal),
	.ce             (cpu_ce),
	.cpu_phi1       (cpu_phi1),
	.reset          (reset | apu_hold),
	.cold_reset     (cold_reset),
	.aclk_overlap   (aclk_overlap),
	.ADDR           (addr[4:0]),
	.RW             (cpu_rnw),
	.DBG            (test_mode),
	.DIN            (dbus),
	.DOUT           (apu_dout),
	.audio_channels (audio_channels),
	.Sample         (audio),
	.DmaReq         (apu_dma_request),
	.DmaAck         (apu_dma_ack),
	.DmaAddr        (apu_dma_addr),
	.DmaData        (dma_din),
	.DmcBuffer      (dmc_buffer),
	.get_or_put     (put),
	.IRQ            (apu_irq),
	.put_ce         (put_ce),
	.get_ce         (),
	// savestates
	.SaveStateBus_Din  (SaveStateBus_Din ),
	.SaveStateBus_Adr  (SaveStateBus_Adr ),
	.SaveStateBus_wren (SaveStateBus_wren),
	.SaveStateBus_rst  (SaveStateBus_rst ),
	.SaveStateBus_load (SaveStateBus_load),
	.SaveStateBus_Dout (apu_ss_dout)
);
defparam apu.SSREG_INDEX_TOP  = SSREG_INDEX_APU_TOP;
defparam apu.SSREG_INDEX_DMC1 = SSREG_INDEX_APU_DMC1;
defparam apu.SSREG_INDEX_DMC2 = SSREG_INDEX_APU_DMC2;
defparam apu.SSREG_INDEX_FCT  = SSREG_INDEX_APU_FCT;
defparam apu.SSREG_INDEX_CH1  = SSREG_INDEX_APU_CH1;
defparam apu.SSREG_INDEX_CH2  = SSREG_INDEX_APU_CH2;
defparam apu.SSREG_INDEX_CH3  = SSREG_INDEX_APU_CH3;
defparam apu.SSREG_INDEX_CH4  = SSREG_INDEX_APU_CH4;
defparam apu.SSREG_INDEX_CH5  = SSREG_INDEX_APU_CH5;

always @(posedge clk) begin
	if (SaveStateBus_load)
		internal_bus_data <= SS_IO[14:7];
	else if (!cpu_ce)
		internal_bus_data <= !mr_int ? dbus : internal_data_bus;

	if (apu_hold)
		put <= 0;
	else if (SaveStateBus_load)
		put <= SS_IO[6];
	else if (cpu_ce)
		put <= ~put;
end

reg [2:0] joy_out;
reg [2:0] joy_latch;

eReg_SavestateV #(SSREG_INDEX_CPU_IO, SSREG_DEFAULT_CPU_IO) iREG_SAVESTATE_CPU_IO (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, io_ss_dout, {49'd0, internal_bus_data, put, joy_out, joy_latch}, SS_IO);

always @(posedge clk) begin
	if (put_ce) joy_out <= joy_latch;
	if (joypad1_cs && ~cpu_rnw) begin
		joy_latch <= cpu_dout[2:0];
		if (put_ce) joy_out <= cpu_dout[2:0];
	end
	// Survives reset; only a savestate load restores it.
	if (SaveStateBus_load) begin
		joy_latch <= SS_IO[2:0];
		joy_out   <= SS_IO[5:3];
	end
end

assign a         = addr;
assign d_out     = dbus;
assign d_oe      = ~mr_int && (div >= m2_on + 5'd3); // write data 3 masters after M2 rises
assign rnw       = mr_int;
assign out       = joy_out;
assign oe        = {reg_rd && addr[4:0] == 5'h17, reg_rd && addr[4:0] == 5'h16};
assign halt      = pause_cpu;
assign core_res  = res_hold;

// RES floats A, R/W and the controller port outputs, and M2 unless in test mode.
assign a_oe      = ~res;
assign rnw_oe    = ~res;
assign io_oe     = ~res;
assign m2_oe     = ~res | test_mode;

endmodule
