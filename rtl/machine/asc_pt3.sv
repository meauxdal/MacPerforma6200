// PrimeTime III sound: the EASC's register set over two 2 KB byte FIFOs that
// hold 16-bit samples at 22.05 kHz. Behaviour follows MAME's ASC_PRIMETIME3
// model, measured on a Performa 6200CD.
//
//   50014000-143FF  byte writes: one 8-bit offset-binary sample, channel A
//   50014400-147FF  the same for channel B
//   50014800-14FFF  registers
//   50015000-15FFF  16-bit samples, two's complement: A below 15800, B above
//
// There is no sound input: recording returns silence at the right pace.
// A beat is worked off one byte lane at a time and answered after the last.
module asc_pt3 #(
    parameter integer CLK_HZ = 75_000_000
) (
    input  logic        clk, reset,
    input  logic        sel,            // held until ready
    input  logic        we,
    input  logic [12:0] addr,           // byte address, bit 12 = 16-bit window
    input  logic [3:0]  be,             // be[3] is the lowest byte address
    input  logic [31:0] wdata,
    output logic        ready,          // one clock, rdata valid with it
    output logic [31:0] rdata,
    output logic        irq,
    output logic signed [15:0] left, right
);
    localparam logic [11:0] HALF = 12'h400;

    // ------------------------------------------------------------- pacing
`ifdef SIM_FAST_SOUND
    localparam integer SAMPLE_HZ = 22_050 * 16;     // a short startup chime
`else
    localparam integer SAMPLE_HZ = 22_050;
`endif
    logic tick;
    rate_enable #(.CLK_HZ(CLK_HZ), .RATE_HZ(SAMPLE_HZ)) sample_rate (
        .clk, .nreset(!reset), .ce(1'b1), .tick);
    logic count_tick;                   // 1.4112 MHz, the free counter
    logic [5:0] counter;
    rate_enable #(.CLK_HZ(CLK_HZ), .RATE_HZ(1_411_200)) count_rate (
        .clk, .nreset(!reset), .ce(1'b1), .tick(count_tick));

    // ------------------------------------------------------- the registers
    logic       mode;
    logic [4:0] control;
    logic [7:0] volume;
    logic       recording;
    logic [1:0] irq_off;                // F09 and F29 bit 0: 1 = disabled
    logic [3:0] status, last;
    logic       pend_a, pend_b;
    assign irq = pend_a || pend_b;

    // Registers without a function read back what was written.
    (* ramstyle = "MLAB, no_rw_check" *) logic [7:0] scratch [0:127];
    initial for (int i = 0; i < 128; i++) scratch[i] = 8'd0;

    // ----------------------------------------------------------- the FIFOs
    // Playback channels 0 and 1 are real, the record FIFO is a level only.
    logic [7:0]  fifo0 [0:2047], fifo1 [0:2047];
    logic [10:0] rd [0:2], wr [0:2];
    logic [2:0]  full;
    logic [11:0] cap [0:2];
    always_comb
        for (int f = 0; f < 3; f++)
            cap[f] = full[f] ? 12'h800 : {1'b0, wr[f] - rd[f]};

    logic [10:0] ram_raddr;
    logic [7:0]  ram_q0, ram_q1;
    logic        push;
    logic [1:0]  push_ch;                // 0 or 1
    logic [7:0]  push_byte;
    wire         push_ok = push && !full[push_ch];
    always_ff @(posedge clk) begin
        if (push_ok && !push_ch[0]) fifo0[wr[0]] <= push_byte;
        if (push_ok &&  push_ch[0]) fifo1[wr[1]] <= push_byte;
        ram_q0 <= fifo0[ram_raddr];
        ram_q1 <= fifo1[ram_raddr];
    end

    // -------------------------------------------------- one sample period
    // Both channels are read through one address, so each takes its turn.
    logic [3:0] play;                   // a sequence of clocks after the tick
    logic [7:0] high;
    logic signed [15:0] last_l, last_r;
    logic       have_l;

    // ---------------------------------------------------------- the access
    typedef enum logic [2:0] { IDLE, LANE, SECOND, PEEK, PEEK2, PEEK3, DONE } state_t;
    state_t      state;
    logic [1:0]  lane;                  // byte address bits 1:0
    logic [3:0]  left_be;
    logic [31:0] data;
    logic        wide;                  // the 16-bit window
    logic [11:0] a;
    logic [7:0]  second;

    wire [7:0]  lane_byte = data[31 - 8*lane -: 8];
    wire [11:0] byte_addr = {a[11:2], lane};
    wire        samples = !a[11];       // below 800
    wire        ptr_reg = byte_addr[11:8] == 4'hf && !byte_addr[7] && !byte_addr[6] &&
                          !byte_addr[4] && (byte_addr[3:2] == 2'b00 ||
                          (byte_addr[5] && byte_addr[3:0] >= 4'ha && byte_addr[3:0] <= 4'hd));
    // F2A-F2D belong to playback channel A, F20-F23 to B, F00-F03 to the
    // record FIFO. Bit 1 picks the read pointer (inverted for F2A-F2D).
    wire        ptr_a   = byte_addr[3];
    wire [1:0]  ptr_f   = ptr_a ? 2'd0 : byte_addr[5] ? 2'd1 : 2'd2;
    wire        ptr_rd  = byte_addr[1] ^ ptr_a;
    wire [10:0] ptr_now = ptr_rd ? rd[ptr_f] : wr[ptr_f];

    logic [7:0] reg_q;
    always_comb begin
        reg_q = scratch[{byte_addr[10], byte_addr[5:0]}];
        if (ptr_reg)
            reg_q = byte_addr[0] ? ptr_now[7:0] : {5'd0, ptr_now[10:8]};
        else case (byte_addr)
            12'h800: reg_q = 8'hbb;
            12'h801: reg_q = {7'd0, mode};
            12'h802: reg_q = {3'd0, control};
            12'h804: reg_q = {4'd0, status};
            12'h806: reg_q = volume & 8'hee;
            12'h80a: reg_q = {6'd0, 1'b1, recording};
            12'hf0e, 12'hf2e: reg_q = {2'd0, counter};
            12'hf09: reg_q = {7'd0, irq_off[0]};
            12'hf29: reg_q = {7'd0, irq_off[1]};
            12'hf0f, 12'hf2f: reg_q[7:4] = 4'd0;
            12'h803, 12'h805, 12'h807, 12'h808, 12'h809, 12'h80b, 12'h80c,
            12'h80d, 12'h80e, 12'h80f, 12'hf04, 12'hf05, 12'hf06, 12'hf07,
            12'hf08, 12'hf0a, 12'hf0c, 12'hf24, 12'hf25, 12'hf26, 12'hf27,
            12'hf28: reg_q = 8'd0;
            default: ;
        endcase
    end

    wire step = state == LANE && left_be[3];
    wire lane_ch = wide ? a[11] : a[10];
    assign push = (step && we && (wide || samples)) || state == SECOND;
    assign push_ch = {1'b0, lane_ch};
    assign push_byte = state == SECOND ? second :
                       wide ? lane_byte : lane_byte ^ 8'h80;

    wire reg_write = step && we && !wide && !samples;
    wire reset_fifos = reg_write && byte_addr == 12'h803 && lane_byte[7];
    wire pop_rec = state == DONE && !we && recording && !lane_ch &&
                   (wide || samples) && cap[2] >= 12'd2;

    assign ready = state == DONE;
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
        end else case (state)
            IDLE: if (sel) begin
                a <= addr[11:0];
                wide <= addr[12];
                data <= wdata;
                left_be <= be;
                lane <= 2'd0;
                rdata <= 32'd0;
                state <= !we && addr[12] ? PEEK : LANE;
            end
            LANE: begin
                left_be <= {left_be[2:0], 1'b0};
                lane <= lane + 2'd1;
                if (left_be[3] && !we)
                    rdata[31 - 8*lane -: 8] <=
                        samples && recording && !lane_ch ? 8'h80 : reg_q;
                if (step && we && !wide && samples) begin
                    // An 8-bit sample is stored as 16 bits, low byte zero.
                    second <= 8'd0;
                    lane <= lane;
                    left_be <= left_be;
                    state <= SECOND;
                end else if (lane == 2'd3)
                    state <= DONE;
            end
            SECOND: begin
                left_be <= {left_be[2:0], 1'b0};
                lane <= lane + 2'd1;
                state <= lane == 2'd3 ? DONE : LANE;
            end
            // A 16-bit read peeks at the oldest sample of the channel.
            PEEK: if (play == 4'd0 && !tick) state <= PEEK2;
            PEEK2: if (play == 4'd0) begin
                rdata[31:24] <= lane_ch ? ram_q1 : ram_q0;
                rdata[15:8] <= lane_ch ? ram_q1 : ram_q0;
                state <= PEEK3;
            end else state <= PEEK;
            PEEK3: begin
                rdata[23:16] <= lane_ch ? ram_q1 : ram_q0;
                rdata[7:0] <= lane_ch ? ram_q1 : ram_q0;
                if (recording && !lane_ch) rdata <= 32'h80008000;
                state <= DONE;
            end
            default: state <= IDLE;
        endcase
    end

    // The playback sequence owns the RAM's read port; a peek uses it between.
    always_comb begin
        ram_raddr = lane_ch ? rd[1] : rd[0];
        if (state == PEEK2) ram_raddr = (lane_ch ? rd[1] : rd[0]) + 11'd1;
        case (play)
            4'd1: ram_raddr = rd[0];
            4'd2: ram_raddr = rd[0] + 11'd1;
            4'd5: ram_raddr = rd[1];
            4'd6: ram_raddr = rd[1] + 11'd1;
            default: ;
        endcase
    end
    wire pop_l = play == 4'd4 && mode && cap[0] >= 12'd2;
    wire pop_r = play == 4'd8 && mode && cap[1] >= 12'd2;

    always_ff @(posedge clk) begin
        if (reset) begin
            play <= 4'd0;
            last_l <= '0;
            last_r <= '0;
            have_l <= 1'b0;
        end else begin
            if (play != 4'd0) play <= play == 4'd9 ? 4'd0 : play + 4'd1;
            else if (tick) play <= 4'd1;
            if (play == 4'd2) high <= ram_q0;
            if (play == 4'd3 && cap[0] >= 12'd2 && mode) last_l <= {high, ram_q0};
            if (play == 4'd3) have_l <= cap[0] >= 12'd2;
            if (play == 4'd6) high <= ram_q1;
            if (play == 4'd7 && cap[1] >= 12'd2 && mode) last_r <= {high, ram_q1};
        end
    end

    // --------------------------------------------- pointers and registers
    always_ff @(posedge clk) begin
        if (count_tick) counter <= counter + 6'd1;
        if (reset) begin
            for (int f = 0; f < 3; f++) begin
                rd[f] <= '0;
                wr[f] <= '0;
            end
            full <= 3'd0;
            mode <= 1'b0;
            control <= 5'd0;
            volume <= 8'hee;
            recording <= 1'b0;
            irq_off <= 2'b11;
            counter <= 6'd0;
        end else begin
            if (push_ok) begin
                wr[push_ch] <= wr[push_ch] + 11'd1;
                full[push_ch] <= wr[push_ch] + 11'd1 == rd[push_ch];
            end
            if (pop_l) begin rd[0] <= rd[0] + 11'd2; full[0] <= 1'b0; end
            if (pop_r) begin rd[1] <= rd[1] + 11'd2; full[1] <= 1'b0; end
            // Silence arrives while recording, two bytes a sample.
            if (play == 4'd9 && recording && !full[2]) begin
                wr[2] <= wr[2] + 11'd2;
                full[2] <= wr[2] + 11'd2 == rd[2];
            end else if (pop_rec) begin
                rd[2] <= rd[2] + 11'd2;
                full[2] <= 1'b0;
            end
            if (reg_write) begin
                scratch[{byte_addr[10], byte_addr[5:0]}] <= lane_byte;
                if (ptr_reg) begin
                    full[ptr_f] <= 1'b0;
                    if (ptr_rd) begin
                        if (byte_addr[0]) rd[ptr_f][7:0] <= lane_byte;
                        else rd[ptr_f][10:8] <= lane_byte[2:0];
                    end else begin
                        if (byte_addr[0]) wr[ptr_f][7:0] <= lane_byte;
                        else wr[ptr_f][10:8] <= lane_byte[2:0];
                    end
                end
                case (byte_addr)
                    12'h801: mode <= lane_byte[0];
                    12'h802: control <= lane_byte[4:0];
                    12'h806: volume <= lane_byte;
                    12'h80a: recording <= lane_byte[0];
                    12'hf09: irq_off[0] <= lane_byte[0];
                    12'hf29: irq_off[1] <= lane_byte[0];
                    12'hf0e, 12'hf2e: counter <= lane_byte[5:0];
                    default: ;
                endcase
            end
            if (reset_fifos) begin
                for (int f = 0; f < 3; f++) begin
                    rd[f] <= '0;
                    wr[f] <= '0;
                end
                full <= 3'd0;
            end
        end
    end

    // ------------------------------------------------- status and interrupt
    // Bit 0/1: record half full, full (A empty or full when not recording).
    // Bit 2/3: playback at most half full, empty or full.
    logic [3:0] now;
    always_comb begin
        now[0] = recording && cap[2] >= HALF;
        now[1] = !recording || full[2];
        now[2] = cap[0] <= HALF && cap[1] <= HALF;
        now[3] = (cap[0] == 0 || full[0]) && (cap[1] == 0 || full[1]);
    end
    wire write_f09 = reg_write && byte_addr == 12'hf09;
    wire write_f29 = reg_write && byte_addr == 12'hf29;
    always_ff @(posedge clk) begin
        if (reset) begin
            status <= 4'b1110;
            last <= 4'b0000;
            pend_a <= 1'b0;
            pend_b <= 1'b0;
        end else begin
            status <= now;
            last <= status;
            // A pending request drops when its condition does.
            if (!status[0]) pend_a <= 1'b0;
            else if (!last[0] && !irq_off[0]) pend_a <= 1'b1;
            if (!status[2]) pend_b <= 1'b0;
            else if (!last[2] && !irq_off[1]) pend_b <= 1'b1;
            // Enabling reports a condition that already holds.
            if (write_f09) pend_a <= !lane_byte[0] && (irq_off[0] ? status[0] : pend_a);
            if (write_f29) pend_b <= !lane_byte[0] && (irq_off[1] ? status[2] : pend_b);
        end
    end

    // -------------------------------------------------------------- volume
    // Three bits a side: 0, 1/8, 3/16, 1/4, 3/8, 1/2, 3/4, 1 (in sixteenths).
    function automatic logic [4:0] gain(input logic [2:0] v);
        case (v)
            3'd0: gain = 5'd0;
            3'd1: gain = 5'd2;
            3'd2: gain = 5'd3;
            3'd3: gain = 5'd4;
            3'd4: gain = 5'd6;
            3'd5: gain = 5'd8;
            3'd6: gain = 5'd12;
            default: gain = 5'd16;
        endcase
    endfunction
    logic signed [21:0] mul_l, mul_r;
    logic signed [15:0] src_l;
    logic signed [5:0]  gain_l, gain_r;
    always_ff @(posedge clk) begin
        src_l <= recording && !have_l ? last_r : last_l;
        gain_l <= {1'b0, gain(volume[7:5])};
        gain_r <= {1'b0, gain(volume[3:1])};
        mul_l <= src_l * gain_l;
        mul_r <= last_r * gain_r;
        left <= mul_l[19:4];
        right <= mul_r[19:4];
    end
endmodule
