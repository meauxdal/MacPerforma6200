// DSPPC603 memory port to a synchronous, big-endian 32-bit board bus.
// One beat commits at a rising edge with valid && ready && !error.
// The target decodes the original address (including ROM mirror bits).
module capella (
    input  logic         clk, reset,
    input  logic         mem_req, mem_we, mem_line,
    input  logic [31:2]  mem_addr,
    input  logic [3:0]   mem_be,
    input  logic [255:0] mem_wdata,
    output logic         mem_ack,
    output logic [255:0] mem_rdata,
    output logic         fault, overlay,
    input  logic [2:0]   ipl,
    output logic         ext_irq, irq_selected,
    output logic [31:0]  irq_rdata,

    output logic         bus_valid, bus_we, bus_line,
    output logic [31:0]  bus_addr,
    output logic [3:0]   bus_be,
    output logic [31:0]  bus_wdata,
    output logic         bus_rom, bus_ram,
    input  logic         bus_ready, bus_error,
    input  logic [31:0]  bus_rdata
);
    wire rom = mem_addr[31:24] == 8'hff || mem_addr[31:28] == 4'h4;
    wire ram = !overlay && mem_addr[31:23] == 9'd0;
    // Never let a speculative line fill touch a device. The target must
    // reject unimplemented word accesses, including diagnostic registers.
    wire io_word = mem_addr[31:28] == 4'h5 && !mem_line;

    logic active;
    logic [31:5] base;
    logic [4:2] word_index;
    logic [255:0] data;
    assign bus_valid = active && !reset;
    assign bus_addr = {base, word_index, 2'b00};
    assign bus_wdata = data[255:224];
    assign mem_rdata = data;

    logic [2:0] previous_ipl;
    wire [31:0] register_slot = {bus_addr[31:3], 3'b000};
    wire irq_ack_slot = register_slot == 32'h53000018;
    wire ipl_slot = register_slot == 32'h53000020;
    wire write_beat = bus_valid && bus_ready && !bus_error && bus_we;
    wire clear_irq = write_beat && irq_ack_slot && bus_addr[2] && bus_be[0];
    wire reset_irq = write_beat && register_slot == 32'h53000000;
    assign irq_selected = bus_valid && (irq_ack_slot || ipl_slot);
    assign irq_rdata = bus_addr[2] ? {29'd0, ipl_slot ? ~ipl : {2'b0, ext_irq}} : 32'd0;

    // The PPC sees a latched interrupt on every 68k IPL change, including
    // a drop to zero. A new change survives a simultaneous acknowledge.
    always_ff @(posedge clk) begin
        previous_ipl <= ipl;
        if (reset || reset_irq)
            ext_irq <= 1'b0;
        else if (ipl != previous_ipl)
            ext_irq <= 1'b1;
        else if (clear_irq)
            ext_irq <= 1'b0;
    end

    always_ff @(posedge clk) begin
        mem_ack <= 1'b0;
        if (reset) begin
            active <= 1'b0;
            fault <= 1'b0;
            overlay <= 1'b1;
        end else if (active) begin
            if (bus_ready) begin
                if (bus_error) begin
                    active <= 1'b0;
                    fault <= 1'b1;
                end else begin
                    // Shifting puts a single read in [31:0] and the first
                    // word of a completed line in [255:224].
                    data <= {data[223:0], bus_rdata};
                    if (bus_addr[31:20] == 12'h410)
                        overlay <= 1'b0;
                    if (!bus_line || word_index == 3'd7) begin
                        active <= 1'b0;
                        mem_ack <= 1'b1;
                    end else begin
                        word_index <= word_index + 3'd1;
                    end
                end
            end
        end else if (mem_req && !mem_ack && !fault) begin
            if (ram || (rom && !mem_we) || io_word) begin
                active <= 1'b1;
                bus_rom <= rom;
                bus_ram <= ram;
                bus_we <= mem_we;
                bus_line <= mem_line;
                base <= mem_addr[31:5];
                // A fill can name any word within its line.
                word_index <= mem_line ? 3'd0 : mem_addr[4:2];
                bus_be <= mem_line ? 4'hf : mem_be;
                data <= mem_line ? mem_wdata : {mem_wdata[31:0], 224'd0};
            end else begin
                // Bring-up stop, pending a CPU machine-check interface.
                fault <= 1'b1;
            end
        end
    end
endmodule
