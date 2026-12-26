// Dividers imported from slower machines have to hold 75,000 clocks a
// millisecond, which 16 bits do not.
`timescale 1ns/1ps
module tb_rates;
    logic clk = 0;
    always #6.667 clk = ~clk;
    wire line;
    adb_device #(.CLK_HZ(75_000_000)) adb (
        .clk, .reset(1'b0), .host_line(line), .dev_line(line), .ps2_key(11'd0), .ps2_mouse(25'd0),
        .debug_mouse(), .debug_mouse_listen());
    cuda_pram_host #(.SYS_CLK_HZ(75_000_000)) pram (
        .clk, .power_reset_n(1'b1), .img_mounted(1'b0), .img_size(64'd0), .OSD_STATUS(1'b0),
        .clear(1'b0), .machine_reset(1'b0), .pram_ack(1'b0), .sd_buff_addr(13'd0),
        .sd_buff_wr(1'b0), .pram_wr_stb(1'b0), .pram_rd(), .pram_wr(), .pram_h_we(),
        .pram_h_zero(), .pram_h_addr(), .pram_ready(), .pram_force_reset(), .pram_pending());
    int us_kbd = 0, us_mouse = 0, ms = 0;
    always @(posedge clk) begin
        us_kbd <= us_kbd + 32'(adb.kbd.eng.us);
        us_mouse <= us_mouse + 32'(adb.mouse.eng.us);
        ms <= ms + 32'(pram.pram_ms);
    end
    initial begin
        repeat (750_010) @(posedge clk);
        if (us_kbd < 9999 || us_kbd > 10001 || us_mouse != us_kbd || ms != 10)
            $fatal(1, "ten milliseconds took %0d and %0d us, %0d ms", us_kbd, us_mouse, ms);
        $display("rates PASS");
        $finish;
    end
endmodule
