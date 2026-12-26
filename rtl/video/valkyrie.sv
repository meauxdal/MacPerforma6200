// Valkyrie, the Performa 6200's video: registers and RAMDAC, dot clock
// generator, 1 MB of frame buffer in the HPS's DDR3, and the beam.
// docs/video.md has the ports, the clocks and how to connect it.
module valkyrie #(
    parameter logic [28:0] DDR_BASE = 29'h0500_0000,   // 64-bit words
    parameter bit          MIRROR   = 1'b1
) (
    input  logic         clk, reset,
    input  logic         video_reset,   // any clock: PLL unlocked or moving

    // the monitor plugged in, read under reset: 0 13" 640x480, 1 12"
    // 512x384, 2 VGA 640x480, 3 16" 832x624
    input  logic [1:0]   monitor,

    // register beats at 50F2A000 and 50F24000
    input  logic         bus_valid, bus_we,
    input  logic [31:0]  bus_addr, bus_wdata,
    input  logic [3:0]   bus_be,
    output logic         selected, ready, error,
    output logic [31:0]  rdata,
    output logic         irq,

    // Cuda's I2C bus, for the dot clock generator
    input  logic         scl, sda,
    output logic         sda_release,

    // the frame buffer
    input  logic         vram_req, vram_we, vram_line, vram_vin,
    input  logic [19:2]  vram_addr,
    input  logic [3:0]   vram_be,
    input  logic [255:0] vram_wdata,
    output logic         vram_ack,
    output logic [255:0] vram_rdata,

    output logic         DDRAM_CLK,
    input  logic         DDRAM_BUSY,
    output logic [7:0]   DDRAM_BURSTCNT,
    output logic [28:0]  DDRAM_ADDR,
    input  logic [63:0]  DDRAM_DOUT,
    input  logic         DDRAM_DOUT_READY,
    output logic         DDRAM_RD,
    output logic [63:0]  DDRAM_DIN,
    output logic [7:0]   DDRAM_BE,
    output logic         DDRAM_WE,

    output logic [7:0]   dot_div,       // for valkyrie_dot_clock
    output logic [7:0]   late_lines,    // since reset, stops at FF; want 0

    input  logic         clk_video,     // the dot clock
    output logic         ce_pixel,
    output logic [7:0]   r, g, b,
    output logic         hs, vs, hblank, vblank, de
);
    assign DDRAM_CLK = clk;
    assign ce_pixel  = 1'b1;
    assign error     = 1'b0;

    logic        frame_ask, line_done_t, late_line_t, vblank_t, blank_v;
    logic [2:0]  ask_s, done_s, late_s, vbl_s;
    logic [1:0]  blank_s;
    initial {ask_s, done_s, late_s, vbl_s, blank_s} = 14'd0;
    always_ff @(posedge clk) begin
        ask_s   <= {ask_s[1:0], frame_ask};
        done_s  <= {done_s[1:0], line_done_t};
        late_s  <= {late_s[1:0], late_line_t};
        vbl_s   <= {vbl_s[1:0], vblank_t};
        blank_s <= {blank_s[0], blank_v};
    end
    wire  snap      = ask_s[2] ^ ask_s[1];
    wire  line_done = done_s[2] ^ done_s[1];
    wire  late_line = late_s[2] ^ late_s[1];
    wire  vbl       = vbl_s[2] ^ vbl_s[1];
    // the settings are in f_* a clock after snap, the line length two later
    logic [2:0] start;
    initial start = 3'd0;
    always_ff @(posedge clk) begin
        start <= {start[1:0], snap};
        if (late_line && late_lines != 8'hff) late_lines <= late_lines + 1'b1;
        if (reset) late_lines <= 8'd0;
    end

    logic [3:0]  f_timing;
    logic [2:0]  f_depth;
    logic        f_blank, f_window, f_double, f_buffer;
    logic [7:0]  f_key;
    logic [15:0] f_win_x, f_win_y, f_win_w, f_win_h, f_field_x, f_field_y;
    logic [2:0]  clut_we;
    logic [8:0]  clut_wa;
    logic [23:0] clut_wd;
    logic [9:0]  main_ra;
    logic [8:0]  over_ra;
    logic [63:0] main_q, over_q;
    logic [3:0]  over_ok;
    logic [2:0]  lines_ready;

    valkyrie_regs #(.MIRROR(MIRROR)) regs (
        .clk, .reset, .monitor,
        .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be,
        .selected, .ready, .rdata, .irq,
        .vblank_start(vbl), .beam_blank(blank_s[1]), .snap,
        .f_timing, .f_depth, .f_blank, .f_window, .f_double, .f_buffer, .f_key,
        .f_win_x, .f_win_y, .f_win_w, .f_win_h, .f_field_x, .f_field_y,
        .clut_we, .clut_wa, .clut_wd);

    /* verilator lint_off PINCONNECTEMPTY */
    valkyrie_clkgen clkgen (
        .clk, .reset, .scl, .sda, .sda_release,
        .m(), .n(), .p(), .dot_div);
    /* verilator lint_on PINCONNECTEMPTY */

    valkyrie_vram #(.DDR_BASE(DDR_BASE)) vram (
        .clk, .reset,
        .vram_req, .vram_we, .vram_line, .vram_vin, .vram_addr, .vram_be,
        .vram_wdata, .vram_ack, .vram_rdata,
        .DDRAM_RD, .DDRAM_WE, .DDRAM_ADDR, .DDRAM_BURSTCNT, .DDRAM_DIN,
        .DDRAM_BE, .DDRAM_BUSY, .DDRAM_DOUT, .DDRAM_DOUT_READY,
        .frame_start(start[2]), .line_done,
        .f_timing, .f_depth, .f_blank, .f_window, .f_double, .f_buffer,
        .f_win_y, .f_win_h, .f_field_y,
        .clk_video, .main_ra, .main_q, .over_ra, .over_q, .over_ok, .lines_ready);

    valkyrie_beam beam (
        .clk_video, .hold(video_reset), .frame_ask,
        .f_timing, .f_depth, .f_blank, .f_double, .f_key,
        .f_win_x, .f_win_w, .f_field_x,
        .main_ra, .main_q, .over_ra, .over_q, .over_ok, .lines_ready,
        .line_done(line_done_t), .late_line(late_line_t),
        .vblank_tog(vblank_t), .blank_level(blank_v),
        .clk, .clut_we, .clut_wa, .clut_wd,
        .r, .g, .b, .hs, .vs, .hblank, .vblank, .de);
endmodule
