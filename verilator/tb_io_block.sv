// The I/O block's bus cycle to the SCC: registers written and read back on
// both channels, then random accesses. +trace prints every answer with its
// clock, so that two versions can be compared.
`timescale 1ns/1ps
module tb_io_block;
    logic clk = 0, reset = 1;
    always #5 clk = !clk;
    logic bus_valid = 0, bus_we = 0;
    logic [31:0] bus_addr = 0, bus_wdata = 0, rdata;
    logic [3:0] bus_be = 0;
    logic selected, ready, sound_irq, scc_irq, txd_a, rts_a;
    logic swim_stb, swim_rw;
    logic [2:0] swim_rs;
    logic [7:0] swim_wdata;
    logic signed [15:0] audio_l, audio_r;
    io_block dut (.clk, .reset, .bus_valid, .bus_we, .bus_addr, .bus_wdata, .bus_be,
        .selected, .ready, .rdata, .sound_irq, .scc_irq, .audio_l, .audio_r,
        .rxd_a(1'b1), .cts_a(1'b0), .txd_a, .rts_a,
        .swim_stb, .swim_rw, .swim_rs, .swim_wdata, .swim_rdata(swim_wdata ^ 8'h5a));

    integer cycle = 0, errors = 0;
    logic trace;
    always @(negedge clk) begin
        cycle = cycle + 1;
        if (trace && (ready || swim_stb))
            $display("%0d %b %h %b %h %b %b %b", cycle, bus_we, bus_addr, bus_be, rdata, scc_irq, rts_a, swim_stb);
    end

    task automatic access(input logic we, input logic [31:0] a, input logic [3:0] be,
                          input logic [31:0] d, input integer gap, output logic [31:0] q);
        integer n;
        // (driven just after the edge, looked at in the middle of the clock)
        bus_valid = 1; bus_we = we; bus_addr = a; bus_be = be; bus_wdata = d;
        n = 0;
        do begin @(negedge clk); n = n + 1; end while (!ready && n < 2000);
        if (!ready) begin $display("no answer at %h", a); $fatal(1); end
        q = rdata;
        @(posedge clk); #1;
        // (without a gap the next access is on the bus in the next clock)
        if (gap != 0) begin
            bus_valid = 0; bus_addr = $urandom; bus_we = 1'($urandom);
            repeat (gap) @(posedge clk);
            #1;
        end
    endtask

    // Channel B is the halfword's upper byte at 0, channel A at 2; data at +4.
    function automatic logic [3:0] lane(input logic cha); return cha ? 4'b0010 : 4'b1000; endfunction
    task automatic wreg(input logic cha, input logic [3:0] r, input logic [7:0] v);
        logic [31:0] q;
        access(1, 32'h5000c000, lane(cha), {4{4'd0, r}}, 1, q);
        access(1, 32'h5000c000, lane(cha), {4{v}}, $urandom_range(0, 2), q);
    endtask
    task automatic check(input logic cha, input logic [3:0] r, input logic [7:0] v);
        logic [31:0] q;
        access(1, 32'h5000c000, lane(cha), {4{4'd0, r}}, $urandom_range(0, 2), q);
        access(0, 32'h5000c000, lane(cha), 0, 1, q);
        if (q != {4{v}}) begin errors++; $display("channel %b register %0d: %h, not %h", cha, r, q, v); end
    endtask

    logic [31:0] q;
    initial begin
        trace = $test$plusargs("trace") != 0;
        repeat (10) @(posedge clk);
        #1 reset = 0;
        repeat (4) @(posedge clk);
        #1;
        for (int i = 0; i < 200; i++) begin
            logic [7:0] a, b;
            a = 8'($urandom); b = 8'($urandom);
            wreg(1, 4'd12, a); wreg(0, 4'd12, b);
            check(1, 4'd12, a); check(0, 4'd12, b);
        end
        for (int i = 0; i < 40000; i++) begin
            logic [31:0] a;
            a = 32'h5000c000 | (32'($urandom_range(0, 1)) << 2);
            case ($urandom_range(0, 9))
                0: a = 32'h50018000 | (32'($urandom_range(0, 31)) << 8);
                1: a = 32'h5001e000 | (32'($urandom_range(0, 7)) << 9);
                2: a = 32'h50008000;
                default: ;
            endcase
            access(1'($urandom), a, 4'(1 << $urandom_range(0, 3)), $urandom, $urandom_range(0, 3), q);
        end
        if (errors != 0) $fatal(1, "%0d errors", errors);
        $display("pass, %0d clocks", cycle);
        $finish;
    end
endmodule
