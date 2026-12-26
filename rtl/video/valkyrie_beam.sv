// The beam: sync, blanking and pixels, one dot per clk_video.
//
// Lines come from the two line stores in valkyrie_vram.sv, four lines deep,
// eight bytes a word. A new frame's settings are asked for ten lines before
// the frame starts and taken up eight lines before, so all of a frame is
// drawn from one set of registers and a new screen size starts cleanly.
//
// Timings are from the LC 630 developer note, tables 3-13 and 3-14; the
// 16-inch one, which Apple left out there, is the LC III core's.
module valkyrie_beam (
    input  logic        clk_video,
    input  logic        hold,           // any clock: the dot clock is moving

    // settings, steady from shortly after frame_ask until the next one
    output logic        frame_ask,      // toggles
    input  logic [3:0]  f_timing,
    input  logic [2:0]  f_depth,
    input  logic        f_blank, f_double,
    input  logic [7:0]  f_key,
    input  logic [15:0] f_win_x, f_win_w, f_field_x,

    // line stores: registered read, one clock
    output logic [9:0]  main_ra,        // {line, word}
    input  logic [63:0] main_q,
    output logic [8:0]  over_ra,
    input  logic [63:0] over_q,
    input  logic [3:0]  over_ok,        // the line has a piece of the window
    input  logic [2:0]  lines_ready,    // Gray: lines fetched this frame
    output logic        line_done,      // toggles after each line shown
    output logic        late_line,      // toggles when a line was not ready
    output logic        vblank_tog,     // toggles as the picture ends
    output logic        blank_level,

    // colour tables, written from the register side
    input  logic        clk,
    input  logic [2:0]  clut_we,
    input  logic [8:0]  clut_wa,
    input  logic [23:0] clut_wd,

    output logic [7:0]  r, g, b,
    output logic        hs, vs,         // active high
    output logic        hblank, vblank, de
);
    logic [1:0] hold_s;
    initial hold_s = 2'b11;
    always_ff @(posedge clk_video) hold_s <= {hold_s[0], hold};
    wire stop = hold_s[1];

    // -------------------------------------------------------------- timings
    logic [3:0]  timing;
    logic [2:0]  depth;
    logic        dark;
    logic [10:0] h_act, h_sync_on, h_sync_off, h_last;
    logic [9:0]  v_act, v_sync_on, v_sync_off, v_last, v_ask, v_take;
    always_ff @(posedge clk_video) begin
        case (timing)
            4'd2: begin
                h_act      <= 11'd512;
                h_sync_on  <= 11'd528;
                h_sync_off <= 11'd560;
                h_last     <= 11'd639;
                v_act      <= 10'd384;
                v_sync_on  <= 10'd385;
                v_sync_off <= 10'd388;
                v_last     <= 10'd406;
            end
            4'd9: begin
                h_act      <= 11'd832;
                h_sync_on  <= 11'd864;
                h_sync_off <= 11'd928;
                h_last     <= 11'd1151;
                v_act      <= 10'd624;
                v_sync_on  <= 10'd625;
                v_sync_off <= 10'd628;
                v_last     <= 10'd666;
            end
            4'd11: begin
                h_act      <= 11'd640;
                h_sync_on  <= 11'd656;
                h_sync_off <= 11'd752;
                h_last     <= 11'd799;
                v_act      <= 10'd480;
                v_sync_on  <= 10'd490;
                v_sync_off <= 10'd492;
                v_last     <= 10'd524;
            end
            4'd12: begin
                h_act      <= 11'd800;
                h_sync_on  <= 11'd840;
                h_sync_off <= 11'd968;
                h_last     <= 11'd1055;
                v_act      <= 10'd600;
                v_sync_on  <= 10'd601;
                v_sync_off <= 10'd605;
                v_last     <= 10'd627;
            end
            4'd13: begin
                h_act      <= 11'd800;
                h_sync_on  <= 11'd856;
                h_sync_off <= 11'd976;
                h_last     <= 11'd1039;
                v_act      <= 10'd600;
                v_sync_on  <= 10'd637;
                v_sync_off <= 10'd643;
                v_last     <= 10'd665;
            end
            default: begin              // 6: the 13-inch monitor
                h_act      <= 11'd640;
                h_sync_on  <= 11'd704;
                h_sync_off <= 11'd768;
                h_last     <= 11'd863;
                v_act      <= 10'd480;
                v_sync_on  <= 10'd483;
                v_sync_off <= 10'd486;
                v_last     <= 10'd524;
            end
        endcase
        v_ask  <= v_last - 10'd10;
        v_take <= v_last - 10'd8;
    end

    // -------------------------------------------------------------- counters
    logic [10:0] h;
    logic [9:0]  v;
    logic        h_end, taking;
    logic [2:0]  ready_1, ready_2;
    wire  [2:0]  ready = {ready_2[2], ^ready_2[2:1], ^ready_2};
    wire         h_vis = h < h_act;
    wire         v_vis = v < v_act;
    initial begin
        timing     = 4'd6;
        depth      = 3'd0;
        dark       = 1'b1;
        frame_ask  = 1'b0;
        line_done  = 1'b0;
        late_line  = 1'b0;
        vblank_tog = 1'b0;
        h          = 11'd0;
        v          = 10'd640;
        h_end      = 1'b0;
        taking     = 1'b0;
    end

    always_ff @(posedge clk_video) begin
        ready_1 <= lines_ready;
        ready_2 <= ready_1;
        h_end   <= h == h_last - 11'd1;
        h       <= h_end ? 11'd0 : h + 1'b1;
        if (h_end) v <= (v == v_last) ? 10'd0 : v + 1'b1;

        if (h == 11'd8 && v == v_ask) frame_ask <= ~frame_ask;
        // A new timing changes the line count under the beam, so the beam is
        // put on the same line of the new frame, as the row ends.
        if (h == 11'd8 && v == v_take) begin
            timing <= f_timing;
            depth  <= f_depth;
            dark   <= f_blank;
            taking <= 1'b1;
        end
        if (taking && h == 11'd16) begin
            taking <= 1'b0;
            v      <= v_take;
        end

        if (h == 11'd0 && v == v_act) vblank_tog <= ~vblank_tog;
        if (h == h_sync_on && v_vis && !dark) line_done <= ~line_done;
        if (h == 11'd0 && v_vis && !dark && ready == v[2:0])
            late_line <= ~late_line;
        blank_level <= !h_vis || !v_vis || stop;

        if (stop) begin                 // restart in the vertical blank
            h      <= 11'd0;
            h_end  <= 1'b0;
            v      <= v_sync_off;
            taking <= 1'b0;
        end
    end

    // ------------------------------------------------------- the pixel pipe
    // 1: word addresses  2: words  3: 16 bits of each  4: pixels
    // 5: table addresses  6: colours  7: out
    localparam int LAST = 6;
    logic [LAST:1] p_hs, p_vs, p_hb, p_vb, p_de;
    always_ff @(posedge clk_video) begin
        p_hs <= {p_hs[LAST-1:1], h >= h_sync_on && h < h_sync_off && !stop};
        p_vs <= {p_vs[LAST-1:1], v >= v_sync_on && v < v_sync_off && !stop};
        p_hb <= {p_hb[LAST-1:1], !h_vis || stop};
        p_vb <= {p_vb[LAST-1:1], !v_vis || stop};
        p_de <= {p_de[LAST-1:1], h_vis && v_vis && !stop};
        hs     <= p_hs[LAST];
        vs     <= p_vs[LAST];
        hblank <= p_hb[LAST];
        vblank <= p_vb[LAST];
        de     <= p_de[LAST];
    end

    logic [5:0] sub_1, sub_2;
    logic [3:0] sub_3;
    always_ff @(posedge clk_video) begin
        case (depth)
            3'd0:    main_ra <= {v[1:0], 3'd0, h[10:6]};
            3'd1:    main_ra <= {v[1:0], 2'd0, h[10:5]};
            3'd2:    main_ra <= {v[1:0], 1'd0, h[10:4]};
            3'd3:    main_ra <= {v[1:0], h[10:3]};
            default: main_ra <= {v[1:0], h[9:2]};
        endcase
        sub_1 <= h[5:0];
        sub_2 <= sub_1;
        sub_3 <= sub_2[3:0];
    end

    // The video window: its column in the picture, or none
    logic        in_window, repeat_col;
    logic        in_2, in_3, in_4;
    logic [8:0]  col;
    logic [15:0] cols_left;
    logic [1:0]  col_2;
    logic [3:0]  over_ok_1, over_ok_2;
    wire         line_has_window = over_ok_2[v[1:0]] && v_vis && !dark;
    always_ff @(posedge clk_video) begin
        over_ok_1 <= over_ok;
        over_ok_2 <= over_ok_1;
        if (h == f_win_x[10:0] && f_win_x[15:11] == 0 && f_win_w != 0 &&
            f_field_x < 16'd320 && line_has_window) begin
            in_window  <= 1'b1;
            repeat_col <= 1'b0;
            col        <= f_field_x[8:0];
            cols_left  <= f_win_w - 1'b1;
        end else if (in_window) begin
            cols_left <= cols_left - 1'b1;
            if (f_double) repeat_col <= ~repeat_col;
            if (!f_double || repeat_col) begin
                col <= col + 1'b1;
                if (col == 9'd319) in_window <= 1'b0;
            end
            if (cols_left == 0) in_window <= 1'b0;
        end
        if (!h_vis || stop) in_window <= 1'b0;
        in_2  <= in_window;
        in_3  <= in_2;
        in_4  <= in_3;
        col_2 <= col[1:0];
    end
    logic [1:0] line_1;
    assign over_ra = {line_1, col[8:2]};
    always_ff @(posedge clk_video) line_1 <= v[1:0];

    // Lane 0 of a word holds the lowest address: bits 31:16, 15:0, 63:48,
    // then 47:32.
    function automatic logic [15:0] lane(input logic [63:0] q, input logic [1:0] n);
        case (n)
            2'd0: lane = q[31:16];
            2'd1: lane = q[15:0];
            2'd2: lane = q[63:48];
            2'd3: lane = q[47:32];
        endcase
    endfunction

    logic [15:0] main_3;
    logic [14:0] over_3;
    logic [7:0]  index_4;
    logic [14:0] direct_4, over_4;      // x555: the top bit means nothing
    logic [8:0]  ra_r, ra_g, ra_b;
    always_ff @(posedge clk_video) begin
        case (depth)
            3'd0:    main_3 <= lane(main_q, sub_2[5:4]);
            3'd1:    main_3 <= lane(main_q, sub_2[4:3]);
            3'd2:    main_3 <= lane(main_q, sub_2[3:2]);
            3'd3:    main_3 <= lane(main_q, sub_2[2:1]);
            default: main_3 <= lane(main_q, sub_2[1:0]);
        endcase
        over_3 <= 15'(lane(over_q, col_2));

        case (depth)
            3'd0:    index_4 <= {7'd0, main_3[~sub_3]};
            3'd1:    index_4 <= {6'd0, main_3[{~sub_3[2:0], 1'b0} +: 2]};
            3'd2:    index_4 <= {4'd0, main_3[{~sub_3[1:0], 2'b00} +: 4]};
            default: index_4 <= sub_3[0] ? main_3[7:0] : main_3[15:8];
        endcase
        direct_4 <= main_3[14:0];
        over_4   <= over_3;

        if (in_4 && index_4 == f_key) begin
            ra_r <= {4'b1000, over_4[14:10]};
            ra_g <= {4'b1000, over_4[9:5]};
            ra_b <= {4'b1000, over_4[4:0]};
        end else if (depth == 3'd4) begin
            ra_r <= {4'b0000, direct_4[14:10]};
            ra_g <= {4'b0000, direct_4[9:5]};
            ra_b <= {4'b0000, direct_4[4:0]};
        end else begin
            ra_r <= {1'b0, index_4};
            ra_g <= {1'b0, index_4};
            ra_b <= {1'b0, index_4};
        end
    end

    (* ramstyle = "M10K, no_rw_check" *) logic [7:0] table_r [0:511];
    (* ramstyle = "M10K, no_rw_check" *) logic [7:0] table_g [0:511];
    (* ramstyle = "M10K, no_rw_check" *) logic [7:0] table_b [0:511];
    always_ff @(posedge clk) begin
        if (clut_we[2]) table_r[clut_wa] <= clut_wd[23:16];
        if (clut_we[1]) table_g[clut_wa] <= clut_wd[15:8];
        if (clut_we[0]) table_b[clut_wa] <= clut_wd[7:0];
    end
    logic [7:0] q_r, q_g, q_b;
    always_ff @(posedge clk_video) begin
        q_r <= table_r[ra_r];
        q_g <= table_g[ra_g];
        q_b <= table_b[ra_b];
        r   <= (p_de[LAST] && !dark) ? q_r : 8'd0;
        g   <= (p_de[LAST] && !dark) ? q_g : 8'd0;
        b   <= (p_de[LAST] && !dark) ? q_b : 8'd0;
    end
endmodule
