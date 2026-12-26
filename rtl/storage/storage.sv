// Storage of the Performa 6200CD: the ATA hard disk, and the 53C96 with a
// CD-ROM (ID 3) and two hard disks (IDs 0 and 1), behind one board bus
// port and four MiSTer image slots.
//
// Slot order of the sd_* and img_* vectors:
//   0  internal IDE hard disk
//   1  CD-ROM, SCSI ID 3
//   2  SCSI hard disk, ID 0
//   3  SCSI hard disk, ID 1
//
// hps_io must run on the same clock with WIDE=1 and BLKSZ=2, and its words
// carry the even disk byte in bits 7:0. Slots 1 to 3 share one request
// port, so they carry the same address and data.
module storage #(
    parameter CLK_HZ = 75_000_000,
    parameter CDROM = 1,
    parameter SCSI_STALL_US = 40,
    parameter SCSI_STALL_HOLDS_FOR_IO = 1,
    parameter ATA_DIAG_US = 200
) (
    input  logic        clk, reset,
    input  logic        ata_fast,
    input  logic        bus_valid, bus_we,
    input  logic [31:0] bus_addr, bus_wdata,
    input  logic [3:0]  bus_be,
    output logic        selected, ready, error,
    output logic [31:0] rdata,
    input  logic        vbl_irq,
    output logic        ata_irq, scsi_irq, scsi_drq,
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
    output logic signed [15:0] cd_left, cd_right
);
    wire        a_sel, a_ready, a_error, s_sel, s_ready, s_error;
    wire [31:0] a_rdata, s_rdata, s_lba;
    wire [5:0]  s_cnt;
    wire [15:0] s_din;
    wire [2:0]  s_rd, s_wr;

    logic       reset_q = 1;
    always_ff @(posedge clk) reset_q <= reset;

    assign selected = a_sel || s_sel;
    // One access at a time, and ready is up for one clock: a plain OR
    assign ready = a_ready || s_ready;
    assign error = a_error || s_error;
    assign rdata = a_ready ? a_rdata : s_rdata;

    ata #(.CLK_HZ(CLK_HZ), .DIAG_US(ATA_DIAG_US)) ide (
        .clk(clk), .reset(reset_q), .fast(ata_fast),
        .bus_valid(bus_valid), .bus_we(bus_we), .bus_addr(bus_addr),
        .bus_wdata(bus_wdata), .bus_be(bus_be),
        .selected(a_sel), .ready(a_ready), .error(a_error), .rdata(a_rdata),
        .vbl_irq(vbl_irq), .ata_irq(ata_irq),
        .img_mounted(img_mounted[0]), .img_readonly(img_readonly),
        .img_size(img_size),
        .sd_lba(sd_lba[0]), .sd_blk_cnt(sd_blk_cnt[0]),
        .sd_rd(sd_rd[0]), .sd_wr(sd_wr[0]), .sd_ack(sd_ack[0]),
        .sd_buff_addr(sd_buff_addr), .sd_buff_dout(sd_buff_dout),
        .sd_buff_din(sd_buff_din[0]), .sd_buff_wr(sd_buff_wr)
    );

    f108_scsi #(
        .CLK_HZ(CLK_HZ), .CDROM(CDROM), .STALL_US(SCSI_STALL_US),
        .STALL_HOLDS_FOR_IO(SCSI_STALL_HOLDS_FOR_IO)
    ) scsi (
        .clk(clk), .reset(reset_q),
        .bus_valid(bus_valid), .bus_we(bus_we), .bus_addr(bus_addr),
        .bus_wdata(bus_wdata), .bus_be(bus_be),
        .selected(s_sel), .ready(s_ready), .error(s_error), .rdata(s_rdata),
        .irq(scsi_irq), .drq(scsi_drq),
        .img_mounted({img_mounted[1], img_mounted[3], img_mounted[2]}),
        .img_readonly(img_readonly), .img_size(img_size),
        .sd_lba(s_lba), .sd_blk_cnt(s_cnt), .sd_rd(s_rd), .sd_wr(s_wr),
        .sd_ack({sd_ack[1], sd_ack[3], sd_ack[2]}),
        .sd_buff_addr(sd_buff_addr), .sd_buff_dout(sd_buff_dout),
        .sd_buff_din(s_din), .sd_buff_wr(sd_buff_wr),
        .cd_left(cd_left), .cd_right(cd_right)
    );
    assign sd_rd[3:1] = {s_rd[1], s_rd[0], s_rd[2]};
    assign sd_wr[3:1] = {s_wr[1], s_wr[0], s_wr[2]};
    genvar i;
    generate for (i = 1; i < 4; i = i + 1) begin : g_slot
        assign sd_lba[i] = s_lba;
        assign sd_blk_cnt[i] = s_cnt;
        assign sd_buff_din[i] = s_din;
    end endgenerate
endmodule
