// The machine's one clock. The names inside are the ones sys/sys_top.sdc and
// rtl/pll.qip look for.
module pll (
	input  wire refclk,                    // 50 MHz
	output wire outclk_0,                  // 75 MHz
	output wire locked
);
	pll_0002 pll_inst (.refclk(refclk), .outclk_0(outclk_0), .locked(locked));
endmodule

module pll_0002 (
	input  wire refclk,
	output wire outclk_0,
	output wire locked
);
	altera_pll #(
		.fractional_vco_multiplier("false"),
		.reference_clock_frequency("50.0 MHz"),
		.operation_mode("direct"),
		.number_of_clocks(1),
`ifdef CPU_60MHZ
		.output_clock_frequency0("60.000000 MHz"),
`elsif CPU_66MHZ
		.output_clock_frequency0("66.666667 MHz"),
`else
		.output_clock_frequency0("75.000000 MHz"),
`endif
		.phase_shift0("0 ps"),
		.duty_cycle0(50),
		.pll_type("General"),
		.pll_subtype("General")
	) altera_pll_i (
		.rst      (1'b0),
		.outclk   (outclk_0),
		.locked   (locked),
		.fboutclk (),
		.fbclk    (1'b0),
		.refclk   (refclk)
	);
endmodule
