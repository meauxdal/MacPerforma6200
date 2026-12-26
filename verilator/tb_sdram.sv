// The SDRAM controller against a module of two chips that checks commands,
// row and bank timing, and answers with CAS latency 2. Random lines and
// words are compared with a shadow copy.
`timescale 1ns/1ps
module tb_sdram;
    logic clk = 0, init = 1, ready, req = 0, we = 0, line = 0, ack;
    always #6.667 clk = ~clk;
    logic [26:2] addr = 0;
    logic [3:0] be = 0;
    logic [255:0] wdata = 0, rdata;
    wire [15:0] SDRAM_DQ;
    logic [12:0] SDRAM_A;
    logic SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS;
    logic SDRAM_CKE, SDRAM_CLK;
    logic [1:0] SDRAM_BA;
    sdram dut (.*);

    // --------------------------------------------------------- the module
    logic [15:0] cells [int unsigned];
    int clocks = 0, refreshes [2] = '{0, 0}, last_refresh [2];
    int opened [8], closed [8], wrote [8];
    logic [12:0] row [8];
    logic [7:0] is_open = 0;
    logic [1:0] mode_set = 0;
    int read_left = 0, errors = 0;
    int unsigned read_at;
    logic read_auto;
    logic [2:0] read_bank;
    logic [15:0] out0, out1;
    logic oe0 = 0, oe1 = 0;
    // The part sees its clock some 4 ns late, answers 6 ns after the edge and
    // the data needs 2 ns back: pads and board, roughly.
    logic module_clk = 0;
    always @(SDRAM_CLK) module_clk <= #4 SDRAM_CLK;
    logic [15:0] late;
    logic late_oe = 0;
    always @(posedge module_clk) begin
        #8 late = out1; late_oe = oe1;
    end
    assign SDRAM_DQ = late_oe ? late : 16'hzzzz;
    task automatic bad(input string what);
        $display("%t: %s", $time, what); errors++;
    endtask
    wire [2:0] cmd = {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE};
    always @(posedge module_clk) begin
        automatic logic [2:0] b = {SDRAM_nCS, SDRAM_BA};
        automatic int unsigned at = {5'd0, SDRAM_nCS, SDRAM_A[9], row[b], SDRAM_BA, SDRAM_A[8:0]};
        clocks++;
        oe1 <= oe0; out1 <= out0;
        oe0 = 0;
        if (cmd == 3'b010) begin                              // PRECHARGE
            for (int i = 0; i < 4; i++)
                if ((SDRAM_A[10] || i[1:0] == SDRAM_BA) && is_open[{SDRAM_nCS, i[1:0]}]) begin
                    if (clocks - opened[{SDRAM_nCS, i[1:0]}] < 4) bad("tRAS");
                    if (clocks - wrote[{SDRAM_nCS, i[1:0]}] < 2) bad("tWR");
                    is_open[{SDRAM_nCS, i[1:0]}] = 0;
                    closed[{SDRAM_nCS, i[1:0]}] = clocks;
                    if (read_left > 1) read_left = 1;         // one more by latency
                end
        end
        if (cmd == 3'b101) begin                              // READ
            if (!is_open[b]) bad("READ on a closed row");
            if (clocks - opened[b] < 2) bad("tRCD");
            read_left = 8; read_at = at; read_auto = SDRAM_A[10]; read_bank = b;
        end
        if (read_left > 0) begin
            out0 = cells.exists(read_at) ? cells[read_at] : 16'h0;
            oe0 = 1;
            read_at = {read_at[31:3], read_at[2:0] + 3'd1};
            read_left--;
            if (read_left == 0 && read_auto && is_open[read_bank]) begin
                is_open[read_bank] = 0; closed[read_bank] = clocks;
            end
        end
        if (cmd == 3'b100) begin                              // WRITE
            automatic logic [15:0] w = cells.exists(at) ? cells[at] : 16'h0;
            if (!is_open[b]) bad("WRITE on a closed row");
            if (clocks - opened[b] < 2) bad("tRCD");
            if (oe0 || oe1) bad("bus fight");
            if (!SDRAM_DQML) w[7:0] = SDRAM_DQ[7:0];
            if (!SDRAM_DQMH) w[15:8] = SDRAM_DQ[15:8];
            cells[at] = w;
            wrote[b] = clocks;
            if (SDRAM_A[10]) begin is_open[b] = 0; closed[b] = clocks + 2; end
        end
        if (cmd == 3'b011) begin                              // ACTIVE
            if (is_open[b]) bad("ACTIVE on an open row");
            if (clocks - closed[b] < 2) bad("tRP");
            if (clocks - last_refresh[SDRAM_nCS] < 5) bad("tRFC");
            if (!mode_set[SDRAM_nCS]) bad("no mode");
            is_open[b] = 1; row[b] = SDRAM_A; opened[b] = clocks;
        end
        if (cmd == 3'b001) begin                              // REFRESH
            for (int i = 0; i < 4; i++) begin
                if (is_open[{SDRAM_nCS, i[1:0]}]) bad("REFRESH with an open row");
                if (clocks - closed[{SDRAM_nCS, i[1:0]}] < 2) bad("tRP before REFRESH");
            end
            if (clocks - last_refresh[SDRAM_nCS] < 5) bad("tRFC");
            last_refresh[SDRAM_nCS] = clocks; refreshes[SDRAM_nCS]++;
        end
        if (cmd == 3'b000) begin
            if (SDRAM_A !== 13'h223) bad("mode word");
            mode_set[SDRAM_nCS] = 1;
        end
    end

    // --------------------------------------------------------- the master
    task automatic go(input logic w, input logic l, input logic [26:0] a,
                      input logic [3:0] b, input logic [255:0] d, output int took);
        @(negedge clk);
        req = 1; we = w; line = l; addr = a[26:2]; be = b; wdata = d; took = 0;
        do begin @(posedge clk); took++; end while (!ack);
        #1 req = 0; wdata = 'x;
    endtask
    logic [31:0] shadow [int unsigned];
    initial begin
        automatic int took, worst = 0;
        automatic logic [26:0] bases [4] = '{27'h0, 27'h1fff000, 27'h3a00400, 27'h47fe000};
        repeat (10) @(posedge clk);
        init = 0;
        wait (ready);
        foreach (bases[i]) for (int k = 0; k < 64; k++) begin
            automatic logic [255:0] d;
            for (int j = 0; j < 8; j++) begin
                d[255 - 32*j -: 32] = $urandom;
                shadow[(32'(bases[i]) >> 2) + 8*k + j] = d[255 - 32*j -: 32];
            end
            go(1, 1, bases[i] + 27'(32*k), 4'hf, d, took);
        end
        repeat (20000) begin
            automatic int unsigned a = (32'(bases[$urandom_range(0, 3)]) >> 2) + $urandom_range(0, 511);
            automatic logic w = $urandom_range(0, 2) == 0, l = $urandom_range(0, 1) == 0;
            automatic logic [255:0] d = {8{$urandom}};
            automatic logic [3:0] b = 4'($urandom);
            if (w && l) for (int j = 0; j < 8; j++) d[255 - 32*j -: 32] = $urandom;
            go(w, l, {a[24:0], 2'b00}, b, d, took);
            if (!w && l && took > worst) worst = took;
            if (w && l) for (int j = 0; j < 8; j++) shadow[(a & ~7) + j] = d[255 - 32*j -: 32];
            else if (w) begin
                for (int j = 0; j < 4; j++) if (b[j]) shadow[a][8*j +: 8] = d[8*j +: 8];
            end else if (l) begin
                for (int j = 0; j < 8; j++)
                    if (rdata[255 - 32*j -: 32] !== shadow[(a & ~7) + j]) bad("line data");
            end else if (rdata[31:0] !== shadow[a])
                bad($sformatf("word at %h: %h, expected %h", {a, 2'b00}, rdata[31:0], shadow[a]));
            if (errors > 5) $fatal(1, "giving up");
            if ($urandom_range(0, 3) == 0) repeat ($urandom_range(0, 30)) @(posedge clk);
        end
        // 8192 refreshes each 64 ms is one every 586 clocks
        for (int i = 0; i < 2; i++)
            if (refreshes[i] * 586 < clocks - 20000) bad("too few refreshes");
        go(0, 1, 27'h0, 0, 0, took); repeat (40) @(posedge clk);
        go(0, 1, 27'h0, 0, 0, took); $display("line read %0d clocks, worst %0d", took, worst);
        repeat (40) @(posedge clk);
        go(0, 0, 27'h0, 0, 0, took); $display("word read %0d clocks", took);
        if (errors != 0) $fatal(1, "%0d errors", errors);
        $display("SDRAM PASS");
        $finish;
    end
    initial #50ms $fatal(1, "timeout");
endmodule
