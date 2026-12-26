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

    // the floppy, one block at a time
    input  logic        fd_mounted, fd_write_en,
    output logic [31:0] fd_lba,
    output logic        fd_rd, fd_wr,
    input  logic        fd_ack,
    output logic [15:0] fd_buff_din,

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

    // ------------------------------------------ memory: the CPU, the floppy
    // The floppy's image lies at 0600000, 2 MB, a halfword an access. It
    // gets the port in the gaps between the CPU's requests.
    logic        b_req, b_we, b_line, b_ack;
    logic [26:2] b_addr;
    logic [3:0]  b_be;
    logic [255:0] b_wdata;
    logic        dk_req, dk_we, dk_ack, dk_owns;
    logic [23:0] dk_addr;
    logic [15:0] dk_wdata, dk_rdata;
    always_ff @(posedge clk) begin
        if (power_reset) begin
            dk_owns <= 1'b0;
            dk_ack <= 1'b0;
        end else begin
            if (!dk_req) dk_ack <= 1'b0;
            if (dk_owns) begin
                if (c_ack) begin
                    dk_owns <= 1'b0;
                    dk_ack <= 1'b1;
                    dk_rdata <= dk_addr[0] ? c_rdata[15:0] : c_rdata[31:16];
                end
            end else if (dk_req && !dk_ack && !b_req)
                dk_owns <= 1'b1;
        end
    end
    logic        c_ack;
    logic [255:0] c_rdata;
    assign b_ack = c_ack && !dk_owns;
    l2_cache l2 (
        .clk, .reset(reset || power_reset),
        .req(dk_owns || b_req), .we(dk_owns ? dk_we : b_we), .line(!dk_owns && b_line),
        .addr(dk_owns ? {6'b000011, dk_addr[19:1]} : b_addr),
        .be(!dk_owns ? b_be : dk_addr[0] ? 4'b0011 : 4'b1100),
        .wdata({b_wdata[255:32], dk_owns ? {2{dk_wdata}} : b_wdata[31:0]}),
        .ack(c_ack), .rdata(c_rdata),
        .mem_req, .mem_we, .mem_line, .mem_addr, .mem_be, .mem_wdata, .mem_ack, .mem_rdata);

    logic        swim_stb, swim_rw, fd_hdsel, c16_en, c32_en;
    logic [2:0]  swim_rs;
    logic [7:0]  swim_wdata, swim_rdata;
    rate_enable #(.CLK_HZ(CLK_HZ), .RATE_HZ(15_667_200)) c16_rate (
        .clk, .nreset(1'b1), .ce(1'b1), .tick(c16_en));
    rate_enable #(.CLK_HZ(CLK_HZ), .RATE_HZ(31_334_400)) c32_rate (
        .clk, .nreset(1'b1), .ce(1'b1), .tick(c32_en));
    floppy floppy (
        .clk, .c16_en, .swim_en(c32_en), .pll_locked(!power_reset), .mac_reset_n(!reset),
        .hdsel(fd_hdsel), .sel(swim_stb), .rw(swim_rw), .addr(swim_rs),
        .wdata(swim_wdata), .rdata(swim_rdata),
        .img_mounted(fd_mounted), .img_size, .img_readonly, .write_en(fd_write_en),
        .sd_lba(fd_lba), .sd_rd(fd_rd), .sd_wr(fd_wr), .sd_ack(fd_ack),
        .sd_buff_addr(sd_buff_addr[7:0]), .sd_buff_dout, .sd_buff_wr, .sd_buff_din(fd_buff_din),
        .dk_req, .dk_we, .dk_addr, .dk_wdata, .dk_rdata, .dk_ack);

    /* verilator lint_off PINCONNECTEMPTY */
    perf6200 #(.CLK_HZ(CLK_HZ), .CUDA_ROM(CUDA_ROM)) board (
        .clk, .power_reset, .hold_reset, .reset, .ram_size,
        .mem_req(b_req), .mem_we(b_we), .mem_line(b_line), .mem_addr(b_addr), .mem_be(b_be),
        .mem_wdata(b_wdata), .mem_ack(b_ack), .mem_rdata(c_rdata),
        .vram_req, .vram_vin, .vram_addr, .vram_ack, .vram_rdata,
        .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be,
        .ext_selected(video_selected || disk_selected),
        .ext_ready((video_selected && video_ready) || (disk_selected && disk_ready)),
        .ext_error((video_selected && video_error) || (disk_selected && disk_error)),
        .ext_rdata((video_rdata & {32{video_selected}}) | (disk_rdata & {32{disk_selected}})),
        .vbl_irq, .ata_irq, .scsi_irq, .scsi_drq,
        .i2c_scl, .i2c_sda, .i2c_sda_release,
        .audio_l, .audio_r, .rxd_a, .cts_a, .txd_a, .rts_a,
        .swim_stb, .swim_rw, .swim_rs, .swim_wdata, .swim_rdata, .fd_hdsel,
        .timestamp, .pram_h_we, .pram_h_addr, .pram_h_wdata, .pram_h_rdata, .pram_wr_stb,
        .storage_ready(), .ps2_key, .ps2_mouse);

    valkyrie video (
        .clk, .reset, .video_reset, .monitor,
        .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be,
        .selected(video_selected), .ready(video_ready), .error(video_error),
        .rdata(video_rdata), .irq(vbl_irq),
        .scl(i2c_scl), .sda(i2c_sda), .sda_release(i2c_sda_release),
        .vram_req, .vram_we(b_we), .vram_line(b_line), .vram_vin, .vram_addr,
        .vram_be(b_be), .vram_wdata(b_wdata), .vram_ack, .vram_rdata,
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
