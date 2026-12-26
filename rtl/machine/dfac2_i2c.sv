// Register interface for the Performa 6200CD DFAC II at I2C address $6F.
// The interface accepts one subaddress and one data byte per transaction.
module dfac2_i2c (
    input logic clk, reset,
    input logic scl, sda,
    output logic sda_release
);
    typedef enum logic [2:0] {IDLE, ADDRESS, SUBADDRESS, WRITE_DATA,
                              ACK, READ_DATA, READ_ACK} phase_t;
    phase_t phase, after_ack;
    logic old_scl, old_sda, read_request;
    logic [3:0] bits_seen;
    logic [7:0] received, transmit;
    logic [4:0] reg_addr;
    logic [7:0] registers [0:16];

    function automatic logic [7:0] write_mask(input logic [4:0] addr);
        case (addr)
            5'h00: write_mask = 8'h3f;
            5'h02: write_mask = 8'h9f;
            5'h04, 5'h06, 5'h0d: write_mask = 8'hff;
            5'h08, 5'h0a: write_mask = 8'h1f;
            5'h0c: write_mask = 8'hf7;
            5'h0e: write_mask = 8'hc7;
            5'h0f: write_mask = 8'hf3;
            default: write_mask = 8'h00;
        endcase
    endfunction
    wire subaddress_valid = (received < 8'h0c && !received[0]) ||
                            (received >= 8'h0c && received <= 8'h10);
    wire [7:0] mask = write_mask(reg_addr);
    wire scl_rise = scl && !old_scl;
    wire scl_fall = !scl && old_scl;

    always_ff @(posedge clk) begin
        old_scl <= scl;
        old_sda <= sda;
        if (reset) begin
            phase <= IDLE;
            after_ack <= IDLE;
            sda_release <= 1;
            bits_seen <= 0;
            received <= 0;
            read_request <= 0;
            reg_addr <= 0;
            transmit <= 0;
            // Measured warm-reset defaults with neither jack connected.
            for (int i = 0; i <= 16; ++i) registers[i] <= 0;
            registers[0] <= 8'h20;
            registers[2] <= 8'h16;
            registers[4] <= 8'h1a;
            registers[6] <= 8'h16;
            registers[10] <= 8'h10;
            registers[16] <= 8'h10;
        end else if (scl && old_scl && sda != old_sda) begin
            // A falling SDA is START (including a repeated START).
            phase <= sda ? IDLE : ADDRESS;
            bits_seen <= 0;
            sda_release <= 1;
        end else begin
            case (phase)
                ADDRESS, SUBADDRESS, WRITE_DATA: begin
                    if (scl_rise) begin
                        received <= {received[6:0], sda};
                        bits_seen <= bits_seen + 1'b1;
                    end
                    if (scl_fall && bits_seen == 8) begin
                        bits_seen <= 0;
                        if (phase == ADDRESS && received[7:1] == 7'h6f) begin
                            read_request <= received[0];
                            after_ack <= SUBADDRESS;
                            phase <= ACK;
                            sda_release <= 0;
                        end else if (phase == SUBADDRESS && subaddress_valid) begin
                            reg_addr <= received[4:0];
                            after_ack <= read_request ? READ_DATA : WRITE_DATA;
                            phase <= ACK;
                            sda_release <= 0;
                        end else if (phase == WRITE_DATA) begin
                            registers[reg_addr] <= (registers[reg_addr] & ~mask) | (received & mask);
                            after_ack <= IDLE;
                            phase <= ACK;
                            sda_release <= 0;
                        end else begin
                            phase <= IDLE;
                        end
                    end
                end
                ACK: if (scl_fall) begin
                    phase <= after_ack;
                    if (after_ack == READ_DATA) begin
                        sda_release <= registers[reg_addr][7];
                        transmit <= {registers[reg_addr][6:0], 1'b1};
                    end else begin
                        sda_release <= 1;
                    end
                end
                READ_DATA: begin
                    if (scl_rise) bits_seen <= bits_seen + 1'b1;
                    if (scl_fall) begin
                        sda_release <= bits_seen == 8 || transmit[7];
                        transmit <= {transmit[6:0], 1'b1};
                        if (bits_seen == 8) phase <= READ_ACK;
                    end
                end
                READ_ACK: if (scl_fall) phase <= IDLE;
                default: ;
            endcase
        end
    end
endmodule
