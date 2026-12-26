`timescale 1ns/1ps
module tb_dfac2_i2c;
    logic clk = 0, reset = 1, scl = 1, master_release = 1;
    wire sda_release;
    wire sda = master_release && sda_release;
    dfac2_i2c dut (.*);
    always #5 clk = !clk;

    task automatic start;
        master_release = 1;
        #40 scl = 1;
        #40 master_release = 0;
        #40 scl = 0;
        #40;
    endtask

    task automatic stop;
        scl = 0;
        master_release = 0;
        #40 scl = 1;
        #40 master_release = 1;
        #40;
        if (!sda) $fatal(1, "SDA held after STOP");
    endtask

    task automatic send(input [7:0] value, input bit ack);
        for (int i = 7; i >= 0; --i) begin
            master_release = value[i];
            #40 scl = 1;
            #40 scl = 0;
            #40;
        end
        master_release = 1;
        #40 scl = 1;
        #20;
        if (sda !== !ack) $fatal(1, "byte %02x expected ACK=%b, SDA=%b", value, ack, sda);
        #20 scl = 0;
        #40;
    endtask

    task automatic read_reg(input [7:0] addr, expected);
        logic [7:0] result;
        start();
        send(8'hdf, 1);
        send(addr, 1);
        for (int i = 7; i >= 0; --i) begin
            scl = 1;
            #20 result[i] = sda;
            #20 scl = 0;
            #40;
        end
        #40 scl = 1; // NACK from the master terminates the read.
        #20;
        if (!sda) $fatal(1, "target drove master NACK");
        #20 scl = 0;
        #40;
        stop();
        if (result !== expected)
            $fatal(1, "register %02x read %02x, expected %02x", addr, result, expected);
    endtask

    initial begin
        #40 reset = 0;
        start();
        send(8'hdc, 0);
        stop();
        start();
        send(8'hde, 1);
        send(8'h03, 0);
        stop();
        read_reg(8'h10, 8'h10);
        read_reg(8'h02, 8'h16);
        start();
        send(8'hde, 1);
        send(8'h0d, 1);
        send(8'h02, 1);
        stop();
        read_reg(8'h0d, 8'h02);
        start();
        send(8'hde, 1);
        send(8'h0c, 1);
        send(8'hff, 1);
        send(8'hff, 0); // DFAC II accepts one data byte.
        stop();
        read_reg(8'h0c, 8'hf7);
        start();
        send(8'hde, 1);
        send(8'h10, 1);
        send(8'hff, 1);
        stop();
        read_reg(8'h10, 8'h10);
        $display("DFAC II I2C PASS: address and subaddress ACK, one-byte transfer, masks and readback");
        $finish;
    end
endmodule
