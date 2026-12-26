// Main memory on the MiSTer SDRAM module, one 32-byte line or one word per
// request, on the machine's own 75 MHz clock.
//
// The part runs with CAS latency 2 on an inverted clock, and read data is
// taken three edges after the READ command, as MacLC475_MiSTer does at the
// same clock on hardware. Every access opens its row and closes it again.
// A write is acknowledged as soon as it is latched. From the request a line
// read takes 23 clocks and a word read 9.
//
// Modules of 32, 64 and 128 MB work without configuration for addresses they
// have: column bit 9 and the second chip are the two highest address bits.
module sdram #(
    parameter integer CLK_HZ = 75_000_000
) (
    input  logic         clk, init,     // init: the PLL is not locked
    output logic         ready,         // initialized

    // a request is held until its acknowledge, one clock long
    input  logic         req, we, line,
    input  logic [26:2]  addr,
    input  logic [3:0]   be,
    input  logic [255:0] wdata,         // line: first word on top; word: low
    output logic         ack,
    output logic [255:0] rdata,

    inout  wire  [15:0]  SDRAM_DQ,
    output logic [12:0]  SDRAM_A,
    output logic         SDRAM_DQML, SDRAM_DQMH,
    output logic [1:0]   SDRAM_BA,
    output logic         SDRAM_nCS, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS,
    output logic         SDRAM_CKE, SDRAM_CLK
);
    // {nRAS, nCAS, nWE}
    localparam logic [2:0] NOP = 3'b111, ACTIVE = 3'b011, READ = 3'b101, WRITE = 3'b100,
                           PRECHARGE = 3'b010, REFRESH = 3'b001, MODE = 3'b000;
    // burst of 8, sequential, CAS latency 2, single writes
    localparam logic [12:0] MODE_WORD = 13'b000_1_00_010_0_011;
    localparam integer REFRESH_CLOCKS = CLK_HZ / 1_000_000 * 7;     // 7 us
    localparam integer START_CLOCKS = CLK_HZ / 8000;                // 125 us

    logic [2:0]  command;
    logic [15:0] dq_out, dq_in;
    logic        dq_oe;
    assign {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} = command;
    assign SDRAM_CKE = 1'b1;
    // The module takes its byte masks from the top address lines.
    assign {SDRAM_DQMH, SDRAM_DQML} = SDRAM_A[12:11];
    assign SDRAM_DQ = dq_oe ? dq_out : 16'hzzzz;

    typedef enum logic [2:0] { START, IDLE, RUN, REST } state_t;
    state_t       state;
    logic [13:0]  start;
    logic [9:0]   refresh_timer;
    logic         refresh_due, refreshing;
    logic [4:0]   step;                 // clocks since ACTIVE
    logic         do_we, do_line;
    logic [9:0]   column;
    logic [3:0]   mask;
    logic [255:0] data;
    logic [3:0]   capture;              // READs' halfwords on their way
    logic [3:0]   rest;

    wire accept = state == IDLE && !refresh_due && req && !ack;
    wire [3:0] beat = step[3:0] - 4'd2; // halfword of the write under way

    always_ff @(posedge clk) dq_in <= SDRAM_DQ;

    always_ff @(posedge clk) begin
        command <= NOP;
        dq_oe <= 1'b0;
        ack <= 1'b0;
        // A halfword is in dq_in three clocks after its command, and in
        // rdata a clock later. The last one acknowledges.
        capture <= {capture[2:0], state == RUN && !do_we && step >= 5'd2 &&
                                  step <= (do_line ? 5'd17 : 5'd3)};
        if (capture[3]) begin
            rdata <= {rdata[239:0], dq_in};
            ack <= !capture[2];
        end
        refresh_timer <= refresh_timer == 0 ? 10'(REFRESH_CLOCKS - 1) : refresh_timer - 10'd1;
        if (refresh_timer == 0) refresh_due <= 1'b1;

        case (state)
            START: begin
                // Both chips in turn: precharge, eight refreshes, mode.
                start <= start + 14'd1;
                SDRAM_nCS <= start[8];
                SDRAM_A <= MODE_WORD;
                SDRAM_BA <= 2'b00;
                if (start >= 14'(START_CLOCKS)) begin
                    if (start[7:0] == 8'd8) begin
                        command <= PRECHARGE;
                        SDRAM_A <= 13'h0400;
                    end
                    if (start[7:0] >= 8'd32 && start[7:0] < 8'd160 && start[3:0] == 4'd0)
                        command <= REFRESH;
                    if (start[7:0] == 8'd200) command <= MODE;
                end
                if (&start) begin
                    state <= IDLE;
                    ready <= 1'b1;
                end
            end
            IDLE: begin
                if (refresh_due) begin
                    refresh_due <= 1'b0;
                    refreshing <= 1'b1;
                    command <= REFRESH;
                    SDRAM_nCS <= 1'b0;
                    rest <= 4'd7;
                    state <= REST;
                end else if (accept) begin
                    command <= ACTIVE;
                    SDRAM_nCS <= addr[26];
                    SDRAM_BA <= addr[11:10];
                    SDRAM_A <= addr[24:12];
                    column <= {addr[25], line ? {addr[9:5], 4'd0} : {addr[9:2], 1'b0}};
                    do_we <= we;
                    do_line <= line;
                    mask <= line ? 4'h0 : ~be;
                    data <= line ? wdata : {wdata[31:0], 224'd0};
                    ack <= we;
                    step <= 5'd1;
                    state <= RUN;
                end
            end
            RUN: begin
                step <= step + 5'd1;
                if (do_we && step >= 5'd2) begin
                    command <= WRITE;
                    dq_oe <= 1'b1;
                    dq_out <= data[255:240];
                    data <= {data[239:0], 16'd0};
                    // The last one closes the row by itself (A10).
                    SDRAM_A <= {beat[0] ? mask[1:0] : mask[3:2],
                                beat == (do_line ? 4'd15 : 4'd1), column | {6'd0, beat}};
                    if (beat == (do_line ? 4'd15 : 4'd1)) begin
                        rest <= 4'd4;
                        state <= REST;
                    end
                end
                if (!do_we) begin
                    if (step == 5'd2 || (do_line && step == 5'd10)) begin
                        command <= READ;
                        SDRAM_A <= {2'b00, step[3], column | {6'd0, step[3], 3'd0}};
                    end
                    // A single word cuts its burst short.
                    if (!do_line && step == 5'd4) begin
                        command <= PRECHARGE;
                        SDRAM_A[10] <= 1'b1;
                    end
                    if (step == (do_line ? 5'd20 : 5'd6)) begin
                        rest <= 4'd1;
                        state <= REST;
                    end
                end
            end
            REST: begin
                rest <= rest - 4'd1;
                if (rest == 4'd1) begin
                    // the second chip's refresh follows the first one's
                    refreshing <= 1'b0;
                    state <= IDLE;
                    if (refreshing) begin
                        command <= REFRESH;
                        SDRAM_nCS <= 1'b1;
                        rest <= 4'd7;
                        state <= REST;
                    end
                end
            end
            default: state <= START;
        endcase
        if (init) begin
            state <= START;
            start <= '0;
            ready <= 1'b0;
            refresh_due <= 1'b0;
            refreshing <= 1'b0;
            capture <= '0;
            ack <= 1'b0;
        end
    end

`ifdef VERILATOR
    assign SDRAM_CLK = !clk;
`else
    altddio_out #(
        .extend_oe_disable("OFF"), .intended_device_family("Cyclone V"),
        .invert_output("OFF"), .lpm_hint("UNUSED"), .lpm_type("altddio_out"),
        .oe_reg("UNREGISTERED"), .power_up_high("OFF"), .width(1)
    ) sdram_clock (
        .datain_h(1'b0), .datain_l(1'b1), .outclock(clk), .dataout(SDRAM_CLK),
        .aclr(1'b0), .aset(1'b0), .oe(1'b1), .outclocken(1'b1), .sclr(1'b0), .sset(1'b0));
`endif
endmodule
