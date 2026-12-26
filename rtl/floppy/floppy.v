// The LC III's floppy: SWIM II (lc475_swim2.v), one SuperDrive (se30_fdhd.v)
// and the SE/30 core's image chain: loader, track encoder, decoder of written
// tracks and SD writer. This is the Macintosh LC 475 core's lc475_floppy.v by
// Daniel Baum, with these changes:
//
//   - 50 MHz, with Sonora's 15.6672 MHz enable
//     (here 75 MHz, and PrimeTime III's 31.3344 MHz for the SWIM2)
//   - the head and register select is VIA 1's PA5, as MAME has it on Sonora
//   - the image goes to rtl/sdram.sv's floppy port
//
// The drive and the chain run from the PLL's lock on, not from the machine's
// reset, which keeps the disk in. SWIM II is on the reset line. mac_reset_n
// also lets the loader take a disk held back because the Mac had not ejected
// the last one.

`timescale 1ns/1ps

module floppy (
  input         clk,
  input         c16_en,                // the drive's 15.6672 MHz
  input         swim_en,               // the SWIM2's 31.3344 MHz
  input         pll_locked,
  input         mac_reset_n,
  input         hdsel,

  input         sel,                   // one clk per access
  input         rw,                    // 1 = read
  input   [2:0] addr,
  input   [7:0] wdata,
  output  [7:0] rdata,

  input         img_mounted,
  input  [63:0] img_size,
  input         img_readonly,
  input         write_en,              // the menu's Floppy write, live
  output [31:0] sd_lba,
  output        sd_rd,
  output        sd_wr,
  input         sd_ack,
  input   [7:0] sd_buff_addr,
  input  [15:0] sd_buff_dout,
  input         sd_buff_wr,
  output [15:0] sd_buff_din,

  output        dk_req,
  output        dk_we,
  output [23:0] dk_addr,
  output [15:0] dk_wdata,
  input  [15:0] dk_rdata,
  input         dk_ack
);

  wire flp_reset_n = pll_locked;

  // ------------------------------------------------------- the SWIM2
  wire [3:0] ph_out, ph_oe;
  wire [3:0] ph_pin = (ph_oe & ph_out) | ~ph_oe;
  wire       enbl1_n, enbl2_n, wrdata, wrreq_n;
  reg        rd;                       // a register between drive and chip
  lc475_swim2 swim (
    .clk(clk), .c16_en(swim_en), .reset_n(mac_reset_n && flp_reset_n),
    .sel(sel), .strobe(sel), .rw(rw), .rs(addr), .wdata(wdata), .rdata(rdata),
    .ph_out(ph_out), .ph_oe(ph_oe), .ph_in(ph_pin),
    .enbl1_n(enbl1_n), .enbl2_n(enbl2_n), .motoen_n(), .hdsel(), .sel35(),
    .rddata(rd), .sense(rd), .wrdata(wrdata), .wrreq_n(wrreq_n), .dat1byte());

  // ------------------------------------------------------- the drive
  wire        disk_in, img_ds, img_800k, img_tags, img_mfm, img_hd, flp_readonly, flp_loading, disk_eject;
  wire  [6:0] disk_cyl, trk_cyl;
  wire        trk_valid, trk_side, trk_bit;
  wire [17:0] trk_addr;
  wire        trk_we, trk_wbit, arc_done, arc_side, arc_whole;
  wire [17:0] trk_cells, arc_start, arc_end;
  wire        drv_sense;
  always @(posedge clk) rd <= enbl1_n ? 1'b1 : drv_sense;

  // /WRTPRT, which also gates the drive's recording.  A change of write_en
  // waits for 0.67 s with nothing recorded, so it never cuts into a write;
  // the chain behind the drive follows the image's own flag, so what was
  // recorded before a change to Off still reaches the card.
  reg         flp_write = 0;
  reg  [24:0] flp_quiet = 25'h1FFFFFF;
  always @(posedge clk) begin
    if (trk_we) flp_quiet <= 0;
    else if (!(&flp_quiet)) flp_quiet <= flp_quiet + 1'd1;
    else flp_write <= write_en;
  end

  se30_fdhd drive (
    .clk(clk), .c16_en(c16_en), .reset_n(flp_reset_n),
    .enbl_n(enbl1_n), .ph(ph_pin), .sel(hdsel),
    .sense(drv_sense), .disk_in(disk_in), .eject(disk_eject),
    .cyl(disk_cyl), .trk_cyl(trk_cyl), .trk_valid(trk_valid), .trk_addr(trk_addr), .trk_side(trk_side), .trk_bit(trk_bit),
    .hd(img_hd), .wprot(flp_readonly || !flp_write), .wrreq_n(wrreq_n), .wrdata(wrdata),
    .trk_we(trk_we), .trk_wbit(trk_wbit), .trk_cells(trk_cells),
    .arc_done(arc_done), .arc_side(arc_side), .arc_start(arc_start), .arc_end(arc_end), .arc_whole(arc_whole),
    .dbg());

  // ------------------------------------------------- the image chain
  wire        ld_req, ld_ack, en_req, en_ack, de_req, de_ack, wr_req, wr_ack, cm_done, cm_ready;
  wire [23:0] ld_addr, en_addr, de_addr, wr_addr;
  wire [15:0] ld_wdata, en_rdata, de_wdata, wr_rdata;
  wire        enc_hold, enc_idle, dec_bit, ds_eff, flp_dc42;
  wire [18:0] dec_addr;
  wire  [5:0] hdr_addr;
  wire [15:0] hdr_data;
  wire [12:0] flp_blks;
  wire [11:0] cm_blk;
  wire [31:0] rd_lba, wr_lba;

  assign sd_lba = sd_wr ? wr_lba : rd_lba;

  se30_flp_loader #(.BASE(24'h000000)) loader (
    .clk(clk), .reset_n(flp_reset_n),
    .img_mounted(img_mounted), .img_size(img_size), .img_readonly(img_readonly),
    .sd_lba(rd_lba), .sd_rd(sd_rd), .sd_ack(sd_ack),
    .sd_buff_addr(sd_buff_addr), .sd_buff_dout(sd_buff_dout), .sd_buff_wr(sd_buff_wr),
    .mem_req(ld_req), .mem_addr(ld_addr), .mem_wdata(ld_wdata), .mem_ack(ld_ack),
    .eject(disk_eject), .mac_reset_n(mac_reset_n),
    .disk_in(disk_in), .img_ds(img_ds), .img_800k(img_800k), .img_tags(img_tags),
    .img_mfm(img_mfm), .img_hd(img_hd),
    .readonly(flp_readonly), .loading(flp_loading),
    .hdr_addr(hdr_addr), .hdr_data(hdr_data), .is_dc42(flp_dc42), .file_blks(flp_blks),
    .dbg());

  se30_flp_encoder #(.BASE(24'h000000)) encoder (
    .clk(clk), .reset_n(flp_reset_n),
    .disk_in(disk_in), .img_ds(ds_eff), .img_tags(img_tags), .img_800k(img_800k),
    .img_mfm(img_mfm), .img_hd(img_hd),
    .cyl(disk_cyl), .trk_cyl(trk_cyl), .trk_valid(trk_valid),
    .trk_addr(trk_addr), .trk_side(trk_side), .trk_bit(trk_bit),
    .trk_we(trk_we), .trk_wbit(trk_wbit), .hold(enc_hold), .dec_addr(dec_addr), .dec_bit(dec_bit), .enc_idle(enc_idle),
    .mem_req(en_req), .mem_addr(en_addr), .mem_rdata(en_rdata), .mem_ack(en_ack),
    .dbg());

  se30_flp_decoder #(.BASE(24'h000000)) decoder (
    .clk(clk), .reset_n(flp_reset_n),
    .disk_in(disk_in), .loading(flp_loading), .write_ok(!flp_readonly),
    .img_ds(img_ds), .img_800k(img_800k), .img_tags(img_tags), .img_mfm(img_mfm), .img_hd(img_hd), .ds_eff(ds_eff),
    .arc_done(arc_done), .arc_side(arc_side), .arc_start(arc_start), .arc_end(arc_end),
    .arc_whole(arc_whole), .trk_cells(trk_cells), .cyl(disk_cyl),
    .dec_addr(dec_addr), .dec_bit(dec_bit), .enc_idle(enc_idle), .hold(enc_hold),
    .mem_req(de_req), .mem_addr(de_addr), .mem_wdata(de_wdata), .mem_ack(de_ack),
    .cm_done(cm_done), .cm_blk(cm_blk), .cm_ready(cm_ready),
    .dbg());

  se30_flp_sdwriter #(.BASE(24'h000000), .ACK_TIMEOUT_BITS(25)) sdwriter (
    .clk(clk), .reset_n(flp_reset_n),
    .img_mounted(img_mounted), .loading(flp_loading), .write_ok(!flp_readonly),
    .dc42(flp_dc42), .img_tags(img_tags), .img_800k(img_800k), .file_blks(flp_blks),
    .cm_done(cm_done), .cm_blk(cm_blk), .cm_ready(cm_ready),
    .flush_req(disk_eject),
    .hdr_addr(hdr_addr), .hdr_data(hdr_data),
    .mem_req(wr_req), .mem_addr(wr_addr), .mem_rdata(wr_rdata), .mem_ack(wr_ack),
    .sd_lba(wr_lba), .sd_wr(sd_wr), .sd_ack(sd_ack),
    .sd_buff_addr(sd_buff_addr), .sd_buff_din(sd_buff_din),
    .busy(), .dbg());

  se30_flp_dkmux dkmux (
    .clk(clk), .reset_n(flp_reset_n),
    .ld0_req(ld_req), .ld0_addr(ld_addr), .ld0_wdata(ld_wdata), .ld0_ack(ld_ack),
    .en0_req(en_req), .en0_addr(en_addr), .en0_rdata(en_rdata), .en0_ack(en_ack),
    .ld1_req(1'b0), .ld1_addr(24'd0), .ld1_wdata(16'd0), .ld1_ack(),
    .en1_req(1'b0), .en1_addr(24'd0), .en1_rdata(), .en1_ack(),
    .de0_req(de_req), .de0_addr(de_addr), .de0_wdata(de_wdata), .de0_ack(de_ack),
    .wr0_req(wr_req), .wr0_addr(wr_addr), .wr0_rdata(wr_rdata), .wr0_ack(wr_ack),
    .de1_req(1'b0), .de1_addr(24'd0), .de1_wdata(16'd0), .de1_ack(),
    .wr1_req(1'b0), .wr1_addr(24'd0), .wr1_rdata(), .wr1_ack(),
    .dk_req(dk_req), .dk_we(dk_we), .dk_addr(dk_addr), .dk_wdata(dk_wdata), .dk_rdata(dk_rdata), .dk_ack(dk_ack));

endmodule
