// Capella: the 603's memory port to the 6200's 32-bit board.
//
// Three targets leave here. RAM, ROM and the L2 diagnostic windows go to one
// memory port that moves a whole line at a time, the frame buffer goes to the
// video subsystem's port, and everything else is a beat on the I/O bus. A
// line never reaches the I/O bus, so a speculative fill touches no device.
//
// Memory port byte addresses (the backing store's own map):
//   0000000-03FFFFF  ROM
//   0400000-041FFFF  L2 data, one word per 64-bit slot
//   0420000-043FFFF  L2 tags, one word per slot
//   0600000-07FFFFF  the floppy's image (machine6200.sv)
//   0800000-         RAM
//
// An access nothing answers returns zero, as it does on the board, except in
// the empty expansion slots, whose bus errors the ROM looks for.
module capella #(
    parameter logic [31:0] MODEL_ID = 32'ha55a2250
) (
    input  logic         clk, reset,
    input  logic [3:0]   ram_size,      // in 8 MB units, 1 to 8

    // the CPU: a request is held until its acknowledge
    input  logic         cpu_req, cpu_we, cpu_line,
    input  logic [31:2]  cpu_addr,
    input  logic [3:0]   cpu_be,
    input  logic [255:0] cpu_wdata,
    output logic         cpu_ack, cpu_err,
    output logic [255:0] cpu_rdata,
    output logic         ext_irq,

    // backing memory, same conventions
    output logic         mem_req, mem_we, mem_line,
    output logic [26:2]  mem_addr,
    output logic [3:0]   mem_be,
    output logic [255:0] mem_wdata,
    input  logic         mem_ack,
    input  logic [255:0] mem_rdata,

    // the frame buffer at F9000000
    output logic         vram_req,
    output logic         vram_vin,      // the video-in buffers at F9300000
    input  logic         vram_ack,
    input  logic [255:0] vram_rdata,

    // the I/O bus: one beat commits with valid && ready
    output logic         bus_valid, bus_we,
    output logic [31:0]  bus_addr, bus_wdata,
    output logic [3:0]   bus_be,
    input  logic         bus_ready, bus_error,
    input  logic [31:0]  bus_rdata,

    input  logic [2:0]   ipl,
    output logic         overlay,
    // simulation and debugging: an access with no target
    output logic         unmapped
);
    typedef enum logic [2:0] { IDLE, DECODE, MEM, TAG, VRAM, BUS, DONE } state_t;
    state_t state;

    logic         we, line;
    logic [31:2]  addr;
    logic [3:0]   be;

    // ---------------------------------------------------- registered decode
    wire rom_hit = cpu_addr[31:24] == 8'hff || cpu_addr[31:28] == 4'h4;
    wire ram_hit = cpu_addr[31:26] == 6'd0 && {1'b0, cpu_addr[25:23]} < ram_size;
    wire l2_hit  = cpu_addr[31:24] == 8'h51 || cpu_addr[31:24] == 8'h52;
    logic is_rom, is_ram, is_l2d, is_l2t, is_vram, is_io, is_reg, is_id, is_err;

    wire id_slot   = addr == 30'(32'h5ffffffc >> 2);
    wire [5:3] reg_slot = addr[5:3];

    // ------------------------------------------------------------ registers
    logic [4:0] control, control_b;
    logic [2:0] previous_ipl;
    logic [31:0] reg_rdata;
    // The whole word, or its low byte, reaches a register. A word write to
    // the upper half of a 64-bit slot is taken as replicated.
    wire reg_strobe = state == DECODE && is_reg && we && (addr[2] ? be[0] : &be);
    wire reset_slot = state == DECODE && is_reg && we && reg_slot == 3'd0;
    wire [4:0] reg_wdata = mem_wdata[4:0];
    always_comb begin
        reg_rdata = 32'd0;
        if (addr[2])
            case (reg_slot)
                3'd1: reg_rdata = {27'd0, control};
                3'd2: reg_rdata = {27'd0, control_b};
                3'd3: reg_rdata = {31'd0, ext_irq};
                3'd4: reg_rdata = {29'd0, ~ipl};
                default: ;
            endcase
    end

    // Any change of the 68K interrupt level interrupts the PPC, a drop to
    // zero included. A change that meets an acknowledge survives it.
    always_ff @(posedge clk) begin
        previous_ipl <= ipl;
        if (reset || reset_slot) begin
            ext_irq <= 1'b0;
            control <= 5'd0;
            control_b <= 5'd0;
        end else begin
            if (reg_strobe && reg_slot == 3'd1) control <= reg_wdata;
            if (reg_strobe && reg_slot == 3'd2) control_b <= reg_wdata;
            if (ipl != previous_ipl) ext_irq <= 1'b1;
            else if (reg_strobe && reg_slot == 3'd3) ext_irq <= 1'b0;
        end
    end

    // ------------------------------------------------------------- the paths
    // An L2 write keeps only its enabled bytes and clears the others. Data
    // needs control = x10, tags control = 1x0, and tag slots 0 mod 4 hold
    // one bit less.
    wire l2_write_ok = is_l2d ? control[1:0] == 2'b10
                              : control[2] && !control[0];
    logic [31:0] be_mask;
    always_comb
        for (int i = 0; i < 4; i++) be_mask[8*i +: 8] = {8{be[i]}};

    assign bus_we = we;
    assign bus_addr = {addr, 2'b00};
    assign bus_be = be;
    assign bus_wdata = mem_wdata[31:0];
    assign mem_we = we;
    assign mem_line = line;

    always_ff @(posedge clk) begin
        cpu_ack <= 1'b0;
        cpu_err <= 1'b0;
        unmapped <= 1'b0;
        if (reset) begin
            state <= IDLE;
            mem_req <= 1'b0;
            vram_req <= 1'b0;
            bus_valid <= 1'b0;
            overlay <= 1'b1;
        end else case (state)
            IDLE: if (cpu_req && !cpu_ack) begin
                we <= cpu_we;
                line <= cpu_line;
                addr <= cpu_addr;
                be <= cpu_be;
                mem_be <= cpu_be;
                mem_wdata <= cpu_wdata;
                is_rom <= rom_hit && !l2_hit;
                is_ram <= ram_hit;
                is_l2d <= cpu_addr[31:24] == 8'h51;
                is_l2t <= cpu_addr[31:24] == 8'h52;
                is_vram <= cpu_addr[31:20] == 12'hf90 || cpu_addr[31:19] == 13'h1f26;
                vram_vin <= cpu_addr[21];
                is_io <= cpu_addr[31:24] == 8'h50;
                is_reg <= cpu_addr[31:24] == 8'h53;
                is_id <= cpu_addr[31:28] == 4'h5;
                // Empty PDS and NuBus space, and the comm slot.
                is_err <= (cpu_addr[31:28] >= 4'ha && cpu_addr[31:28] <= 4'he) ||
                          (cpu_addr[31:28] == 4'hf && cpu_addr[27:24] >= 4'ha &&
                           cpu_addr[27:24] != 4'hf) ||
                          (cpu_addr[31:24] == 8'h50 && cpu_addr[17:13] == 5'b00101);
                // The map of the memory port, see the top of the file.
                mem_addr <= {4'(cpu_addr[25:23]) + 4'd1, cpu_addr[22:2]};
                if (rom_hit) mem_addr <= {5'd0, cpu_addr[21:2]};
                if (l2_hit) mem_addr <= {9'h010, cpu_addr[25], cpu_addr[17:3]};
                state <= DECODE;
            end
            DECODE: begin
                state <= DONE;
                cpu_rdata <= 256'd0;
                if (addr[31:20] == 12'h410 && !we) overlay <= 1'b0;
                if (is_err) begin
                    if (!line) begin
                        cpu_ack <= 1'b1;
                        cpu_err <= 1'b1;
                        state <= IDLE;
                    end
                end else if ((is_ram && !overlay) || (is_rom && !we)) begin
                    mem_req <= 1'b1;
                    state <= MEM;
                end else if ((is_l2d || is_l2t) && !line) begin
                    if (we) begin
                        mem_be <= 4'hf;
                        mem_wdata[31:0] <= mem_wdata[31:0] & be_mask &
                            (is_l2d ? 32'hffffffff : addr[4:3] == 2'd0 ? 32'd7 : 32'd15);
                    end else begin
                        // The data word first; a tag replaces its low bits.
                        mem_addr[17] <= 1'b0;
                    end
                    if (!we || l2_write_ok) begin
                        mem_req <= 1'b1;
                        state <= MEM;
                    end
                end else if (is_vram) begin
                    vram_req <= 1'b1;
                    state <= VRAM;
                end else if (is_reg && !line) begin
                    cpu_rdata[31:0] <= reg_rdata;
                end else if (is_id && id_slot) begin
                    cpu_rdata[31:0] <= MODEL_ID;
                end else if (is_io && !line) begin
                    bus_valid <= 1'b1;
                    state <= BUS;
                end else
                    unmapped <= !is_rom;
            end
            MEM: if (mem_ack) begin
                mem_req <= 1'b0;
                cpu_rdata <= mem_rdata;
                if (is_l2t && !we && addr[2]) begin
                    mem_addr[17] <= 1'b1;
                    state <= TAG;
                end else begin
                    cpu_ack <= 1'b1;
                    state <= IDLE;
                end
            end
            TAG: begin
                mem_req <= !mem_ack;
                if (mem_ack) begin
                    cpu_rdata[3:0] <= mem_rdata[3:0];
                    cpu_ack <= 1'b1;
                    state <= IDLE;
                end
            end
            VRAM: if (vram_ack) begin
                vram_req <= 1'b0;
                cpu_rdata <= vram_rdata;
                cpu_ack <= 1'b1;
                state <= IDLE;
            end
            BUS: if (bus_ready) begin
                bus_valid <= 1'b0;
                cpu_rdata[31:0] <= bus_rdata;
                cpu_ack <= 1'b1;
                cpu_err <= bus_error;
                state <= IDLE;
            end
            default: begin
                cpu_ack <= 1'b1;
                state <= IDLE;
            end
        endcase
    end
endmodule
