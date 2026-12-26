// Moves the video PLL's output 0 to a new divider. After
// MacLCIII_MiSTer/rtl/dot_clock.sv, with the PLL and the framework's
// reconfiguration block left to the parent: connect the mgmt_* ports to
// sys/pll_cfg/pll_cfg_hdmi.v and that to MacLCIII's rtl/pll_video.v, whose
// VCO is 1209.6 MHz and which starts at the same divider of 40. Only the
// divider moves, so the PLL never loses its lock.
module valkyrie_dot_clock #(
    parameter int SETTLE_BITS = 22      // 84 ms at 50 MHz
) (
    input  logic        clk_50,
    input  logic [7:0]  dot_div,        // any clock
    input  logic        locked,         // from the PLL, any clock
    output logic        moving,         // hold the beam: a new rate settles

    input  logic        mgmt_waitrequest,
    output logic        mgmt_write,
    output logic [5:0]  mgmt_address,
    output logic [31:0] mgmt_writedata
);
    localparam logic [5:0] MODE = 6'd0, START = 6'd2, C_COUNTER = 6'd5;
    logic [7:0] want_1, want_2, want, have;
    logic [1:0] locked_s;
    logic [2:0] step;
    logic [SETTLE_BITS-1:0] settle;
    initial begin
        want       = 8'd40;
        have       = 8'd40;
        want_1     = 8'd40;
        want_2     = 8'd40;
        locked_s   = 2'b00;
        step       = 3'd0;
        settle     = '0;
        moving     = 1'b0;
        mgmt_write = 1'b0;
    end

    // Rounded up and down halves, and the duty correction for an odd one
    wire [7:0] high = {1'b0, have[7:1]} + {7'd0, have[0]};
    wire [7:0] low  = {1'b0, have[7:1]};

    always_ff @(posedge clk_50) begin
        want_1   <= dot_div;
        want_2   <= want_1;
        if (want_1 == want_2) want <= want_2;
        locked_s <= {locked_s[0], locked};
        moving   <= settle != 0 || !locked_s[1];
        if (settle != 0) settle <= settle - 1'b1;

        if (!mgmt_waitrequest) begin
            mgmt_write <= 1'b0;
            if (step != 0) step <= step + 1'b1;
            case (step)
                3'd0: if (locked_s[1] && want != have) begin
                    have   <= want;
                    settle <= '1;
                    step   <= 3'd1;
                end
                3'd1: begin             // wait on waitrequest, not on status
                    mgmt_write     <= 1'b1;
                    mgmt_address   <= MODE;
                    mgmt_writedata <= 32'd0;
                end
                3'd3: begin
                    mgmt_write     <= 1'b1;
                    mgmt_address   <= C_COUNTER;
                    mgmt_writedata <= {14'd0, have[0], 1'b0, high, low};
                end
                3'd5: begin
                    mgmt_write     <= 1'b1;
                    mgmt_address   <= START;
                    mgmt_writedata <= 32'd0;
                end
                default: ;
            endcase
        end
    end
endmodule
