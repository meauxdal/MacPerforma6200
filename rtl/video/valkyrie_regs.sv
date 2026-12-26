// Valkyrie's registers, its RAMDAC port and the vertical blanking interrupt.
// Behaviour follows MAME's valkyrie.cpp (R. Belmont, BSD-3-Clause).
//
// A beat takes three clocks: seen, ready, gone. Side effects happen on the
// edge that ends the ready clock. Byte registers sit in bits 31:24, and a
// beat that leaves that byte out changes nothing in them.
module valkyrie_regs #(
    // 1: decode as PrimeTime does, ignoring address bits 23:18
    parameter bit MIRROR = 1'b1
) (
    input  logic        clk, reset,
    input  logic [1:0]  monitor,        // see valkyrie.sv, taken under reset

    input  logic        bus_valid, bus_we,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] bus_addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] bus_wdata,
    input  logic [3:0]  bus_be,
    output logic        selected, ready,
    output logic [31:0] rdata,
    output logic        irq,

    // from the beam, already in this clock
    input  logic        vblank_start,   // one clock
    input  logic        beam_blank,     // level: horizontal or vertical
    input  logic        snap,           // take the settings for a new frame

    // the settings of the frame being drawn; steady from one snap to the next
    output logic [3:0]  f_timing,       // 2, 6, 9, 11, 12 or 13
    output logic [2:0]  f_depth,        // 0-4: 1, 2, 4, 8, 16 bits per pixel
    output logic        f_blank,
    output logic        f_window, f_double, f_buffer,
    output logic [7:0]  f_key,
    output logic [15:0] f_win_x, f_win_y, f_win_w, f_win_h, f_field_x, f_field_y,

    // both colour tables, one write port: 000-0FF graphics, 100-1FF video in
    output logic [2:0]  clut_we,        // red, green, blue
    output logic [8:0]  clut_wa,
    output logic [23:0] clut_wd
);
    // ---------------------------------------------------------------- decode
    wire page = (bus_addr[31:24] == 8'h50) &&
                (MIRROR || bus_addr[23:18] == 6'h3c);
    wire is_regs = page && bus_addr[17:13] == 5'h15;     // 50F2A000
    wire is_dac  = page && bus_addr[17:13] == 5'h12;     // 50F24000
    assign selected = is_regs || is_dac;

    logic       clearing;               // the tables are being zeroed
    logic [1:0] settle;                 // the palette latch is being loaded
    logic       q_regs, q_dac, q_we;
    logic [3:0] q_be;
    logic [31:0] q_wdata;
    logic [12:2] q_addr;
    logic       seen;

    // The request is registered before anything looks at it.
    always_ff @(posedge clk) begin
        q_regs  <= is_regs;
        q_dac   <= is_dac;
        q_we    <= bus_we;
        q_be    <= bus_be;
        q_wdata <= bus_wdata;
        q_addr  <= bus_addr[12:2];
        seen    <= bus_valid && selected && !seen && !ready && !clearing && settle == 0;
        ready   <= seen;
        if (reset) begin
            seen  <= 1'b0;
            ready <= 1'b0;
        end
    end
    // The master holds the beat, so q_* still describes it here.
    wire       commit   = ready && bus_valid;
    wire       in_range = q_addr[12:8] == 5'd0;
    wire [7:2] offset   = q_addr[7:2];
    wire       reg_wr   = commit && q_we && q_regs && in_range;
    wire       byte_wr  = reg_wr && q_be[3];
    wire       dac_beat = commit && q_dac && q_be[3] && q_addr[12:4] == 9'd0;
    wire [7:0] d        = q_wdata[31:24];

    // ------------------------------------------------------- mode registers
    logic [7:0] timing, color_key;
    logic       vin_window, vin_buffer, vin_double;
    logic [2:0] depth, sense_drive;
    logic [6:1] config_bits;
    logic [1:0] int_enable;
    logic       vbl_latch;
    logic [3:0] mode_now;               // the last timing that is a real one
    logic [15:0] win_x, win_y, win_w, win_h, field_x, field_y;
    wire        stopped = timing[6:0] == 7'h1f;

    always_ff @(posedge clk) begin
        if (byte_wr) case (offset)
            6'h00: timing <= d;
            6'h01: depth  <= d[2:0];
            6'h02: begin                // any write resets the chip
                timing     <= 8'h9f;
                depth      <= 3'd0;
                int_enable <= 2'd0;
            end
            6'h04: config_bits <= d[6:1];
            6'h06: int_enable  <= d[7] ? (int_enable | d[1:0])
                                       : (int_enable & ~d[1:0]);
            6'h07: sense_drive <= d[2:0];
            6'h08: begin
                vin_buffer <= d[6];
                vin_window <= d[5];
                vin_double <= d[1];
            end
            default: ;
        endcase
        if (reg_wr) for (int i = 0; i < 2; i++) if (q_be[2 + i]) case (offset)
            6'h18: win_x[8*i +: 8]   <= q_wdata[16 + 8*i +: 8];
            6'h19: win_y[8*i +: 8]   <= q_wdata[16 + 8*i +: 8];
            6'h1c: win_w[8*i +: 8]   <= q_wdata[16 + 8*i +: 8];
            6'h1d: win_h[8*i +: 8]   <= q_wdata[16 + 8*i +: 8];
            6'h20: field_x[8*i +: 8] <= q_wdata[16 + 8*i +: 8];
            6'h21: field_y[8*i +: 8] <= q_wdata[16 + 8*i +: 8];
            default: ;
        endcase

        if (byte_wr && offset == 6'h04 && d[0]) vbl_latch <= 1'b0;
        if (vblank_start && !stopped)           vbl_latch <= 1'b1;
        irq <= vbl_latch && int_enable[0];

        if (!timing[7]) case (timing[6:0])
            7'd2, 7'd6, 7'd9, 7'd11, 7'd12, 7'd13: mode_now <= timing[3:0];
            default: ;
        endcase

        if (reset) begin
            timing      <= 8'h80;
            depth       <= 3'd0;
            config_bits <= 6'd0;
            int_enable  <= 2'd0;
            vbl_latch   <= 1'b0;
            irq         <= 1'b0;
            sense_drive <= 3'd0;
            vin_window  <= 1'b0;
            vin_buffer  <= 1'b0;
            vin_double  <= 1'b0;
            win_x       <= 16'd0;
            win_y       <= 16'd0;
            win_w       <= 16'd0;
            win_h       <= 16'd0;
            field_x     <= 16'd0;
            field_y     <= 16'd0;
        end
    end
    initial mode_now = 4'd6;

    // -------------------------------------------------------- monitor sense
    logic [6:0] mon;                    // bit 6: an extended code
    logic [2:0] sense;
    always_ff @(posedge clk) begin
        if (reset) case (monitor)
            2'd0: mon <= 7'h06;         // 13" RGB, 640x480 at 67 Hz
            2'd1: mon <= 7'h02;         // 12" RGB, 512x384
            2'd2: mon <= 7'h57;         // VGA, 640x480 at 60 Hz
            2'd3: mon <= 7'h6d;         // 16" RGB, 832x624
        endcase
        // An extended monitor answers according to the one line pulled low.
        sense <= mon[2:0];
        if (mon[6]) case (sense_drive)
            3'd4:    sense <= {1'b1, mon[5:4]};
            3'd2:    sense <= {mon[3], 1'b1, mon[2]};
            3'd1:    sense <= {mon[1:0], 1'b1};
            default: sense <= 3'd7;
        endcase
    end

    // --------------------------------------------------------------- RAMDAC
    // Reads and writes share the three-byte latch. The graphics table is
    // written whole on blue; the video-in table a component at a time.
    logic [7:0] dac_addr;
    logic [1:0] dac_idx;
    logic [7:0] latch [0:2];
    logic       load;                   // reload the latch from the table
    logic [8:0] clear_at;
    (* ramstyle = "M10K, no_rw_check" *) logic [23:0] palette [0:255];
    logic [23:0] palette_q;

    always_ff @(posedge clk) begin
        palette_q <= palette[dac_addr];
        if (clut_we[0] && !clut_wa[8]) palette[clut_wa[7:0]] <= clut_wd;
    end

    always_ff @(posedge clk) begin
        clut_we <= 3'b000;
        load    <= 1'b0;
        if (load)             settle <= 2'd3;
        else if (settle != 0) settle <= settle - 1'b1;
        if (settle == 2'd1) {latch[0], latch[1], latch[2]} <= palette_q;

        if (dac_beat && !q_we && q_addr[3:2] == 2'd1) begin
            if (dac_idx == 2'd1) dac_addr <= dac_addr + 1'b1;
            dac_idx <= dac_idx + 1'b1;
            if (dac_idx == 2'd2) begin
                dac_idx <= 2'd0;
                load    <= 1'b1;
                settle  <= 2'd3;        // no beat before the load is done
            end
        end
        if (dac_beat && q_we) case (q_addr[3:2])
            2'd0: begin
                dac_addr <= d;
                dac_idx  <= 2'd0;
                load     <= 1'b1;
                settle   <= 2'd3;
            end
            2'd1: begin
                if (dac_idx != 2'd3) latch[dac_idx] <= d;
                dac_idx <= dac_idx + 1'b1;
                if (dac_idx == 2'd2) begin
                    dac_idx  <= 2'd0;
                    dac_addr <= dac_addr + 1'b1;
                    clut_we  <= 3'b111;
                    clut_wa  <= {1'b0, dac_addr};
                    clut_wd  <= {latch[0], latch[1], d};
                end
            end
            2'd2: begin
                clut_we <= 3'b100 >> dac_idx;
                clut_wa <= {1'b1, dac_addr};
                clut_wd <= {3{d}};
                dac_idx <= dac_idx + 1'b1;
                if (dac_idx == 2'd2) begin
                    dac_idx  <= 2'd0;
                    dac_addr <= dac_addr + 1'b1;
                end
            end
            2'd3: color_key <= d;
        endcase

        if (clearing) begin
            clut_we  <= 3'b111;
            clut_wa  <= clear_at;
            clut_wd  <= 24'd0;
            clear_at <= clear_at + 1'b1;
            if (clear_at == 9'h1ff) clearing <= 1'b0;
        end
        if (reset) begin
            clearing  <= 1'b1;
            clear_at  <= 9'd0;
            clut_we   <= 3'b000;
            load      <= 1'b0;
            settle    <= 2'd0;
            dac_addr  <= 8'd0;
            dac_idx   <= 2'd0;
            color_key <= 8'd0;
            {latch[0], latch[1], latch[2]} <= 24'd0;
        end
    end

    // ---------------------------------------------------------------- reads
    always_ff @(posedge clk) begin
        rdata <= 32'd0;
        if (q_regs && in_range) case (offset)
            6'h00: rdata[31:24] <= timing;
            6'h01: rdata[31:24] <= {5'd0, depth};
            6'h04: rdata[31:24] <= {beam_blank || stopped, config_bits, vbl_latch};
            6'h05: rdata[31:24] <= (vbl_latch && int_enable[0]) ? 8'h81 : 8'h00;
            6'h06: rdata[31:24] <= {6'd0, int_enable};
            6'h07: rdata[31:24] <= {1'b0, sense, 4'd0};
            default: ;
        endcase
        if (q_dac && q_addr[12:4] == 9'd0) case (q_addr[3:2])
            2'd0: rdata[31:24] <= dac_addr;
            2'd1: rdata[31:24] <= latch[dac_idx];
            default: ;
        endcase
    end

    // ------------------------------------------------------- frame settings
    always_ff @(posedge clk) if (snap) begin
        f_timing  <= mode_now;
        f_depth   <= depth;
        f_blank   <= timing[7] || stopped || depth > 3'd4;
        f_window  <= vin_window && depth == 3'd3;
        f_double  <= vin_double;
        f_buffer  <= vin_buffer;
        f_key     <= color_key;
        f_win_x   <= win_x;
        f_win_y   <= win_y;
        f_win_w   <= win_w;
        f_win_h   <= win_h;
        f_field_x <= field_x;
        f_field_y <= field_y;
    end
    initial begin
        f_timing = 4'd6;
        f_blank  = 1'b1;
        f_window = 1'b0;
        f_depth  = 3'd0;
    end
endmodule
