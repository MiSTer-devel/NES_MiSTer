// Switches the PLL between the NTSC (compiled) and PAL/Dendy master clocks.
//
// NTSC and Vs. run 21.477272 MHz. PAL and Dendy take 26.601712 MHz: VCO 478.83 MHz (M 9, K 0.5766),
// counters 6, 9 and 18 instead of 5, 10 and 20, so SDRAM runs at 3x the master clock. Rewriting the
// counters disturbs the clocks, so a switch waits for any download to finish, stalls new ones,
// holds the SDRAM controller at NOP, resets the PLL to line the counters up again, and only then
// reports the new region as applied.

module pll_region (
	input             clk_50,          // reconfiguration management clock
	input             clk,             // master clock
	input             clk_sdram,
	input             pal_req,         // wanted region needs the PAL/Dendy clock (clk domain)
	input             download,        // a file download is in progress (clk domain)
	input             locked,          // PLL lock
	input             sdram_ready,     // SDRAM controller initialised (clk_sdram domain)

	input             cfg_waitrequest,
	output reg        cfg_write = 0,
	output reg  [5:0] cfg_address = 0,
	output reg [31:0] cfg_data = 0,
	output reg        pll_rst = 0,

	output            sdram_hold,      // clk_sdram domain: issue NOPs only
	output            busy,            // clk domain: stall downloads, keep the core in reset
	output            pal_applied      // clk domain: the clocks run at the PAL/Dendy rate
);

reg [1:0] dl_s, pal_s;
reg       pal_cfg = 0;                 // region the PLL is programmed for
reg       target  = 0;
reg       armed   = 0;
reg [4:0] lead    = 0;
reg [3:0] state   = 0;
reg [7:0] rst_cnt = 0;
reg       seq     = 0;                 // a switch is under way, up to the end of the PLL reset

always @(posedge clk_50) begin
	dl_s  <= {dl_s[0], download};
	pal_s <= {pal_s[0], pal_req};

	cfg_write <= 0;
	pll_rst   <= |rst_cnt;
	seq       <= armed | |state | |rst_cnt;
	if (rst_cnt) rst_cnt <= rst_cnt - 1'd1;

	// Start only between downloads; the lead-in lets the stalls reach the other clock domains.
	if (!armed && !state && !rst_cnt && pal_s[1] != pal_cfg && !dl_s[1]) begin
		armed  <= 1;
		target <= pal_s[1];
		lead   <= 5'd31;
	end
	if (armed) begin
		if (lead) lead <= lead - 1'd1;
		else begin
			armed <= 0;
			state <= 1;
		end
	end

	if (!cfg_waitrequest && state) begin
		state <= state + 1'd1;
		case (state)
			1: begin
					cfg_address <= 0;
					cfg_data <= 0;
					cfg_write <= 1;
				end
			3: begin
					cfg_address <= 4;
					cfg_data <= target ? 32'h00020504 : 32'h00000404;     // M
					cfg_write <= 1;
				end
			5: begin
					cfg_address <= 5;
					cfg_data <= target ? 32'h00000303 : 32'h00020302;     // C0, SDRAM
					cfg_write <= 1;
				end
			7: begin
					cfg_address <= 5;
					cfg_data <= target ? 32'h00060504 : 32'h00040505;     // C1, CLK_VIDEO
					cfg_write <= 1;
				end
			9: begin
					cfg_address <= 5;
					cfg_data <= target ? 32'h00080909 : 32'h00080A0A;     // C2, master clock
					cfg_write <= 1;
				end
			11: begin
					cfg_address <= 7;
					cfg_data <= target ? 32'd2476548237 : 32'd2537933971; // K
					cfg_write <= 1;
				end
			13: begin
					cfg_address <= 2;
					cfg_data <= 0;
					cfg_write <= 1;
				end
			15: begin
					rst_cnt <= 8'd255;
					pal_cfg <= target;
				end
		endcase
	end
end

reg [1:0] hold_s;
always @(posedge clk_sdram) hold_s <= {hold_s[0], seq};
assign sdram_hold = hold_s[1];

// Busy until the switch is over, the PLL has relocked and the SDRAM controller has reinitialised.
reg [1:0] seq_c, lock_c, ready_c, pal_c;
always @(posedge clk) begin
	seq_c   <= {seq_c[0], seq};
	lock_c  <= {lock_c[0], locked};
	ready_c <= {ready_c[0], sdram_ready};
	pal_c   <= {pal_c[0], pal_cfg};
end
assign busy        = seq_c[1] | ~lock_c[1] | ~ready_c[1];
assign pal_applied = pal_c[1];

endmodule
