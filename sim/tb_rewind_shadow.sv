`timescale 1ns/1ps
// =============================================================================
// tb_rewind_shadow.sv — Self-Checking Icarus Verilog Testbench for Milestone 4
// =============================================================================
// Verifies rtl/rewind_shadow.sv bit-for-bit:
//   Test A: SDRAM write snooping across ch0/ch1/ch2 (including simultaneous
//           ch0_wr + ch1_wr rising edges on the exact same clock)
//   Test B: Exact 288-clock micro-freeze (72 PPU dots), OAM/internals capture,
//           background DDR3 streaming + LIFO undo rollback under heavy live
//           multi-writes (V0 -> V1 -> V2 -> V3) to all 4 RAM regions!
//   Test C: Subsequent CHR-ROM snapshot sees the latest live (V3) state and
//           skips CHR-RAM cleanly with exact DDR3 layout matching savestates.vhd
//   Test D: Clean abort if rewind_on drops during ST_WAIT_VBLANK
// =============================================================================

module tb_rewind_shadow;

	reg         clk = 1'b0;
	always #23 clk = ~clk; // ~21.7 MHz

	reg         reset          = 1'b1;
	reg         save_req       = 1'b0;
	reg         rewind_on      = 1'b1;
	reg  [25:0] savestate_addr = 26'd0;
	reg         rewind_has_chr = 1'b0;
	reg         rewind_chr_32k = 1'b0;
	wire        busy;

	reg         snap_can_enter = 1'b0;
	wire        snap_req;
	wire        snap_hold;

	wire  [9:0] bus_adr;
	wire        bus_active;
	reg  [63:0] int_regs [0:63];
	wire [63:0] bus_dout = bus_active ? int_regs[bus_adr[5:0]] : 64'd0;

	wire  [7:0] oam_addr;
	wire        oam_rden;
	reg   [7:0] oam_mem [0:255];
	reg   [7:0] oam_rdata = 8'd0;

	// Exact 1-cycle PPU OAM read latency matching rtl/ppu.sv:619
	always @(posedge clk) begin
		if (oam_rden)
			oam_rdata <= oam_mem[oam_addr];
	end

	reg  [24:0] ch0_addr = 25'd0;
	reg         ch0_wr   = 1'b0;
	reg   [7:0] ch0_din  = 8'd0;
	reg  [24:0] ch1_addr = 25'd0;
	reg         ch1_wr   = 1'b0;
	reg   [7:0] ch1_din  = 8'd0;
	reg  [24:0] ch2_addr = 25'd0;
	reg         ch2_wr   = 1'b0;
	reg   [7:0] ch2_din  = 8'd0;

	wire [63:0] ddram_din;
	wire [25:0] ddram_adr;
	wire        ddram_ena;
	wire  [7:0] ddram_be;
	reg         ddram_done = 1'b0;

	// Behavioral DDR3 backing store (32768 QWORDs = 256 KiB -> 2 x 128 KiB slots)
	reg  [63:0] ddr_mem [0:32767];
	integer     ddram_b;

	always @(posedge clk) begin
		ddram_done <= 1'b0;
		if (ddram_ena) begin
			ddram_done <= 1'b1;
			for (ddram_b = 0; ddram_b < 8; ddram_b = ddram_b + 1) begin
				if (ddram_be[ddram_b])
					ddr_mem[ddram_adr[15:1]][ddram_b * 8 +: 8] <= ddram_din[ddram_b * 8 +: 8];
			end
		end
	end

	rewind_shadow dut (
		.clk            (clk),
		.reset          (reset),
		.save_req       (save_req),
		.rewind_on      (rewind_on),
		.savestate_addr (savestate_addr),
		.rewind_has_chr (rewind_has_chr),
		.rewind_chr_32k (rewind_chr_32k),
		.busy           (busy),
		.snap_can_enter (snap_can_enter),
		.snap_req       (snap_req),
		.snap_hold      (snap_hold),
		.bus_adr        (bus_adr),
		.bus_active     (bus_active),
		.bus_dout       (bus_dout),
		.oam_addr       (oam_addr),
		.oam_rden       (oam_rden),
		.oam_rdata      (oam_rdata),
		.ch0_addr       (ch0_addr),
		.ch0_wr         (ch0_wr),
		.ch0_din        (ch0_din),
		.ch1_addr       (ch1_addr),
		.ch1_wr         (ch1_wr),
		.ch1_din        (ch1_din),
		.ch2_addr       (ch2_addr),
		.ch2_wr         (ch2_wr),
		.ch2_din        (ch2_din),
		.ddram_din      (ddram_din),
		.ddram_adr      (ddram_adr),
		.ddram_ena      (ddram_ena),
		.ddram_be       (ddram_be),
		.ddram_done     (ddram_done)
	);

	// Golden T0 RAM mirrors for bit-exact verification
	reg [7:0] exp_chr  [0:8191];
	reg [7:0] exp_vram [0:2047];
	reg [7:0] exp_cpu  [0:2047];
	reg [7:0] exp_cram [0:32767];

	task automatic tick(input integer n);
		integer k;
		begin
			for (k = 0; k < n; k = k + 1)
				@(posedge clk);
		end
	endtask

	task automatic wr_ch0(input [24:0] addr, input [7:0] data);
		begin
			ch0_addr <= addr;
			ch0_din  <= data;
			ch0_wr   <= 1'b1;
			tick(4);
			ch0_wr   <= 1'b0;
			tick(4);
		end
	endtask

	task automatic wr_ch1(input [24:0] addr, input [7:0] data);
		begin
			ch1_addr <= addr;
			ch1_din  <= data;
			ch1_wr   <= 1'b1;
			tick(5);
			ch1_wr   <= 1'b0;
			tick(7);
		end
	endtask

	task automatic wr_ch2(input [24:0] addr, input [7:0] data);
		begin
			ch2_addr <= addr;
			ch2_din  <= data;
			ch2_wr   <= 1'b1;
			tick(3);
			ch2_wr   <= 1'b0;
			tick(2);
		end
	endtask

	function automatic [7:0] ddr_byte(input [25:0] region_base_dw, input integer byte_off);
		reg [25:0] dw;
		reg [2:0]  lane;
		begin
			dw   = region_base_dw + {byte_off[25:3], 1'b0};
			lane = byte_off[2:0];
			ddr_byte = ddr_mem[dw[15:1]][lane * 8 +: 8];
		end
	endfunction

	integer i, hold_cycles, errs;
	reg [7:0] got_b, exp_b;

	initial begin
		$display("=== [tb_rewind_shadow] Starting Milestone 4 Shadow-BRAM Testbench ===");
		errs = 0;

		for (i = 0; i < 32768; i = i + 1) ddr_mem[i] = 64'hDEAD_BEEF_DEAD_BEEF;
		for (i = 0; i < 64; i = i + 1)    int_regs[i] = {32'hA500_0000 + i, 32'h5A00_0000 + i};
		for (i = 0; i < 256; i = i + 1)   oam_mem[i]  = (i * 3 + 7) & 8'hFF;

		for (i = 0; i < 8192; i = i + 1)  exp_chr[i]  = 8'h00;
		for (i = 0; i < 2048; i = i + 1)  exp_vram[i] = 8'h00;
		for (i = 0; i < 2048; i = i + 1)  exp_cpu[i]  = 8'h00;
		for (i = 0; i < 32768; i = i + 1) exp_cram[i] = 8'h00;

		// Match Cyclone V M10K power-on zero state in simulation
		for (i = 0; i < 32768; i = i + 1) dut.chr_shadow[i]  = 8'h00;
		for (i = 0; i < 2048; i = i + 1)  dut.vram_shadow[i] = 8'h00;
		for (i = 0; i < 2048; i = i + 1)  dut.cpu_shadow[i]  = 8'h00;
		for (i = 0; i < 32768; i = i + 1) dut.cram_shadow[i] = 8'h00;

		tick(5);
		reset <= 1'b0;
		tick(5);

		// ---------------------------------------------------------------------
		// TEST A: Populate shadow BRAMs via ch0, ch1, ch2 (including simultaneous)
		// ---------------------------------------------------------------------
		$display("[TEST A] Snooping ch0/ch1/ch2 writes (including simultaneous ch0+ch1)...");

		// Back-to-back 5-clock ch2 writes (mimicking savestate/rewind load)
		for (i = 0; i < 64; i = i + 1) begin
			wr_ch2(25'h0200000 + i, (i ^ 8'h11));       exp_chr[i]  = (i ^ 8'h11);
			wr_ch2(25'h03A0000 + i, (i ^ 8'h22));       exp_vram[i] = (i ^ 8'h22);
			wr_ch2(25'h0380000 + i, (i ^ 8'h33));       exp_cpu[i]  = (i ^ 8'h33);
			wr_ch2(25'h03C0000 + i, (i ^ 8'h44));       exp_cram[i] = (i ^ 8'h44);
		end
		// Boundary bytes at very top of each region
		wr_ch0(25'h0201FFF, 8'hE1); exp_chr[8191]   = 8'hE1;
		wr_ch0(25'h03A07FF, 8'hE2); exp_vram[2047]  = 8'hE2;
		wr_ch1(25'h03807FF, 8'hE3); exp_cpu[2047]   = 8'hE3;
		wr_ch1(25'h03C7FFF, 8'hE4); exp_cram[32767] = 8'hE4;

		// Simultaneous ch0_wr + ch1_wr rising edge on the EXACT SAME CLOCK
		ch0_addr <= 25'h03A0123; ch0_din <= 8'hB1; ch0_wr <= 1'b1; exp_vram[16'h123] = 8'hB1;
		ch1_addr <= 25'h0380456; ch1_din <= 8'hB2; ch1_wr <= 1'b1; exp_cpu[16'h456]  = 8'hB2;
		tick(4);
		ch0_wr <= 1'b0;
		ch1_wr <= 1'b0;
		tick(8);

		// ---------------------------------------------------------------------
		// TEST B: 8 KiB CHR-RAM Snapshot + Heavy Live Mutations During Streaming
		// ---------------------------------------------------------------------
		$display("[TEST B] Capturing 8K CHR-RAM slot with live multi-write LIFO undo bombardment...");
		savestate_addr <= 26'h000000;
		rewind_has_chr <= 1'b1;
		rewind_chr_32k <= 1'b0;
		save_req       <= 1'b1;
		tick(1);
		save_req       <= 1'b0;

		// Wait for snap_req, then grant snap_can_enter for 1 clock
		while (!snap_req) tick(1);
		snap_can_enter <= 1'b1;
		tick(1);
		snap_can_enter <= 1'b0;

		// Measure exact snap_hold duration (1 entry edge + 287 held edges = 288 total)
		hold_cycles = 0;
		while (!snap_hold) tick(1);
		while (snap_hold) begin
			hold_cycles = hold_cycles + 1;
			tick(1);
		end
		if (hold_cycles !== 287) begin
			$display("FAIL: Expected 287 snap_hold clocks (288 total frozen), got %0d!", hold_cycles);
			$fatal(1);
		end
		$display("  [OK] Atomic micro-freeze = %0d + 1 = 288 clocks (72 PPU dots)", hold_cycles);

		// IMMEDIATELY bombard all 4 RAM regions with rapid V0->V1->V2->V3 writes
		// while rewind_shadow is streaming in the background!
		// Mutation 1: Early (before streamer reaches CPU/CRAM)
		wr_ch0(25'h0200005, 8'h91);
		wr_ch0(25'h0200005, 8'h92);
		wr_ch0(25'h0200005, 8'h93); // V3

		wr_ch0(25'h03A0003, 8'h81);
		wr_ch0(25'h03A0003, 8'h82); // V2

		wr_ch1(25'h0380007, 8'h71);
		wr_ch1(25'h0380007, 8'h72);
		wr_ch1(25'h0380007, 8'h73); // V3

		wr_ch1(25'h03C000A, 8'h61);
		wr_ch1(25'h03C000A, 8'h62);
		wr_ch1(25'h03C000A, 8'h63); // V3

		// Wait mid-stream and hit already-streamed CHR + top of CRAM simultaneously!
		tick(6000);
		ch0_addr <= 25'h0200000; ch0_din <= 8'hF1; ch0_wr <= 1'b1;
		ch1_addr <= 25'h03C7FFF; ch1_din <= 8'hF2; ch1_wr <= 1'b1;
		tick(4);
		ch0_wr <= 1'b0; ch1_wr <= 1'b0;
		tick(8);
		wr_ch1(25'h03C7FFF, 8'hF3); // second write to very last byte of CRAM!

		// Wait for streaming + LIFO undo + header commit to finish
		while (busy) tick(1);
		tick(5);

		// Verify header at op_addr + 0
		if (ddr_mem[0] !== 64'h52455702_00000001) begin
			$display("FAIL: Slot 0 header mismatch! got=%h expected=5245570200000001", ddr_mem[0]);
			$fatal(1);
		end

		// Verify all 64 internal registers (+2..+128 DWORDs -> QWORD 1..64)
		for (i = 0; i < 64; i = i + 1) begin
			if (ddr_mem[1 + i] !== int_regs[i]) begin
				$display("FAIL: Internal reg[%0d] mismatch! got=%h exp=%h", i, ddr_mem[1 + i], int_regs[i]);
				errs = errs + 1;
			end
		end

		// Verify all 256 OAM bytes (base = +130 DWORDs)
		for (i = 0; i < 256; i = i + 1) begin
			got_b = ddr_byte(26'd130, i);
			if (got_b !== oam_mem[i]) begin
				$display("FAIL: OAM[%0d] mismatch! got=%h exp=%h", i, got_b, oam_mem[i]);
				errs = errs + 1;
			end
		end

		// Verify CHR (base = +194 DWORDs, 8192 bytes)
		for (i = 0; i < 8192; i = i + 1) begin
			got_b = ddr_byte(26'd194, i);
			if (got_b !== exp_chr[i]) begin
				$display("FAIL: CHR[%0d] mismatch! got=%h exp=%h", i, got_b, exp_chr[i]);
				errs = errs + 1;
			end
		end

		// Verify VRAM (base = 194 + 2048 = 2242 DWORDs, 2048 bytes)
		for (i = 0; i < 2048; i = i + 1) begin
			got_b = ddr_byte(26'd2242, i);
			if (got_b !== exp_vram[i]) begin
				$display("FAIL: VRAM[%0d] mismatch! got=%h exp=%h", i, got_b, exp_vram[i]);
				errs = errs + 1;
			end
		end

		// Verify CPU-RAM (base = 2242 + 512 = 2754 DWORDs, 2048 bytes)
		for (i = 0; i < 2048; i = i + 1) begin
			got_b = ddr_byte(26'd2754, i);
			if (got_b !== exp_cpu[i]) begin
				$display("FAIL: CPU[%0d] mismatch! got=%h exp=%h", i, got_b, exp_cpu[i]);
				errs = errs + 1;
			end
		end

		// Verify CARTRAM (base = 2754 + 512 = 3266 DWORDs, 32768 bytes)
		for (i = 0; i < 32768; i = i + 1) begin
			got_b = ddr_byte(26'd3266, i);
			if (got_b !== exp_cram[i]) begin
				$display("FAIL: CRAM[%0d] mismatch! got=%h exp=%h", i, got_b, exp_cram[i]);
				errs = errs + 1;
			end
		end

		if (errs > 0) begin
			$display("TEST B FAILED with %0d byte mismatches!", errs);
			$fatal(1);
		end
		$display("[TEST B] PASS (all 45,824 bytes + 64 internals + LIFO undo bit-exact!)");

		// ---------------------------------------------------------------------
		// TEST C: Second Snapshot (CHR-ROM mode) Sees Live V3 Values!
		// ---------------------------------------------------------------------
		$display("[TEST C] Capturing CHR-ROM slot 1 verifying live V3 mutations persisted...");
		savestate_addr <= 26'h008000; // Slot 1 (QWORD 16384)
		rewind_has_chr <= 1'b0;
		rewind_chr_32k <= 1'b0;
		save_req       <= 1'b1;
		tick(1);
		save_req       <= 1'b0;

		while (!snap_req) tick(1);
		snap_can_enter <= 1'b1; tick(1); snap_can_enter <= 1'b0;
		while (busy) tick(1);
		tick(5);

		if (ddr_mem[16384] !== 64'h52455700_00000001) begin
			$display("FAIL: Slot 1 CHR-ROM header mismatch! got=%h", ddr_mem[16384]);
			$fatal(1);
		end
		// In CHR-ROM mode: VRAM starts at +194, CPU at +706, CRAM at +1218
		if (ddr_byte(26'h008000 + 26'd194,  16'h0003) !== 8'h82 ||
		    ddr_byte(26'h008000 + 26'd706,  16'h0007) !== 8'h73 ||
		    ddr_byte(26'h008000 + 26'd1218, 16'h000A) !== 8'h63 ||
		    ddr_byte(26'h008000 + 26'd1218, 16'h7FFF) !== 8'hF3) begin
			$display("FAIL: Slot 1 live V3 values did not persist in shadow BRAM!");
			$fatal(1);
		end
		$display("[TEST C] PASS");

		// ---------------------------------------------------------------------
		// TEST D: Clean Abort When rewind_on Drops in ST_WAIT_VBLANK
		// ---------------------------------------------------------------------
		$display("[TEST D] Verifying clean abort if rewind_on drops before VBlank...");
		ddr_mem[16384] = 64'hCAFE_BABE_CAFE_BABE;
		savestate_addr <= 26'h008000;
		save_req       <= 1'b1;
		tick(1);
		save_req       <= 1'b0;
		tick(5);
		if (!busy || !snap_req) begin
			$display("FAIL: Expected busy=1 and snap_req=1 in ST_WAIT_VBLANK!");
			$fatal(1);
		end
		rewind_on <= 1'b0;
		tick(3);
		if (busy || snap_req || ddr_mem[16384] !== 64'hCAFE_BABE_CAFE_BABE) begin
			$display("FAIL: Clean abort failed!");
			$fatal(1);
		end
		$display("[TEST D] PASS");

		$display("=== [tb_rewind_shadow] ALL 4 TESTS PASSED! ===");
		$finish;
	end

endmodule
