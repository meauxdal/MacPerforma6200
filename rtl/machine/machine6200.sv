// The logic board with its video chip and disks: everything of the 6200
// that is the same on the FPGA and in simulation. Outside are main memory,
// the DDR3 port, the dot clock's PLL and MiSTer's framework.
module machine6200 #(
    parameter integer CLK_HZ = 75_000_000,
    parameter CUDA_ROM = "cuda341s0788.hex"
) (
    input  logic        clk, power_reset, hold_reset,
    output logic        reset,
    input  logic [3:0]  ram_size,
    input  logic [1:0]  monitor,

    output logic        mem_req, mem_we, mem_line,
    output logic [26:2] mem_addr,
    output logic [3:0]  mem_be,
    output logic [255:0] mem_wdata,
    input  logic        mem_ack,
    input  logic [255:0] mem_rdata,

    output logic        DDRAM_CLK,
    input  logic        DDRAM_BUSY,
    output logic [7:0]  DDRAM_BURSTCNT,
    output logic [28:0] DDRAM_ADDR,
    input  logic [63:0] DDRAM_DOUT,
    input  logic        DDRAM_DOUT_READY,
    output logic        DDRAM_RD,
    output logic [63:0] DDRAM_DIN,
    output logic [7:0]  DDRAM_BE,
    output logic        DDRAM_WE,

    input  logic        clk_video, video_reset,
    output logic [7:0]  dot_div,
    output logic [7:0]  r, g, b,
    output logic        ce_pixel, hs, vs, hblank, vblank, de,

    output logic signed [15:0] audio_l, audio_r,
    input  logic        rxd_a, cts_a,
    output logic        txd_a, rts_a,

    output logic signed [15:0] cd_left, cd_right,

    // the disks on hps_io's block interface: IDE, CD-ROM (SCSI ID 3), SCSI
    // disks with IDs 0 and 1
    input  logic [3:0]  img_mounted,
    input  logic        img_readonly,
    input  logic [63:0] img_size,
    output logic [31:0] sd_lba [0:3],
    output logic [5:0]  sd_blk_cnt [0:3],
    output logic [3:0]  sd_rd, sd_wr,
    input  logic [3:0]  sd_ack,
    input  logic [12:0] sd_buff_addr,
    input  logic [15:0] sd_buff_dout,
    output logic [15:0] sd_buff_din [0:3],
    input  logic        sd_buff_wr,

    input  logic [32:0] timestamp,
    input  logic        pram_h_we,
    input  logic [6:0]  pram_h_addr,
    input  logic [15:0] pram_h_wdata,
    output logic [15:0] pram_h_rdata,
    output logic        pram_wr_stb,
    input  logic [10:0] ps2_key,
    input  logic [24:0] ps2_mouse
);
    logic        bus_valid, bus_we;
    logic [31:0] bus_addr, bus_wdata;
    logic [3:0]  bus_be;
    logic        vram_req, vram_vin, vram_ack;
    logic [19:2] vram_addr;
    logic [255:0] vram_rdata;
    logic        video_selected, video_ready, video_error, vbl_irq;
    logic [31:0] video_rdata;
    logic        disk_selected, disk_ready, disk_error, ata_irq, scsi_irq, scsi_drq;
    logic [31:0] disk_rdata;
    logic        i2c_scl, i2c_sda, i2c_sda_release;

    /* verilator lint_off PINCONNECTEMPTY */
    perf6200 #(.CLK_HZ(CLK_HZ), .CUDA_ROM(CUDA_ROM)) board (
        .clk, .power_reset, .hold_reset, .reset, .ram_size,
        .mem_req, .mem_we, .mem_line, .mem_addr, .mem_be, .mem_wdata, .mem_ack, .mem_rdata,
        .vram_req, .vram_vin, .vram_addr, .vram_ack, .vram_rdata,
        .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be,
        .ext_selected(video_selected || disk_selected),
        .ext_ready((video_selected && video_ready) || (disk_selected && disk_ready)),
        .ext_error((video_selected && video_error) || (disk_selected && disk_error)),
        .ext_rdata((video_rdata & {32{video_selected}}) | (disk_rdata & {32{disk_selected}})),
        .vbl_irq, .ata_irq, .scsi_irq, .scsi_drq,
        .i2c_scl, .i2c_sda, .i2c_sda_release,
        .audio_l, .audio_r, .rxd_a, .cts_a, .txd_a, .rts_a,
        .c16_en(), .fd_phases(), .fd_enable_n(), .fd_hdsel(), .fd_wrdata(), .fd_wrreq_n(),
        .fd_rd(1'b1),
        .timestamp, .pram_h_we, .pram_h_addr, .pram_h_wdata, .pram_h_rdata, .pram_wr_stb,
        .storage_ready(), .ps2_key, .ps2_mouse);

    valkyrie video (
        .clk, .reset, .video_reset, .monitor,
        .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be,
        .selected(video_selected), .ready(video_ready), .error(video_error),
        .rdata(video_rdata), .irq(vbl_irq),
        .scl(i2c_scl), .sda(i2c_sda), .sda_release(i2c_sda_release),
        .vram_req, .vram_we(mem_we), .vram_line(mem_line), .vram_vin, .vram_addr,
        .vram_be(mem_be), .vram_wdata(mem_wdata), .vram_ack, .vram_rdata,
        .DDRAM_CLK, .DDRAM_BUSY, .DDRAM_BURSTCNT, .DDRAM_ADDR, .DDRAM_DOUT, .DDRAM_DOUT_READY,
        .DDRAM_RD, .DDRAM_DIN, .DDRAM_BE, .DDRAM_WE,
        .dot_div, .late_lines(), .clk_video, .ce_pixel, .r, .g, .b,
        .hs, .vs, .hblank, .vblank, .de);
    /* verilator lint_on PINCONNECTEMPTY */

    storage #(.CLK_HZ(CLK_HZ)) disks (
        .clk, .reset, .ata_fast(1'b0),
        .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be,
        .selected(disk_selected), .ready(disk_ready), .error(disk_error), .rdata(disk_rdata),
        .vbl_irq, .ata_irq, .scsi_irq, .scsi_drq,
        .img_mounted, .img_readonly, .img_size,
        .sd_lba, .sd_blk_cnt, .sd_rd, .sd_wr, .sd_ack,
        .sd_buff_addr, .sd_buff_dout, .sd_buff_din, .sd_buff_wr, .cd_left, .cd_right);
endmodule
