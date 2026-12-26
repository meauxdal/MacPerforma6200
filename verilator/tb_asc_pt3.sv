// PrimeTime III sound registers, FIFO levels, interrupts and samples. The
// clock is scaled so that a sample period is a hundred clocks.
`timescale 1ns/1ps
module tb_asc_pt3;
    logic clk = 0, reset = 1, sel = 0, we = 0, ready, irq;
    always #5 clk = ~clk;
    logic [12:0] addr;
    logic [3:0] be;
    logic [31:0] wdata, rdata;
    logic signed [15:0] left, right;
    asc_pt3 #(.CLK_HZ(2_205_000)) dut (.*);

    int errors = 0;
    task automatic access(input logic w, input logic [12:0] a, input logic [3:0] b,
                          input logic [31:0] d, output logic [31:0] q);
        @(negedge clk);
        sel = 1; we = w; addr = {a[12:2], 2'b00}; be = b; wdata = d;
        do @(posedge clk); while (!ready);
        q = rdata;
        @(negedge clk) sel = 0;
        @(negedge clk);
    endtask
    logic [31:0] q;
    task automatic wr8(input logic [12:0] a, input logic [7:0] d);
        access(1, a, 4'b1000 >> a[1:0], {4{d}}, q);
    endtask
    task automatic rd8(input logic [12:0] a, input logic [7:0] want);
        access(0, a, 4'b1000 >> a[1:0], 0, q);
        if (q[31 - 8*a[1:0] -: 8] !== want) begin
            $display("read %h: %h, expected %h", a, q[31 - 8*a[1:0] -: 8], want);
            errors++;
        end
    endtask
    task automatic check(input logic ok, input string what);
        if (!ok) begin $display("failed: %s", what); errors++; end
    endtask

    initial begin
        repeat (4) @(posedge clk);
        reset = 0;
        rd8('h800, 8'hbb); rd8('h806, 8'hee); rd8('h804, 8'h0e); rd8('h80a, 8'h02);
        rd8('hf09, 8'h01); rd8('hf29, 8'h01);
        wr8('hf15, 8'h5a); rd8('hf15, 8'h5a);
        // 32-bit writes in the 16-bit window: two samples of one channel
        for (int i = 0; i < 300; i++) begin
            access(1, 13'h1000, 4'hf, {16'(i*2 + 1000), 16'(i*2 + 1001)}, q);
            access(1, 13'h1400, 4'hf, {16'(-i*2 - 1000), 16'(-i*2 - 1001)}, q);
        end
        rd8('hf2a, 8'h04); rd8('hf2b, 8'hb0);      // A's write pointer: 1200
        rd8('hf20, 8'h04); rd8('hf21, 8'hb0);
        rd8('hf2c, 8'h00);
        rd8('h804, 8'h02);                         // above half, not empty
        access(0, 13'h1000, 4'hf, 0, q);
        check(q === {16'd1000, 16'd1000}, "peek");
        wr8('hf29, 0);
        check(!irq, "no interrupt above half full");
        wr8('h806, 8'hee);
        wr8('h801, 1);
        // every sample has to come out once, in order
        begin
            automatic int seen = 0;
            automatic logic signed [15:0] prev = 0;
            while (seen < 600) begin
                @(posedge clk);
                if (left !== prev) begin
                    if (left !== 16'(1000 + seen)) begin
                        $display("sample %0d: %0d", seen, left);
                        errors++; seen = 600;
                    end
                    prev = left; seen++;
                    if (seen == 80) check(!irq, "interrupt too early");
                    if (seen == 100) begin
                        check(irq, "interrupt at half");
                        repeat (20) @(posedge clk);
                        check(right === -16'sd1099, "right channel");
                    end
                end
            end
        end
        repeat (20) @(posedge clk);                // the right channel's turn
        rd8('h804, 8'h0e);
        wr8('hf29, 1); check(!irq, "disable clears");
        wr8('hf29, 0); check(irq, "enable with the condition true");
        // 8-bit offset binary samples
        wr8('h801, 0);
        access(1, 13'h0400, 4'hf, 32'hff800040, q);
        rd8('hf21, 8'hb8);
        access(0, 13'h1400, 4'hc, 0, q); check(q[31:16] === 16'h7f00, "8-bit sample");
        wr8('h803, 8'h80); rd8('hf21, 8'h00);
        // recording: silence arrives, half full raises bit 0
        wr8('h80a, 1); wr8('hf09, 0); wr8('hf29, 1);
        check(!irq, "record idle");
        repeat (520 * 101) @(posedge clk);
        check(irq, "record half full");
        access(0, 13'h1000, 4'hc, 0, q); check(q[31:16] === 16'h8000, "record data");
        rd8('h80a, 8'h03);
        if (errors != 0) $fatal(1, "%0d errors", errors);
        $display("PrimeTime III sound PASS");
        $finish;
    end
    initial #20ms $fatal(1, "timeout");
endmodule
