// Capella between a 603 port master and models of its three targets, with
// random wait states. Memory contents are checked against a shadow copy.
`timescale 1ns/1ps
module tb_capella;
    logic clk = 0, reset = 1;
    always #5 clk = ~clk;
    logic [3:0] ram_size = 4'd1;
    logic cpu_req = 0, cpu_we = 0, cpu_line = 0, cpu_ack, cpu_err, ext_irq;
    logic [31:2] cpu_addr = 0;
    logic [3:0] cpu_be = 0;
    logic [255:0] cpu_wdata = 0, cpu_rdata;
    logic mem_req, mem_we, mem_line, mem_ack = 0;
    logic [26:2] mem_addr;
    logic [3:0] mem_be;
    logic [255:0] mem_wdata, mem_rdata = 0;
    logic vram_req, vram_vin, vram_ack = 0;
    logic [255:0] vram_rdata = 0;
    logic bus_valid, bus_we, bus_ready = 0, bus_error = 0;
    logic [31:0] bus_addr, bus_wdata, bus_rdata = 0;
    logic [3:0] bus_be;
    logic [2:0] ipl = 0;
    logic overlay, unmapped;
    capella dut (.*);

    // ------------------------------------------------------------ targets
    logic [31:0] mem [int unsigned];
    function automatic logic [31:0] word(input int unsigned a);
        word = mem.exists(a) ? mem[a] : a < 32'h100000 ? 32'ha5000000 | a : 32'd0;
    endfunction
    int mem_beats = 0, io_beats = 0, vram_beats = 0, lost = 0;
    always @(posedge clk) if (unmapped) lost++;
    initial forever begin
        @(posedge clk);
        if (mem_req && !mem_ack) begin
            automatic int unsigned a = 32'(mem_addr);
            repeat ($urandom_range(0, 4)) @(posedge clk);
            if (mem_line) begin
                for (int i = 0; i < 8; i++)
                    if (mem_we) mem[(a & ~7) + i] = mem_wdata[255 - 32*i -: 32];
                    else mem_rdata[255 - 32*i -: 32] <= word((a & ~7) + i);
            end else begin
                automatic logic [31:0] w = word(a);
                for (int i = 0; i < 4; i++)
                    if (mem_we && mem_be[i]) w[8*i +: 8] = mem_wdata[8*i +: 8];
                if (mem_we) mem[a] = w;
                mem_rdata <= {224'd0, w};
            end
            mem_beats++;
            mem_ack <= 1;
            @(posedge clk) mem_ack <= 0;
        end
    end
    initial forever begin
        @(posedge clk);
        if (vram_req && !vram_ack) begin
            repeat ($urandom_range(0, 4)) @(posedge clk);
            vram_beats++;
            vram_rdata <= {8{32'h11223344}};
            vram_ack <= 1;
            @(posedge clk) vram_ack <= 0;
        end
    end
    initial forever begin
        @(posedge clk);
        if (bus_valid && !bus_ready) begin
            repeat ($urandom_range(0, 4)) @(posedge clk);
            bus_ready <= 1;
            bus_error <= bus_addr[7:0] == 8'hf0;
            bus_rdata <= ~bus_addr;
            @(posedge clk) bus_ready <= 0;
            io_beats++;
        end
    end

    // ------------------------------------------------------------- master
    int errors = 0;
    logic [255:0] q;
    logic err;
    task automatic go(input logic w, input logic l, input logic [31:0] a,
                      input logic [3:0] b, input logic [255:0] d);
        @(negedge clk);
        cpu_req = 1; cpu_we = w; cpu_line = l; cpu_addr = a[31:2]; cpu_be = b; cpu_wdata = d;
        do @(posedge clk); while (!cpu_ack);
        q = cpu_rdata; err = cpu_err;
        @(negedge clk) cpu_req = 0;
    endtask
    task automatic rd(input logic [31:0] a, input logic [31:0] want);
        go(0, 0, a, 4'hf, 0);
        if (q[31:0] !== want || err) begin
            $display("read %h: %h err %b, expected %h", a, q[31:0], err, want);
            errors++;
        end
    endtask
    task automatic wr(input logic [31:0] a, input logic [3:0] b, input logic [31:0] d);
        go(1, 0, a, b, {224'd0, d});
    endtask
    task automatic check(input logic ok, input string what);
        if (!ok) begin $display("failed: %s", what); errors++; end
    endtask

    localparam CTRL = 32'h5300000c, DATA = 32'h51000000, TAG = 32'h52000000;
    initial begin
        repeat (4) @(posedge clk);
        @(negedge clk) reset = 0;
        // the overlay hides RAM until the ROM is read at 410xxxxx
        wr(32'h100, 4'hf, 32'hdeadbeef);
        rd(32'h100, 0);
        check(mem_beats == 0 && lost == 2, "overlay");
        rd(32'hfff00100, 32'ha5000000 | (32'h300100 >> 2));
        rd(32'h40300100, 32'ha5000000 | (32'h300100 >> 2));
        check(overlay, "overlay still on");
        rd(32'h41000004, 32'ha5000001);
        check(!overlay, "overlay off");
        // RAM: words, bytes, lines, the end of memory, ROM writes ignored
        wr(32'h100, 4'hf, 32'h12345678);
        wr(32'h100, 4'h4, 32'h00ab0000);
        rd(32'h100, 32'h12ab5678);
        wr(32'h7ffffc, 4'hf, 32'hcafef00d);
        rd(32'h7ffffc, 32'hcafef00d);
        wr(32'h800000, 4'hf, 32'h1); rd(32'h800000, 0); rd(32'h0, 0);
        ram_size = 4'd8;
        wr(32'h3fffffc, 4'hf, 32'h600df00d); rd(32'h3fffffc, 32'h600df00d);
        rd(32'h7ffffc, 32'hcafef00d);
        wr(32'h40000010, 4'hf, 0); rd(32'h40000010, 32'ha5000004);
        for (int i = 0; i < 8; i++) q[255 - 32*i -: 32] = 32'h1000 + i;
        go(1, 1, 32'h2040, 4'hf, q);
        for (int i = 0; i < 8; i++) rd(32'h2040 + 4*i, 32'h1000 + i);
        go(0, 1, 32'h2050, 4'hf, 0);
        check(q[255:224] === 32'h1000 && q[31:0] === 32'h1007, "line read");
        // L2 windows, as MAME's Capella answers
        wr(DATA, 4'hf, 1); rd(DATA, 0);
        wr(CTRL - 4, 4'hf, 2); rd(CTRL, 2);
        wr(DATA, 4'hf, 32'h12345678); rd(DATA + 32'hc0004, 32'h12345678);
        wr(DATA + 12, 4'h2, 32'hffffffff); rd(DATA + 8, 32'hff00);
        wr(TAG + 4, 4'h1, 15); rd(TAG + 4, 32'h12345670);
        wr(CTRL, 4'h1, 4);
        wr(TAG + 4, 4'h1, 15); wr(TAG + 12, 4'h1, 15);
        rd(TAG + 32'h40004, 32'h12345677); rd(TAG, 32'h12345678);
        rd(TAG + 12, 32'hff0f);
        wr(CTRL, 4'h1, 7);
        wr(DATA, 4'hf, 0); wr(TAG + 4, 4'h1, 0); rd(TAG + 4, 32'h12345677);
        wr(CTRL + 8, 4'h1, 5); rd(CTRL + 8, 5);
        wr(32'h53000000, 4'hf, 0); rd(CTRL, 0); rd(CTRL + 8, 0); rd(DATA, 32'h12345678);
        // interrupts: any change latches, an acknowledge clears
        check(!ext_irq, "irq idle");
        @(negedge clk) ipl = 1;
        rd(32'h5300001c, 1); rd(32'h53000024, 6);
        wr(32'h5300001c, 4'h1, 0); rd(32'h5300001c, 0);
        @(negedge clk) ipl = 0;
        rd(32'h5300001c, 1); wr(32'h53000018, 4'hf, 0); check(!ext_irq, "acknowledged");
        // the other targets, one side effect each
        rd(32'h5ffffffc, 32'ha55a2250);
        rd(32'h50f01a00, ~32'h50f01a00);
        wr(32'h50f01a00, 4'h8, 32'h7f000000);
        check(io_beats == 2, "I/O beats");
        go(0, 0, 32'h50f000f0, 4'hf, 0); check(err, "bus error from a device");
        go(0, 1, 32'h50f01a00, 4'hf, 0); check(!err && io_beats == 3, "line to I/O");
        rd(32'hf9001000, 32'h11223344); check(vram_beats == 1, "frame buffer");
        go(0, 0, 32'h50f0a000, 4'hf, 0); check(err, "comm slot");
        go(0, 0, 32'hfe000000, 4'hf, 0); check(err, "PDS slot");
        go(0, 0, 32'he0000000, 4'hf, 0); check(err, "NuBus space");
        rd(32'h60000000, 0);
        // random traffic against the shadow
        begin
            automatic logic [31:0] shadow [256];
            foreach (shadow[i]) begin shadow[i] = $urandom; wr(32'h10000 + 4*i, 4'hf, shadow[i]); end
            repeat (4000) begin
                automatic int i = $urandom_range(0, 255);
                automatic logic [31:0] d = $urandom;
                automatic logic [3:0] b = 4'($urandom);
                if ($urandom_range(0, 1) == 1) begin
                    wr(32'h10000 + 4*i, b, d);
                    for (int k = 0; k < 4; k++) if (b[k]) shadow[i][8*k +: 8] = d[8*k +: 8];
                end else rd(32'h10000 + 4*i, shadow[i]);
            end
        end
        if (errors != 0) $fatal(1, "%0d errors", errors);
        $display("Capella PASS");
        $finish;
    end
    initial #5ms $fatal(1, "timeout");
endmodule
