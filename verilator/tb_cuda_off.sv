`timescale 1ns/1ns
// Shut Down, then the menu's reset, with Cuda's real firmware (not in the
// repository, see tb_cuda_off.sh). The Mac's power-off command ($0A) is
// entered at its handler, $187B. Cuda must then hold the Mac in reset until
// the menu's reset, and must keep the time.
module tb_cuda_off;
    logic clk = 0, reset = 1, start = 0, host_reset_n, storage_ready;
    logic tip = 1, tack = 1;
    always #100 clk = ~clk;
    logic [32:0] ts = 0;
    cuda_link #(.CLK_HZ(5_000_000), .ROM_FILE("cuda341s0788.hex")) c (
        .clk, .reset, .start, .tip, .tack, .via_data_release(1'b1),
        .treq(), .via_clock(), .via_data(), .host_reset_n, .nmi_n(),
        .i2c_sda_release(1'b1), .i2c_scl(), .i2c_sda(), .timestamp(ts),
        .pram_h_we(1'b0), .pram_h_addr('0), .pram_h_wdata('0), .pram_h_rdata(),
        .pram_wr_stb(), .storage_ready, .ps2_key('0), .ps2_mouse('0));
    wire [15:0] pc = c.board.mcu.cpu.regPC;
    wire own_reset = c.board.pc_ddr[3] && !c.board.pc[3];
    logic own_q = 0;
    int resets = 0, loops = 0, was;
    logic [31:0] t0, t1;
    always @(posedge clk) begin
        own_q <= own_reset;
        if (pc == 16'h101b) ++loops;
        if (own_reset != own_q)
            $display("%8.1f ms Cuda %s the Mac's reset", $realtime / 1e6, own_reset ? "pulls" : "releases");
        if (own_reset && !own_q) ++resets;
    end
    task check(input string what, input logic ok);
        $display("%8.1f ms %s: %s (pc %04x, reset_n %b)", $realtime / 1e6, ok ? "ok" : "FAIL", what, pc, host_reset_n);
        if (!ok) $finish;
    endtask
    task menu_reset; start = 1; #51_200 start = 0; endtask
    function automatic logic [31:0] seconds();
        return {c.board.mcu.ram[9'h1b], c.board.mcu.ram[9'h1c],
                c.board.mcu.ram[9'h1d], c.board.mcu.ram[9'h1e]};
    endfunction
    initial begin
        #5000 reset = 0;
        #5000 ts = 33'h1_694D_0000;
        #2_500_000_000 check("started", host_reset_n && storage_ready);
        was = resets;
        menu_reset;
        loops = 0;
        #1_000_000_000 check("a reset leaves a running Cuda alone", host_reset_n && resets == was && loops > 0);
        t0 = seconds();
        for (int i = 0; i < 3; ++i) begin
            // JSR $187B in the main loop, once.
            {c.board.mcu.rom[13'h11b], c.board.mcu.rom[13'h11c], c.board.mcu.rom[13'h11d]} = 24'hcd187b;
            wait (pc == 16'h187b);
            {c.board.mcu.rom[13'h11b], c.board.mcu.rom[13'h11c], c.board.mcu.rom[13'h11d]} = 24'hb6a448;
            #(1_500_000_000 + i * 7_300_000) check("shut down: the Mac is off", !host_reset_n);
            loops = 0;
            #1_000_000_000 check("and stays off", !host_reset_n && loops == 0);
            was = resets;
            menu_reset;
            #1_500_000_000 check("the menu's reset starts it", host_reset_n && loops > 0);
        end
        t1 = seconds();
        check("the clock kept the time", t1 - t0 >= 11 && t1 - t0 <= 13);
        $display("pass");
        $finish;
    end
endmodule
