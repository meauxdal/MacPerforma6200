derive_pll_clocks
derive_clock_uncertainty

# The CPU, the board and the SDRAM share one 75 MHz clock.
#
# The dot clock has its own PLL and shares nothing with the rest but
# synchronizers, toggles and two-clock RAM. The PLL starts at 30.24 MHz, but
# the 16-inch monitor runs it at 57.6 MHz, so it is checked at both.
set dot_clk [get_clocks -nowarn {emu|pll_video|*|divclk}]
set dot_pin [get_pins -nowarn -compatibility_mode {emu|pll_video|*|divclk}]
if {[get_collection_size $dot_clk] == 1 && [get_collection_size $dot_pin] == 1} {
	create_clock -add -name dot_fast -period 17.361 $dot_pin
	set_clock_groups -asynchronous -group $dot_clk
	set_clock_groups -asynchronous -group [get_clocks {dot_fast}]
} else {
	post_message -type error "MacPerforma6200.sdc: dot clock not found"
}
