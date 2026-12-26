// One ATA-2 hard disk (device 0, no device 1) on a MiSTer hps_io image.
// Written for this core from the ATA-2 command set and the behaviour the
// 6200 ROM's ATA Manager expects (docs/storage.md).
//
// The host side is a 16-bit register port: acc_rdata follows acc_reg after
// two clocks, and acc_stb performs the access's side effects. A data word
// has disk byte 0 in bits 7:0, as on the ATA cable and in hps_io.
//
// Sectors pass through a ring of 16. Reads fetch up to 8 sectors per
// hps_io transaction, the guest starts on the first while the rest arrive,
// and sequential reading runs ahead of the command. Writes are collected
// into transactions of up to 8 sectors, and a command completes only after
// the last one has been acknowledged, so good status means handed over.
module ata_disk #(
    parameter CLK_HZ = 75_000_000,
    parameter CMD_NS = 4000,
    parameter GAP_NS = 1000,
    parameter DIAG_US = 200
) (
    input  logic        clk, reset,
    // {cs1, DA2:0}
    input  logic [3:0]  acc_reg,
    input  logic        acc_stb, acc_we,
    input  logic [15:0] acc_wdata,
    output logic [15:0] acc_rdata,
    output logic        irq,
    // one hps_io slot, 512-byte blocks, WIDE=1
    input  logic        img_mounted, img_readonly,
    input  logic [63:0] img_size,
    output logic [31:0] sd_lba,
    output logic [5:0]  sd_blk_cnt,
    output logic        sd_rd, sd_wr,
    input  logic        sd_ack,
    input  logic [12:0] sd_buff_addr,
    input  logic [15:0] sd_buff_dout,
    output logic [15:0] sd_buff_din,
    input  logic        sd_buff_wr
);
    localparam integer CLK_MHZ = CLK_HZ / 1_000_000;
    localparam [19:0] CMD_CLKS = 20'(CMD_NS * CLK_MHZ / 1000 + 4);
    localparam [19:0] GAP_CLKS = 20'(GAP_NS * CLK_MHZ / 1000 + 4);
    localparam [19:0] DIAG_CLKS = 20'(DIAG_US * CLK_MHZ + 4);
    localparam [7:0] E_ABRT = 8'h04, E_IDNF = 8'h10, E_PASS = 8'h01;

    //------------------------------------------------------------------
    // Image. Survives a machine reset, as the drive stays plugged in.
    //------------------------------------------------------------------
    logic [27:0] size = 0;
    logic        present = 0, readonly = 0;
    logic        new_disk = 0;      // drive plugged in: power-on reset
    logic        new_media = 0;     // same image again: buffer is stale
    logic        new_disk_ack, new_media_ack;
    wire  [27:0] mount_size = (img_size[63:37] != 0) ? 28'hfffffff :
                                                       img_size[36:9];
    always_ff @(posedge clk) begin
        if (new_disk_ack) new_disk <= 0;
        if (new_media_ack) new_media <= 0;
        if (img_mounted) begin
            size <= mount_size;
            present <= mount_size != 0;
            readonly <= img_readonly;
            if (mount_size != size) new_disk <= 1;
            new_media <= 1;
        end
    end

    //------------------------------------------------------------------
    // Platform engine: one hps_io transaction at a time. It has no reset
    // so that a request the platform has already seen always completes.
    //------------------------------------------------------------------
    logic        hps_start, hps_start_wr;   // from the ring logic
    logic [3:0]  hps_n_m1;
    logic        kill;                      // drop the read in flight
    logic        hps_busy = 0, hps_wr = 0, hps_drop = 0, ack_d = 0;
    logic [3:0]  hps_base = 0;
    logic [4:0]  issued, filled, consumed;  // sector pointers, modulo 32
    logic [27:0] next_lba;
    initial begin
        sd_rd = 0;
        sd_wr = 0;
        sd_lba = 0;
        sd_blk_cnt = 0;
    end
    wire hps_done = hps_busy && ack_d && !sd_ack;
    always_ff @(posedge clk) begin
        ack_d <= sd_ack && hps_busy;
        if (hps_start) begin
            hps_busy <= 1;
            hps_wr <= hps_start_wr;
            hps_drop <= 0;
            hps_base <= issued[3:0];
            sd_lba <= {4'd0, next_lba};
            sd_blk_cnt <= {2'd0, hps_n_m1};
            sd_rd <= !hps_start_wr;
            sd_wr <= hps_start_wr;
        end else begin
            if (kill) hps_drop <= 1;
            if (sd_ack) begin
                sd_rd <= 0;
                sd_wr <= 0;
            end
            if (hps_done) hps_busy <= 0;
        end
    end

    //------------------------------------------------------------------
    // Ring: 4096 x 16, one write port and one read port. Reads fill it
    // from the platform, writes from the guest, never both at once.
    //------------------------------------------------------------------
    logic        guest_we;
    logic [7:0]  word;
    logic [11:0] mem_wa, mem_ra;
    logic [15:0] mem_wd, mem_q;
    logic        mem_we;
    wire  [3:0]  hps_sect = hps_base + sd_buff_addr[11:8];
    wire         fill_we = sd_buff_wr && sd_ack && hps_busy && !hps_wr &&
                           !hps_drop && !kill;
    wire         fill_last = fill_we && (&sd_buff_addr[7:0]);
    always_ff @(posedge clk) begin
        mem_we <= guest_we || fill_we;
        mem_wa <= guest_we ? {filled[3:0], word} :
                             {hps_sect, sd_buff_addr[7:0]};
        mem_wd <= guest_we ? acc_wdata : sd_buff_dout;
    end
    assign mem_ra = (hps_busy && hps_wr) ? {hps_sect, sd_buff_addr[7:0]} :
                                           {consumed[3:0], word};
    ata_ring_ram ring (
        .clk(clk), .we(mem_we), .waddr(mem_wa), .wdata(mem_wd),
        .raddr(mem_ra), .q(mem_q)
    );
    assign sd_buff_din = mem_q;

    //------------------------------------------------------------------
    // Drive state
    //------------------------------------------------------------------
    typedef enum logic [4:0] {
        S_RESET, S_IDLE, S_DEC, S_CHS1, S_CHS2, S_CHS3, S_ROOM, S_CLIP,
        S_SPLIT, S_LOOK, S_HIT, S_MISS, S_RNEXT, S_RWAIT, S_RDRQ, S_WPREP,
        S_WNEXT, S_WWAIT, S_WDRQ, S_WFLUSH, S_IDENT, S_IDDRQ, S_DONE,
        S_GEO1, S_GEO2, S_GEO3, S_GEO4, S_GEO5, S_CAP, S_DIAG
    } state_t;
    state_t st;
    logic [19:0] dly;
    logic [7:0]  cmd, feature, error_r, count, sect, cyl_lo, cyl_hi;
    logic [6:0]  devhead;                   // L, DEV and head; see dh_read
    logic        busy, drdy, drq, err, irq_r, irq_seen, nien, srst;
    logic        from_reset;
    logic [3:0]  mult;                      // 0: READ/WRITE MULTIPLE off
    logic [4:0]  heads;
    logic [7:0]  spt;
    logic [15:0] cyls, cyls_def;
    logic [27:0] chs_cap;

    logic        is_write, is_mult, is_verify, is_seek, chs_bad, first;
    logic [27:0] lba, head_lba, seq_lba, room, diff;
    logic [8:0]  remain;                    // sectors the command still owes
    logic [8:0]  left_ok;                   // of those, inside the image
    logic [8:0]  fetch_left;                // of those, not yet requested
    logic [4:0]  occ;
    logic [3:0]  blk_n, blk_left;
    logic        ring_ok, hold, ahead, sequential, ahead_fits, flush_all;

    wire dev1 = devhead[4];
    wire lba_mode = devhead[6];
    wire [7:0] status = {busy, drdy, 1'b0, drdy, drq, 2'b00, err};
    wire [7:0] status_sel = dev1 ? 8'h00 : status;

    // Serial multiplier (8 steps) and divider (28 steps)
    logic [23:0] mul_a;
    logic [7:0]  mul_b;
    logic [31:0] acc;
    logic [11:0] div_d;
    logic [12:0] div_r;
    logic [27:0] div_q;
    logic [4:0]  steps;
    logic        math_mul, math_div;
    wire  [31:0] mul_next = {acc[30:0], 1'b0} + (mul_b[7] ? {8'd0, mul_a} : 0);
    wire  [12:0] div_shift = {div_r[11:0], div_q[27]};
    wire  [13:0] div_try = {1'b0, div_shift} - {2'd0, div_d};
    wire         math = math_mul || math_div;

    //------------------------------------------------------------------
    // IDENTIFY DEVICE data: a PIO drive of the time
    //------------------------------------------------------------------
    localparam [319:0] MODEL = "MiSTer IDE Hard Disk                    ";
    localparam [159:0] SERIAL = "         MISTER62000";
    localparam [63:0]  FIRMWARE = "1.0     ";
    logic [15:0] id_word;
    wire [4:0] model_i = 5'(8'd46 - word);
    wire [3:0] serial_i = 4'(8'd19 - word);
    wire [1:0] fw_i = 2'(8'd26 - word);
    always_ff @(posedge clk) begin
        casez (word)
            8'd0: id_word <= 16'h045a;
            8'd1: id_word <= cyls_def;
            8'd3: id_word <= 16'd16;
            8'd6: id_word <= 16'd63;
            8'd10, 8'd11, 8'd12, 8'd13, 8'd14, 8'd15, 8'd16, 8'd17,
            8'd18, 8'd19: id_word <= SERIAL[{serial_i, 4'd0} +: 16];
            8'd20: id_word <= 16'd3;
            8'd21: id_word <= 16'd16;
            8'd22: id_word <= 16'd4;
            8'd23, 8'd24, 8'd25, 8'd26: id_word <= FIRMWARE[{fw_i, 4'd0} +: 16];
            8'd47: id_word <= 16'h8008;         // 8 sectors per block
            8'd49: id_word <= 16'h0a00;         // LBA, IORDY
            8'd51: id_word <= 16'h0200;         // PIO mode 2
            8'd53: id_word <= 16'h0003;
            8'd54: id_word <= cyls;
            8'd55: id_word <= {11'd0, heads};
            8'd56: id_word <= {8'd0, spt};
            8'd57: id_word <= chs_cap[15:0];
            8'd58: id_word <= {4'd0, chs_cap[27:16]};
            8'd59: id_word <= (mult != 0) ? {12'h010, mult} : 16'd0;
            8'd60: id_word <= size[15:0];
            8'd61: id_word <= {4'd0, size[27:16]};
            8'd64: id_word <= 16'h0001;         // PIO mode 3
            8'd67: id_word <= 16'd240;
            8'd68: id_word <= 16'd180;
            8'd80: id_word <= 16'h0006;         // ATA-1, ATA-2
            default: id_word <= (word >= 8'd27 && word <= 8'd46) ?
                                MODEL[{model_i, 4'd0} +: 16] : 16'd0;
        endcase
    end

    //------------------------------------------------------------------
    // Register reads. irq_seen travels with the sampled status, so a
    // status read never clears an interrupt it did not report.
    //------------------------------------------------------------------
    always_ff @(posedge clk) begin
        irq_seen <= irq_r;
        irq <= irq_r && !nien && !dev1 && present;
        acc_rdata <= 16'hffff;
        if (present) begin
            if (acc_reg == 4'd0) begin
                if (drq && !is_write && !dev1)
                    acc_rdata <= (st == S_IDDRQ) ? id_word : mem_q;
            end else if (acc_reg == 4'd14) begin
                acc_rdata[7:0] <= status_sel;
            end else if (acc_reg == 4'd15) begin
                acc_rdata[7:0] <= {2'b11, ~devhead[3:0], !dev1, dev1};
            end else if (!acc_reg[3]) begin
                if (busy) acc_rdata[7:0] <= status_sel;
                else case (acc_reg[2:0])
                    3'd1: acc_rdata[7:0] <= error_r;
                    3'd2: acc_rdata[7:0] <= count;
                    3'd3: acc_rdata[7:0] <= sect;
                    3'd4: acc_rdata[7:0] <= cyl_lo;
                    3'd5: acc_rdata[7:0] <= cyl_hi;
                    3'd6: acc_rdata[7:0] <= dh_read;
                    default: acc_rdata[7:0] <= status_sel;
                endcase
            end
        end
    end
    logic [1:0] dh_ones;                    // bits 7 and 5 as last written
    wire  [7:0] dh_read = {dh_ones[1], devhead[6], dh_ones[0], devhead[4:0]};

    //------------------------------------------------------------------
    // Ring occupancy and platform requests
    //------------------------------------------------------------------
    // A hit may skip past sectors still on their way: then this is negative
    wire [4:0] avail = filled - consumed;
    wire       avail_ok = avail <= 5'd16 && avail >= {1'b0, blk_n};
    wire [4:0] space = 5'd16 - (issued - consumed);
    wire [4:0] wspace = 5'd16 - (filled - consumed);
    wire [4:0] pend = filled - issued;
    logic      dir_wr;                      // the ring holds a write
    wire [3:0] need = (fetch_left > 9'd8) ? 4'd8 : fetch_left[3:0];
    wire [3:0] pend_n = (pend > 5'd8) ? 4'd8 : pend[3:0];
    logic [3:0] hps_n;
    always_comb begin
        hps_start = 0;
        hps_start_wr = dir_wr;
        hps_n = 4'd8;
        if (!hps_busy && !reset) begin
            if (dir_wr) begin
                hps_n = pend_n;
                hps_start = pend >= 5'd8 || (flush_all && pend != 0);
            end else if (ring_ok && !hold && fetch_left != 0) begin
                hps_n = need;
                hps_start = space >= {1'b0, need};
            end else if (ring_ok && !hold && ahead) begin
                hps_start = space >= 5'd8 && ahead_fits;
            end
        end
    end
    assign hps_n_m1 = hps_n - 4'd1;

    // Next sector address in the task file
    logic [7:0] n_sect, n_cl, n_ch;
    logic [3:0] n_head;
    wire sect_wrap = lba_mode ? (&sect) : (sect == spt);
    wire head_wrap = {1'b0, devhead[3:0]} + 5'd1 == heads;
    always_comb begin
        n_sect = sect_wrap ? {7'd0, !lba_mode} : sect + 8'd1;
        n_cl = cyl_lo;
        n_ch = cyl_hi;
        n_head = devhead[3:0];
        if (sect_wrap) begin
            if (lba_mode) begin
                n_cl = cyl_lo + 8'd1;
                if (&cyl_lo) n_ch = cyl_hi + 8'd1;
                if ((&cyl_lo) && (&cyl_hi)) n_head = devhead[3:0] + 4'd1;
            end else begin
                n_head = head_wrap ? 4'd0 : devhead[3:0] + 4'd1;
                if (head_wrap) n_cl = cyl_lo + 8'd1;
                if (head_wrap && (&cyl_lo)) n_ch = cyl_hi + 8'd1;
            end
        end
    end

    wire acc_sel = acc_stb && present;
    wire data_rd = acc_sel && !acc_we && acc_reg == 4'd0 && drq && !dev1 &&
                   !is_write;
    wire data_wr = acc_sel && acc_we && acc_reg == 4'd0 && drq && !dev1 &&
                   is_write;
    assign guest_we = data_wr;
    wire word_end = (data_rd || data_wr) && (&word);
    wire sector_end = word_end && st != S_IDDRQ;
    wire cmd_wr = acc_sel && acc_we && acc_reg == 4'd7 && !busy &&
                  (!dev1 || acc_wdata[7:0] == 8'h90);

    task automatic finish(input logic [7:0] e);
        error_r <= e;
        err <= e != 0;
        busy <= 0;
        drq <= 0;
        irq_r <= 1;
        st <= S_IDLE;
    endtask

    wire unused = &{1'b0, img_size[8:0], sd_buff_addr[12], devhead[5], acc[31],
                    div_r[12]};

    assign new_disk_ack = !reset && new_disk;
    assign kill = reset || new_disk || (hps_busy && !hps_wr &&
                  (st == S_MISS || st == S_WPREP));
    assign new_media_ack = new_media && st == S_LOOK && !reset;

    always_ff @(posedge clk) begin
        if (dly != 0) dly <= dly - 20'd1;
        ahead_fits <= ({1'b0, next_lba} + 29'd8) <= {1'b0, size};

        if (math) begin
            steps <= steps - 5'd1;
            if (steps == 0) begin
                math_mul <= 0;
                math_div <= 0;
            end
        end
        if (math_mul) begin
            acc <= mul_next;
            mul_b <= {mul_b[6:0], 1'b0};
        end
        if (math_div) begin
            div_q <= {div_q[26:0], !div_try[13]};
            div_r <= div_try[13] ? div_shift : div_try[12:0];
        end

        // ring bookkeeping
        if (hps_start) begin
            issued <= issued + {1'b0, hps_n};
            next_lba <= next_lba + {24'd0, hps_n};
            if (!dir_wr && fetch_left != 0)
                fetch_left <= fetch_left - {5'd0, hps_n};
        end
        if (fill_last) filled <= filled + 5'd1;
        if (hps_done && hps_wr) consumed <= issued;

        // guest accesses
        if (acc_sel && !acc_we && acc_reg == 4'd7 && !dev1 && irq_seen)
            irq_r <= 0;
        if (data_rd || data_wr) word <= word + 8'd1;
        if (acc_sel && acc_we && acc_reg == 4'd14) begin
            nien <= acc_wdata[1];
            srst <= acc_wdata[2];
        end
        if (acc_sel && acc_we && !busy && !acc_reg[3]) begin
            case (acc_reg[2:0])
                3'd1: if (!drq) feature <= acc_wdata[7:0];
                3'd2: if (!drq) count <= acc_wdata[7:0];
                3'd3: if (!drq) sect <= acc_wdata[7:0];
                3'd4: if (!drq) cyl_lo <= acc_wdata[7:0];
                3'd5: if (!drq) cyl_hi <= acc_wdata[7:0];
                3'd6: begin
                    devhead <= {acc_wdata[6], 1'b0, acc_wdata[4:0]};
                    dh_ones <= {acc_wdata[7], acc_wdata[5]};
                end
                default: ;
            endcase
        end

        // one sector moved: advance the task file, except past the last
        if (sector_end) begin
            remain <= remain - 9'd1;
            left_ok <= left_ok - 9'd1;
            count <= 8'(remain - 9'd1);
            blk_left <= blk_left - 4'd1;
            if (remain != 9'd1) begin
                sect <= n_sect;
                cyl_lo <= n_cl;
                cyl_hi <= n_ch;
                devhead[3:0] <= n_head;
            end
            if (is_write) filled <= filled + 5'd1;
            else begin
                consumed <= consumed + 5'd1;
                head_lba <= head_lba + 28'd1;
            end
        end

        case (st)
            S_RESET: if (!srst && dly == 0) begin
                from_reset <= 1;
                st <= S_GEO1;
            end

            S_IDLE: ;

            S_DEC: if (dly == 0) begin
                is_write <= 0;
                is_mult <= 0;
                is_verify <= 0;
                is_seek <= 0;
                remain <= (count == 0) ? 9'd256 : {1'b0, count};
                casez (cmd)
                    8'h1?: st <= S_DONE;            // RECALIBRATE
                    8'h20, 8'h21: st <= S_CHS1;     // READ SECTORS
                    8'hc4: begin                    // READ MULTIPLE
                        is_mult <= 1;
                        if (mult == 0) finish(E_ABRT);
                        else st <= S_CHS1;
                    end
                    8'h30, 8'h31, 8'h3c: begin      // WRITE SECTORS, VERIFY
                        is_write <= 1;
                        if (readonly) finish(E_ABRT);
                        else st <= S_CHS1;
                    end
                    8'hc5: begin                    // WRITE MULTIPLE
                        is_write <= 1;
                        is_mult <= 1;
                        if (mult == 0 || readonly) finish(E_ABRT);
                        else st <= S_CHS1;
                    end
                    8'h40, 8'h41: begin             // READ VERIFY
                        is_verify <= 1;
                        st <= S_CHS1;
                    end
                    8'h7?: begin                    // SEEK
                        is_seek <= 1;
                        remain <= 9'd1;
                        st <= S_CHS1;
                    end
                    8'h90: begin                    // DIAGNOSTIC
                        dly <= DIAG_CLKS;
                        st <= S_DIAG;
                    end
                    8'h91: begin                    // INIT DEVICE PARAMETERS
                        if (count == 0) finish(E_ABRT);
                        else begin
                            heads <= {1'b0, devhead[3:0]} + 5'd1;
                            spt <= count;
                            from_reset <= 0;
                            st <= S_GEO1;
                        end
                    end
                    8'hc6: begin                    // SET MULTIPLE MODE
                        case (count)
                            8'd0, 8'd1, 8'd2, 8'd4, 8'd8: begin
                                mult <= count[3:0];
                                finish(0);
                            end
                            default: begin
                                mult <= 0;
                                finish(E_ABRT);
                            end
                        endcase
                    end
                    8'h94, 8'h95, 8'h96, 8'h97, 8'h99,
                    8'he0, 8'he1, 8'he2, 8'he3, 8'he6,
                    8'he7: finish(0);               // power modes, FLUSH
                    8'h98, 8'he5: begin             // CHECK POWER MODE
                        count <= 8'hff;
                        finish(0);
                    end
                    8'hec: st <= S_IDENT;
                    8'hef: case (feature)           // SET FEATURES
                        8'h02, 8'h82, 8'h55, 8'haa, 8'h66, 8'hcc, 8'h33,
                        8'h99, 8'h77, 8'hbb: finish(0);
                        8'h03: finish((count[7:1] == 0 ||
                                       (count[7:3] == 5'd1 && !count[2])) ?
                                      8'h00 : E_ABRT);
                        default: finish(E_ABRT);
                    endcase
                    default: finish(E_ABRT);
                endcase
            end

            // Address: LBA as given, or (cyl * heads + head) * spt + sect-1
            S_CHS1: begin
                lba <= {devhead[3:0], cyl_hi, cyl_lo, sect};
                chs_bad <= !lba_mode && (sect == 0 || sect > spt ||
                                         {1'b0, devhead[3:0]} >= heads);
                mul_a <= {8'd0, cyl_hi, cyl_lo};
                mul_b <= {3'd0, heads};
                acc <= 0;
                steps <= 5'd7;
                math_mul <= !lba_mode;
                st <= lba_mode ? S_ROOM : S_CHS2;
            end
            S_CHS2: if (!math) begin
                mul_a <= acc[23:0] + {20'd0, devhead[3:0]};
                mul_b <= spt;
                acc <= 0;
                steps <= 5'd7;
                math_mul <= 1;
                st <= S_CHS3;
            end
            S_CHS3: if (!math) begin
                lba <= acc[27:0] + {20'd0, sect} - 28'd1;
                st <= S_ROOM;
            end
            S_ROOM: begin
                room <= size - lba;
                chs_bad <= chs_bad || lba >= size;
                st <= S_CLIP;
            end
            S_CLIP: begin
                left_ok <= chs_bad ? 9'd0 :
                           (room < {19'd0, remain}) ? room[8:0] : remain;
                st <= S_SPLIT;
            end
            S_SPLIT: begin
                seq_lba <= lba + {19'd0, left_ok};
                sequential <= lba == seq_lba;
                word <= 0;
                first <= 1;
                if (left_ok == 0) finish(E_IDNF);
                else if (is_verify || is_seek) begin
                    if (left_ok != remain) finish(E_IDNF);
                    else begin
                        if (is_verify) count <= 0;
                        finish(0);
                    end
                end
                else st <= is_write ? S_WPREP : S_LOOK;
            end

            // Read: take what the ring already holds or is fetching
            S_LOOK: begin
                diff <= lba - head_lba;
                occ <= issued - consumed;
                if (new_media) ring_ok <= 0;
                st <= S_HIT;
            end
            S_HIT: begin
                ahead <= sequential;
                if (ring_ok && diff < {23'd0, occ}) begin
                    consumed <= consumed + diff[4:0];
                    head_lba <= lba;
                    fetch_left <= (left_ok > {4'd0, occ - diff[4:0]}) ?
                                  left_ok - {4'd0, occ - diff[4:0]} : 9'd0;
                    hold <= 0;
                    st <= S_RNEXT;
                end else begin
                    ring_ok <= 0;
                    st <= S_MISS;
                end
            end
            S_MISS: if (!hps_busy) begin
                issued <= 0;
                filled <= 0;
                consumed <= 0;
                dir_wr <= 0;
                head_lba <= lba;
                next_lba <= lba;
                fetch_left <= left_ok;
                ring_ok <= 1;
                hold <= 0;
                st <= S_RNEXT;
            end
            S_RNEXT: begin
                blk_n <= !is_mult ? 4'd1 :
                         (left_ok < {5'd0, mult}) ? left_ok[3:0] : mult;
                if (left_ok == 0) finish(E_IDNF);
                else st <= S_RWAIT;
            end
            S_RWAIT: if (dly == 0 && avail_ok) begin
                blk_left <= blk_n;
                busy <= 0;
                drq <= 1;
                irq_r <= 1;
                st <= S_RDRQ;
            end
            S_RDRQ: if (sector_end && blk_left == 4'd1) begin
                drq <= 0;
                if (remain == 9'd1) st <= S_IDLE;
                else begin
                    busy <= 1;
                    dly <= GAP_CLKS;
                    st <= S_RNEXT;
                end
            end

            // Write
            S_WPREP: begin
                ring_ok <= 0;
                ahead <= 0;
                if (!hps_busy) begin
                    issued <= 0;
                    filled <= 0;
                    consumed <= 0;
                    fetch_left <= 0;
                    dir_wr <= 1;
                    flush_all <= 0;
                    next_lba <= lba;
                    st <= S_WNEXT;
                end
            end
            S_WNEXT: begin
                blk_n <= !is_mult ? 4'd1 :
                         (left_ok < {5'd0, mult}) ? left_ok[3:0] : mult;
                if (left_ok == 0) begin
                    flush_all <= 1;
                    st <= S_WFLUSH;
                end else st <= S_WWAIT;
            end
            S_WWAIT: if (dly == 0 && wspace >= {1'b0, blk_n}) begin
                blk_left <= blk_n;
                busy <= 0;
                drq <= 1;
                irq_r <= !first;
                first <= 0;
                st <= S_WDRQ;
            end
            S_WDRQ: if (sector_end && blk_left == 4'd1) begin
                drq <= 0;
                busy <= 1;
                dly <= GAP_CLKS;
                st <= S_WNEXT;
            end
            S_WFLUSH: if (filled == consumed && !hps_busy && dly == 0) begin
                dir_wr <= 0;
                finish((remain != 0) ? E_IDNF : 8'h00);
            end

            S_IDENT: begin
                word <= 0;
                busy <= 0;
                drq <= 1;
                irq_r <= 1;
                st <= S_IDDRQ;
            end
            S_IDDRQ: if (word_end) begin
                drq <= 0;
                st <= S_IDLE;
            end

            S_DONE: finish(0);

            // Geometry: cylinders = size / (heads * spt), and the CHS
            // capacity that follows from it
            S_GEO1: begin
                mul_a <= {19'd0, heads};
                mul_b <= spt;
                acc <= 0;
                steps <= 5'd7;
                math_mul <= 1;
                st <= S_GEO2;
            end
            S_GEO2: if (!math) begin
                div_d <= acc[11:0];
                div_q <= size;
                div_r <= 0;
                steps <= 5'd27;
                math_div <= 1;
                st <= S_GEO3;
            end
            S_GEO3: if (!math) begin
                if (heads == 5'd16 && spt == 8'd63) begin
                    if (div_q >= 28'd16383) begin
                        cyls <= 16'd16383;
                        cyls_def <= 16'd16383;
                    end else begin
                        cyls <= div_q[15:0];
                        cyls_def <= div_q[15:0];
                    end
                end else
                    cyls <= (div_q[27:16] != 0) ? 16'hffff : div_q[15:0];
                st <= S_GEO4;
            end
            S_GEO4: begin
                mul_a <= {8'd0, cyls};
                mul_b <= {3'd0, heads};
                acc <= 0;
                steps <= 5'd7;
                math_mul <= 1;
                st <= S_GEO5;
            end
            S_GEO5: if (!math) begin
                mul_a <= acc[23:0];
                mul_b <= spt;
                acc <= 0;
                steps <= 5'd7;
                math_mul <= 1;
                st <= S_CAP;
            end
            S_CAP: if (!math) begin
                chs_cap <= acc[27:0];
                if (from_reset) begin
                    signature();
                    drdy <= 1;
                    busy <= 0;
                    err <= 0;
                    error_r <= E_PASS;
                    st <= S_IDLE;
                end else finish(0);
            end
            S_DIAG: if (dly == 0) begin
                signature();
                finish(0);
                error_r <= E_PASS;
            end
            default: st <= S_IDLE;
        endcase

        if (cmd_wr) begin
            cmd <= acc_wdata[7:0];
            err <= 0;
            error_r <= 0;
            irq_r <= 0;
            busy <= 1;
            drq <= 0;
            hold <= 1;
            dir_wr <= 0;
            dly <= CMD_CLKS;
            st <= S_DEC;
        end

        // SRST holds the drive in reset; it keeps its translation
        if (srst && st != S_RESET || new_disk || reset) begin
            st <= S_RESET;
            dly <= DIAG_CLKS;
            busy <= 1;
            drdy <= 0;
            drq <= 0;
            err <= 0;
            irq_r <= 0;
            ring_ok <= 0;
            ahead <= 0;
            hold <= 1;
            dir_wr <= 0;
            math_mul <= 0;
            math_div <= 0;
            is_write <= 0;
            cmd <= 0;
        end
        if (new_disk || reset) begin
            heads <= 5'd16;
            spt <= 8'd63;
            mult <= 0;
            nien <= 0;
            srst <= 0;
            devhead <= 0;
            dh_ones <= 2'b11;
        end
        if (reset) begin
            issued <= 0;
            filled <= 0;
            consumed <= 0;
            fetch_left <= 0;
            word <= 0;
            seq_lba <= 0;
            head_lba <= 0;
            next_lba <= 0;
        end
    end

    task automatic signature;
        count <= 8'd1;
        sect <= 8'd1;
        cyl_lo <= 0;
        cyl_hi <= 0;
        devhead <= 0;
        dh_ones <= 0;
    endtask
endmodule

// 4096 x 16 simple dual port block RAM
module ata_ring_ram (
    input  logic        clk, we,
    input  logic [11:0] waddr, raddr,
    input  logic [15:0] wdata,
    output logic [15:0] q
);
    (* ramstyle = "M10K, no_rw_check" *) logic [15:0] mem [0:4095];
    always_ff @(posedge clk) if (we) mem[waddr] <= wdata;
    always_ff @(posedge clk) q <= mem[raddr];
endmodule
