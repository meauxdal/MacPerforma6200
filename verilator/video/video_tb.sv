// The video subsystem with its dot clock controller. video_tb.cpp plays the
// PLL, the DDR3, the CPU and Cuda.
module video_tb (
    input  logic         clk, reset, clk_50, clk_video, locked,
    input  logic [1:0]   monitor,
    input  logic         bus_valid, bus_we,
    input  logic [31:0]  bus_addr, bus_wdata,
    input  logic [3:0]   bus_be,
    output logic         selected, ready, error, irq,
    output logic [31:0]  rdata,
    input  logic         scl, sda,
    output logic         sda_release,
    input  logic         vram_req, vram_we, vram_line, vram_vin,
    input  logic [17:0]  vram_addr,
    input  logic [3:0]   vram_be,
    input  logic [255:0] vram_wdata,
    output logic         vram_ack,
    output logic [255:0] vram_rdata,
    input  logic         ddr_busy, ddr_valid,
    input  logic [63:0]  ddr_dout,
    output logic         ddr_rd, ddr_we,
    output logic [28:0]  ddr_addr,
    output logic [7:0]   ddr_burst, ddr_be,
    output logic [63:0]  ddr_din,
    input  logic         mgmt_wait,
    output logic         mgmt_write,
    output logic [5:0]   mgmt_address,
    output logic [31:0]  mgmt_data,
    output logic         moving,
    output logic [7:0]   late_lines, r, g, b,
    output logic         ce_pixel, hs, vs, hblank, vblank, de
);
    logic [7:0] dot_div;
    logic       ddr_clk;
    valkyrie dut (
        .clk, .reset, .video_reset(moving), .monitor,
        .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be,
        .selected, .ready, .error, .rdata, .irq,
        .scl, .sda, .sda_release,
        .vram_req, .vram_we, .vram_line, .vram_vin, .vram_addr, .vram_be,
        .vram_wdata, .vram_ack, .vram_rdata,
        .DDRAM_CLK(ddr_clk), .DDRAM_BUSY(ddr_busy), .DDRAM_BURSTCNT(ddr_burst),
        .DDRAM_ADDR(ddr_addr), .DDRAM_DOUT(ddr_dout), .DDRAM_DOUT_READY(ddr_valid),
        .DDRAM_RD(ddr_rd), .DDRAM_DIN(ddr_din), .DDRAM_BE(ddr_be), .DDRAM_WE(ddr_we),
        .dot_div, .late_lines, .clk_video, .ce_pixel, .r, .g, .b,
        .hs, .vs, .hblank, .vblank, .de);
    valkyrie_dot_clock #(.SETTLE_BITS(8)) dot (
        .clk_50, .dot_div, .locked, .moving,
        .mgmt_waitrequest(mgmt_wait), .mgmt_write, .mgmt_address,
        .mgmt_writedata(mgmt_data));
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused = ddr_clk;
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
