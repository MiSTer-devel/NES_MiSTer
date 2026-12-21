// =============================================================================
// rewind_shadow.sv — Zero-Hitch Shadow-BRAM Rewind Capture Engine (Milestone 4)
// =============================================================================
// Eliminates the 10-33 ms forward-play pause during automatic rewind snapshots
// on standard NES cartridges (~98% of games; rewind_full_cram == 0):
//
//   1. Continuously snoops SDRAM writes (ch0/ch1/ch2) into 4 on-chip M10K
//      shadow BRAMs (32K CHR-RAM, 2K CHR-VRAM, 2K CPU-RAM, 32K CARTRAM).
//   2. On a rewind capture request, waits for scanline 240 (ppu_cycle 2..52;
//      plus PAL fallback scanline 258, ppu_cycle < 250) and asserts an atomic
//      288-clock (13.41 us = 72 PPU dots) micro-freeze to copy the 64x64-bit
//      internal state bus and 256-byte OAM into local BRAM. While frozen and
//      during the 864-clock /3-PPU /9-CPU catch-up (288 PPU dots total),
//      div_sys free-runs and clockgen_pause drives video sync so ce_pix and
//      CRT/HDMI HSync/VSync remain 100% continuous with zero phase jitter.
//   3. Immediately resumes the NES while streaming the snapshot from shadow
//      BRAMs to DDR3 (~2.2-4.1 ms). Any live CPU/PPU writes during streaming
//      record their pre-write (T0) byte onto a 4096-entry LIFO undo stack.
//   4. Plays back the undo stack in reverse order (LIFO) using DDR3 byte
//      enables so DDR3 holds an exact point-in-time T0 image, then commits
//      the "REW" header last.
//
// Binary layout matches rtl/savestates.vhd LOAD identically (with Region 1
// MAPPER skipped when op_rewind=1 and op_full_cram=0).
// =============================================================================

module rewind_shadow (
	input             clk,
	input             reset,            // reset_nes (aborts active capture; snoop stays live)

	// Capture request from statemanager (when is_rewind && !rewind_full_cram)
	input             save_req,
	input             rewind_on,
	input      [25:0] savestate_addr,   // 32-bit DWORD address in DDR3
	input             rewind_has_chr,
	input             rewind_chr_32k,
	output            busy,

	// Atomic 288-clock micro-freeze handshake with rtl/nes.v clockgen
	input             snap_can_enter,
	output reg        snap_req  = 1'b0,
	output reg        snap_hold = 1'b0,

	// Internal register bus read port (shared via mux when bus_active=1)
	output reg  [9:0] bus_adr    = 10'd0,
	output reg        bus_active = 1'b0,
	input      [63:0] bus_dout,

	// PPU OAM read port (shared via mux when oam_rden=1)
	output reg  [7:0] oam_addr = 8'd0,
	output reg        oam_rden = 1'b0,
	input       [7:0] oam_rdata,

	// SDRAM write snooping (all 3 channels in clk domain)
	input      [24:0] ch0_addr,
	input             ch0_wr,
	input       [7:0] ch0_din,
	input      [24:0] ch1_addr,
	input             ch1_wr,
	input       [7:0] ch1_din,
	input      [24:0] ch2_addr,
	input             ch2_wr,
	input       [7:0] ch2_din,

	// DDR3 write port (shared via mux with savestates.vhd when busy=1)
	output reg [63:0] ddram_din = 64'd0,
	output reg [25:0] ddram_adr = 26'd0,
	output reg        ddram_ena = 1'b0,
	output reg  [7:0] ddram_be  = 8'hFF,
	input             ddram_done
);

	// -------------------------------------------------------------------------
	// 1. Address decoding helper for the 4 shadowed SDRAM regions
	//    2'd0 = CHR-RAM   (0x200000..0x207FFF, 32 KiB)
	//    2'd1 = CHR-VRAM  (0x3A0000..0x3A07FF,  2 KiB)
	//    2'd2 = CPU-RAM   (0x380000..0x3807FF,  2 KiB)
	//    2'd3 = CARTRAM   (0x3C0000..0x3C7FFF, 32 KiB)
	// -------------------------------------------------------------------------
	function automatic [17:0] decode_sdram(input [24:0] a);
		// Returns {hit[0], region[1:0], offset[14:0]}
		if (a[24:15] == 10'b0_0010_0000_0)
			decode_sdram = {1'b1, 2'd0, a[14:0]};
		else if (a[24:11] == 14'b0_0011_1010_0000_0)
			decode_sdram = {1'b1, 2'd1, 4'd0, a[10:0]};
		else if (a[24:11] == 14'b0_0011_1000_0000_0)
			decode_sdram = {1'b1, 2'd2, 4'd0, a[10:0]};
		else if (a[24:15] == 10'b0_0011_1100_0)
			decode_sdram = {1'b1, 2'd3, a[14:0]};
		else
			decode_sdram = 18'd0;
	endfunction

	wire [17:0] dec0 = decode_sdram(ch0_addr);
	wire [17:0] dec1 = decode_sdram(ch1_addr);
	wire [17:0] dec2 = decode_sdram(ch2_addr);

	reg ch0_wr_d = 1'b0;
	reg ch1_wr_d = 1'b0;
	reg ch2_wr_d = 1'b0;

	wire rise0 = ch0_wr && !ch0_wr_d && dec0[17];
	wire rise1 = ch1_wr && !ch1_wr_d && dec1[17];
	wire rise2 = ch2_wr && !ch2_wr_d && dec2[17];

	// 1-deep pending write latches per SDRAM channel (2-cycle snoop services
	// simultaneous ch0+ch1 in 4 clocks vs min 5/8/12-clock channel spacing)
	reg        p0_v = 1'b0, p1_v = 1'b0, p2_v = 1'b0;
	reg  [1:0] p0_reg, p1_reg, p2_reg;
	reg [14:0] p0_off, p1_off, p2_off;
	reg  [7:0] p0_dat, p1_dat, p2_dat;

	// Snoop 2-cycle read-before-write state
	reg        snoop_phase = 1'b0; // 0: read old_byte, 1: write new_byte + push undo
	reg  [1:0] sn_reg = 2'd0;
	reg [14:0] sn_off = 15'd0;
	reg  [7:0] sn_dat = 8'd0;

	wire       sel_valid = p0_v || p1_v || p2_v;
	wire [1:0] sel_reg   = p0_v ? p0_reg : (p1_v ? p1_reg : p2_reg);
	wire [14:0] sel_off  = p0_v ? p0_off : (p1_v ? p1_off : p2_off);
	wire [7:0] sel_dat   = p0_v ? p0_dat : (p1_v ? p1_dat : p2_dat);

	wire [14:0] portA_addr = snoop_phase ? sn_off : sel_off;
	wire        we_chr     = snoop_phase && (sn_reg == 2'd0);
	wire        we_vram    = snoop_phase && (sn_reg == 2'd1);
	wire        we_cpu     = snoop_phase && (sn_reg == 2'd2);
	wire        we_cram    = snoop_phase && (sn_reg == 2'd3);

	// -------------------------------------------------------------------------
	// 2. On-chip M10K Shadow BRAMs (True Dual-Port: Port A snoop, Port B stream)
	// -------------------------------------------------------------------------
	reg [15:0] stream_addr = 16'd0;

	(* ramstyle = "M10K, no_rw_check" *) reg [7:0] chr_shadow  [0:32767];
	(* ramstyle = "M10K, no_rw_check" *) reg [7:0] vram_shadow [0:2047];
	(* ramstyle = "M10K, no_rw_check" *) reg [7:0] cpu_shadow  [0:2047];
	(* ramstyle = "M10K, no_rw_check" *) reg [7:0] cram_shadow [0:32767];

	reg [7:0] chr_sn_q,  vram_sn_q,  cpu_sn_q,  cram_sn_q;
	reg [7:0] chr_st_q,  vram_st_q,  cpu_st_q,  cram_st_q;

	always @(posedge clk) begin
		if (we_chr)
			chr_shadow[portA_addr] <= sn_dat;
		else
			chr_sn_q <= chr_shadow[portA_addr];
		chr_st_q <= chr_shadow[stream_addr[14:0]];
	end

	always @(posedge clk) begin
		if (we_vram)
			vram_shadow[portA_addr[10:0]] <= sn_dat;
		else
			vram_sn_q <= vram_shadow[portA_addr[10:0]];
		vram_st_q <= vram_shadow[stream_addr[10:0]];
	end

	always @(posedge clk) begin
		if (we_cpu)
			cpu_shadow[portA_addr[10:0]] <= sn_dat;
		else
			cpu_sn_q <= cpu_shadow[portA_addr[10:0]];
		cpu_st_q <= cpu_shadow[stream_addr[10:0]];
	end

	always @(posedge clk) begin
		if (we_cram)
			cram_shadow[portA_addr] <= sn_dat;
		else
			cram_sn_q <= cram_shadow[portA_addr];
		cram_st_q <= cram_shadow[stream_addr[14:0]];
	end

	wire [7:0] snoop_old_byte = (sn_reg == 2'd0) ? chr_sn_q  :
	                            (sn_reg == 2'd1) ? vram_sn_q :
	                            (sn_reg == 2'd2) ? cpu_sn_q  :
	                                               cram_sn_q;

	// -------------------------------------------------------------------------
	// 3. Local Snapshot BRAMs (int_snap, oam_snap) & LIFO Undo Stack (undo_mem)
	// -------------------------------------------------------------------------
	(* ramstyle = "M10K, no_rw_check" *) reg [63:0] int_snap [0:63];
	(* ramstyle = "M10K, no_rw_check" *) reg  [7:0] oam_snap [0:255];
	(* ramstyle = "M10K, no_rw_check" *) reg [24:0] undo_mem [0:4095];

	reg        int_we = 1'b0;
	reg  [5:0] int_waddr = 6'd0;
	reg [63:0] int_wdata = 64'd0;
	reg  [5:0] int_idx = 6'd0;
	reg [63:0] int_q;

	always @(posedge clk) begin
		if (int_we)
			int_snap[int_waddr] <= int_wdata;
		int_q <= int_snap[int_idx];
	end

	reg        oam_we = 1'b0;
	reg  [7:0] oam_waddr = 8'd0;
	reg  [7:0] oam_wdata = 8'd0;
	reg  [7:0] oam_st_q;

	always @(posedge clk) begin
		if (oam_we)
			oam_snap[oam_waddr] <= oam_wdata;
		oam_st_q <= oam_snap[stream_addr[7:0]];
	end

	reg        undo_en       = 1'b0;
	reg        undo_overflow = 1'b0;
	reg [12:0] undo_ptr      = 13'd0;
	reg [11:0] undo_idx      = 12'd0;
	reg [24:0] undo_q;

	// Snapshot profile latched at request start
	reg [25:0] op_addr    = 26'd0;
	reg        op_has_chr = 1'b0;
	reg        op_chr_32k = 1'b0;

	wire sn_chr_in_range = op_has_chr && (op_chr_32k || (sn_off[14:13] == 2'b00));
	wire undo_push       = snoop_phase && undo_en && ((sn_reg != 2'd0) || sn_chr_in_range);

	always @(posedge clk) begin
		if (undo_push && !undo_ptr[12])
			undo_mem[undo_ptr[11:0]] <= {sn_reg, sn_off, snoop_old_byte};
		undo_q <= undo_mem[undo_idx];
	end

	// Continuous snoop FSM (never reset by reset_nes so ROM clear & .sav stay synced)
	always @(posedge clk) begin
		ch0_wr_d <= ch0_wr;
		ch1_wr_d <= ch1_wr;
		ch2_wr_d <= ch2_wr;

		if (!snoop_phase) begin
			if (sel_valid) begin
				sn_reg      <= sel_reg;
				sn_off      <= sel_off;
				sn_dat      <= sel_dat;
				snoop_phase <= 1'b1;
				if (p0_v)
					p0_v <= 1'b0;
				else if (p1_v)
					p1_v <= 1'b0;
				else
					p2_v <= 1'b0;
			end
		end else begin
			snoop_phase <= 1'b0;
		end

		// Incoming rising edges latch after pop so simultaneous pop/push never drops
		if (rise0) begin
			p0_v   <= 1'b1;
			p0_reg <= dec0[16:15];
			p0_off <= dec0[14:0];
			p0_dat <= ch0_din;
		end
		if (rise1) begin
			p1_v   <= 1'b1;
			p1_reg <= dec1[16:15];
			p1_off <= dec1[14:0];
			p1_dat <= ch1_din;
		end
		if (rise2) begin
			p2_v   <= 1'b1;
			p2_reg <= dec2[16:15];
			p2_off <= dec2[14:0];
			p2_dat <= ch2_din;
		end
	end

	// -------------------------------------------------------------------------
	// 4. Snapshot Capture, DDR3 Streaming & LIFO Undo Patching FSM
	// -------------------------------------------------------------------------
	localparam [3:0]
		ST_IDLE           = 4'd0,
		ST_WAIT_VBLANK    = 4'd1,
		ST_FREEZE         = 4'd2,
		ST_INT_READ       = 4'd3,
		ST_INT_SEND       = 4'd4,
		ST_INT_WAIT       = 4'd5,
		ST_MEM_NEXT       = 4'd6,
		ST_MEM_PRE        = 4'd7,
		ST_MEM_PACK       = 4'd8,
		ST_MEM_WAIT       = 4'd9,
		ST_UNDO_DRAIN     = 4'd10,
		ST_UNDO_READ      = 4'd11,
		ST_UNDO_PATCH     = 4'd12,
		ST_UNDO_WAIT      = 4'd13,
		ST_WRITE_HDR      = 4'd14,
		ST_WRITE_HDR_WAIT = 4'd15;

	reg  [3:0] state      = ST_IDLE;
	reg  [8:0] freeze_cnt = 9'd0;
	reg  [2:0] cur_region = 3'd0; // 0:OAM, 1:CHR, 2:VRAM, 3:CPU, 4:CRAM
	reg [15:0] reg_size   = 16'd0;
	reg  [2:0] byte_cnt   = 3'd0;

	assign busy = (state != ST_IDLE);

	wire [7:0] sel_stream_byte = (cur_region == 3'd0) ? oam_st_q  :
	                             (cur_region == 3'd1) ? chr_st_q  :
	                             (cur_region == 3'd2) ? vram_st_q :
	                             (cur_region == 3'd3) ? cpu_st_q  :
	                                                    cram_st_q;

	// DDR3 DWORD region base addresses matching rtl/savestates.vhd LOAD
	// (+0: header, +2..+128: 64 internals, +130..+192: 256B OAM, Region 1 MAPPER skipped)
	wire [25:0] chr_base_adr  = op_addr + 26'd194;
	wire [25:0] chr_dwords    = !op_has_chr ? 26'd0 : (op_chr_32k ? 26'd8192 : 26'd2048);
	wire [25:0] vram_base_adr = chr_base_adr  + chr_dwords;
	wire [25:0] cpu_base_adr  = vram_base_adr + 26'd512;
	wire [25:0] cram_base_adr = cpu_base_adr  + 26'd512;

	wire  [1:0] u_reg  = undo_q[24:23];
	wire [14:0] u_off  = undo_q[22:8];
	wire  [7:0] u_byte = undo_q[7:0];

	wire [25:0] undo_ddram_adr = (u_reg == 2'd0) ? (chr_base_adr  + {13'd0, u_off[14:3], 1'b0}) :
	                             (u_reg == 2'd1) ? (vram_base_adr + {17'd0, u_off[10:3], 1'b0}) :
	                             (u_reg == 2'd2) ? (cpu_base_adr  + {17'd0, u_off[10:3], 1'b0}) :
	                                               (cram_base_adr + {13'd0, u_off[14:3], 1'b0});

	wire u_skip_chr = (u_reg == 2'd0) && (!op_has_chr || (!op_chr_32k && u_off[14:13] != 2'b00));
	wire [8:0] oam_snap_idx = freeze_cnt - 9'd1;

	always @(posedge clk) begin
		ddram_ena <= 1'b0;
		int_we    <= 1'b0;
		oam_we    <= 1'b0;

		if (reset) begin
			state         <= ST_IDLE;
			snap_req      <= 1'b0;
			snap_hold     <= 1'b0;
			bus_active    <= 1'b0;
			oam_rden      <= 1'b0;
			undo_en       <= 1'b0;
			undo_ptr      <= 13'd0;
			undo_overflow <= 1'b0;
		end else begin
			// Track LIFO undo stack pointer during live streaming
			if (undo_push) begin
				if (!undo_ptr[12])
					undo_ptr <= undo_ptr + 13'd1;
				else
					undo_overflow <= 1'b1;
			end

			case (state)
				ST_IDLE: begin
					snap_req   <= 1'b0;
					snap_hold  <= 1'b0;
					bus_active <= 1'b0;
					oam_rden   <= 1'b0;
					undo_en    <= 1'b0;
					if (save_req) begin
						op_addr    <= savestate_addr;
						op_has_chr <= rewind_has_chr;
						op_chr_32k <= rewind_chr_32k;
						snap_req   <= 1'b1;
						state      <= ST_WAIT_VBLANK;
					end
				end

				ST_WAIT_VBLANK: begin
					if (!rewind_on) begin
						snap_req <= 1'b0;
						state    <= ST_IDLE;
					end else if (snap_can_enter) begin
						snap_req   <= 1'b0;
						snap_hold  <= 1'b1;
						freeze_cnt <= 9'd0;
						oam_addr   <= 8'd0;
						oam_rden   <= 1'b1;
						state      <= ST_FREEZE;
					end
				end

				// Exact 288-clock atomic capture (1 entry edge + 287 held edges = 72 PPU dots):
				// - Reads all 256 OAM bytes (1-cycle latency in ppu.sv)
				// - Reads all 64 internal savestate registers (combinational bus_dout)
				// - Releases NES clocks into 864-clock catch-up and enables LIFO undo tracking
				ST_FREEZE: begin
					if (freeze_cnt < 9'd255)
						oam_addr <= oam_addr + 8'd1;
					if (freeze_cnt == 9'd255)
						oam_rden <= 1'b0;
					if (freeze_cnt >= 9'd1 && freeze_cnt <= 9'd256) begin
						oam_we    <= 1'b1;
						oam_waddr <= oam_snap_idx[7:0];
						oam_wdata <= oam_rdata;
					end

					if (freeze_cnt == 9'd191) begin
						bus_adr    <= 10'd0;
						bus_active <= 1'b1;
					end else if (freeze_cnt >= 9'd192 && freeze_cnt <= 9'd255) begin
						int_we    <= 1'b1;
						int_waddr <= bus_adr[5:0];
						int_wdata <= bus_dout;
						bus_adr   <= bus_adr + 10'd1;
						if (freeze_cnt == 9'd255)
							bus_active <= 1'b0;
					end

					if (freeze_cnt == 9'd286) begin
						snap_hold     <= 1'b0;
						undo_en       <= 1'b1;
						undo_ptr      <= 13'd0;
						undo_overflow <= 1'b0;
						ddram_adr     <= op_addr + 26'd2;
						int_idx       <= 6'd0;
						state         <= ST_INT_READ;
					end else begin
						freeze_cnt <= freeze_cnt + 9'd1;
					end
				end

				// Stream 64x64-bit internal registers from int_snap to DDR3
				ST_INT_READ: begin
					state <= ST_INT_SEND;
				end

				ST_INT_SEND: begin
					ddram_din <= int_q;
					ddram_be  <= 8'hFF;
					ddram_ena <= 1'b1;
					state     <= ST_INT_WAIT;
				end

				ST_INT_WAIT: begin
					if (ddram_done) begin
						ddram_adr <= ddram_adr + 26'd2;
						if (int_idx < 6'd63) begin
							int_idx <= int_idx + 6'd1;
							state   <= ST_INT_READ;
						end else begin
							cur_region <= 3'd0;
							state      <= ST_MEM_NEXT;
						end
					end
				end

				// Stream OAM, CHR (optional), VRAM, CPU-RAM, CARTRAM to DDR3
				ST_MEM_NEXT: begin
					if (cur_region == 3'd5) begin
						state <= ST_UNDO_DRAIN;
					end else if (cur_region == 3'd1 && !op_has_chr) begin
						cur_region <= 3'd2;
					end else begin
						case (cur_region)
							3'd0: reg_size <= 16'd256;
							3'd1: reg_size <= op_chr_32k ? 16'd32768 : 16'd8192;
							3'd2: reg_size <= 16'd2048;
							3'd3: reg_size <= 16'd2048;
							default: reg_size <= 16'd32768;
						endcase
						stream_addr <= 16'd0;
						byte_cnt    <= 3'd0;
						state       <= ST_MEM_PRE;
					end
				end

				ST_MEM_PRE: begin
					// BRAM latches byte 0 on this clock; advance address for byte 1
					stream_addr <= stream_addr + 16'd1;
					byte_cnt    <= 3'd0;
					state       <= ST_MEM_PACK;
				end

				ST_MEM_PACK: begin
					ddram_din[byte_cnt * 8 +: 8] <= sel_stream_byte;
					if (byte_cnt < 3'd7) begin
						byte_cnt    <= byte_cnt + 3'd1;
						stream_addr <= stream_addr + 16'd1;
					end else begin
						ddram_be  <= 8'hFF;
						ddram_ena <= 1'b1;
						state     <= ST_MEM_WAIT;
					end
				end

				ST_MEM_WAIT: begin
					if (ddram_done) begin
						ddram_adr <= ddram_adr + 26'd2;
						if (stream_addr < reg_size) begin
							state <= ST_MEM_PRE;
						end else begin
							cur_region <= cur_region + 3'd1;
							state      <= ST_MEM_NEXT;
						end
					end
				end

				// Freeze undo stack once any in-flight 2-cycle snoop finishes
				ST_UNDO_DRAIN: begin
					if (!snoop_phase && !p0_v && !p1_v && !p2_v) begin
						undo_en <= 1'b0;
						if (undo_overflow) begin
							// Safety abort: never commit header if undo buffer overflowed
							state <= ST_IDLE;
						end else if (undo_ptr == 13'd0) begin
							state <= ST_WRITE_HDR;
						end else begin
							undo_idx <= undo_ptr[11:0] - 12'd1;
							state    <= ST_UNDO_READ;
						end
					end
				end

				// LIFO reverse playback: oldest T0 byte always wins
				ST_UNDO_READ: begin
					state <= ST_UNDO_PATCH;
				end

				ST_UNDO_PATCH: begin
					if (u_skip_chr) begin
						if (undo_idx == 12'd0)
							state <= ST_WRITE_HDR;
						else begin
							undo_idx <= undo_idx - 12'd1;
							state    <= ST_UNDO_READ;
						end
					end else begin
						ddram_adr <= undo_ddram_adr;
						ddram_din <= {8{u_byte}};
						ddram_be  <= 8'b0000_0001 << u_off[2:0];
						ddram_ena <= 1'b1;
						state     <= ST_UNDO_WAIT;
					end
				end

				ST_UNDO_WAIT: begin
					if (ddram_done) begin
						if (undo_idx == 12'd0)
							state <= ST_WRITE_HDR;
						else begin
							undo_idx <= undo_idx - 12'd1;
							state    <= ST_UNDO_READ;
						end
					end
				end

				// Commit "REW" + profile header last (only after DDR3 image is complete)
				ST_WRITE_HDR: begin
					ddram_adr <= op_addr;
					ddram_din <= {24'h524557, 5'b00000, 1'b0, op_has_chr, op_chr_32k, 32'd1};
					ddram_be  <= 8'hFF;
					ddram_ena <= 1'b1;
					state     <= ST_WRITE_HDR_WAIT;
				end

				ST_WRITE_HDR_WAIT: begin
					if (ddram_done)
						state <= ST_IDLE;
				end
			endcase
		end
	end

endmodule
