// The whole machine for simulation. Main memory, DDR3 and the disk image are
// the C++ side's; the debugging taps stay out of the board's RTL.
module sim_top (
    input  logic        clk, clk_video, power_reset, hold_reset,
    input  logic [3:0]  ram_size,
    input  logic [1:0]  monitor,
    output logic        mem_req, mem_we, mem_line,
    output logic [26:2] mem_addr,
    output logic [3:0]  mem_be,
    output logic [255:0] mem_wdata,
    input  logic        mem_ack,
    input  logic [255:0] mem_rdata,
    output logic [7:0]  ddr_burst,
    output logic [28:0] ddr_addr,
    input  logic [63:0] ddr_dout,
    input  logic        ddr_valid, ddr_busy,
    output logic        ddr_rd, ddr_we,
    output logic [63:0] ddr_din,
    output logic [7:0]  ddr_be,
    output logic [7:0]  dot_div,
    output logic [7:0]  r, g, b,
    output logic        vs, de,
    input  logic [4:0]  img_mounted,      // 4 is the floppy
    input  logic [63:0] img_size,
    output logic [31:0] sd_lba [0:3],
    output logic [5:0]  sd_blk_cnt [0:3],
    output logic [4:0]  sd_rd, sd_wr,
    output logic [31:0] fd_lba,
    output logic [15:0] fd_buff_din,
    input  logic [4:0]  sd_ack,
    input  logic [12:0] sd_buff_addr,
    input  logic [15:0] sd_buff_dout,
    output logic [15:0] sd_buff_din [0:3],
    input  logic        sd_buff_wr,
    input  logic [32:0] timestamp,
    input  logic [10:0] ps2_key,
    input  logic [24:0] ps2_mouse,
    output logic signed [15:0] audio_l, audio_r,
    // taps
    // Cuda's RAM, written to put it in a state that takes a long boot to reach
    input  logic        poke,
    input  logic [8:0]  poke_addr,
    input  logic [7:0]  poke_data,
    output logic [8:0]  cuda_flags,       // its RAM at A2, and TREQ
    output logic [12:0] cuda_addr,
    output logic        machine_reset, io_done, io_we, io_err, unmapped, overlay,
    output logic [31:0] io_addr, io_data,
    output logic [3:0]  io_be,
    output logic        retire,
    output logic [31:0] pc, insn, msr,
    output logic        exc,
    output logic [31:0] srr0, srr1,
    output logic [31:0] debug
);
    machine6200 dut (
        .clk, .power_reset, .hold_reset, .reset(machine_reset), .ram_size, .monitor,
        .mem_req, .mem_we, .mem_line, .mem_addr, .mem_be, .mem_wdata, .mem_ack, .mem_rdata,
        .DDRAM_CLK(), .DDRAM_BUSY(ddr_busy), .DDRAM_BURSTCNT(ddr_burst), .DDRAM_ADDR(ddr_addr),
        .DDRAM_DOUT(ddr_dout), .DDRAM_DOUT_READY(ddr_valid), .DDRAM_RD(ddr_rd),
        .DDRAM_DIN(ddr_din), .DDRAM_BE(ddr_be), .DDRAM_WE(ddr_we),
        .clk_video, .video_reset(1'b0), .dot_div, .r, .g, .b, .ce_pixel(), .hs(), .vs,
        .hblank(), .vblank(), .de,
        .audio_l, .audio_r, .rxd_a(1'b1), .cts_a(1'b0), .txd_a(), .rts_a(),
        .cd_left(), .cd_right(), .img_mounted(img_mounted[3:0]), .img_readonly(1'b0), .img_size,
        .sd_lba, .sd_blk_cnt, .sd_rd(sd_rd[3:0]), .sd_wr(sd_wr[3:0]),
        .sd_ack(sd_ack[3:0]),
        .sd_buff_addr, .sd_buff_dout, .sd_buff_din, .sd_buff_wr,
        .fd_mounted(img_mounted[4]), .fd_write_en(1'b1), .fd_lba, .fd_rd(sd_rd[4]), .fd_wr(sd_wr[4]),
        .fd_ack(sd_ack[4]), .fd_buff_din,
        .timestamp, .pram_h_we(1'b0), .pram_h_addr(7'd0), .pram_h_wdata(16'd0),
        .pram_h_rdata(), .pram_wr_stb(), .ps2_key, .ps2_mouse);

    always @(posedge clk)
        if (poke && poke_addr == 9'd0)      // JSR $187B at $101B, or its own code
            {dut.board.io.cuda_host.cuda.board.mcu.rom[13'h11b],
             dut.board.io.cuda_host.cuda.board.mcu.rom[13'h11c],
             dut.board.io.cuda_host.cuda.board.mcu.rom[13'h11d]} <= poke_data[0] ? 24'hcd187b : 24'hb6a448;
        else if (poke) dut.board.io.cuda_host.cuda.board.mcu.ram[poke_addr - 9'h090] <= poke_data;
    assign cuda_flags = {dut.board.io.cuda_treq, dut.board.io.cuda_host.cuda.board.mcu.ram[9'h012]};
    assign cuda_addr = dut.board.io.cuda_host.cuda.board.mcu.cpu_addr;

    wire bus_valid = dut.bus_valid, bus_we = dut.bus_we;
    wire [31:0] bus_addr = dut.bus_addr, bus_wdata = dut.bus_wdata;
    wire [3:0] bus_be = dut.bus_be;
    // Capella's own registers and the bus errors are logged with the bus.
    wire local_done = dut.board.bridge.state == 3'd1 &&
        (dut.board.bridge.is_err ||
         ((dut.board.bridge.is_reg || dut.board.bridge.is_id) && !dut.board.bridge.is_io));
    logic local_q;
    always_ff @(posedge clk) local_q <= local_done;
    wire bus_done = bus_valid && dut.board.bus_ready;
    assign io_done = bus_done || local_q;
    assign io_we = bus_we;
    assign io_addr = bus_addr;
    assign io_be = bus_be;
    assign io_data = bus_we ? bus_wdata : bus_done ? dut.board.bus_rdata : dut.board.bridge.cpu_rdata[31:0];
    assign io_err = bus_done ? dut.board.bus_error : dut.board.bridge.is_err;
    assign unmapped = dut.board.bridge.unmapped;
    assign overlay = dut.board.bridge.overlay;
    assign retire = dut.board.cpu.trace_valid && dut.board.cpu.trace_last;
    assign pc = dut.board.cpu.trace_pc;
    assign insn = dut.board.cpu.trace_insn;
    assign msr = dut.board.cpu.msr;
    assign exc = dut.board.cpu.dbg_exc;
    assign srr0 = dut.board.cpu.srr0;
    assign srr1 = dut.board.cpu.srr1;
    assign debug = {8'(dut.board.bridge.state), 3'd0, dut.board.cpu_req, dut.board.cpu_we, dut.board.cpu_line,
                    dut.board.cpu_ack, dut.board.cpu_reset, mem_req, dut.vram_req, bus_valid, dut.board.via_selected,
                    dut.board.via_ready, dut.board.io_selected, dut.board.io_ready, dut.board.ext_irq, 8'(dut.board.ipl)};
endmodule
