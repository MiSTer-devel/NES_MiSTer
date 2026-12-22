// 2A03 sprite DMA, DMC DMA, address mux and DMA buffer.
//
// Each CPU cycle has two update points, both on clk_sys:
//
//   phi1      start of the cycle, the same edge where the CPU core samples RDY and puts out its
//             address. ACLK1 (get cycle) or ACLK2 (put cycle) latches update here.
//   phi2_end  end of the cycle, where the data bus is final. Register writes, the DMA buffer,
//             and the read-cycle checks that start a DMA happen here.
//
// The CPU core holds a read cycle when RDY is low at the end of its phase 2, and never holds
// a write, so both DMAs confirm their start on a read (an opcode fetch on the 2A07):
//
//   $4014 on a put:  W h h S s S s ... S s r      (514 halted cycles)
//   $4014 on a get:  W h S s S s ... S s r        (513)
//   DMC reload:      h h h D r                    (halt on put; 3 when it lands on a get)
//
// S reads memory on get cycles, s writes $2004 on put cycles, D is the DMC fetch, which also
// lands on a get cycle and pauses the sprite DMA for one get/put pair.

module rp2a03_dma (
	input  logic        clk,
	input  logic        reset,
	input  logic        phi1,
	input  logic        phi2_end,
	input  logic        put,          // this cycle is a put cycle

	input  logic [15:0] cpu_addr,
	input  logic        cpu_rnw,
	input  logic        cpu_read,     // a cycle a DMA may halt: R/W, or SYNC on the 2A07
	input  logic  [7:0] cpu_dout,
	output logic        rdy,

	input  logic        dmc_req,      // sample buffer empty while playback is enabled
	input  logic [15:0] dmc_addr,
	output logic        dmc_ack,      // the DMC owns this cycle and takes the byte at its end

	input  logic  [7:0] din,          // internal data bus
	output logic [15:0] aout,
	output logic        rnw,
	output logic  [7:0] dout,
	output logic        dma_bus       // a DMA owns the address bus
);

	// Sprite DMA
	logic [7:0] spr_page = 8'd0;      // $4014
	logic [7:0] spr_lo   = 8'd0;      // low address counter
	logic [7:0] spr_buf  = 8'd0;      // byte carried from the read to the $2004 write
	logic       spr_start  = 0;       // $4014 written, waiting for a read cycle
	logic       spr_run    = 0;       // confirmed on a read cycle
	logic       spr_on     = 0;       // running (inverse of NOSPR)
	logic       spr_wait_n = 1;       // DOSPR latch
	logic       spr_last   = 0;       // the low counter was $FF at the last get
	logic       toggle     = 0;       // put cycle, as latched at phase 1

	// DMC DMA
	logic       dmc_start = 0;        // DMAStart
	logic       dmc_run1  = 0;        // DMAStart at the last put
	logic       dmc_run   = 0;        // RUNDMC: holds the sprite DMA around a fetch
	logic       dmc_bus   = 0;        // the DMC owns the address bus (inverse of /DMCAB)

	wire spr_ppu = spr_on & ~dmc_run & toggle;
	wire spr_cpu = spr_on & ~dmc_run & ~toggle;

	// The register decoder takes A15-5 from the core and A4-0 from the mux.
	wire w4014 = ~cpu_rnw && cpu_addr[15:5] == 11'h200 && aout[4:0] == 5'h14;

	// Phase 2 results. A DMC fetch fills the buffer, which drops its own request.
	wire spr_start_next = (spr_start | w4014) & ~spr_on;
	wire dmc_start_next = dmc_req & ~dmc_bus & (dmc_start | cpu_read);

	assign rdy = ~spr_start & ~spr_on & ~dmc_start & ~dmc_bus;

	// RDY as the core will sample it at the end of this cycle.
	wire rdy_end = ~spr_start_next & ~spr_on & ~dmc_start_next & ~dmc_bus;

	always_ff @(posedge clk) begin
		if (reset) begin
			spr_lo     <= 8'd0;
			spr_start  <= 0;
			spr_run    <= 0;
			spr_on     <= 0;
			spr_wait_n <= 1;
			spr_last   <= 0;
			toggle     <= 0;
			dmc_start  <= 0;
			dmc_run1   <= 0;
			dmc_run    <= 0;
			dmc_bus    <= 0;
		end else if (phi1) begin
			toggle <= put;

			// The enable delay can drop the request at any phase 1.
			dmc_start <= dmc_start & dmc_req;

			if (~put) begin
				spr_on   <= spr_run;
				spr_last <= &spr_lo;
				dmc_run  <= dmc_run1;
				if (dmc_run1)
					dmc_bus <= 1;
				if (spr_run)
					spr_start <= 0;
			end else begin
				spr_wait_n <= ~spr_start;
				dmc_run1   <= dmc_start;
				dmc_bus    <= 0;
				if (spr_on & ~dmc_run) begin
					spr_lo <= spr_lo + 8'd1;
					if (spr_last)
						spr_run <= 0;
				end
			end
		end else if (phi2_end) begin
			if (~spr_ppu)
				spr_buf <= din;

			if (w4014) begin
				spr_page <= cpu_dout;
				spr_lo   <= 8'd0;
			end
			spr_start <= spr_start_next;
			if (~spr_wait_n & cpu_read)
				spr_run <= 1;

			dmc_start <= dmc_start_next;
		end
	end

	// The selects never overlap, so the order here is not a priority.
	always_comb begin
		if (spr_ppu)
			aout = 16'h2004;
		else if (spr_cpu)
			aout = {spr_page, spr_lo};
		else if (dmc_bus)
			aout = dmc_addr;
		else
			aout = cpu_addr;
	end

	assign rnw     = cpu_rnw & ~spr_ppu;
	assign dout    = spr_ppu ? spr_buf : cpu_dout;
	assign dmc_ack = dmc_bus;
	assign dma_bus = spr_ppu | spr_cpu | dmc_bus;

endmodule
