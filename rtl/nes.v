// Copyright (c) 2012-2013 Ludvig Strigeus
// This program is GPL Licensed. See COPYING for the full license.

module NES(
	input         clk,
	input         reset_nes,
	input         cold_start,     // power-on, game load, region or PLL change; the cart sees only this
	input         ppu_rst_behavior,
	input         cold_reset,
	input         pausecore,
	output        corepaused,
	input   [1:0] sys_type,
	input   [2:0] cpu_ppu_align,  // CPU cycle lead over the PPU dot in master clocks, 0 at power on
	input   [3:0] res_point,      // NTSC: master clock of the CPU cycle where /RES rises, 0 = PHI2 start;
								  // 12 and 13 are half a master after 5 and 11, 14 is 12 with a late core
	input   [7:0] vs_dip_switches,
	output  [2:0] nes_div,
	output  [2:0] video_div,      // nes_div, kept running through a pause
	input  [63:0] mapper_flags,
	output [15:0] sample,         // sample generated from APU
	output  [5:0] color,          // pixel generated from PPU
	output  [1:0] joypad_clock,   // Set to 1 for each joypad to clock it.
	output  [2:0] joypad_out,     // Set to 1 to strobe joypads. Then set to zero to keep the value.
	output        joypad_oe,      // joypad_clock and joypad_out driven
	input   [4:0] joypad1_data,   // Port1
	input   [4:0] joypad2_data,   // Port2
	input         fds_busy,       // FDS Disk Swap Busy
	input         fds_eject,      // FDS Disk Swap Pause
	input         fds_auto_eject,
	input   [1:0] max_diskside,
	input         fds_fast,
	input         misc_wr,        // NES 2.0 misc ROM byte being loaded
	input  [10:0] misc_addr,
	input   [7:0] misc_data,
	output  [1:0] diskside,

	input   [4:0] audio_channels, // Enabled audio channels
	input         ex_sprites,
	input   [1:0] mask,
	input 		  dejitter_timing,

	// Access signals for the SDRAM.
	output [24:0] cpumem_addr,
	output        cpumem_read,
	output        cpumem_write,
	output  [7:0] cpumem_dout,
	input   [7:0] cpumem_din,
	output [21:0] ppumem_addr,
	output        ppumem_read,
	output        ppumem_write,
	output  [7:0] ppumem_dout,
	input   [7:0] ppumem_din,
	output        refresh,

	input   [9:0] prg_mask,
	input   [9:0] chr_mask,

	// Override for BRAM
	output [17:0] bram_addr,      // address to access
	input   [7:0] bram_din,       // Data from BRAM
	output  [7:0] bram_dout,
	output        bram_write,     // is a write operation
	output        bram_override,

	output  [8:0] cycle,
	output  [8:0] scanline,
	input         int_audio,
	input         ext_audio,
	input         gg,
	input [128:0] gg_code,
	output        gg_avail,
	input         gg_reset,
	output  [2:0] emphasis,
	output        save_written,
	output        mapper_has_flashsaves,
	input         debug_dots,
	input         oam_corrupt,    // OAM row copies when the row select changes mid-access
	input         chr_settle,     // CHR ROM reads $FF when a bank write lands mid-read
	input         pin30,          // 2A03 pin 30; the Vs. board ties it low
	input         pad_diodes,     // controller ports have diodes and pull-ups (some PAL boards)

	// savestates
	output        mapper_has_savestate,
	input         increaseSSHeaderCount,
	input         save_state,
	input         load_state,
	input  [1:0]  savestate_number,
	output        sleep_savestate,
	output        state_loaded,

	output        hsync,
	output        hblank,
	output        vsync,
	output        vblank,
	// Composite video at the RCA jack, two samples per clock.
	output signed [23:0] composite_a,
	output signed [23:0] composite_b,

	output [24:0] Savestate_SDRAMAddr,
	output        Savestate_SDRAMRdEn,
	output        Savestate_SDRAMWrEn,
	output [7:0]  Savestate_SDRAMWriteData,
	input  [7:0]  Savestate_SDRAMReadData,

	output [63:0] SaveStateExt_Din,
	output [9:0]  SaveStateExt_Adr,
	output        SaveStateExt_wren,
	output        SaveStateExt_rst,
	input  [63:0] SaveStateExt_Dout,
	output        SaveStateExt_load,

	output [63:0] SAVE_out_Din,  	// data read from savestate
	input  [63:0] SAVE_out_Dout, 	// data written to savestate
	output [25:0] SAVE_out_Adr,  	// all addresses are DWORD addresses!
	output        SAVE_out_rnw,   // read = 1, write = 0
	output        SAVE_out_ena,   // one cycle high for each action
	output  [7:0] SAVE_out_be,
	input         SAVE_out_done   // should be one cycle high when write is done or read value is valid
);

/**********************************************************/
/*************            Clocks            ***************/
/**********************************************************/

// Master clock speed: NTSC/Vs.: 21.477272, PAL/Dendy: 26.601712

// NTSC at alignment 0:
// Cyc 123456789ABC123456789ABC
// CPU ----M------C----M------C
// PPU ---P---P---P---P---P---P
//  M: M2 rises, C: CPU cycle ends, P: dot ends
//
// SDRAM data has to be requested ahead of use. A CPU access is requested in the 2A03's prefetch
// window after M2 rises and must be back by its mapper strobe. The PPU reads memory at most
// every other dot, which leaves a free dot for the CPU request.
//
// PAL and Dendy have 15 SDRAM clocks per dot instead of 16, and PAL dots drift against the CPU
// cycle, so their CPU prefetch window opens six clocks before the mapper strobe instead of four,
// leaving room for a PPU access and one other ahead of it.

wire       vs_mode    = (sys_type == 2'b11);
wire       pal_clocks = (sys_type == 2'b01) || (sys_type == 2'b10);
wire [2:0] div_ppu_n  = pal_clocks ? 3'd5 : 3'd4;

wire cpu_ce, ppu_ce;
wire m2;
wire cart_ce;                   // mapper strobe
wire cart_pre;                 // CPU SDRAM prefetch window
wire cpu_sync_pos, ppu_sync_pos, dot_late;

// CPU/PPU alignment: on a restart the CPU divider starts at 1 + align while the PPU's starts at 1.
// NTSC has four phases, 0-3; 4 is phase 0 with the CPU starting one dot further on. PAL steps
// through all five dot phases every five CPU cycles. What lasts is the CPU cycle's offset from the
// frame start: a frame is 33247.5 cycles, so the offset alternates by 8 masters and PAL has eight
// alignments, 0-7. Dendy has five fixed phases.
// The NES-001 and the PAL NES also wire /RES to the PPU, whose divider and frame restart at the
// release, so there the release point sets the alignment.
reg  [1:0] last_sys_type;
reg  [2:0] last_align = 3'd0;
wire       nes_res = ppu_rst_behavior && (sys_type != 2'b10);
// NTSC points 12 and 13 release /RES half a master after m5 and m11. The 2A03 sees m5 or m11, and
// the PPU, which takes /RES on a master clock, sees the next point. Point 14 is 12 with the CPU
// core missing the release by a cycle while the APU catches it.
wire       res_half  = !pal_clocks && (res_point >= 4'd12);
wire       core_lag  = !pal_clocks && (res_point == 4'd14);
wire [3:0] cpu_point = res_half ? (res_point[0] ? 4'd11 : 4'd5) : res_point;
wire [2:0] align   = (nes_res && !pal_clocks) ? {1'b0, cpu_point[1:0] + 2'd3 + {1'b0, res_half}} : cpu_ppu_align;
wire       restart = (last_sys_type != sys_type) || (last_align != align);
wire       ppu_restart;         // the PPU divider restarts at the /RES release

// The dividers restart together on a region or alignment change and throughout a pause,
// including its last clock when a reset ends it, so div_sys stays in step with the PPU.
wire       pause_hold, pause_active;
wire       div_sync = restart || pause_active || (~reset_nes && pause_hold);

// SDRAM slot counter, one count per master clock, wrapping each dot.
reg  [2:0] div_sys = 3'd0;
assign nes_div = div_sys;

always @(posedge clk) begin
	last_sys_type <= sys_type;
	last_align    <= align;
	if (div_sync)
		div_sys <= 3'd0;
	else if (ppu_restart)
		div_sys <= (sys_type == 2'b01) ? 3'd0 : 3'd1;
	else
		div_sys <= (div_sys == div_ppu_n - 3'd1) ? 3'd0 : div_sys + 3'd1;
end

// One master clock enable for the chips and the cart. A de-jitter freeze stops it for one dot,
// from the clock before a dot strobe, and a pause stops it throughout.
wire skip_pixel, skip_pixel_pause;
wire freeze_clocks, fake_dot;
wire mclk_ce = (~freeze_clocks | ~dot_late) & ~pause_active;

// A skip decided on the dot strobe itself (a $2001 write late in dot 339) leaves no room to stop
// for a whole dot, so that line goes out a dot short instead.
dejitter dejitter(
	.clk      (clk),
	.enable   (~dejitter_timing),
	.skip     (pause_active ? skip_pixel_pause : (skip_pixel & ~ppu_ce)),
	.dot_len  (div_ppu_n),
	.freeze   (freeze_clocks),
	.fake_dot (fake_dot)
);


/**********************************************************/
/*************            Reset             ***************/
/**********************************************************/

reg  hold_reset = 0;
reg  res_d = 0;
reg  res_m = 0;                        // /RES one master clock later
reg  [1:0] res_cycles = 2'd0;          // CPU cycles /RES has been low, up to 2
wire res   = reset_nes | hold_reset;   // /RES, released at the release point
wire reset = reset_ss | hold_reset;
wire res_ppu = res | (res_half & res_m); // /RES as the PPU takes it
// The cart has no reset pin. A cold start restarts it, and it comes out with /RES.
reg  cart_hold = 1;
wire cart_reset = cold_start | (cart_hold & res);
wire res_pos;
wire core_res;                         // the CPU core holds /RES
// The Famicom PPU has no reset pin, so a warm reset reaches only the CPU. A cold start clears it
// until the CPU core leaves reset.
reg  cold_res = 1;
wire cold     = cold_start | cold_res;
wire ss_load  = reset_ss & loading_savestate;
wire ppu_res  = nes_res ? reset : ((cold & (reset | core_res)) | ss_load);
wire gen_res  = nes_res ? res_ppu : (cold & (res | core_res));
assign ppu_restart = nes_res && res_d && !res_ppu;

always @(posedge clk) begin
	// /RES stays low at least two CPU cycles, so the core and the APU both latch it. It releases
	// after the request ends, when the savestate reset (one clock behind it) has cleared too.
	if (reset_nes) hold_reset <= 1;
	if (res_pos && res_cycles[1] && !reset_nes) hold_reset <= 0;
	if (!res) res_cycles <= 2'd0;
	else if (cpu_ce && !res_cycles[1]) res_cycles <= res_cycles + 2'd1;
	res_d <= res_ppu;
	if (mclk_ce) res_m <= res;
	cart_hold <= cart_reset;
	if (cold_start) cold_res <= 1;
	else if (!res && !core_res) cold_res <= 0;
end


/**********************************************************/
/*************            Pause             ***************/
/**********************************************************/

// Savestates and the OSD pause the chips; the video keeps running from the pause block.
// The chips' own divider positions pick the stop point. The pause reloads div_sys, which puts it
// back in step should it ever slip.
wire       pause_settled, pause_dot_ce;
wire [8:0] pause_cycle, pause_scanline;
wire [8:0] ppu_cycle, scanline_ppu;
wire       render_ena, evenframe;
wire       pause_cpu;

core_pause pause(
	.clk           (clk),
	.reset         (reset_nes),
	.gen_reset     (gen_res),
	.request       (pausecore),
	.can_stop      (cpu_sync_pos && ppu_sync_pos && ~freeze_clocks && ~pause_cpu),
	.sys_type      (sys_type),
	.dot_len       (div_ppu_n),
	.dot_ce        (ppu_ce),
	.freeze        (freeze_clocks),
	.rendering     (render_ena),
	.ppu_cycle     (ppu_cycle),
	.ppu_scanline  (scanline_ppu),
	.ppu_evenframe (evenframe),
	.div_sys       (div_sys),
	.active        (pause_active),
	.hold          (pause_hold),
	.settled       (pause_settled),
	.pause_dot_ce  (pause_dot_ce),
	.cycle         (pause_cycle),
	.scanline      (pause_scanline),
	.short_frame   (skip_pixel_pause),
	.video_div     (video_div)
);

assign corepaused = pause_active;
assign refresh    = pause_settled && pause_dot_ce;
assign cycle      = fake_dot ? 9'd340 : pause_cycle;
assign scanline   = pause_scanline;


/**********************************************************/
/*************         CPU (RP2A03)         ***************/
/**********************************************************/

wire [15:0] addr;
wire [15:0] a_out;
wire        a_oe, m2_oe;
wire  [7:0] dbus;
wire        dbus_oe;
wire  [7:0] from_data_bus;
wire  [7:0] cpu_d_in;
wire        cpu_rnw;          // R/W pin; floating reads high
wire        rnw_out, rnw_oe;
assign cpu_rnw = rnw_out | ~rnw_oe;
wire        nmi;
wire        mapper_irq;
wire [15:0] sample_apu;

// /INT is open drain with a pull-up, so the CPU sees it released about 140 ns late: 3 master
// clocks, 4 on PAL.
reg  [3:0] nmi_rel;
always @(posedge clk)
	if (reset)
		nmi_rel <= 4'd0;
	else if (mclk_ce)
		nmi_rel <= {nmi_rel[2:0], nmi};
wire nmi_line = nmi | (|nmi_rel[2:0]) | (nmi_rel[3] & (sys_type == 2'b01));

rp2a03 cpu(
	.clk               (clk),
	.mclk_ce           (mclk_ce),
	.div_sync          (div_sync),
	.align             (align),
	.cpu_ce            (cpu_ce),
	.m2                (m2),
	.reset             (reset),
	.reset_dma         (res),
	.res               (res),
	.res_point         (cpu_point),
	.core_lag          (core_lag),
	.res_pos           (res_pos),
	.core_res          (core_res),
	.cold_reset        (cold_reset),
	.pal               (sys_type == 2'b01),
	.dendy             (sys_type == 2'b10),
	.audio_channels    (audio_channels),

	.a                 (a_out),
	.a_oe              (a_oe),
	.d_out             (dbus),
	.d_oe              (dbus_oe),
	.d_in              (cpu_d_in),
	.rnw               (rnw_out),
	.rnw_oe            (rnw_oe),
	.m2_oe             (m2_oe),
	.irq               (mapper_irq),
	.nmi               (nmi_line),
	.out               (joypad_out),
	.oe                (joypad_clock),
	.io_oe             (joypad_oe),
	.pin30             (pin30 & ~vs_mode),
	.audio             (sample_apu),

	.cart_ce           (cart_ce),
	.cart_pre          (cart_pre),
	.halt              (pause_cpu),
	.sync_pos          (cpu_sync_pos),

	.SaveStateBus_Din  (SaveStateBus_Din ),
	.SaveStateBus_Adr  (SaveStateBus_Adr ),
	.SaveStateBus_wren (SaveStateBus_wren),
	.SaveStateBus_rst  (SaveStateBus_rst ),
	.SaveStateBus_load (loading_savestate ),
	.ss_cpu_load       (reset_ss & loading_savestate),
	.SaveStateBus_Dout (SaveStateBus_wired_or[0])
);

// In test mode M2 keeps running through reset while A floats. The board then sees the last address.
reg  [15:0] addr_held;
assign addr = (m2_oe & ~a_oe) ? addr_held : a_out;
always @(posedge clk)
	if (a_oe)
		addr_held <= a_out;


/**********************************************************/
/*************             PPU              ***************/
/**********************************************************/

// PPU /CS comes from the 74LS139 decode of M2 and A13-A15.
wire ppu_cs   = addr >= 'h2000 && addr < 'h4000;
wire ppu_cs_n = ~(ppu_cs && m2);

wire  [7:0] ppu_din;
wire  [7:0] ppu_dout;
wire        ppu_dout_oe;
wire        chr_read, chr_write, chr_read_ex;   // PPU memory reads/writes
wire [13:0] chr_addr, chr_addr_ex;
wire  [7:0] chr_from_ppu;
wire  [7:0] chr_to_ppu;

wire signed [23:0] ppu_pin_a, ppu_pin_b;

PPU ppu(
	.clk              (clk),
	.rst_behavior     (ppu_rst_behavior),
	.mclk_ce          (mclk_ce),
	.div_sync         (div_sync),
	.dot_ce           (ppu_ce),
	.reset_in         (ppu_res),
	.ss_load          (ss_load),
	.res              (nes_res & res_ppu),
	.sys_type         (sys_type),
	.vs_ppu_type      (mapper_flags[48:45]),
	.debug_dots       (debug_dots),
	.oam_corrupt      (oam_corrupt),
	.color            (color),
	.cs_n             (ppu_cs_n),
	.rw               (cpu_rnw),
	.ain              (addr[2:0]),
	.din              (ppu_din),
	.dout             (ppu_dout),
	.dout_oe          (ppu_dout_oe),
	.nmi              (nmi),
	.vram_r           (chr_read),
	.vram_r_ex        (chr_read_ex),
	.vram_w           (chr_write),
	.vram_addr        (chr_addr),
	.vram_a_ex        (chr_addr_ex),
	.vram_dbus_in     (chr_to_ppu),
	.vram_dout        (chr_from_ppu),
	.scanline         (scanline_ppu),
	.cycle            (ppu_cycle),
	.emphasis         (emphasis),
	.short_frame      (skip_pixel),
	.extra_sprites    (ex_sprites),
	.mask             (mask),
	.render_ena_out   (render_ena),
	.evenframe        (evenframe),
	.sync_pos         (ppu_sync_pos),
	.dot_late         (dot_late),
	.hblank           (hblank),
	.vblank           (vblank),
	.hsync            (hsync),
	.vsync            (vsync),
	.composite_a      (ppu_pin_a),
	.composite_b      (ppu_pin_b),
	// savestates
	.SaveStateBus_Din       (SaveStateBus_Din        ),
	.SaveStateBus_Adr       (SaveStateBus_Adr        ),
	.SaveStateBus_wren      (SaveStateBus_wren       ),
	.SaveStateBus_rst       (SaveStateBus_rst        ),
	.SaveStateBus_load      (loading_savestate       ),
	.SaveStateBus_Dout      (SaveStateBus_wired_or[1]),
	.Savestate_OAMAddr      (Savestate_OAMAddr       ),
	.Savestate_OAMRdEn      (Savestate_OAMRdEn       ),
	.Savestate_OAMWrEn      (Savestate_OAMWrEn       ),
	.Savestate_OAMWriteData (Savestate_OAMWriteData  ),
	.Savestate_OAMReadData  (Savestate_OAMReadData   )
);

// Motherboard and RF module analog path from pin 21 to the RCA jack.

composite_board composite_board(
	.clk              (clk),
	.reset            (res),
	.pin_a            (ppu_pin_a),
	.pin_b            (ppu_pin_b),
	.rca_a            (composite_a),
	.rca_b            (composite_b)
);


/**********************************************************/
/*************         CPU data bus         ***************/
/**********************************************************/

reg  [7:0] open_bus_data;
reg  [7:0] ext_bus_driven;
reg  [7:0] bus_prev;
wire [7:0] joypad1_read_data, joypad2_read_data;

// On a write the data bus keeps the previous cycle's byte until the 2A03 drives it.
assign ppu_din = (~cpu_rnw && ~dbus_oe) ? bus_prev : dbus;
always @(posedge clk)
	if (cpu_ce)
		bus_prev <= open_bus_data;

// The bus keeps the last driven byte. The CPU samples at cpu_ce, after M2 falls and the PPU has
// let go, so a PPU read reaches it through this latch.
always @(posedge clk) begin
	if (loading_savestate)
		open_bus_data <= SS_TOP[8:1];
	else if (!cpu_ce)
		open_bus_data <= cpu_rnw ? from_data_bus : dbus;
end

// The CPU latched D when M2 fell. A PPU read still driving after /CS rise reaches only the bus.
assign cpu_d_in = (ppu_dout_oe & ppu_cs_n) ? open_bus_data : from_data_bus;

always @* begin
	if (ppu_dout_oe)                         // PPU read
		ext_bus_driven = ppu_dout;
	else if (vs_protection_data_valid)       // Vs. CPU protection device
		ext_bus_driven = vs_protection_data;
	else if (prg_allow)                      // PRG read
		ext_bus_driven = cpumem_din;
	else if (prg_bus_write)                  // mapper register read
		ext_bus_driven = prg_dout_mapper;
	else                                     // open bus
		ext_bus_driven = open_bus_data;
end

// The controller port buffers drive the bus whenever /OE1 or /OE2 is low, whoever owns the
// address bus.
wire [7:0] external_data_bus = joypad_clock[0] ? joypad1_read_data :
	joypad_clock[1] ? joypad2_read_data : ext_bus_driven;

assign from_data_bus = genie_ovr ? genie_data : external_data_bus;


/**********************************************************/
/*************             Cart             ***************/
/**********************************************************/

wire [7:0] prg_din = (dbus & (prg_conflict ? cpumem_din : 8'hFF)) | (prg_conflict_d0 ? cpumem_din & 8'h01 : 8'h00);

wire prg_read  = cpu_rnw && cart_pre && (addr[15:5] != 11'b0100_0000_000) && !ppu_cs;
wire prg_write = ~cpu_rnw && cart_pre;

wire prg_allow, vram_a10, vram_ce, chr_allow;
wire [24:0] prg_linaddr;
wire [21:0] chr_linaddr;
wire [7:0] prg_dout_mapper, chr_from_ppu_mapper;
wire [15:0] sample_ext;
wire has_chr_from_ppu_mapper, prg_bus_write, prg_conflict, prg_conflict_d0, has_flashsaves;

assign save_written = has_flashsaves ? (!prg_linaddr[24] && prg_write && prg_allow) :                            // Flash save: writes to PRG-ROM
					  (mapper_flags[7:0] == 8'h14) ? (prg_linaddr[21:18] == 4'b1111 && prg_write && prg_allow) : // Mapper 20/FDS
					  (addr[15:13] == 3'b011 && prg_write) | bram_write |                                    // Default - $6000-$7FFF or BRAM
					  ({mapper_flags[18:17], mapper_flags[7:0]} == 10'd513 && ppumem_write && ~chr_linaddr[17]); // Mapper 513 - CHR-RAM

assign mapper_has_flashsaves = has_flashsaves;

cart_top multi_mapper (
	// FPGA specific
	.clk               (clk),
	.reset             (cart_reset),
	.vs_mode           (vs_mode),
	.flags             (mapper_flags),            // iNES header data (use 0 while loading)
	.paused            (~mclk_ce),
	.pal_master        (pal_clocks),
	// Cart pins (slightly abstracted)
	.ce                (cart_ce),                 // Mapper strobe, off during reset
	.mclk_ce           (mclk_ce),                 // Master clock enable
	.m2                (m2 & m2_oe),              // M2 pin; the pad is off in reset
	.cpu_ce            (cpu_ce),                  // M2 falling edge
	.prg_ain           (addr),                    // CPU Address in (a15 abstracted from ROMSEL)
	.prg_read          (prg_read),                // CPU RnW split
	.prg_write         (prg_write),               // CPU RnW split
	.prg_din           (prg_din),                 // CPU Data bus in (split from bid)
	.prg_dout          (prg_dout_mapper),         // CPU Data bus out (split from bid)
	.chr_ex            (chr_read_ex),             // Flag indicating to use extra sprite addr
	.chr_ain_orig      (chr_addr),                // PPU address in
	.chr_ain_ex        (chr_addr_ex),             // PPU address for extra sprites
	.chr_read          (chr_read),                // PPU read (inverted, active high)
	.chr_write         (chr_write),               // PPU write (inverted, active high)
	.chr_din           (chr_from_ppu),            // PPU data bus in (split from bid)
	.chr_dout          (chr_from_ppu_mapper),     // PPU data bus in (split from bid)
	.vram_a10          (vram_a10),                // CIRAM a10 line
	.vram_ce           (vram_ce),                 // CIRAM chip enable
	.irq               (mapper_irq),              // IRQ (inverted, active high)
	.audio_in          (audio_mappers),           // Amplified and inverted APU audio
	.audio             (sample_ext),              // Mixed audio output from cart
	// SDRAM Communication
	.prg_aout          (prg_linaddr),             // SDRAM adjusted PRG RAM address
	.prg_allow         (prg_allow),               // Simulates internal CE/Locking
	.chr_aout          (chr_linaddr),             // SDRAM adjusted CHR RAM address
	.chr_allow         (chr_allow),               // Simulates internal CE/Locking
	.prg_mask          (prg_mask),                // PRG Mask for SDRAM translation
	.chr_mask          (chr_mask),                // CHR Mask for SDRAM translation
	// External hardware interface (EEPROM)
	.mapper_addr       (bram_addr),
	.mapper_data_in    (bram_din),
	.mapper_data_out   (bram_dout),
	.mapper_prg_write  (bram_write),
	.mapper_ovr        (bram_override),
	// Cheats
	.prg_from_ram      (from_data_bus),           // Data bus as the cart sees it
	// Behavior helper flags
	.has_chr_dout      (has_chr_from_ppu_mapper), // Output specific data for CHR rather than from SDRAM
	.prg_bus_write     (prg_bus_write),           // PRG data driven to bus
	.prg_conflict      (prg_conflict),            // Simulate bus conflicts
	.has_savestate     (mapper_has_savestate),    // Mapper supports savestates
	.prg_conflict_d0   (prg_conflict_d0),         // Simulate bus conflicts for Mapper 144
	.has_flashsaves    (has_flashsaves),          // Homebrew mapper that saves to PRG-ROM in flash memory
	// User input/FDS controls
	.fds_eject         (fds_eject_cart),          // FDS button is a coin input in Vs. mode
	.fds_busy          (fds_busy),                // Used to trigger FDS disk changes
	.fds_fast          (fds_fast),
	.diskside          (diskside),
	.max_diskside      (max_diskside),
	.fds_auto_eject    (fds_auto_eject),
	.misc_wr           (misc_wr),
	.misc_addr         (misc_addr),
	.misc_data         (misc_data),

	// savestates
	.SaveStateBus_Din  (SaveStateBus_Din ),
	.SaveStateBus_Adr  (SaveStateBus_Adr ),
	.SaveStateBus_wren (SaveStateBus_wren),
	.SaveStateBus_rst  (SaveStateBus_rst ),
	.SaveStateBus_load (loading_savestate ),
	.SaveStateBus_Dout (SaveStateBus_wired_or[2]),

	.Savestate_MAPRAMactive   (Savestate_MAPRAMactive),
	.Savestate_MAPRAMAddr     (Savestate_MAPRAMAddr),
	.Savestate_MAPRAMRdEn     (Savestate_MAPRAMRdEn),
	.Savestate_MAPRAMWrEn     (Savestate_MAPRAMWrEn),
	.Savestate_MAPRAMWriteData(Savestate_MAPRAMWriteData),
	.Savestate_MAPRAMReadData (Savestate_MAPRAMReadData)
);

wire [7:0] vs_protection_data;
wire       vs_protection_data_valid;
wire [4:0] vs_protection_state;

VsProtection vs_protection
(
	.clk(clk),
	.reset(reset),
	.load(loading_savestate),
	.enable(vs_mode),
	.protection_type(mapper_flags[52:49]),
	.ce(cart_ce),
	.read(prg_read),
	.address(addr),
	.state_in(SS_TOP[21:17]),
	.state_out(vs_protection_state),
	.data_valid(vs_protection_data_valid),
	.data(vs_protection_data)
);

wire genie_ovr;
wire [7:0] genie_data;

CODES codes (
	.clk        (clk),
	.reset      (gg_reset),
	.enable     (~gg),
	.addr_in    (addr),
	.data_in    (prg_allow ? cpumem_din : prg_dout_mapper),
	.code       (gg_code),
	.available  (gg_avail),
	.genie_ovr  (genie_ovr),
	.genie_data (genie_data)
);

// A CHR ROM whose address moves during a read outputs all ones until it settles. A move after
// the first clock of the PPU's read dot leaves the PPU latching $FF.
reg  [21:0] chr_rd_addr;
reg         chr_dot_start, chr_unsettled;
wire        chr_rom_read = chr_read & ~chr_read_ex & ~chr_addr[13] & ~chr_allow & ~has_chr_from_ppu_mapper;
wire        chr_moved    = chr_settle & chr_rom_read & ~chr_dot_start & (chr_linaddr != chr_rd_addr);

always @(posedge clk)
	if (loading_savestate) begin             // a load moves the address, but not mid-read
		chr_rd_addr   <= chr_linaddr;
		chr_unsettled <= 1'b0;
	end else if (mclk_ce) begin
		chr_dot_start <= ppu_ce;
		if (chr_dot_start)
			chr_rd_addr <= chr_linaddr;
		chr_unsettled <= ~ppu_ce & (chr_unsettled | chr_moved);
	end

assign chr_to_ppu = (chr_unsettled | chr_moved) ? 8'hFF : has_chr_from_ppu_mapper ? chr_from_ppu_mapper : ppumem_din;

assign cpumem_addr  = prg_linaddr;
assign cpumem_read  = (prg_read & prg_allow) | (prg_write && prg_conflict);
assign cpumem_write = prg_write && prg_allow;
assign cpumem_dout  = prg_din;
assign ppumem_addr  = chr_linaddr;
assign ppumem_read  = chr_read;
assign ppumem_write = chr_write && (chr_allow || vram_ce);
assign ppumem_dout  = chr_from_ppu;


/**********************************************************/
/*************   Controllers and expansion  ***************/
/**********************************************************/

wire fds_eject_cart;

// With port diodes the board only pulls the controller lines high through resistors. The
// controller sees CLK and OUT rise 23 masters late, and D0 then rises slowly and falls fast:
// a released bit reads as pressed until 86 masters (3.2 us on PAL) after the read that
// shifted it in, a pressed bit shows after 45.
wire [1:0] pad_in = {joypad2_data[0], joypad1_data[0]};   // 1 = D0 low
wire [1:0] pad_d0;
genvar pad;
generate for (pad = 0; pad < 2; pad = pad + 1) begin : pad_line
	reg [4:0] hold  = 5'd0;    // masters the controller's new D0 has waited
	reg       late  = 1'b0;    // D0 as the controller drives it, CLK delay applied
	reg [6:0] level = 7'd127;  // line voltage, 127 = high
	always @(posedge clk)
		if (mclk_ce) begin
			if (pad_in[pad] == late)
				hold <= 5'd0;
			else if (hold == 5'd22) begin
				late <= pad_in[pad];
				hold <= 5'd0;
			end else
				hold <= hold + 5'd1;

			if (late)
				level <= (level < 7'd3) ? 7'd0 : level - 7'd3;
			else if (~&level)
				level <= level + 7'd1;
		end
	assign pad_d0[pad] = pad_diodes ? (level < 7'd63) : pad_in[pad];
end endgenerate

VsCoinInput vs_coin_input
(
	.clk(clk),
	.reset(reset),
	.enable(vs_mode),
	.ppu_ce(ppu_ce),
	.vblank(vblank),
	.coin_button(fds_eject),
	.dip_switches(vs_dip_switches),
	.protection_type(mapper_flags[52:49]),
	.controller_strobe(joypad_out[0]),
	.controller_read(joypad_clock),
	.joypad1_data_in({joypad1_data[4:1], pad_d0[0]}),
	.joypad2_data_in({joypad2_data[4:1], pad_d0[1]}),
	.open_bus_in(ext_bus_driven[7:5]),
	.joypad1_data_out(joypad1_read_data),
	.joypad2_data_out(joypad2_read_data),
	.fds_eject_out(fds_eject_cart),
	.coin_active()
);


/**********************************************************/
/*************            Audio             ***************/
/**********************************************************/

// The cart mixes the APU into its own audio unless only cart audio is enabled.
wire [15:0] sample_inverted = 16'hFFFF - sample_apu;
wire [15:0] audio_mappers   = (~int_audio & ext_audio) ? 16'd0 : sample_inverted;
assign sample = ext_audio ? sample_ext : int_audio ? sample_inverted : 16'd0;


/**********************************************************/
/*************       Savestates             ***************/
/**********************************************************/

wire [63:0] SaveStateBus_Din;
wire [9:0] SaveStateBus_Adr;
wire SaveStateBus_wren, SaveStateBus_rst;

wire [7:0]  Savestate_RAMWriteData;
wire [7:0]  Savestate_RAMReadData;
wire [24:0] Savestate_RAMAddr;
wire        Savestate_RAMRdEn;
wire        Savestate_RAMWrEn;
wire [2:0]  Savestate_RAMType;

localparam SAVESTATE_MODULES    = 4;
wire [63:0] SaveStateBus_wired_or[0:SAVESTATE_MODULES-1];

wire reset_ss;
wire reset_delay;
wire savestate_savestate;
wire savestate_loadstate;
wire [31:0] savestate_address;
wire savestate_busy;

wire [63:0] SS_TOP;
wire [63:0] SS_TOP_BACK;
eReg_SavestateV #(SSREG_INDEX_TOP, SSREG_DEFAULT_TOP) iREG_SAVESTATE_TOP (clk, SaveStateBus_Din, SaveStateBus_Adr, SaveStateBus_wren, SaveStateBus_rst, SaveStateBus_wired_or[3], SS_TOP_BACK, SS_TOP);

// Board state: open bus and the Vs. protection counter.
assign SS_TOP_BACK[ 8: 1] = open_bus_data;
assign SS_TOP_BACK[21:17] = vs_protection_state;
assign {SS_TOP_BACK[63:22], SS_TOP_BACK[16:9], SS_TOP_BACK[0]} = 51'd0; // free to be used

wire [63:0] SaveStateBus_Dout  = SaveStateBus_wired_or[0] | SaveStateBus_wired_or[1] | SaveStateBus_wired_or[2] | SaveStateBus_wired_or[3] | SaveStateExt_Dout;

wire loading_savestate;
wire saving_savestate;
wire sleep_savestates;
wire sleep_rewind;

assign Savestate_SDRAMAddr      = Savestate_RAMAddr;
assign Savestate_SDRAMRdEn      = Savestate_RAMRdEn && (Savestate_RAMType > 1);
assign Savestate_SDRAMWrEn      = Savestate_RAMWrEn && (Savestate_RAMType > 1);
assign Savestate_SDRAMWriteData = Savestate_RAMWriteData;

wire [7:0] Savestate_OAMAddr      = Savestate_RAMAddr[7:0];
wire       Savestate_OAMRdEn      = Savestate_RAMRdEn && (Savestate_RAMType == 0);
wire       Savestate_OAMWrEn      = Savestate_RAMWrEn && (Savestate_RAMType == 0);
wire [7:0] Savestate_OAMWriteData = Savestate_RAMWriteData;
wire [7:0] Savestate_OAMReadData;

wire        Savestate_MAPRAMactive    = loading_savestate | saving_savestate;
wire [12:0] Savestate_MAPRAMAddr      = Savestate_RAMAddr[12:0];
wire        Savestate_MAPRAMRdEn      = Savestate_RAMRdEn && (Savestate_RAMType == 1);
wire        Savestate_MAPRAMWrEn      = Savestate_RAMWrEn && (Savestate_RAMType == 1);
wire [7:0]  Savestate_MAPRAMWriteData = Savestate_RAMWriteData;
wire [7:0]  Savestate_MAPRAMReadData;

assign Savestate_RAMReadData = (Savestate_RAMType == 0) ? Savestate_OAMReadData :
										 (Savestate_RAMType == 1) ? Savestate_MAPRAMReadData :
										 Savestate_SDRAMReadData;

assign SaveStateExt_Din  = SaveStateBus_Din;
assign SaveStateExt_Adr  = SaveStateBus_Adr;
assign SaveStateExt_wren = SaveStateBus_wren;
assign SaveStateExt_rst  = SaveStateBus_rst;
assign SaveStateExt_load = loading_savestate;


savestates savestates (
	.clk                    (clk),
	.reset_in               (reset_nes),
	.reset_ss               (reset_ss),
	.reset_delay            (reset_delay),

	.load_done              (state_loaded),

	.increaseSSHeaderCount  (increaseSSHeaderCount),
	.save                   (savestate_savestate),
	.load                   (savestate_loadstate),
	.savestate_address      (savestate_address),
	.savestate_busy         (savestate_busy),

	.paused                 (pause_settled),

	.BUS_Din                (SaveStateBus_Din),
	.BUS_Adr                (SaveStateBus_Adr),
	.BUS_wren               (SaveStateBus_wren),
	.BUS_rst                (SaveStateBus_rst),
	.BUS_Dout               (SaveStateBus_Dout),

	.loading_savestate      (loading_savestate),
	.saving_savestate       (saving_savestate),
	.sleep_savestate        (sleep_savestates),

	.Save_RAMAddr           (Savestate_RAMAddr),
	.Save_RAMRdEn           (Savestate_RAMRdEn),
	.Save_RAMWrEn           (Savestate_RAMWrEn),
	.Save_RAMWriteData      (Savestate_RAMWriteData),
	.Save_RAMReadData       (Savestate_RAMReadData),
	.Save_RAMType           (Savestate_RAMType),

	.bus_out_Din            (SAVE_out_Din),
	.bus_out_Dout           (SAVE_out_Dout),
	.bus_out_Adr            (SAVE_out_Adr),
	.bus_out_rnw            (SAVE_out_rnw),
	.bus_out_ena            (SAVE_out_ena),
	.bus_out_be             (SAVE_out_be),
	.bus_out_done           (SAVE_out_done)
);

statemanager #(58720256, 33554432) statemanager (
	.clk                 (clk),
	.reset               (reset_nes),

	.rewind_on           (1'b0),
	.rewind_active       (1'b0),

	.savestate_number    (savestate_number),
	.save                (save_state),
	.load                (load_state),

	.sleep_rewind        (sleep_rewind),
	.vsync               (1'b0),

	.request_savestate   (savestate_savestate),
	.request_loadstate   (savestate_loadstate),
	.request_address     (savestate_address),
	.request_busy        (savestate_busy)
);

assign sleep_savestate = sleep_rewind | sleep_savestates;

endmodule
