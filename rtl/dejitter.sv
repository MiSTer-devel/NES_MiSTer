// De-jitter: the NTSC odd-frame skip drops a dot, which upsets scalers and displays. Instead
// the whole system stops for one dot, and the video side shows a replacement dot at the end of
// the line. The emulated machine runs exactly as before, a few master clocks per frame later.

module dejitter (
	input        clk,
	input        enable,
	input        skip,       // the dot about to be skipped
	input  [2:0] dot_len,    // master clocks per dot
	output       freeze,     // stop the master clock at the next dot_late
	output       fake_dot    // video shows dot 340
);

// Loaded with 2 * dot_len - 1 and counted down. The master clock stops at the first dot_late
// inside the freeze, which leaves it stopped for exactly one dot.
reg [4:0] cnt = 5'd0;

always @(posedge clk)
	if (enable && skip && cnt == 5'd0)
		cnt <= {dot_len - 3'd1, 1'b0} + 5'd1;
	else if (|cnt)
		cnt <= cnt - 5'd1;

assign freeze   = (cnt >= 5'd3);
assign fake_dot = freeze && (cnt < 5'd6);

endmodule
