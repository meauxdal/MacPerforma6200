// The F108's 53C96 and PrimeTime's turbo SCSI access to it, on the 32-bit
// board bus. Offsets are in the 50000000 I/O space, mirrored on address
// bits 23:18:
//
//   10000-100FF  53C96 registers, number on address bits 7:4
//   10100-10103  pseudo-DMA: 8, 16 and 32-bit accesses move data bytes,
//                each halfword waiting for DRQ
//
// An access that finds no DRQ holds the bus for STALL_US and then ends in a
// bus error, as MAME's turboscsi_stall does. The donor core showed that a
// slow SD card must not count as a dead target, so with STALL_HOLDS_FOR_IO
// time does not run while a block transfer is out (up to about 1.3 s).
//
// The controller and its targets come from the LC 475, where they run at
// 25 MHz. Here they keep that pace on a clock enable, one clock in CE_DIV,
// inside scsi_slow. Every register in there is enabled by it, so paths from
// scsi_slow to itself have CE_DIV clocks (rtl/storage/storage.sdc).
module f108_scsi #(
    parameter CLK_HZ = 75_000_000,
    parameter CE_DIV = 3,
    parameter STALL_US = 40,
    parameter STALL_HOLDS_FOR_IO = 1,
    parameter CDROM = 1
) (
    input  logic        clk, reset,
    input  logic        bus_valid, bus_we,
    input  logic [31:0] bus_addr, bus_wdata,
    input  logic [3:0]  bus_be,
    output logic        selected, ready, error,
    output logic [31:0] rdata,
    output logic        irq, drq,
    // Targets: 0 = disk ID 0, 1 = disk ID 1, 2 = CD-ROM ID 3
    input  logic [2:0]  img_mounted,
    input  logic        img_readonly,
    input  logic [63:0] img_size,
    output logic [31:0] sd_lba,         // shared: one request at a time
    output logic [5:0]  sd_blk_cnt,
    output logic [2:0]  sd_rd, sd_wr,
    input  logic [2:0]  sd_ack,
    input  logic [12:0] sd_buff_addr,
    input  logic [15:0] sd_buff_dout,
    output logic [15:0] sd_buff_din,
    input  logic        sd_buff_wr,
    output logic signed [15:0] cd_left, cd_right
);
    logic [$clog2(CE_DIV)-1:0] div = 0;
    (* direct_enable *) logic ce = 0;     // an enable, never data
    always_ff @(posedge clk) begin
        ce <= div == 0;
        div <= (div == 0) ? ($clog2(CE_DIV))'(CE_DIV - 1) : div - 1'b1;
    end

    //------------------------------------------------------------------
    // Platform side. The request register has no reset: a transfer the
    // platform may have seen runs to its end, and the controller stays in
    // reset until then so that its sector buffer keeps the data.
    //------------------------------------------------------------------
    wire  [31:0] core_lba;
    wire  [5:0]  core_blk_cnt;
    wire  [2:0]  core_rd, core_wr;
    typedef enum logic [1:0] {P_IDLE, P_REQ, P_XFER, P_GAP} pstate_t;
    pstate_t     pst = P_IDLE;
    logic [2:0]  owner = 0;
    logic        ack_in = 0, core_ack = 0;
    logic        strm_empty;
    initial begin
        sd_rd = 0;
        sd_wr = 0;
        sd_lba = 0;
        sd_blk_cnt = 0;
    end
    always_ff @(posedge clk) begin
        ack_in <= |(sd_ack & owner);
        case (pst)
            // core_* change only with ce and are taken with it
            P_IDLE: if (ce && (core_rd | core_wr) != 0 && !core_reset) begin
                sd_rd <= core_rd;
                sd_wr <= core_wr;
                sd_lba <= core_lba;
                sd_blk_cnt <= core_blk_cnt;
                owner <= core_rd | core_wr;
                pst <= P_REQ;
            end
            P_REQ: if (ack_in) begin
                sd_rd <= 0;
                sd_wr <= 0;
                core_ack <= 1;
                pst <= P_XFER;
            end
            P_XFER: if (!ack_in && strm_empty) begin
                core_ack <= 0;
                gap <= 4'd15;
                pst <= P_GAP;
            end
            // long enough for the controller to see the end
            default: begin
                gap <= gap - 4'd1;
                if (gap == 0) pst <= P_IDLE;
            end
        endcase
    end
    logic [3:0] gap = 0;

    // Words also pass to the controller's side at its own pace, for the CD
    // audio frames and the few values it picks off the stream. hps_io
    // delivers them slower than one per CE_DIV clocks on average.
    logic [28:0] strm [0:7];
    logic [2:0]  strm_w = 0, strm_r = 0;
    wire         strm_push = sd_buff_wr && (sd_ack & owner) != 0;
    assign strm_empty = strm_w == strm_r;
    always_ff @(posedge clk) begin
        if (strm_push) begin
            strm[strm_w] <= {sd_buff_addr, sd_buff_dout};
            strm_w <= strm_w + 3'd1;
        end
        if (ce && !strm_empty) strm_r <= strm_r + 3'd1;
    end

    //------------------------------------------------------------------
    // Mounts: kept over a machine reset and handed over after it
    //------------------------------------------------------------------
    logic [2:0]  mnt_pend = 0, mnt_ro = 0, mnt_valid = 0;
    logic [63:0] mnt_size [0:2];
    logic [2:0]  give = 0;
    logic [63:0] give_size = 0;
    logic        give_ro = 0;
    logic [1:0]  mnt_i = 0;
    integer m;
    always_ff @(posedge clk) begin
        if (ce) begin
            give <= 0;
            if (!core_reset) begin
                mnt_i <= (mnt_i == 2'd2) ? 2'd0 : mnt_i + 2'd1;
                if (mnt_pend[mnt_i]) begin
                    give <= 3'b001 << mnt_i;
                    give_size <= mnt_size[mnt_i];
                    give_ro <= mnt_ro[mnt_i];
                    mnt_pend[mnt_i] <= 0;
                end
            end
        end
        if (core_reset) mnt_pend <= mnt_valid;
        for (m = 0; m < 3; m = m + 1)
            if (img_mounted[m]) begin
                mnt_size[m] <= img_size;
                mnt_ro[m] <= img_readonly;
                mnt_valid[m] <= 1;
                mnt_pend[m] <= 1;
            end
    end

    // Reset, long enough to be seen by ce and to outlast a transfer
    logic       core_reset = 1;
    logic [5:0] rst_cnt = 0;
    always_ff @(posedge clk) begin
        if (reset) begin
            core_reset <= 1;
            rst_cnt <= 6'd63;
        end else if (rst_cnt != 0) rst_cnt <= rst_cnt - 6'd1;
        else if (pst == P_IDLE) core_reset <= 0;
    end

    wire unused = &{1'b0, bus_addr[23:18], bus_addr[1:0]};

    //------------------------------------------------------------------
    // Bus side: four-phase handshake with scsi_slow
    //------------------------------------------------------------------
    wire hit_regs = bus_addr[17:8] == 10'h100;
    wire hit_dma = bus_addr[17:2] == 16'h4040;
    assign selected = bus_addr[31:24] == 8'h50 && (hit_regs || hit_dma);
    logic        req, rq_we, rq_dma;
    logic [3:0]  rq_reg, rq_be;
    logic [31:0] rq_wdata;
    wire         done, done_err;
    wire  [31:0] done_rdata;
    wire         slow_irq, slow_drq;
    always_ff @(posedge clk) begin
        ready <= 0;
        error <= 0;
        irq <= slow_irq;
        drq <= slow_drq;
        if (req) begin
            if (done) begin
                req <= 0;
                ready <= 1;
                error <= done_err;
                rdata <= done_rdata;
            end
        end else if (bus_valid && selected && !ready && !done &&
                     !core_reset) begin
            req <= 1;
            rq_we <= bus_we;
            rq_dma <= hit_dma;
            rq_reg <= bus_addr[7:4];
            rq_be <= bus_be;
            rq_wdata <= bus_wdata;
        end
        if (reset) begin
            req <= 0;
            ready <= 0;
            error <= 0;
            irq <= 0;
            drq <= 0;
        end
    end

    scsi_slow #(
        .CLK_HZ(CLK_HZ / CE_DIV), .STALL_US(STALL_US),
        .STALL_HOLDS_FOR_IO(STALL_HOLDS_FOR_IO), .CDROM(CDROM)
    ) slow (
        .clk(clk), .ce(ce), .reset(core_reset),
        .req(req), .rq_we(rq_we), .rq_dma(rq_dma), .rq_reg(rq_reg),
        .rq_be(rq_be), .rq_wdata(rq_wdata),
        .done(done), .done_err(done_err), .done_rdata(done_rdata),
        .irq(slow_irq), .drq(slow_drq),
        .mount(give), .mount_size(give_size), .mount_ro(give_ro),
        .io_lba(core_lba), .io_blk_cnt(core_blk_cnt),
        .io_rd(core_rd), .io_wr(core_wr),
        .io_ack(core_ack ? owner : 3'b000),
        .buff_addr(sd_buff_addr), .buff_dout(sd_buff_dout),
        .buff_din(sd_buff_din), .buff_wr(strm_push),
        .strm(strm[strm_r]), .strm_valid(!strm_empty),
        .cd_left(cd_left), .cd_right(cd_right)
    );
endmodule

// Everything on the clock enable: the turbo SCSI sequencer, and the
// controller with its targets. Inputs are registered on ce here first.
module scsi_slow #(
    parameter CLK_HZ = 25_000_000,          // rate of ce
    parameter STALL_US = 40,
    parameter STALL_HOLDS_FOR_IO = 1,
    parameter CDROM = 1
) (
    input  logic        clk, reset,
    input  logic        ce,
    input  logic        req, rq_we, rq_dma,
    input  logic [3:0]  rq_reg, rq_be,
    input  logic [31:0] rq_wdata,
    output logic        done, done_err,
    output logic [31:0] done_rdata,
    output logic        irq, drq,
    input  logic [2:0]  mount,
    input  logic [63:0] mount_size,
    input  logic        mount_ro,
    output logic [31:0] io_lba,
    output logic [5:0]  io_blk_cnt,
    output logic [2:0]  io_rd, io_wr,
    input  logic [2:0]  io_ack,
    input  logic [12:0] buff_addr,          // these four at full rate
    input  logic [15:0] buff_dout,
    output logic [15:0] buff_din,
    input  logic        buff_wr,
    input  logic [28:0] strm,
    input  logic        strm_valid,
    output logic signed [15:0] cd_left, cd_right
);
    localparam [15:0] STALL = 16'(STALL_US * (CLK_HZ / 1_000_000));

    logic        nreset_r, mount_ro_r, st_wr_r;
    logic [2:0]  mount_r, ack_r;
    logic [63:0] size_r;
    logic [28:0] strm_r;
    logic        sel, sel_we, dma_rd, dma_wr;
    logic [3:0]  rs;
    logic [7:0]  wbyte;
    wire  [7:0]  reg_rdata, dma_rdata;
    wire  [31:0] c_lba;
    wire  [5:0]  c_blk_cnt;
    wire  [2:0]  c_rd, c_wr;
    wire         dma_valid, core_drq, core_irq, tc_zero, io_pending;

    always_ff @(posedge clk) if (ce) begin
        nreset_r <= !reset;
        mount_r <= mount;
        size_r <= mount_size;
        mount_ro_r <= mount_ro;
        ack_r <= io_ack;
        strm_r <= strm;
        st_wr_r <= strm_valid;
        irq <= core_irq;
        drq <= core_drq;
        // a request holds until its ack, so a stage here costs only time
        io_lba <= c_lba;
        io_blk_cnt <= c_blk_cnt;
        io_rd <= c_rd;
        io_wr <= c_wr;
    end

    // One access. Data lanes are moved from the lowest address up.
    typedef enum logic [2:0] {
        T_IDLE, T_START, T_REG, T_WAIT, T_BYTE, T_DONE
    } tstate_t;
    tstate_t     st;
    logic        we;
    logic [3:0]  lanes;                     // still to move
    logic [31:0] wd;
    logic [15:0] stall;
    logic [24:0] stall_io;                  // about 1.3 s at 25 MHz
    logic [1:0]  lane;
    always_comb begin
        lane = 2'd0;
        if (lanes[3]) lane = 2'd3;
        else if (lanes[2]) lane = 2'd2;
        else if (lanes[1]) lane = 2'd1;
    end
    wire [3:0] lanes_next = lanes & ~(4'b0001 << lane);
    // the next byte is the second of the same halfword
    wire       pair = lane[0] && lanes_next[lane - 2'd1];
    wire       hold = STALL_HOLDS_FOR_IO != 0 && io_pending && !(&stall_io);

    always_ff @(posedge clk) if (ce) begin
        sel <= 0;
        case (st)
            T_IDLE: begin
                done <= 0;
                if (req && !done) begin
                    we <= rq_we;
                    rs <= rq_reg;
                    lanes <= rq_be;
                    wd <= rq_wdata;
                    done_err <= 0;
                    done_rdata <= 0;
                    stall <= STALL;
                    stall_io <= 0;
                    st <= rq_dma ? T_WAIT : T_START;
                end
            end
            T_START: begin
                sel <= 1;
                sel_we <= we;
                wbyte <= wd[{lane, 3'd0} +: 8];
                st <= T_REG;
            end
            T_REG: begin                    // sel is up: sample, then done
                done_rdata <= {4{reg_rdata}};
                st <= T_DONE;
            end
            T_WAIT: begin                   // each halfword waits for DRQ
                wbyte <= wd[{lane, 3'd0} +: 8];
                if (lanes == 0) st <= T_DONE;
                else if (core_drq) begin
                    dma_rd <= !we;
                    dma_wr <= we;
                    st <= T_BYTE;
                end else begin
                    if (io_pending && !(&stall_io)) stall_io <= stall_io + 25'd1;
                    if (stall == 0) begin
                        done_err <= 1;
                        st <= T_DONE;
                    end else if (!hold) stall <= stall - 16'd1;
                end
            end
            T_BYTE: if (dma_valid) begin
                done_rdata[{lane, 3'd0} +: 8] <= dma_rdata;
                lanes <= lanes_next;
                stall <= STALL;
                stall_io <= 0;
                // An odd count ends on the first byte of a halfword
                if (pair && !(we && tc_zero))
                    wbyte <= wd[{lane - 2'd1, 3'd0} +: 8];
                else begin
                    dma_rd <= 0;
                    dma_wr <= 0;
                    if (pair) lanes <= lanes_next & ~(4'b0001 << (lane - 2'd1));
                    st <= T_WAIT;
                end
            end
            default: begin
                done <= 1;
                if (!req) begin
                    done <= 0;
                    st <= T_IDLE;
                end
            end
        endcase
        if (reset) begin
            st <= T_IDLE;
            done <= 0;
            dma_rd <= 0;
            dma_wr <= 0;
        end
    end

    ncr53c96 #(.CDROM(CDROM), .CLK_HZ(CLK_HZ)) scsi (
        .clk(clk), .nreset(nreset_r), .ce(ce),
        .sel(sel), .write(sel_we), .rs(rs), .wdata(wbyte), .rdata(reg_rdata),
        .dma_rd(dma_rd), .dma_wr(dma_wr), .dma_wdata(wbyte),
        .dma_rdata(dma_rdata), .dma_valid(dma_valid),
        .drq(core_drq), .dma_tc_zero(tc_zero), .io_pending(io_pending),
        .irq(core_irq),
        .img_mounted(mount_r), .img_size(size_r), .img_readonly(mount_ro_r),
        .io_lba(c_lba), .io_rd(c_rd), .io_wr(c_wr),
        .io_blk_cnt(c_blk_cnt), .io_ack(ack_r),
        .sd_buff_addr(buff_addr), .sd_buff_dout(buff_dout),
        .sd_buff_din(buff_din), .sd_buff_wr(buff_wr),
        .st_addr(strm_r[28:16]), .st_dout(strm_r[15:0]), .st_wr(st_wr_r),
        .cd_snd_l(cd_left), .cd_snd_r(cd_right),
        // verilator lint_off PINCONNECTEMPTY
        .dbg_op(), .dbg_op_stb(), .dbg_op_cd(), .dbg_st(), .dbg_st_stb(),
        .dbg_cd()
        // verilator lint_on PINCONNECTEMPTY
    );
endmodule
