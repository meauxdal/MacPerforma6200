// The Performa 6200CD's logic board on one clock: the 603, Capella and
// PrimeTime III with Cuda, serial, floppy and sound. Memory, the frame
// buffer, the video chip and F108's disk controllers connect outside.
module perf6200 #(
    parameter integer CLK_HZ = 75_000_000,
    parameter CUDA_ROM = "cuda341s0788.hex",
    parameter HOST_STORAGE = 1
) (
    input  logic        clk,
    input  logic        power_reset,    // power-on: Cuda and everything else
    input  logic        hold_reset,     // keeps the machine, not Cuda, in reset
    output logic        reset,          // the machine's reset, for the devices outside
    input  logic [3:0]  ram_size,       // in 8 MB units

    // backing memory (map in capella.sv) and the frame buffer: a request is
    // held until its acknowledge, lines have their first word in [255:224]
    output logic        mem_req, mem_we, mem_line,
    output logic [26:2] mem_addr,
    output logic [3:0]  mem_be,
    output logic [255:0] mem_wdata,
    input  logic        mem_ack,
    input  logic [255:0] mem_rdata,
    output logic        vram_req, vram_vin,
    output logic [19:2] vram_addr,
    input  logic        vram_ack,
    input  logic [255:0] vram_rdata,

    // the I/O bus for the devices outside: one beat with valid && ready
    output logic        bus_valid, bus_we,
    output logic [31:0] bus_addr, bus_wdata,
    output logic [3:0]  bus_be,
    input  logic        ext_selected, ext_ready, ext_error,
    input  logic [31:0] ext_rdata,
    input  logic        vbl_irq, ata_irq, scsi_irq, scsi_drq,

    output logic        i2c_scl, i2c_sda,
    input  logic        i2c_sda_release,

    output logic signed [15:0] audio_l, audio_r,
    input  logic        rxd_a, cts_a,
    output logic        txd_a, rts_a,

    output logic        swim_stb, swim_rw,
    output logic [2:0]  swim_rs,
    output logic [7:0]  swim_wdata,
    input  logic [7:0]  swim_rdata,
    output logic        fd_hdsel,       // VIA1 PA5

    input  logic [32:0] timestamp,
    input  logic        pram_h_we,
    input  logic [6:0]  pram_h_addr,
    input  logic [15:0] pram_h_wdata,
    output logic [15:0] pram_h_rdata,
    output logic        pram_wr_stb, storage_ready,
    input  logic [10:0] ps2_key,
    input  logic [24:0] ps2_mouse
);
    // -------------------------------------------------------------- resets
    logic cuda_host_reset_n;
    (* preserve *) logic cpu_reset;
    // Cuda's reset pin floats high until its firmware runs, so the machine
    // also waits for Cuda's start, with the clock and PRAM in place.
    wire hold = power_reset || hold_reset || !cuda_host_reset_n || !storage_ready;
    always_ff @(posedge clk) begin
        reset <= hold;
        cpu_reset <= hold;
    end

`ifdef SIM_SKIP_HOLD
    // Simulation only: the CPU and the I/O block stand still while Cuda
    // starts, which takes a second and a half of machine time.
    logic [4:0] held;
    logic running = 1'b1;
    always_ff @(posedge clk) begin
        held <= !hold ? 5'd0 : held[4] ? held : held + 5'd1;
        running <= !hold || !held[4];
    end
    wire host_clk = clk && running;
`else
    wire host_clk = clk;
`endif

    // ----------------------------------------------------------------- CPU
    logic         cpu_req, cpu_we, cpu_line, cpu_ack, cpu_err;
    logic [31:2]  cpu_addr;
    logic [3:0]   cpu_be;
    logic [255:0] cpu_wdata, cpu_rdata;
    logic         ext_irq, tb_tick;
    // The time base counts a quarter of the 37.4272 MHz bus clock.
    rate_enable #(.CLK_HZ(CLK_HZ), .RATE_HZ(9_356_800)) tb_rate (
        .clk, .nreset(!reset), .ce(1'b1), .tick(tb_tick));

    /* verilator lint_off PINCONNECTEMPTY */
    DSPPC603 #(.PERF(0)) cpu (
        .clk(host_clk), .reset(cpu_reset), .reset_pc(32'hfff00100), .ext_irq, .tb_tick,
        .mem_req(cpu_req), .mem_we(cpu_we), .mem_line(cpu_line), .mem_addr(cpu_addr),
        .mem_be(cpu_be), .mem_wdata(cpu_wdata), .mem_ack(cpu_ack), .mem_rdata(cpu_rdata),
        .mem_err(cpu_err),
        .snoop_req(1'b0), .snoop_we(1'b0), .snoop_addr('0), .snoop_ack(),
        .trace_valid(), .trace_last(), .trace_pc(), .trace_insn(), .trace_fold(),
        .trace_fold_insn(), .trace_reg_we(), .trace_reg_idx(), .trace_reg_val(),
        .trace_reg2_we(), .trace_reg2_idx(), .trace_reg2_val(), .trace_cr(), .trace_xer(),
        .trace_lr(), .trace_ctr(), .trace_fpscr(), .trace_msr(), .trace_dreq(), .trace_dwe(),
        .trace_dkind(), .trace_daddr(), .trace_dbe(), .trace_dwdata(), .perf_cnt(),
        .dbg_dense(1'b0), .dbg_ev(), .dbg_rec(), .dbg_capflags());

    // ------------------------------------------------------------- Capella
    logic bus_ready, bus_error;
    logic [31:0] bus_rdata;
    logic [2:0] ipl;
    capella bridge (
        .clk(host_clk), .reset, .ram_size,
        .cpu_req, .cpu_we, .cpu_line, .cpu_addr, .cpu_be, .cpu_wdata, .cpu_ack, .cpu_err,
        .cpu_rdata, .ext_irq,
        .mem_req, .mem_we, .mem_line, .mem_addr, .mem_be, .mem_wdata, .mem_ack, .mem_rdata,
        .vram_req, .vram_vin, .vram_ack, .vram_rdata,
        .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be, .bus_ready, .bus_error, .bus_rdata,
        .ipl, .overlay(), .unmapped());
    // The bridge holds the request's own address beside the mapped one.
    assign vram_addr = bus_addr[19:2];

    // ----------------------------------------------------------- PrimeTime
    logic via_selected, via_ready, via_error, via_irq, via2_irq, nmi_n;
    logic [31:0] via_rdata;
    logic io_selected, io_ready, sound_irq, scc_irq;
    logic [31:0] io_rdata;
    logic [7:0] via1_pa;
    assign fd_hdsel = via1_pa[5];
    logic tick60, tick60_edge;
    rate_enable #(.CLK_HZ(CLK_HZ), .RATE_HZ(120)) ca1_rate (
        .clk, .nreset(!reset), .ce(1'b1), .tick(tick60_edge));
    always_ff @(posedge clk)
        if (reset) tick60 <= 1'b0;
        else if (tick60_edge) tick60 <= !tick60;

    primetime #(.CLK_HZ(CLK_HZ), .WITH_CUDA(1), .ROM_FILE(CUDA_ROM), .HOST_STORAGE(HOST_STORAGE)) io (
        .clk, .reset, .bus_valid, .bus_we, .bus_addr, .bus_be, .bus_wdata,
        .selected(via_selected), .ready(via_ready), .error(via_error), .rdata(via_rdata),
        .pa_in(8'h80), .pb_in(8'h08), .ca1(tick60), .ca2(1'b1), .cb1(1'b1), .cb2(1'b1),
        .pa_out(via1_pa), .pb_out(), .cuda_enable(1'b1), .cuda_power_reset(power_reset),
        .cuda_treq(), .cuda_cb1(), .cuda_cb2(), .cuda_host_reset_n, .cuda_nmi_n(nmi_n),
        .cuda_i2c_scl(i2c_scl), .cuda_i2c_sda(i2c_sda), .i2c_sda_release,
        .timestamp, .pram_h_we, .pram_h_addr, .pram_h_wdata, .pram_h_rdata,
        .pram_wr_stb, .cuda_storage_ready(storage_ready), .ps2_key, .ps2_mouse,
        .irq(via_irq),
        .slots_n({1'b1, !vbl_irq, 1'b1, !ata_irq, 4'b1111}), .buttons(8'h00),
        .scsi_irq, .scsi_drq, .sound_irq, .irq2(via2_irq));
    /* verilator lint_on PINCONNECTEMPTY */

    io_block #(.CLK_HZ(CLK_HZ)) block (
        .clk(host_clk), .reset, .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be,
        .selected(io_selected), .ready(io_ready), .rdata(io_rdata),
        .sound_irq, .scc_irq, .audio_l, .audio_r, .rxd_a, .cts_a, .txd_a, .rts_a,
        .swim_stb, .swim_rw, .swim_rs, .swim_wdata, .swim_rdata);

    always_ff @(posedge clk)
        ipl <= !nmi_n ? 3'd7 : scc_irq ? 3'd4 : via2_irq ? 3'd2 : via_irq ? 3'd1 : 3'd0;

    // An address none of the devices claims reads zero a few clocks later.
    logic [2:0] waited;
    wire claimed = via_selected || io_selected || ext_selected;
    always_ff @(posedge clk)
        waited <= !bus_valid || claimed || waited[2] ? 3'd0 : waited + 3'd1;
    assign bus_ready = (via_selected && via_ready) || (io_selected && io_ready) ||
                       (ext_selected && ext_ready) || waited[2];
    assign bus_error = (via_selected && via_error) || (ext_selected && ext_error);
    assign bus_rdata = (via_rdata & {32{via_selected}}) | (io_rdata & {32{io_selected}}) |
                       (ext_rdata & {32{ext_selected}});
endmodule
