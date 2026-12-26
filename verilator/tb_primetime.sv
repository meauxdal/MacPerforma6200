`timescale 1ns/1ps
module tb_primetime;
    logic clk = 0, reset = 1, bus_valid = 0, bus_we = 0;
    logic [31:0] bus_addr = 0, bus_wdata = 0;
    logic [3:0] bus_be = 0;
    logic [7:0] pa_in = 8'h96, pb_in = 8'h08;
    logic ca1 = 1, ca2 = 1, cb1 = 1, cb2 = 1;
    wire selected, ready, error, irq;
    wire [31:0] rdata;
    wire [7:0] pa_out, pb_out;
    logic cuda_enable = 0, cuda_power_reset = 1;
    wire cuda_treq, cuda_cb1, cuda_cb2, cuda_host_reset_n;
    wire cuda_i2c_scl, cuda_i2c_sda, cuda_nmi_n, pram_wr_stb, cuda_storage_ready;
    logic i2c_sda_release = 1, pram_h_we = 0;
    logic [32:0] timestamp = 0;
    logic [6:0] pram_h_addr = 0;
    logic [15:0] pram_h_wdata = 0;
    wire [15:0] pram_h_rdata;
    logic [10:0] ps2_key = 0;
    logic [24:0] ps2_mouse = 0;
    logic [7:0] slots_n = 8'hff, buttons = 0;
    logic scsi_irq = 0, scsi_drq = 0, sound_irq = 0;
    wire irq2;
    primetime dut (.*);
    always #6.667 clk = !clk;

    integer cycles = 0, writes = 0, reads = 0, waits = 0;
    always @(posedge clk) begin
        cycles <= cycles + 1;
        if (cycles > 8000) $fatal(1, "watchdog at %h", bus_addr);
        if (!reset) begin
            if (dut.via_write) writes <= writes + 1;
            if (dut.via_read) reads <= reads + 1;
            if (selected && !ready) waits <= waits + 1;
            if ((dut.via_write || dut.via_read) && (!bus_valid || !selected || error))
                $fatal(1, "unexpected VIA strobe at %h", bus_addr);
        end
    end

    // Drive on falling edges and sample the accepting edge before NBA updates.
    task automatic access(input [31:0] addr, input bit wr, input [3:0] be,
                          input [31:0] data, input bit invalid);
        integer w, r;
        begin
            w = writes;
            r = reads;
            bus_addr = addr;
            bus_be = be;
            bus_we = wr;
            bus_wdata = wr ? data : 0;
            bus_valid = 1;
            @(posedge clk);
            while (ready !== 1) @(posedge clk);
            if (selected !== 1 || error !== invalid)
                $fatal(1, "bad response at %h be=%h", addr, be);
            if (!invalid && !wr && rdata !== data)
                $fatal(1, "read %h got %h expected %h", addr, rdata, data);
            @(negedge clk);
            bus_valid = 0;
            if (writes != w + (wr && !invalid && !addr[13]) ||
                reads != r + (!wr && !invalid && !addr[13]))
                $fatal(1, "wrong strobe count at %h", addr);
        end
    endtask

    initial begin
        repeat (3) @(negedge clk);
        reset = 0;
        // Abort a request well before the first falling E edge.
        bus_valid = 1;
        bus_addr = 32'h50f01e00;
        bus_be = 8;
        bus_we = 1;
        bus_wdata = 32'hff000000;
        repeat (5) @(negedge clk);
        if (selected !== 1 || ready !== 0 || writes) $fatal(1, "no initial wait");
        reset = 1;
        bus_valid = 0;
        repeat (3) @(negedge clk);
        reset = 0;
        access(32'h50f01e00, 1, 8, 32'h20000000, 0);
        if (pa_out !== 8'h20 || writes != 1 || waits < 10)
            $fatal(1, "first firmware write");

        // Register stride 512, mirror bits 23:18. Check every lane with
        // distinct inactive bytes, reading ORA through its handshake alias.
        access(32'h50000600, 1, 4, 32'h11ff3344, 0); // DDRA
        access(32'h50fc0200, 0, 2, 32'h20202020, 0);
        access(32'h50001e00, 1, 2, 32'h1122a544, 0);
        access(32'h50040200, 0, 1, 32'ha5a5a5a5, 0);
        access(32'h50f00200, 1, 1, 32'h1122335a, 0);
        access(32'h50001e00, 0, 4, 32'h5a5a5a5a, 0);
        access(32'h50001e00, 1, 3, 32'hffffffff, 1);
        access(32'h50001e00, 0, 0, 0, 1);
        access(32'h50001e00, 0, 8, 32'h5a5a5a5a, 0);

        // T1 expires masked. Enable its pending interrupt, then clear IFR6.
        access(32'h50f00800, 1, 8, 32'h02000000, 0);
        access(32'h50f00a00, 1, 8, 0, 0);
        repeat (600) @(negedge clk);
        if (irq !== 0) $fatal(1, "masked IRQ");
        access(32'h50f01c00, 1, 8, 32'hc0000000, 0);
        if (irq !== 1) $fatal(1, "missing T1 IRQ");
        access(32'h50f01a00, 0, 15, 32'hc0c0c0c0, 0);
        access(32'h50f01a00, 1, 8, 32'h40000000, 0);
        if (irq !== 0) $fatal(1, "T1 IRQ not cleared");
        access(32'h50f03e00, 0, 8, 32'hffffffff, 0);
        access(32'h50f03000, 0, 8, 32'h01010101, 0);
        access(32'h50f03000, 1, 8, 32'h01000000, 0);
        access(32'h50f03c00, 1, 8, 32'hff000000, 0);
        access(32'h50f03c00, 0, 8, 32'hbbbbbbbb, 0);
        if (irq2 !== 0) $fatal(1, "button latch did not clear");
        slots_n = 8'hbf;
        scsi_irq = 1;
        @(negedge clk);
        access(32'h50f03a00, 0, 8, 32'h8a8a8a8a, 0);
        sound_irq = 1;
        access(32'h50f03a00, 1, 8, 32'h1b000000, 0);
        access(32'h50f03a00, 0, 8, 32'h90909090, 0);
        access(32'h50f03c00, 1, 8, 32'h10000000, 0);
        if (irq2 !== 0) $fatal(1, "pseudo-VIA interrupt masking");
        access(32'h50f02800, 0, 8, 0, 1);
        bus_addr = 32'h50f04000;
        bus_valid = 1;
        @(posedge clk);
        if (selected !== 0) $fatal(1, "outside VIA windows");
        $display("PrimeTime PASS: VIA1 %0d writes, %0d reads, %0d wait cycles; VIA2 IRQ checks passed", writes, reads, waits);
        $finish;
    end
endmodule
