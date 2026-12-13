derive_pll_clocks
derive_clock_uncertainty

set_multicycle_path -from {emu|sdram|*} -to [get_clocks {*|pll|pll_inst|altera_pll_i|*[2].*|divclk}] -start -setup 2
set_multicycle_path -from {emu|sdram|*} -to [get_clocks {*|pll|pll_inst|altera_pll_i|*[2].*|divclk}] -start -hold 1

set_multicycle_path -from [get_clocks {*|pll|pll_inst|altera_pll_i|*[2].*|divclk}] -to {emu|sdram|*} -setup 2
set_multicycle_path -from [get_clocks {*|pll|pll_inst|altera_pll_i|*[2].*|divclk}] -to {emu|sdram|*} -hold 1

set_false_path -from {emu|mapper_flags*}
set_false_path -from {emu|downloading*}

# PAL and Dendy reconfigure the PLL to a 26.601712 MHz master clock and 53.203424 MHz CLK_VIDEO,
# while timing analysis only sees the compiled NTSC rates. Hold the master and video domains to
# the PAL periods; SDRAM runs at 3x the master clock there, slower than NTSC, so it is covered.
set nes_clk [get_clocks {*|pll|pll_inst|altera_pll_i|*[2].*|divclk}]
set nes_vid [get_clocks {*|pll|pll_inst|altera_pll_i|*[1].*|divclk}]
set_max_delay -from $nes_clk -to $nes_clk 37.592
set_max_delay -from $nes_vid -to $nes_vid 18.796
set_max_delay -from $nes_clk -to $nes_vid 18.796
set_max_delay -from $nes_vid -to $nes_clk 18.796
