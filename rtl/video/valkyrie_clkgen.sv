// Valkyrie's dot clock generator, a write-only I2C target at address 28:
// registers 1, 2 and 3 are M, N and P, and writing P sets
//     dot clock = 31.3344 MHz / 8 * 2^P * N / M,
// or half the crystal if M or N is zero (the 12-inch monitor). The register
// address counts up through a transfer. The bus engine follows
// rtl/machine/dfac2_i2c.sv, the arithmetic MAME's valkyrie.cpp.
//
// The answer here is a divider of a 1209.6 MHz VCO, for the reconfigurable
// PLL the LC III and LC 475 cores use: 40 is 30.24 MHz, 21 is 57.6 MHz.
module valkyrie_clkgen (
    input  logic       clk, reset,
    input  logic       scl, sda,
    output logic       sda_release,
    output logic [7:0] m, n, p,
    output logic [7:0] dot_div          // 21 to 128
);
    localparam logic [7:0] DIV_START   = 8'd40;
    localparam logic [7:0] DIV_CRYSTAL = 8'd77;     // 15.71 for 15.6672 MHz
    localparam logic [7:0] DIV_MIN     = 8'd21;
    localparam logic [7:0] DIV_MAX     = 8'd128;

    // ------------------------------------------------------------- I2C side
    typedef enum logic [2:0] {IDLE, ADDRESS, SUBADDRESS, WRITE_DATA,
                              ACK, READ_DATA, READ_ACK} phase_t;
    phase_t     phase, after_ack;
    logic       old_scl, old_sda;
    logic [3:0] bits_seen;
    logic [7:0] received, reg_addr;
    logic       p_written;
    wire scl_rise = scl && !old_scl;
    wire scl_fall = !scl && old_scl;

    always_ff @(posedge clk) begin
        old_scl   <= scl;
        old_sda   <= sda;
        p_written <= 1'b0;
        if (reset) begin
            phase       <= IDLE;
            after_ack   <= IDLE;
            sda_release <= 1'b1;
            bits_seen   <= 4'd0;
            received    <= 8'd0;
            reg_addr    <= 8'd0;
            m           <= 8'd1;
            n           <= 8'd1;
            p           <= 8'd1;
        end else if (scl && old_scl && sda != old_sda) begin
            phase       <= sda ? IDLE : ADDRESS;    // stop, or start
            bits_seen   <= 4'd0;
            sda_release <= 1'b1;
        end else case (phase)
            ADDRESS, SUBADDRESS, WRITE_DATA: begin
                if (scl_rise) begin
                    received  <= {received[6:0], sda};
                    bits_seen <= bits_seen + 1'b1;
                end
                if (scl_fall && bits_seen == 4'd8) begin
                    bits_seen   <= 4'd0;
                    phase       <= ACK;
                    sda_release <= 1'b0;
                    if (phase == ADDRESS) begin
                        after_ack <= received[0] ? READ_DATA : SUBADDRESS;
                        if (received[7:1] != 7'h28) begin
                            phase       <= IDLE;
                            sda_release <= 1'b1;
                        end
                    end else if (phase == SUBADDRESS) begin
                        reg_addr  <= received;
                        after_ack <= WRITE_DATA;
                    end else begin
                        reg_addr  <= reg_addr + 1'b1;
                        after_ack <= WRITE_DATA;
                        case (reg_addr)
                            8'd1: m <= received;
                            8'd2: n <= received;
                            8'd3: begin
                                p         <= received;
                                p_written <= 1'b1;
                            end
                            default: ;
                        endcase
                    end
                end
            end
            ACK: if (scl_fall) begin
                phase       <= after_ack;
                sda_release <= after_ack != READ_DATA;
            end
            // Nothing can be read back: every byte is zero.
            READ_DATA: begin
                if (scl_rise) bits_seen <= bits_seen + 1'b1;
                if (scl_fall && bits_seen == 4'd8) begin
                    bits_seen   <= 4'd0;
                    sda_release <= 1'b1;
                    phase       <= READ_ACK;
                end
            end
            READ_ACK: begin
                if (scl_rise && sda) phase <= IDLE;
                if (scl_fall) begin
                    phase       <= READ_DATA;
                    sda_release <= 1'b0;
                end
            end
            default: ;
        endcase
    end

    // ---------------------------------------------------------- the divider
    // 1209.6 / (31.3344 / 8) is 308.8, so the divider is 309 M / (N 2^P) to
    // the nearest whole number, found by counting subtractions.
    logic        dividing;
    logic [16:0] left;
    logic [15:0] step;
    logic [7:0]  count;
    logic [1:0]  start;
    always_ff @(posedge clk) begin
        start <= {start[0], p_written};
        if (start[0]) begin
            step <= {8'd0, n} << p[2:0];
            left <= {1'b0, m, 8'd0} + {4'd0, m, 5'd0} + {5'd0, m, 4'd0} +
                    {7'd0, m, 2'd0} + {9'd0, m};
        end
        if (start[1]) begin
            count <= 8'd0;
            if (m == 8'd0 || n == 8'd0) dot_div <= DIV_CRYSTAL;
            else if (p < 8'd8) begin
                left     <= left + {2'd0, step[15:1]};
                dividing <= 1'b1;
            end
        end else if (dividing) begin
            if (left >= {1'b0, step} && count != DIV_MAX) begin
                left  <= left - {1'b0, step};
                count <= count + 1'b1;
            end else begin
                dividing <= 1'b0;
                dot_div  <= (count < DIV_MIN) ? DIV_MIN : count;
            end
        end
        if (reset) begin
            start    <= 2'b00;
            dividing <= 1'b0;
            dot_div  <= DIV_START;
        end
    end
    initial dot_div = DIV_START;
endmodule
