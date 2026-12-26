// Synthetic 603 port master and byte-addressed board model. All stimulus
// changes on falling edges. Both interfaces sample on rising edges.
`timescale 1ns/1ps
module tb_capella;
    logic clk = 0, reset = 1;
    always #5 clk = ~clk;
    logic mem_req = 0, mem_we, mem_line, mem_ack;
    logic [31:2] mem_addr;
    logic [3:0] mem_be;
    logic [255:0] mem_wdata, mem_rdata;
    logic overlay, fault, bus_valid, bus_we, bus_line, bus_rom, bus_ram;
    logic [31:0] bus_addr, bus_wdata, bus_rdata;
    logic [3:0] bus_be;
    logic bus_error = 0, bus_ready;
    logic [2:0] ipl = 0;
    wire ext_irq, irq_selected;
    wire [31:0] irq_rdata;
    capella dut (.*);

    logic [7:0] ram [0:255];
    logic [31:0] fifo;
    integer pushes = 0, pops = 0, beats = 0, stalls = 0, cycles = 0;
    // Always-ready and multi-cycle backpressure are both exercised.
    logic slow = 1;
    assign bus_ready = !slow || (cycles % 4 == 3);
    always @* begin
        if (bus_rom)
            bus_rdata = 32'ha5000000 | {10'b0, bus_addr[21:0]};
        else if (bus_ram)
            bus_rdata = {ram[bus_addr[7:0]], ram[bus_addr[7:0]+1],
                         ram[bus_addr[7:0]+2], ram[bus_addr[7:0]+3]};
        else if (irq_selected)
            bus_rdata = irq_rdata;
        else
            bus_rdata = fifo;
    end

    wire [71:0] payload = {bus_addr, bus_be, bus_wdata, bus_we, bus_line, bus_rom, bus_ram};
    logic [71:0] held;
    logic waiting = 0;
    integer lane;
    always @(posedge clk) begin
        cycles <= cycles + 1;
        if (cycles > 2000) $fatal(1, "watchdog at %h", {mem_addr,2'b00});
        waiting <= !reset && bus_valid && !bus_ready;
        held <= payload;
        if (!reset) begin
            if (waiting && (bus_valid !== 1 || payload !== held))
                $fatal(1, "beat changed while stalled");
            if (bus_valid && !bus_ready) stalls <= stalls + 1;
            if (bus_valid && bus_ready) begin
                beats <= beats + 1;
                if (!bus_error) begin
                    if (bus_ram && bus_we) begin
                        for (lane = 0; lane < 4; lane = lane + 1)
                            if (bus_be[3-lane])
                                ram[bus_addr[7:0]+lane] <= bus_wdata[31-8*lane -: 8];
                    end else if (!bus_ram && !bus_rom) begin
                        if (bus_we) begin
                            pushes <= pushes + 1;
                            fifo <= bus_wdata;
                        end else begin
                            pops <= pops + 1;
                            fifo <= 'x;
                        end
                    end
                end
            end
        end
    end

    task automatic restart;
        begin
            reset = 1;
            mem_req = 0;
            bus_error = 0;
            repeat (2) @(negedge clk);
            if ({fault,overlay,bus_valid,mem_ack} !== 4'b0100)
                $fatal(1, "reset state");
            reset = 0;
        end
    endtask

    // kind selects {ROM,RAM}. For writes, data is the bus payload.
    // For reads it is the expected response, independent of the bus model.
    task automatic transfer(input [31:0] addr, input [1:0] kind,
                            input bit wr, input bit line, input [3:0] be,
                            input [255:0] data);
        integer n, start, count;
        begin
            start = beats;
            count = line ? 8 : 1;
            mem_req = 1;
            mem_addr = addr[31:2];
            mem_line = line;
            mem_we = wr;
            mem_be = be;
            mem_wdata = wr ? data : '0;
            forever begin
                @(posedge clk);
                n = beats - start;
                if (fault !== 0) $fatal(1, "unexpected fault at %h", addr);
                if (bus_valid) begin
                    if (n >= count || bus_addr !== (line ? {addr[31:5],5'd0} : addr) + 4*n ||
                        {bus_rom,bus_ram,bus_we,bus_line} !== {kind,wr,line} ||
                        bus_be !== (line ? 4'hf : be))
                        $fatal(1, "bad beat %0d at %h for %h", n,bus_addr,addr);
                    if (wr && bus_wdata !== (line ? data[255-32*n -: 32] : data[31:0]))
                        $fatal(1, "bad write data at %h", bus_addr);
                end
                if (mem_ack) begin
                    if (n != count) $fatal(1, "%0d beats for %h", n,addr);
                    if (!wr && (line ? mem_rdata !== data : mem_rdata[31:0] !== data[31:0]))
                        $fatal(1, "read at %h returned %h expected %h", addr,mem_rdata,data);
                    @(negedge clk);
                    mem_req = 0;
                    disable transfer;
                end
            end
        end
    endtask

    task automatic reject(input [31:0] addr, input bit wr, input bit line, input bit inject);
        integer start;
        begin
            start = beats;
            mem_req = 1;
            mem_we = wr;
            mem_addr = addr[31:2];
            mem_line = line;
            mem_be = 4'hf;
            bus_error = inject;
            while (!fault) begin
                @(posedge clk);
                if (mem_ack || (!inject && bus_valid)) $fatal(1, "accepted invalid %h", addr);
                @(negedge clk);
            end
            bus_error = 0;
            repeat (5) begin
                @(posedge clk);
                if ({fault,mem_ack,bus_valid,overlay} !== 4'b1001 || beats != start + inject)
                    $fatal(1, "fault containment failed at %h", addr);
            end
            @(negedge clk);
            restart();
        end
    endtask

    localparam [255:0] PATTERN = {
        32'h00112233,32'h44556677,32'h8899aabb,32'hccddeeff,
        32'h01234567,32'h89abcdef,32'hdeadbeef,32'hc001d00d};
    initial begin
        restart();
        reject(32'h0,0,0,0);          // overlay still active
        reject(32'hfff00100,1,0,0);   // read-only ROM
        reject(32'h50000000,0,1,0);   // no speculative device fills
        reject(32'h50000000,1,1,0);
        reject(32'h80000000,0,0,0);
        reject(32'h41000000,0,0,1);   // failed tap must preserve overlay
        reject(32'h50000000,1,0,1);   // no FIFO push on bus error
        // Abort a pending device write before the active beat can commit.
        while (cycles % 4 != 0) @(negedge clk);
        mem_req = 1;
        mem_we = 1;
        mem_addr = 30'h14000000;
        repeat (2) @(negedge clk);
        if ({bus_valid,bus_ready} !== 2'b10) $fatal(1, "expected stalled write");
        restart();
        transfer(32'hfff00100,2,0,0,15,32'ha5300100);
        transfer(32'hff300100,2,0,0,15,32'ha5300100);
        transfer(32'h40300100,2,0,0,15,32'ha5300100);
        if (overlay !== 1) $fatal(1, "premature overlay release");
        transfer(32'h41000000,2,0,0,15,32'ha5000000);
        if (overlay !== 0) $fatal(1, "overlay still active");
        transfer(0,1,1,1,0,PATTERN);
        transfer(12,1,0,1,0,PATTERN); // nonzero word within a line
        transfer(0,1,1,0,8,32'h11000000);
        transfer(0,1,1,0,4,32'h00220000);
        transfer(0,1,1,0,2,32'h00003300);
        transfer(0,1,1,0,1,32'h00000044);
        transfer(0,1,0,0,15,32'h11223344);
        transfer(0,1,1,0,12,32'hffff0000);
        transfer(0,1,1,0,3,32'h0000eeee);
        transfer(0,1,0,0,15,32'hffffeeee);
        transfer(32'h50000000,0,1,0,15,32'h12345678);
        transfer(32'h50000000,0,0,0,15,32'h12345678);
        slow = 0;
        transfer(32'h007fffe0,1,1,1,15,PATTERN);
        transfer(32'h007ffffc,1,0,1,15,PATTERN);
        repeat (3) @(negedge clk);
        if (pushes != 1 || pops != 1 || !stalls || mem_ack || bus_valid)
            $fatal(1, "side effects or idle state");
        $display("PASS: %0d beats, %0d stalled cycles, %0d FIFO push, %0d pop",
                 beats,stalls,pushes,pops);
        transfer(32'h53000024,0,0,0,1,7);
        ipl = 1;
        transfer(32'h53000024,0,0,0,1,6);
        transfer(32'h5300001c,0,0,0,1,1);
        transfer(32'h5300001c,0,1,0,8,0);
        if (!ext_irq) $fatal(1, "wrong lane acknowledged IRQ");
        transfer(32'h5300001c,0,1,0,1,0);
        if (ext_irq) $fatal(1, "acknowledge failed with level still high");
        ipl = 2;
        transfer(32'h53000024,0,0,0,1,5);
        if (!ext_irq) $fatal(1, "priority change failed to interrupt");
        transfer(32'h5300001c,0,1,0,1,0);
        ipl = 0;
        transfer(32'h53000024,0,0,0,1,7);
        if (!ext_irq) $fatal(1, "drop to zero failed to interrupt");
        transfer(32'h53000000,0,1,0,15,0);
        if (ext_irq) $fatal(1, "Capella reset register failed to clear IRQ");
        $display("Capella IRQ PASS: pending, inverted IPL, byte lane, acknowledge and reset");
        $finish;
    end
endmodule
