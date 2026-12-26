// The second-level cache between a random master and a slow memory. Reads
// are compared with a shadow copy, and memory must equal it at the end.
`timescale 1ns/1ps
module tb_l2_cache;
    logic clk = 0, reset = 1;
    always #5 clk = ~clk;
    logic req = 0, we = 0, line = 0, ack;
    logic [26:2] addr = 0;
    logic [3:0] be = 0;
    logic [255:0] wdata = 0, rdata;
    logic mem_req, mem_we, mem_line, mem_ack = 0;
    logic [26:2] mem_addr;
    logic [3:0] mem_be;
    logic [255:0] mem_wdata, mem_rdata = 0;
    l2_cache dut (.*);

    // Memory: writes are acknowledged early or late, reads after a while.
    logic [31:0] mem [int unsigned], shadow [int unsigned];
    function automatic logic [31:0] word(input int unsigned a);
        word = mem.exists(a) ? mem[a] : a * 32'h01000193;
    endfunction
    int reads = 0;
    initial forever begin
        @(posedge clk);
        if (mem_req && !mem_ack) begin
            automatic int unsigned a = 32'(mem_addr);
            repeat (mem_we ? $urandom_range(0, 6) : $urandom_range(3, 12)) @(posedge clk);
            if (mem_req) begin
                if (mem_line) for (int i = 0; i < 8; i++)
                    if (mem_we) mem[(a & ~7) + i] = mem_wdata[255 - 32*i -: 32];
                    else mem_rdata[255 - 32*i -: 32] <= word((a & ~7) + i);
                else begin
                    automatic logic [31:0] w = word(a);
                    for (int i = 0; i < 4; i++) if (mem_we && mem_be[i]) w[8*i +: 8] = mem_wdata[8*i +: 8];
                    if (mem_we) mem[a] = w;
                    mem_rdata <= {224'hx, w};
                end
                if (!mem_we) reads++;
                mem_ack <= 1;
                @(posedge clk) mem_ack <= 0;
            end
        end
    end
    int errors = 0;
    function automatic logic [31:0] want(input int unsigned a);
        want = shadow.exists(a) ? shadow[a] : a * 32'h01000193;
    endfunction
    task automatic go(input logic w, input logic l, input int unsigned a, input logic [3:0] b,
                      input logic [255:0] d, output int took);
        @(negedge clk);
        req = 1; we = w; line = l; addr = a[24:0]; be = b; wdata = d; took = 0;
        do begin @(posedge clk); took++; end while (!ack);
        if (!w && l) begin
            for (int j = 0; j < 8; j++)
                if (rdata[255 - 32*j -: 32] !== want((a & ~7) + j)) errors++;
        end else if (!w && rdata[31:0] !== want(a)) errors++;
        if (w && l) for (int j = 0; j < 8; j++) shadow[(a & ~7) + j] = d[255 - 32*j -: 32];
        else if (w) begin
            automatic logic [31:0] v = want(a);
            for (int j = 0; j < 4; j++) if (b[j]) v[8*j +: 8] = d[8*j +: 8];
            shadow[a] = v;
        end
        if ($urandom_range(0, 1) == 0) begin @(negedge clk) req = 0; wdata = 'x; end
        if (errors > 0) $fatal(1, "wrong data at %h, write %b line %b", a << 2, w, l);
    endtask
    initial begin
        automatic int took, best = 1000;
        repeat (4) @(posedge clk);
        @(negedge clk) reset = 0;
        for (int n = 0; n < 60000; n++) begin
            // a few hundred lines over eight tags of the same sets
            automatic int unsigned a = ($urandom_range(0, 7) << 15) | $urandom_range(0, 1023);
            automatic logic w = $urandom_range(0, 2) == 0, l = $urandom_range(0, 2) != 0;
            automatic logic [255:0] d;
            for (int j = 0; j < 8; j++) d[32*j +: 32] = $urandom;
            go(w, l, a, 4'($urandom), d, took);
            if (!w && took < best) best = took;
            if (n % 15000 == 14999) begin
                @(negedge clk) req = 0; reset = 1;
                repeat ($urandom_range(1, 5)) @(posedge clk);
                @(negedge clk) reset = 0;
            end
        end
        // 128 KB of lines, read once, all stay: the second pass is free
        repeat (5000) @(posedge clk);
        for (int n = 0; n < 4096; n++) go(0, 1, 32'h100000 + 8 * n, 4'hf, 0, took);
        reads = 0;
        for (int n = 0; n < 4096; n++) go(0, n % 2 == 0, 32'h100000 + 8 * n + n % 8, 4'hf, 0, took);
        if (reads != 0) errors++;
        repeat (30) @(posedge clk);
        foreach (shadow[a]) if (word(a) !== shadow[a]) errors++;
        if (errors != 0) $fatal(1, "%0d errors, %0d memory reads", errors, reads);
        $display("L2 cache PASS, a hit takes %0d clocks", best);
        $finish;
    end
    initial #100ms $fatal(1, "timeout");
endmodule
