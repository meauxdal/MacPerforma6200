// Valkyrie's 1 MB frame buffer in the HPS's DDR3: the CPU's port, the line
// fetch for the beam, and the DDR3 master they share.
//
// The DDR3 layout is the LC 475 and Quadra 800 cores' (vram_ddr3.sv): the
// longword at address bit 2 = 0 is in bits 31:0, big-endian within itself.
//
// CPU port, DSPPC603's conventions: the request is held until the one-clock
// acknowledge. A line is 32 bytes with the lowest address in bits 255:224,
// a longword is in bits 31:0. Writes are acknowledged once queued. Reads are
// answered from a 4 KB write-through cache of 64-byte blocks; a miss waits
// for the queue to drain, so a read always sees the writes before it.
//
// Nothing here but the acknowledge looks at reset: a burst once begun must
// finish, or the HPS's port loses step until the next cold boot.
module valkyrie_vram #(
    parameter logic [28:0] DDR_BASE = 29'h0500_0000    // 64-bit words
) (
    input  logic         clk, reset,

    input  logic         vram_req, vram_we, vram_line,
    input  logic         vram_vin,      // F9300000: vram_addr[18:2] is in the
                                        // video-in window, 1 KB to a row
    input  logic [19:2]  vram_addr,
    input  logic [3:0]   vram_be,
    input  logic [255:0] vram_wdata,
    output logic         vram_ack,
    output logic [255:0] vram_rdata,

    output logic         DDRAM_RD, DDRAM_WE,
    output logic [28:0]  DDRAM_ADDR,
    output logic [7:0]   DDRAM_BURSTCNT,
    output logic [63:0]  DDRAM_DIN,
    output logic [7:0]   DDRAM_BE,
    input  logic         DDRAM_BUSY,
    input  logic [63:0]  DDRAM_DOUT,
    input  logic         DDRAM_DOUT_READY,

    // the frame to fetch: f_* are steady from frame_start on
    input  logic         frame_start,   // one clock
    input  logic         line_done,     // one clock per line shown
    input  logic [3:0]   f_timing,
    input  logic [2:0]   f_depth,
    input  logic         f_blank, f_window, f_double, f_buffer,
    input  logic [15:0]  f_win_y, f_win_h, f_field_y,

    input  logic         clk_video,
    input  logic [9:0]   main_ra,
    output logic [63:0]  main_q,
    input  logic [8:0]   over_ra,
    output logic [63:0]  over_q,
    output logic [3:0]   over_ok,
    output logic [2:0]   lines_ready    // Gray
);
    // ------------------------------------------------------- shared signals
    logic        fill_req, fill_grant;  // the CPU's 64-byte read
    logic        scan_req, scan_grant;  // a piece of a line
    logic        fill_beat, scan_beat;
    logic [63:0] beat;

    // ================================================================ CPU
    typedef enum logic [2:0] {C_IDLE, C_ADDR, C_LOOK, C_WRITE, C_WLINE,
                              C_READ, C_DRAIN, C_FILL} cpu_t;
    cpu_t        state;
    logic        r_we, r_line, drop;
    logic [19:2] r_addr;
    logic [3:0]  r_be;
    logic [31:0] r_data;
    logic [1:0]  look;                  // the doubleword being looked up
    logic [2:0]  n;                     // beats dealt with
    logic        answered;

    // The video-in window shows its 640-byte rows 1 KB apart.
    wire [19:2] vin_addr = (r_addr[18] ? 18'h30000 : 18'h25e00) +
                           {3'd0, r_addr[17:10], 7'd0} +
                           {5'd0, r_addr[17:10], 5'd0} +
                           {10'd0, r_addr[9:2]};

    // The cache: one-way, 64 blocks of 64 bytes
    (* ramstyle = "M10K, no_rw_check" *) logic [7:0][7:0] cache [0:511];
    (* ramstyle = "M10K, no_rw_check" *) logic [8:0] tags [0:63];
    initial for (int i = 0; i < 64; i++) tags[i] = 9'd0;
    logic [63:0] cache_q, cw_data;
    logic [8:0]  tag_q, cw_addr;
    logic [7:0]  cw_be;
    logic        cw_en, tag_we;
    wire         hit = tag_q == {1'b1, r_addr[19:12]};
    always_ff @(posedge clk) begin
        cache_q <= cache[{r_addr[11:5], look}];
        // spelled out: Quartus 17.0 builds a loop here out of flip-flops
        if (cw_en) begin
            if (cw_be[0]) cache[cw_addr][0] <= cw_data[7:0];
            if (cw_be[1]) cache[cw_addr][1] <= cw_data[15:8];
            if (cw_be[2]) cache[cw_addr][2] <= cw_data[23:16];
            if (cw_be[3]) cache[cw_addr][3] <= cw_data[31:24];
            if (cw_be[4]) cache[cw_addr][4] <= cw_data[39:32];
            if (cw_be[5]) cache[cw_addr][5] <= cw_data[47:40];
            if (cw_be[6]) cache[cw_addr][6] <= cw_data[55:48];
            if (cw_be[7]) cache[cw_addr][7] <= cw_data[63:56];
        end
    end
    always_ff @(posedge clk) begin
        tag_q <= tags[r_addr[11:6]];
        if (tag_we) tags[r_addr[11:6]] <= {1'b1, r_addr[19:12]};
    end

    // Writes to one doubleword are gathered for a few clocks, then queued.
    logic        g_full;
    logic [16:0] g_addr;
    logic [7:0]  g_be;
    logic [63:0] g_data;
    logic [2:0]  g_age;
    logic        flush;

    // The queue: {first of a four-beat burst, address, enables, data}
    (* ramstyle = "M10K, no_rw_check" *) logic [89:0] queue [0:63];
    logic [89:0] f_in, f_out;
    logic        f_push, f_valid, f_pop, room;
    logic [6:0]  wptr, rptr;
    wire         f_read = wptr != rptr && (!f_valid || f_pop);
    always_ff @(posedge clk) begin
        if (f_push) queue[wptr[5:0]] <= f_in;
        if (f_read) f_out <= queue[rptr[5:0]];
    end
    wire [6:0] queued = wptr - rptr;
    logic      busy;
    initial begin
        wptr    = 7'd0;
        rptr    = 7'd0;
        f_valid = 1'b0;
        f_push  = 1'b0;
        g_full  = 1'b0;
        cw_en   = 1'b0;
        tag_we  = 1'b0;
        room    = 1'b0;
        busy    = 1'b1;
    end
    always_ff @(posedge clk) begin
        if (f_push) wptr <= wptr + 1'b1;
        if (f_read) rptr <= rptr + 1'b1;
        if (f_read)     f_valid <= 1'b1;
        else if (f_pop) f_valid <= 1'b0;
        room <= queued < 7'd48;
        busy <= g_full || f_push || wptr != rptr || f_valid || DDRAM_WE;
    end

    wire [63:0] r_data64 = {2{r_data}};
    wire [7:0]  r_be64   = r_addr[2] ? {r_be, 4'd0} : {4'd0, r_be};
    logic [63:0] line_beat;
    always_comb case (n[1:0])
        2'd0: line_beat = {vram_wdata[223:192], vram_wdata[255:224]};
        2'd1: line_beat = {vram_wdata[159:128], vram_wdata[191:160]};
        2'd2: line_beat = {vram_wdata[95:64],   vram_wdata[127:96]};
        2'd3: line_beat = {vram_wdata[31:0],    vram_wdata[63:32]};
    endcase

    wire g_push_age   = g_full && (g_age == 3'd7 || flush) && room;
    wire g_push_line  = state == C_LOOK && r_we && r_line && room && g_full;
    wire g_same       = g_full && g_addr == r_addr[19:3];
    wire g_push_other = state == C_WRITE && g_full && !g_same;

    always_ff @(posedge clk) begin
        f_push <= 1'b0;
        cw_en  <= 1'b0;
        tag_we <= 1'b0;
        if (g_age != 3'd7) g_age <= g_age + 1'b1;

        if (state == C_WRITE) begin
            // A gathered word that has to go makes way in this clock.
            if (g_same) begin
                g_be <= g_be | r_be64;
                for (int i = 0; i < 8; i++)
                    if (r_be64[i]) g_data[8*i +: 8] <= r_data64[8*i +: 8];
            end else begin
                g_addr <= r_addr[19:3];
                g_be   <= r_be64;
                g_data <= r_data64;
            end
            g_full  <= 1'b1;
            g_age   <= 3'd0;
            cw_en   <= hit;
            cw_addr <= r_addr[11:3];
            cw_be   <= r_be64;
            cw_data <= r_data64;
        end else if (g_push_age || g_push_line) g_full <= 1'b0;

        if (state == C_WLINE) begin
            f_push  <= 1'b1;
            f_in    <= {n[1:0] == 2'd0, r_addr[19:5], n[1:0], 8'hff, line_beat};
            cw_en   <= hit;
            cw_addr <= {r_addr[11:5], n[1:0]};
            cw_be   <= 8'hff;
            cw_data <= line_beat;
        end else if (g_push_other || g_push_line ||
                     (g_push_age && state != C_WRITE)) begin
            f_push <= 1'b1;
            f_in   <= {1'b0, g_addr, g_be, g_data};
        end

        if (state == C_FILL && fill_beat) begin
            cw_en   <= 1'b1;
            cw_addr <= {r_addr[11:6], n};
            cw_be   <= 8'hff;
            cw_data <= beat;
            tag_we  <= n == 3'd7;
        end
    end

    // One access at a time. A longword read shifts in too: its place is the
    // bottom of the register either way.
    function automatic logic [255:0] take(input logic [255:0] old,
                                          input logic [63:0] q,
                                          input logic whole, input logic half);
        if (whole) take = {old[191:0], q[31:0], q[63:32]};
        else       take = {old[255:32], half ? q[63:32] : q[31:0]};
    endfunction

    initial begin
        state    = C_IDLE;
        vram_ack = 1'b0;
        drop     = 1'b0;
        flush    = 1'b0;
        fill_req = 1'b0;
    end
    always_ff @(posedge clk) begin
        vram_ack <= 1'b0;
        if (fill_grant) fill_req <= 1'b0;
        case (state)
            C_IDLE: begin
                r_we     <= vram_we;
                r_line   <= vram_line;
                r_addr   <= vram_addr;
                r_be     <= vram_be;
                r_data   <= vram_wdata[31:0];
                look     <= vram_line ? 2'd0 : vram_addr[4:3];
                n        <= 3'd0;
                answered <= 1'b0;
                drop     <= 1'b0;
                if (vram_req && !vram_ack) state <= vram_vin ? C_ADDR : C_LOOK;
            end
            C_ADDR: begin
                r_addr <= vin_addr;
                state  <= C_LOOK;
            end
            // The cache and its tags are read in this clock.
            C_LOOK: begin
                look <= look + 1'b1;
                if (!r_we) state <= C_READ;
                else if (room) begin
                    state    <= r_line ? C_WLINE : C_WRITE;
                    vram_ack <= !r_line && !drop;
                end
            end
            C_WRITE: state <= C_IDLE;
            C_WLINE: begin
                n <= n + 1'b1;
                if (n[1:0] == 2'd3) begin
                    vram_ack <= !drop;
                    state    <= C_IDLE;
                end
            end
            C_READ: begin
                look <= look + 1'b1;
                n    <= n + 1'b1;
                vram_rdata <= take(vram_rdata, cache_q, r_line, r_addr[2]);
                if (!hit) begin
                    n     <= 3'd0;
                    flush <= 1'b1;
                    state <= C_DRAIN;
                end else if (!r_line || n[1:0] == 2'd3) begin
                    vram_ack <= !drop;
                    state    <= C_IDLE;
                end
            end
            C_DRAIN: if (!busy) begin
                flush    <= 1'b0;
                fill_req <= 1'b1;
                state    <= C_FILL;
            end
            C_FILL: if (fill_beat) begin
                n <= n + 1'b1;
                if (r_line ? n[2] == r_addr[5] : n == r_addr[5:3])
                    vram_rdata <= take(vram_rdata, beat, r_line, r_addr[2]);
                if (n == (r_line ? {r_addr[5], 2'd3} : r_addr[5:3]))
                    vram_ack <= !drop && !answered;
                if (n == 3'd7) state <= C_IDLE;
            end
        endcase
        if (reset) begin                // finish, but say nothing
            drop     <= 1'b1;
            vram_ack <= 1'b0;
            if (state == C_IDLE) state <= C_IDLE;
        end
    end

    // ========================================================= line fetch
    // Lines go into the stores up to four ahead of the beam, in bursts of at
    // most 16. In 8 bits a pixel a line the video window touches is followed
    // by its 640 bytes of video.
    localparam int WINDOW_WORDS = 80;
    typedef enum logic [2:0] {S_IDLE, S_START, S_LINE, S_WINDOW, S_SEND} scan_t;
    scan_t       scan;
    logic        frame_pending;
    logic [9:0]  line, last_line;
    logic [3:0]  ahead;                 // lines begun and not yet shown
    logic [2:0]  done_count, ready_count;
    logic [16:0] row, stride, at, video_row;
    logic [7:0]  words, index;
    logic        in_window, second, sending_video;
    logic [15:0] rows_left;
    logic [7:0]  video_line;
    logic [2:0]  scan_flight;           // bursts asked for and not yet in

    // the burst on offer
    logic [16:0] s_addr;
    logic [4:0]  s_len;
    logic [9:0]  s_dst;
    logic        s_video, s_last;

    logic [3:0]  unit;                  // doublewords a line at 1 bit a pixel
    logic [7:0]  line_words;
    always_ff @(posedge clk) begin
        case (f_timing)
            4'd2:             {unit, last_line} <= {4'd8,  10'd383};
            4'd9:             {unit, last_line} <= {4'd13, 10'd623};
            4'd12, 4'd13:     {unit, last_line} <= {4'd13, 10'd599};
            default:          {unit, last_line} <= {4'd10, 10'd479};
        endcase
        line_words <= {4'd0, unit} << f_depth;
        stride     <= {9'd0, line_words};
        lines_ready <= ready_count ^ {1'b0, ready_count[2:1]};
    end

    initial begin
        scan          = S_IDLE;
        frame_pending = 1'b0;
        scan_req      = 1'b0;
        ahead         = 4'd0;
        done_count    = 3'd0;
        ready_count   = 3'd0;
        over_ok       = 4'd0;
    end
    logic line_begun, line_landed;
    always_ff @(posedge clk) begin
        if (frame_start) frame_pending <= 1'b1;
        if (scan_grant)  scan_req <= 1'b0;
        line_begun <= 1'b0;
        if (line_done)   done_count  <= done_count + 1'b1;
        if (line_landed) ready_count <= ready_count + 1'b1;
        ahead <= ahead + {3'd0, line_begun} - {3'd0, line_done && ahead != 0};

        case (scan)
            S_IDLE: if (frame_pending) scan <= S_START;
            // What was asked for the frame before lands first.
            S_START: if (scan_flight == 0 && !scan_req) begin
                frame_pending <= frame_start;
                done_count    <= 3'd0;
                ready_count   <= 3'd0;
                ahead         <= 4'd0;
                line          <= 10'd0;
                row           <= 17'h00200;     // 1000 bytes in
                in_window     <= 1'b0;
                scan          <= f_blank ? S_IDLE : S_LINE;
            end
            S_LINE: if (frame_pending) scan <= S_START;
            else if (!line_begun && ahead < 4'd4) begin
                line_begun <= 1'b1;
                scan       <= S_WINDOW;
                // the video row of this line
                if (!in_window) begin
                    video_line <= f_field_y[7:0];
                    video_row  <= (f_buffer ? 17'h18000 : 17'h12f00) +
                                  {3'd0, f_field_y[7:0], 6'd0} +
                                  {5'd0, f_field_y[7:0], 4'd0};
                    rows_left  <= f_win_h;
                    second     <= 1'b0;
                    in_window  <= f_window && {6'd0, line} == f_win_y &&
                                  f_win_h != 0 && f_field_y < 16'd240;
                end else begin
                    rows_left <= rows_left - 1'b1;
                    second    <= !second;
                    if (!f_double || second) begin
                        video_line <= video_line + 1'b1;
                        video_row  <= video_row + 17'(WINDOW_WORDS);
                        if (video_line == 8'd239) in_window <= 1'b0;
                    end
                    if (rows_left == 16'd1) in_window <= 1'b0;
                end
            end
            S_WINDOW: begin
                over_ok[line[1:0]] <= in_window;
                sending_video      <= 1'b0;
                at                 <= row;
                index              <= 8'd0;
                words              <= line_words;
                row                <= row + stride;
                scan               <= S_SEND;
            end
            S_SEND: if (!scan_req && !scan_grant) begin
                if (words != 0) begin
                    scan_req <= 1'b1;
                    s_addr   <= at;
                    s_len    <= (words > 8'd16) ? 5'd16 : words[4:0];
                    s_dst    <= {line[1:0], index};
                    s_video  <= sending_video;
                    s_last   <= words <= 8'd16 && (sending_video || !in_window);
                    at       <= at + 17'd16;
                    index    <= index + 8'd16;
                    words    <= (words > 8'd16) ? words - 8'd16 : 8'd0;
                end else if (in_window && !sending_video) begin
                    sending_video <= 1'b1;
                    at            <= video_row;
                    index         <= 8'd0;
                    words         <= 8'(WINDOW_WORDS);
                end else begin
                    line <= line + 1'b1;
                    scan <= (line == last_line) ? S_IDLE : S_LINE;
                end
            end
            default: scan <= S_IDLE;
        endcase
    end

    // =============================================================== DDR3
    // Reads come back in the order they went out; this remembers whose they
    // are. An entry: {CPU's, video, last of its line, first place, beats - 1}
    (* ramstyle = "logic" *) logic [16:0] flight [0:3];
    logic [16:0] f_new;
    logic [1:0]  fl_w, fl_r;
    logic [2:0]  fl_count;
    logic [3:0]  beats_in;
    logic        dv;
    logic [63:0] dq;
    wire [16:0]  head      = flight[fl_r];
    wire         head_done = dv && beats_in == head[3:0];
    wire         line_store_done = head_done && !head[16];
    logic        issue;
    logic [2:0]  write_left;
    logic        writing;
    logic        scan_soon;             // the beam is about to catch up

    // Not on the clock a request is still being accepted
    wire can_issue = !DDRAM_RD && !writing && !fl_count[2];
    assign scan_grant = can_issue && scan_req && scan_flight < 3'd2 &&
                        (scan_soon || (!fill_req && !f_valid));
    assign fill_grant = can_issue && fill_req && !scan_grant;
    wire   start_write = !DDRAM_RD && !writing && f_valid && !scan_grant && !fill_grant;
    // the next beat of a burst is loaded as the last is accepted
    wire   next_write  = writing && write_left != 0 && f_valid &&
                         (!DDRAM_WE || !DDRAM_BUSY);
    assign f_pop = start_write || next_write;
    assign issue = scan_grant || fill_grant;
    assign f_new = fill_grant ? {13'h1000, 4'd7}
                              : {1'b0, s_video, s_last, s_dst, s_len[3:0] - 4'd1};

    initial begin
        DDRAM_RD    = 1'b0;
        DDRAM_WE    = 1'b0;
        writing     = 1'b0;
        write_left  = 3'd0;
        fl_w        = 2'd0;
        fl_r        = 2'd0;
        fl_count    = 3'd0;
        scan_flight = 3'd0;
        beats_in    = 4'd0;
        dv          = 1'b0;
        scan_soon   = 1'b0;
        fill_beat   = 1'b0;
        scan_beat   = 1'b0;
        line_landed = 1'b0;
    end
    wire [2:0] lead = ready_count - done_count;
    always_ff @(posedge clk) begin
        scan_soon <= lead < 3'd2;

        if (DDRAM_RD && !DDRAM_BUSY) DDRAM_RD <= 1'b0;
        if (issue) begin
            DDRAM_RD       <= 1'b1;
            DDRAM_ADDR     <= DDR_BASE + {12'd0, fill_grant ? {r_addr[19:6], 3'd0} : s_addr};
            DDRAM_BURSTCNT <= fill_grant ? 8'd8 : {3'd0, s_len};
        end

        if (DDRAM_WE && !DDRAM_BUSY) DDRAM_WE <= 1'b0;
        if (f_pop) begin
            DDRAM_WE  <= 1'b1;
            DDRAM_DIN <= f_out[63:0];
            DDRAM_BE  <= f_out[71:64];
        end
        if (start_write) begin
            DDRAM_ADDR     <= DDR_BASE + {12'd0, f_out[88:72]};
            DDRAM_BURSTCNT <= f_out[89] ? 8'd4 : 8'd1;
            write_left     <= f_out[89] ? 3'd3 : 3'd0;
            writing        <= 1'b1;
        end
        if (next_write) write_left <= write_left - 1'b1;
        if (writing && write_left == 0 && DDRAM_WE && !DDRAM_BUSY) writing <= 1'b0;

        if (issue) begin
            flight[fl_w] <= f_new;
            fl_w         <= fl_w + 1'b1;
        end
        dv <= DDRAM_DOUT_READY && fl_count != 0;
        dq <= DDRAM_DOUT;
        if (dv) beats_in <= head_done ? 4'd0 : beats_in + 1'b1;
        if (head_done) fl_r <= fl_r + 1'b1;
        fl_count    <= fl_count + {2'd0, issue} - {2'd0, head_done};
        scan_flight <= scan_flight + {2'd0, scan_grant} - {2'd0, line_store_done};
        line_landed <= head_done && !head[16] && head[14];
    end

    // One more register: the CPU's beats, and the way into the line stores
    logic        lb_video;
    logic [9:0]  lb_addr;
    always_ff @(posedge clk) begin
        fill_beat <= dv && head[16];
        scan_beat <= dv && !head[16];
        beat      <= dq;
        lb_video  <= head[15];
        lb_addr   <= head[13:4] + {6'd0, beats_in};
    end

    // ======================================================== line stores
    // Four lines of 256 doublewords of picture, in two halves for the shape
    // of the memory blocks, and four of 128 of video
    (* ramstyle = "M10K, no_rw_check" *) logic [63:0] main_even [0:511];
    (* ramstyle = "M10K, no_rw_check" *) logic [63:0] main_odd  [0:511];
    (* ramstyle = "M10K, no_rw_check" *) logic [63:0] over      [0:511];
    logic [63:0] even_q, odd_q;
    logic        half_q;
    always_ff @(posedge clk) begin
        if (scan_beat && !lb_video && !lb_addr[0]) main_even[lb_addr[9:1]] <= beat;
        if (scan_beat && !lb_video &&  lb_addr[0]) main_odd [lb_addr[9:1]] <= beat;
        if (scan_beat &&  lb_video) over[{lb_addr[9:8], lb_addr[6:0]}] <= beat;
    end
    always_ff @(posedge clk_video) begin
        even_q <= main_even[main_ra[9:1]];
        odd_q  <= main_odd[main_ra[9:1]];
        half_q <= main_ra[0];
        over_q <= over[over_ra];
    end
    assign main_q = half_q ? odd_q : even_q;
endmodule
