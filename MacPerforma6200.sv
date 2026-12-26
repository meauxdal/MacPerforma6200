// SPDX-License-Identifier: GPL-3.0-or-later
//
// Macintosh Performa 6200CD for MiSTer: the logic board
// (rtl/machine/machine6200.sv) and what the platform gives it. RAM and ROM
// are in the SDRAM, the frame buffer is in DDR3.

module emu (
	`include "sys/emu_ports.vh"
);
`ifdef CPU_60MHZ
	localparam integer CLK_HZ = 60_000_000;
`elsif CPU_66MHZ
	localparam integer CLK_HZ = 66_666_667;
`else
	localparam integer CLK_HZ = 75_000_000;
`endif

	assign ADC_BUS  = 'Z;
	assign {SD_SCK, SD_MOSI, SD_CS} = 'Z;
	assign USER_OUT = '1;

	assign VGA_SL         = 2'd0;
	assign VGA_F1         = 1'b0;
	assign VGA_SCALER     = 1'b0;
	assign VGA_DISABLE    = 1'b0;
	assign HDMI_FREEZE    = 1'b0;
	assign HDMI_BLACKOUT  = 1'b0;
	assign HDMI_BOB_DEINT = 1'b0;
	assign LED_POWER      = 2'd0;
	assign BUTTONS        = 2'd0;

	// ------------------------------------------------------------- menu
	// The workspace's notes/mac-osd.md has the rules. Bits in use: 0 to 12
	// without 4, 13 to 17, 121 and 122. Bits 13 and 0 act when pressed.
	`include "build_id.v"
	localparam CONF_STR = {
		"MacPerforma6200;UART57600:115200,MIDI;",
		"S6,DSKIM*DC*,Floppy;",
		"O[15],Floppy write,Off,On;",
		"-;",
		"SC0,IMGVHDHDA,HDD (IDE);",
		"SC1,IMGVHDHDA,HDD (SCSI ID 0);",
		"SC4,ISOTO*CUEBINCHD,CD-ROM (SCSI ID 3);",
		"-;",
		"H2H3O[3:1],Memory,8 MB,16 MB,24 MB,32 MB,40 MB,48 MB,64 MB;",
		"h3O[3:1],Memory,8 MB,16 MB,24 MB,32 MB,40 MB,48 MB;",
		"h2O[3:1],Memory,8 MB,16 MB,24 MB;",
		"-;",

		"P1,Audio & Video;",
		"P1-;",
		"P1O[6:5],Monitor,13-inch 640x480,12-inch 512x384,VGA 640x480,16-inch 832x624;",
		"P1O[122:121],Aspect ratio,Original,Full Screen,[ARC1],[ARC2];",
		"P1O[9:8],Scale,Normal,V-Integer,Narrower HV-Integer,Wider HV-Integer;",
		"P1-;",
		"P1O[17:16],CD volume,Full,3/4,1/2,Off;",

		"P2,Input;",
		"P2-;",
		"P2O[11:10],Mouse speed,Normal,/2,/4,/8;",
		"P2O[12],Swap Alt/Win keys,No,Yes;",

		"P3,Advanced;",
		"P3-;",
		"P3FC0,ROM,Load ROM;",
		"P3-;",
		"P3SC2,NVR,PRAM image;",
		"P3R[13],Clear PRAM and reset;",

		"h1-,Check boot0.rom;",
		"H0-;",
		"h0-,Changes pending;",
		"R[0],Apply and reset;",
		"v,0;",
		"V,v",`BUILD_DATE
	};

	// ------------------------------------------------------------- host
	wire         clk_sys, clk_vid, pll_locked;
	wire   [1:0] buttons;
	wire [127:0] status;
	wire  [15:0] sdram_sz;
	wire  [10:0] ps2_key;
	wire  [24:0] ps2_mouse;
	wire  [32:0] timestamp;

	wire         ioctl_download, ioctl_wr;
	wire  [15:0] ioctl_index, ioctl_dout;
	wire  [26:0] ioctl_addr;
	reg          ioctl_wait;

	// The slots are those of every Mac core: 0 and 1 hard disks (here the
	// first is the IDE one), 2 PRAM, 4 the CD-ROM, 6 the floppy. 3 and 5
	// are Main's.
	localparam   SLOTS = 7;
	wire  [31:0] sd_lba [SLOTS];
	wire   [5:0] sd_blk_cnt [SLOTS];
	wire  [15:0] sd_buff_din [SLOTS];
	wire [SLOTS-1:0] sd_rd, sd_wr, sd_ack, img_mounted;
	wire  [12:0] sd_buff_addr;
	wire  [15:0] sd_buff_dout;
	wire         sd_buff_wr;
	wire         img_readonly;
	wire  [63:0] img_size;
	assign sd_lba[3] = 32'd0;
	assign sd_blk_cnt[3] = 6'd0;
	assign sd_buff_din[3] = 16'd0;
	assign sd_rd[3] = 1'b0;
	assign sd_wr[3] = 1'b0;
	assign sd_lba[5] = 32'd0;
	assign sd_blk_cnt[5] = 6'd0;
	assign sd_buff_din[5] = 16'd0;
	assign sd_rd[5] = 1'b0;
	assign sd_wr[5] = 1'b0;
	assign sd_blk_cnt[6] = 6'd0;

	// The machine's order is IDE, CD-ROM, SCSI ID 0, SCSI ID 1.
	wire  [31:0] m_lba [0:3];
	wire   [5:0] m_blk_cnt [0:3];
	wire  [15:0] m_buff_din [0:3];
	wire   [3:0] m_rd, m_wr;
	assign sd_lba[0] = m_lba[0];
	assign sd_lba[1] = m_lba[2];
	assign sd_lba[4] = m_lba[1];
	assign sd_blk_cnt[0] = m_blk_cnt[0];
	assign sd_blk_cnt[1] = m_blk_cnt[2];
	assign sd_blk_cnt[4] = m_blk_cnt[1];
	assign sd_buff_din[0] = m_buff_din[0];
	assign sd_buff_din[1] = m_buff_din[2];
	assign sd_buff_din[4] = m_buff_din[1];
	assign {sd_rd[4], sd_rd[1:0]} = {m_rd[1], m_rd[2], m_rd[0]};
	assign {sd_wr[4], sd_wr[1:0]} = {m_wr[1], m_wr[2], m_wr[0]};

	reg          rom_ok;
	wire         pending;
	wire         sdram_32 = sdram_sz[15] && (sdram_sz[1:0] < 2'd2);
	wire         sdram_64 = sdram_sz[15] && (sdram_sz[1:0] == 2'd2);

	hps_io #(.CONF_STR(CONF_STR), .WIDE(1), .VDNUM(SLOTS), .BLKSZ(2)) hps_io (
		.clk_sys(clk_sys), .HPS_BUS(HPS_BUS), .EXT_BUS(), .gamma_bus(),
		.buttons(buttons), .status(status), .sdram_sz(sdram_sz), .TIMESTAMP(timestamp),
		.status_menumask({12'd0, sdram_64, sdram_32, !rom_ok && !ioctl_download, pending}),
		.ps2_key(ps2_key), .ps2_mouse(ps2_mouse),
		.ioctl_download(ioctl_download), .ioctl_index(ioctl_index), .ioctl_wr(ioctl_wr),
		.ioctl_addr(ioctl_addr), .ioctl_dout(ioctl_dout), .ioctl_wait(ioctl_wait),
		.sd_lba(sd_lba), .sd_blk_cnt(sd_blk_cnt), .sd_rd(sd_rd), .sd_wr(sd_wr), .sd_ack(sd_ack),
		.sd_buff_addr(sd_buff_addr), .sd_buff_dout(sd_buff_dout), .sd_buff_din(sd_buff_din),
		.sd_buff_wr(sd_buff_wr),
		.img_mounted(img_mounted), .img_readonly(img_readonly), .img_size(img_size));

	assign LED_USER = ioctl_download || (sd_rd != 0) || (sd_wr != 0);
	assign LED_DISK = {1'b1, (sd_rd != 0) || (sd_wr != 0)};

	// ----------------------------------------------------------- clocks
	pll pll (.refclk(CLK_50M), .outclk_0(clk_sys), .locked(pll_locked));

	wire  [7:0] dot_div;
	wire        dot_moving, vid_locked, cfg_wait, cfg_write;
	wire  [5:0] cfg_addr;
	wire [31:0] cfg_data;
	wire [63:0] to_pll, from_pll;
	valkyrie_dot_clock dot_clock (
		.clk_50(CLK_50M), .dot_div(dot_div), .locked(vid_locked), .moving(dot_moving),
		.mgmt_waitrequest(cfg_wait), .mgmt_write(cfg_write), .mgmt_address(cfg_addr),
		.mgmt_writedata(cfg_data));
	pll_cfg_hdmi pll_video_cfg (
		.mgmt_clk(CLK_50M), .mgmt_reset(1'b0), .mgmt_waitrequest(cfg_wait),
		.mgmt_write(cfg_write), .mgmt_address(cfg_addr), .mgmt_writedata(cfg_data),
		.reconfig_to_pll(to_pll), .reconfig_from_pll(from_pll));
	pll_video pll_video (
		.refclk(CLK_50M), .rst(1'b0), .outclk_0(clk_vid), .locked(vid_locked),
		.reconfig_to_pll(to_pll), .reconfig_from_pll(from_pll));

	// ------------------------------------------------------------- reset
	wire       ram_ready, pram_ready, pram_reset;
	reg        rom_in;
	reg  [1:0] reset_s, lock_s;
	reg  [7:0] hold;
	reg        reset;
	initial begin
		rom_in = 1'b0;
		hold   = 8'hFF;
		reset  = 1'b1;
	end
	wire       rom_load = ioctl_download && (ioctl_index[7:0] == 8'h00);
	always @(posedge clk_sys) begin
		reset_s <= {reset_s[0], RESET};
		lock_s  <= {lock_s[0], pll_locked};
		if (reset_s[1] || status[0] || buttons[1] || rom_load || ioctl_wait || !rom_in || !lock_s[1] || !ram_ready
		    || pram_reset || !pram_ready) hold <= 8'hFF;
		else if (hold != 0) hold <= hold - 1'b1;
		reset <= (hold != 0);
	end

	// ----------------------------------------- options that wait for reset
	reg  [2:0] memory;
	reg  [1:0] monitor;
	reg  [3:0] ram_size;                   // in 8 MB units
	wire [2:0] top = sdram_32 ? 3'd2 : sdram_64 ? 3'd5 : 3'd6;
	wire [2:0] memory_menu = (status[3:1] > top) ? 3'd0 : status[3:1];
	wire       pram_pending;
	always @(posedge clk_sys) if (reset) begin
		memory   <= memory_menu;
		monitor  <= status[6:5];
		ram_size <= (memory == 3'd6) ? 4'd8 : {1'b0, memory} + 4'd1;
	end
	assign pending = (memory != memory_menu) || (monitor != status[6:5]) || pram_pending;

	// ----------------------------------------------------- loading the ROM
	// Apple's checksum adds up every halfword but the first two, which hold
	// it; for the 4 MB ROM it covers the first 3 MB. Only the size and the
	// checksum word are compared here.
	reg         ld_req;
	reg  [21:1] ld_addr;
	reg  [15:0] ld_data;
	reg         rom_load_q, whole, known_h, known_l;
	wire [15:0] word = {ioctl_dout[7:0], ioctl_dout[15:8]};
	wire        mem_ack;
	initial begin
		rom_ok     = 1'b0;
		rom_load_q = 1'b0;
		ld_req     = 1'b0;
		ioctl_wait = 1'b0;
	end
	always @(posedge clk_sys) begin
		rom_load_q <= rom_load;
		if (rom_load && !rom_load_q) begin
			whole  <= 1'b0;
			rom_ok <= 1'b0;
		end
		if (rom_load && ioctl_wr) begin
			if (ioctl_addr[26:22] == 5'd0) begin
				ld_req     <= 1'b1;
				ioctl_wait <= 1'b1;
				ld_addr    <= ioctl_addr[21:1];
				ld_data    <= word;
			end
			whole <= (ioctl_addr == 27'h03F_FFFE);
			if (ioctl_addr == 27'd0) known_h <= (word == 16'h63AB);
			if (ioctl_addr == 27'd2) known_l <= (word == 16'hFD3F);
		end
		if (ld_req && mem_ack) begin
			ld_req     <= 1'b0;
			ioctl_wait <= 1'b0;
		end
		if (rom_load_q && !rom_load) begin
			rom_in <= 1'b1;
			rom_ok <= whole && known_h && known_l;
		end
	end

	// ------------------------------------------------------------- memory
	wire         m_req, m_we, m_line;
	wire  [26:2] m_addr;
	wire   [3:0] m_be;
	wire [255:0] m_wdata, m_rdata;
	reg          loading;                  // the loader owns the memory
	always @(posedge clk_sys) loading <= reset;

	sdram #(.CLK_HZ(CLK_HZ)) sdram (
		.clk(clk_sys), .init(!lock_s[1]), .ready(ram_ready),
		.req(loading ? ld_req : m_req), .we(loading || m_we), .line(!loading && m_line),
		.addr(loading ? {5'd0, ld_addr[21:2]} : m_addr),
		.be(loading ? {{2{!ld_addr[1]}}, {2{ld_addr[1]}}} : m_be),
		.wdata({m_wdata[255:32], loading ? {2{ld_data}} : m_wdata[31:0]}),
		.ack(mem_ack), .rdata(m_rdata),
		.SDRAM_DQ(SDRAM_DQ), .SDRAM_A(SDRAM_A), .SDRAM_DQML(SDRAM_DQML), .SDRAM_DQMH(SDRAM_DQMH),
		.SDRAM_BA(SDRAM_BA), .SDRAM_nCS(SDRAM_nCS), .SDRAM_nWE(SDRAM_nWE), .SDRAM_nRAS(SDRAM_nRAS),
		.SDRAM_nCAS(SDRAM_nCAS), .SDRAM_CKE(SDRAM_CKE), .SDRAM_CLK(SDRAM_CLK));

	// --------------------------------------------------------------- PRAM
	wire        pram_h_we, pram_h_zero, pram_wr_stb;
	wire  [6:0] pram_h_addr;
	assign sd_lba[2]     = 32'd0;
	assign sd_blk_cnt[2] = 6'd0;
	cuda_pram_host #(.SYS_CLK_HZ(CLK_HZ)) pram_host (
		.clk(clk_sys), .power_reset_n(lock_s[1]), .img_mounted(img_mounted[2]), .img_size(img_size),
		.OSD_STATUS(OSD_STATUS), .clear(status[13]), .machine_reset(reset), .pram_pending(pram_pending),
		.pram_ack(sd_ack[2]), .sd_buff_addr(sd_buff_addr), .sd_buff_wr(sd_buff_wr),
		.pram_wr_stb(pram_wr_stb), .pram_rd(sd_rd[2]), .pram_wr(sd_wr[2]),
		.pram_h_we(pram_h_we), .pram_h_zero(pram_h_zero), .pram_h_addr(pram_h_addr),
		.pram_ready(pram_ready), .pram_force_reset(pram_reset));

	// ------------------------------------------------- keyboard and mouse
	// Swapped, Alt is Option and the Windows keys are Command. Otherwise they go
	// by where they sit on a Mac keyboard.
	reg  [8:0] key;
	always @(*) begin
		key = ps2_key[8:0];
		if (status[12]) case (ps2_key[8:0])
			9'h011: key = 9'h11F;
			9'h111: key = 9'h127;
			9'h11F: key = 9'h011;
			9'h127: key = 9'h111;
			default: ;
		endcase
	end
	wire [24:0] mouse;
	se30_mouse_speed mouse_speed (.clk(clk_sys), .speed(status[11:10]), .ps2_in(ps2_mouse), .ps2_out(mouse));

	// ------------------------------------------------------ the logic board
	wire        txd, rts;
	assign UART_TXD = txd;
	assign UART_RTS = rts;
	assign UART_DTR = UART_DSR;
	assign AUDIO_S   = 1'b1;
	assign AUDIO_MIX = 2'd0;
	wire signed [15:0] mac_l, mac_r, cd_l, cd_r;
	cd_mix cd_mix (
		.mac_l_in(mac_l), .mac_r_in(mac_r), .cd_l_in(cd_l), .cd_r_in(cd_r), .cd_vol(status[17:16]),
		.out_l(AUDIO_L), .out_r(AUDIO_R));

	wire  [7:0] r, g, b;
	wire        hs, vs, de;
	machine6200 #(.CLK_HZ(CLK_HZ), .CUDA_ROM("local/software/cuda341s0788.hex")) machine (
		.clk(clk_sys), .power_reset(!lock_s[1]), .hold_reset(reset), .reset(),
		.ram_size(ram_size), .monitor(monitor),
		.mem_req(m_req), .mem_we(m_we), .mem_line(m_line), .mem_addr(m_addr), .mem_be(m_be),
		.mem_wdata(m_wdata), .mem_ack(mem_ack && !loading), .mem_rdata(m_rdata),
		.DDRAM_CLK(DDRAM_CLK), .DDRAM_BUSY(DDRAM_BUSY), .DDRAM_BURSTCNT(DDRAM_BURSTCNT),
		.DDRAM_ADDR(DDRAM_ADDR), .DDRAM_DOUT(DDRAM_DOUT), .DDRAM_DOUT_READY(DDRAM_DOUT_READY),
		.DDRAM_RD(DDRAM_RD), .DDRAM_DIN(DDRAM_DIN), .DDRAM_BE(DDRAM_BE), .DDRAM_WE(DDRAM_WE),
		.clk_video(clk_vid), .video_reset(dot_moving), .dot_div(dot_div),
		.r(r), .g(g), .b(b), .ce_pixel(), .hs(hs), .vs(vs), .hblank(), .vblank(), .de(de),
		.audio_l(mac_l), .audio_r(mac_r), .cd_left(cd_l), .cd_right(cd_r),
		.rxd_a(UART_RXD), .cts_a(UART_CTS), .txd_a(txd), .rts_a(rts),
		.img_mounted({1'b0, img_mounted[1], img_mounted[4], img_mounted[0]}),
		.img_readonly(img_readonly), .img_size(img_size),
		.sd_lba(m_lba), .sd_blk_cnt(m_blk_cnt), .sd_rd(m_rd), .sd_wr(m_wr),
		.sd_ack({1'b0, sd_ack[1], sd_ack[4], sd_ack[0]}), .sd_buff_addr(sd_buff_addr),
		.sd_buff_dout(sd_buff_dout), .sd_buff_din(m_buff_din), .sd_buff_wr(sd_buff_wr),
		.fd_mounted(img_mounted[6]), .fd_write_en(status[15]), .fd_lba(sd_lba[6]), .fd_rd(sd_rd[6]),
		.fd_wr(sd_wr[6]), .fd_ack(sd_ack[6]), .fd_buff_din(sd_buff_din[6]),
		.timestamp(timestamp), .pram_h_we(pram_h_we), .pram_h_addr(pram_h_addr),
		.pram_h_wdata(pram_h_zero ? 16'd0 : sd_buff_dout), .pram_h_rdata(sd_buff_din[2]),
		.pram_wr_stb(pram_wr_stb), .ps2_key({ps2_key[10:9], key}), .ps2_mouse(mouse));

	// -------------------------------------------------------------- video
	assign CLK_VIDEO = clk_vid;
	assign CE_PIXEL  = 1'b1;
	assign VGA_R     = r;
	assign VGA_G     = g;
	assign VGA_B     = b;
	assign VGA_HS    = hs;
	assign VGA_VS    = vs;
	reg  [3:0] menu_1, menu_v;
	reg [11:0] arx, ary;
	always @(posedge clk_vid) begin
		menu_1 <= {status[122:121], status[9:8]};
		menu_v <= menu_1;
		{arx, ary} <= (menu_v[3:2] != 0) ? {10'd0, menu_v[3:2] - 2'd1, 12'd0} : {12'd4, 12'd3};
	end
	video_freak video_freak (
		.CLK_VIDEO(clk_vid), .CE_PIXEL(1'b1), .VGA_VS(VGA_VS), .HDMI_WIDTH(HDMI_WIDTH), .HDMI_HEIGHT(HDMI_HEIGHT),
		.VGA_DE(VGA_DE), .VIDEO_ARX(VIDEO_ARX), .VIDEO_ARY(VIDEO_ARY), .VGA_DE_IN(de),
		.ARX(arx), .ARY(ary), .CROP_SIZE(12'd0), .CROP_OFF(5'd0), .SCALE({1'b0, menu_v[1:0]}));
endmodule
