// The rest of PrimeTime III and F108's serial port on the I/O bus: the SCC,
// the SWIM II's bus cycle, the sound chip and the configuration registers. One access is
// in progress at a time and every answer is registered.
module io_block #(
    parameter integer CLK_HZ = 75_000_000
) (
    input  logic        clk, reset,
    input  logic        bus_valid, bus_we,
    input  logic [31:0] bus_addr, bus_wdata,
    input  logic [3:0]  bus_be,
    output logic        selected, ready,
    output logic [31:0] rdata,

    output logic        sound_irq, scc_irq,
    output logic signed [15:0] audio_l, audio_r,

    input  logic        rxd_a, cts_a,
    output logic        txd_a, rts_a,

    // the SWIM II, outside: one strobe an access, read data in the same clock
    output logic        swim_stb, swim_rw,
    output logic [2:0]  swim_rs,
    output logic [7:0]  swim_wdata,
    input  logic [7:0]  swim_rdata
);
    // PrimeTime ignores address bits 23 to 18.
    wire space = bus_valid && bus_addr[31:24] == 8'h50;
    wire [17:12] page = bus_addr[17:12];
    wire sel_scc   = space && page[17:13] == 5'b00110;          // 0C000
    wire sel_asc   = space && page[17:13] == 5'b01010;          // 14000
    wire sel_regs  = space && page[17:12] == 6'b011000;         // 18000
    wire sel_regs2 = space && page[17:12] == 6'b011001;         // 19000
    wire sel_swim  = space && page[17:13] == 5'b01111;          // 1E000
    wire sel_none  = space && page[17:13] == 5'b00100;          // 08000
    assign selected = sel_scc || sel_asc || sel_regs || sel_regs2 || sel_swim || sel_none;

    // -------------------------------------------------- the access sequence
    typedef enum logic [2:0] { IDLE, STROBE, CAPTURE, SOUND, ANSWER } state_t;
    state_t state;
    logic   asc_sel, asc_ready;
    logic [31:0] asc_rdata;
    logic [7:0]  scc_q, swim_q;
    logic [15:0] config_q;

    // The chips sit on the upper byte of a halfword. A byte write to either
    // half of it reaches them; the highest enabled lane wins.
    // Both are taken a clock before the strobe.
    logic upper;
    logic [7:0] scc_byte, swim_byte;
    always_ff @(posedge clk) if (state == IDLE) begin
        upper <= bus_be[3] || bus_be[2];
        scc_byte <= bus_be[3] || bus_be[2] ? bus_wdata[31:24] : bus_wdata[15:8];
        swim_byte <= bus_be[2] ? bus_wdata[23:16] : bus_be[3] ? bus_wdata[31:24] :
                     bus_be[0] ? bus_wdata[7:0] : bus_wdata[15:8];
    end
    wire strobe = state == STROBE;

    // The SCC's strobe and selects are registered too: the address decode is
    // then not in front of the chip's logic (75 MHz). They are up in STROBE,
    // as the bus holds an access until its answer (checked below).
    logic scc_stb, scc_rd, scc_a2;
    always_ff @(posedge clk) begin
        scc_stb <= !reset && state == IDLE && sel_scc && !ready;
        if (state == IDLE) begin
            scc_rd <= !bus_we;
            scc_a2 <= bus_addr[2];
        end
    end
    /* synthesis translate_off */
    always_ff @(posedge clk) if (!reset) begin
        if (scc_stb != (strobe && sel_scc))
            $fatal(1, "the SCC's registered strobe differs from its decode");
        if (scc_stb && (scc_rd != !bus_we || scc_a2 != bus_addr[2]))
            $fatal(1, "the SCC's registered selects differ from the bus");
    end
    /* synthesis translate_on */

    always_ff @(posedge clk) begin
        ready <= 1'b0;
        if (reset) begin
            state <= IDLE;
            asc_sel <= 1'b0;
        end else case (state)
            IDLE: if (selected && !ready) begin
                asc_sel <= sel_asc;
                state <= sel_asc ? SOUND : STROBE;
            end
            STROBE: state <= CAPTURE;
            CAPTURE: begin
                rdata <= sel_scc ? {4{scc_q}} :
                         sel_swim ? {swim_q, 8'd0, swim_q, 8'd0} :
                         sel_none ? 32'hffffffff : {2{config_q}};
                ready <= 1'b1;
                state <= ANSWER;
            end
            SOUND: if (asc_ready) begin
                asc_sel <= 1'b0;
                rdata <= asc_rdata;
                ready <= 1'b1;
                state <= ANSWER;
            end
            default: state <= IDLE;
        endcase
    end

    asc_pt3 #(.CLK_HZ(CLK_HZ)) asc (
        .clk, .reset, .sel(asc_sel), .we(bus_we), .addr(bus_addr[12:0]),
        .be(bus_be), .wdata(bus_wdata), .ready(asc_ready), .rdata(asc_rdata),
        .irq(sound_irq), .left(audio_l), .right(audio_r));

    // ---------------------------------------- configuration, 16 bits by 32
    (* ramstyle = "MLAB, no_rw_check" *) logic [7:0] config_hi [0:31];
    (* ramstyle = "MLAB, no_rw_check" *) logic [7:0] config_lo [0:31];
    logic [31:0] config_valid;
    wire [4:0] index = bus_addr[12:8];
    wire hi_we = bus_be[3] || (bus_be[1] && !bus_be[2]);
    wire lo_we = bus_be[2] || (bus_be[0] && !bus_be[3]);
    always_ff @(posedge clk) begin
        config_q <= config_valid[index] ? {config_hi[index], config_lo[index]} : 16'd0;
        if (reset) config_valid <= '0;
        else if (strobe && bus_we && (sel_regs || sel_regs2)) begin
            config_valid[index] <= 1'b1;
            // The halves of a register's first write start from zero.
            if (hi_we) config_hi[index] <= bus_be[3] ? bus_wdata[31:24] : bus_wdata[15:8];
            else if (!config_valid[index]) config_hi[index] <= 8'd0;
            if (lo_we) config_lo[index] <= bus_be[2] ? bus_wdata[23:16] : bus_wdata[7:0];
            else if (!config_valid[index]) config_lo[index] <= 8'd0;
        end
    end

    // ------------------------------------------------- the serial controller
    // PCLK is 7.8336 MHz. Both RTxC pins carry 3.6864 MHz; TRxC gets the
    // 1 MHz a MIDI interface would supply.
    logic pclk_en, rtxc_tick, trxc_tick, hsko_a, irq_n;
    logic rtxc = 1'b0, trxc = 1'b0;
    rate_enable #(.CLK_HZ(CLK_HZ), .RATE_HZ(7_833_600)) pclk_rate (
        .clk, .nreset(1'b1), .ce(1'b1), .tick(pclk_en));
    rate_enable #(.CLK_HZ(CLK_HZ), .RATE_HZ(7_372_800)) rtxc_rate (
        .clk, .nreset(1'b1), .ce(1'b1), .tick(rtxc_tick));
    rate_enable #(.CLK_HZ(CLK_HZ), .RATE_HZ(2_000_000)) trxc_rate (
        .clk, .nreset(1'b1), .ce(1'b1), .tick(trxc_tick));
    always_ff @(posedge clk) begin
        if (rtxc_tick) rtxc <= !rtxc;
        if (trxc_tick) trxc <= !trxc;
        scc_irq <= !irq_n && !reset;
    end
    assign rts_a = !hsko_a;
    se30_scc scc (
        .clk, .pclk_en, .rtxca(rtxc), .rtxcb(rtxc), .a_trxc(trxc), .b_trxc(trxc),
        .reset_n(!reset), .stb(scc_stb), .rd(scc_rd),
        .a1(!upper), .a2(scc_a2), .wdata(scc_byte), .rdata(scc_q),
        .irq_n, .w_req_n(),
        .a_rxd(rxd_a), .a_hski(!cts_a), .a_gpi(1'b0),
        .b_rxd(1'b1), .b_hski(1'b1), .b_gpi(1'b0),
        .a_txd(txd_a), .a_txd_en(), .a_hsko(hsko_a),
        .b_txd(), .b_txd_en(), .b_hsko(), .dbg());

    // ----------------------------------------------------- the floppy chip
    assign swim_stb = strobe && sel_swim;
    assign swim_rw = !bus_we;
    assign swim_rs = bus_addr[11:9];
    assign swim_wdata = swim_byte;
    always_ff @(posedge clk) if (strobe) swim_q <= swim_rdata;
endmodule
