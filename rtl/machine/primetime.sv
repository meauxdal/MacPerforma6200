// PrimeTime III VIA windows. Capella holds the beat through ready.
module primetime #(
    parameter WITH_CUDA = 0
) (
    input logic clk, reset,
    input logic bus_valid, bus_we,
    input logic [31:0] bus_addr, bus_wdata,
    input logic [3:0] bus_be,
    output logic selected, ready, error,
    output logic [31:0] rdata,
    input logic [7:0] pa_in, pb_in,
    input logic ca1, ca2, cb1, cb2,
    output logic [7:0] pa_out, pb_out,
    input logic cuda_enable, cuda_power_reset,
    output logic cuda_treq, cuda_cb1, cuda_cb2, cuda_host_reset_n,
    output logic cuda_i2c_scl, cuda_i2c_sda,
    output logic irq,
    input logic [7:0] slots_n, buttons,
    input logic scsi_irq, scsi_drq, sound_irq,
    output logic irq2
);
    // 75 MHz * 1632 / 78125 = twice the 783.36 kHz E clock.
    logic [16:0] phase;
    logic high;
    wire edge_en = phase >= 17'd76493;
    wire rising = edge_en && !high;
    wire falling = edge_en && high;
    always_ff @(posedge clk) begin
        if (reset) begin
            phase <= 0;
            high <= 0;
        end else begin
            phase <= edge_en ? phase - 17'd76493 : phase + 17'd1632;
            if (edge_en) high <= !high;
        end
    end

    logic [7:0] din, pseudo_data;
    wire [7:0] dout;
    wire window = !reset && bus_valid && bus_addr[31:24] == 8'h50;
    wire sel1 = window && bus_addr[17:13] == 0;
    wire sel2 = window && bus_addr[17:13] == 1;
    assign selected = sel1 || sel2;
    wire [3:0] regnum = bus_addr[12:9];
    wire unsupported = regnum == 4 || regnum == 5 || regnum == 6 ||
                       regnum == 7 || regnum == 9 || regnum == 10;
    always @* begin
        error = sel2 && unsupported;
        case (bus_be)
            4'h8: din = bus_wdata[31:24];
            4'h4: din = bus_wdata[23:16];
            4'h2: din = bus_wdata[15:8];
            4'h1: din = bus_wdata[7:0];
            default: begin
                din = 0;
                // The PPC ROM polls VIA1 IFR with a word read. The VIA
                // register value is replicated on all lanes of one beat.
                error = selected && !(sel1 && !bus_we && bus_be == 4'hf);
            end
        endcase
    end

    // The donor registers its read data on the strobe edge. Return it
    // during the following cycle, before another E edge can occur.
    logic response;
    wire strobe = sel1 && !error && falling;
    wire via_write = strobe && bus_we;
    wire via_read = strobe && !bus_we;
    always_ff @(posedge clk) response <= strobe;
    assign ready = sel2 || (sel1 && (response || error));
    assign rdata = {4{sel2 ? pseudo_data : dout}};

    // VIA2 is a pseudo-VIA, independent of E. Model the port, button and
    // interrupt registers used by the Quadra-derived I/O controller.
    logic [7:0] orb, ddra, ddrb, acr, pcr, latched;
    logic [6:0] enables, pending, previous;
    wire [6:0] sources = {2'b00, sound_irq, scsi_irq, 1'b0,
                          (slots_n & 8'h79) != 8'h79, scsi_drq};
    wire [6:0] flags = pending | {1'b0, |latched, 5'b0};
    assign irq2 = |(flags & enables);
    wire write2 = sel2 && bus_we && !error;
    wire [6:0] clear = write2 && regnum == 13 ? din[6:0] : 7'd0;
    wire [7:0] clear_buttons = write2 && regnum == 8 ? din : 8'd0;
    always_ff @(posedge clk) begin
        if (reset) begin
            orb <= 0;
            ddra <= 0;
            ddrb <= 0;
            acr <= 0;
            pcr <= 0;
            latched <= 8'h01; // PrimeTime III volume-down reset latch
            enables <= 0;
            previous <= 0;
            pending <= 0;
        end else begin
            previous <= sources;
            // A fresh edge wins over simultaneous write-one-to-clear.
            pending <= (pending & ~clear & {6'h3f, scsi_drq}) | (sources & ~previous);
            latched <= (latched & ~clear_buttons) | buttons;
            if (write2) begin
                case (regnum)
                    0: orb <= din;
                    2: ddrb <= din;
                    3: ddra <= din;
                    11: acr <= din;
                    12: pcr <= din;
                    14: enables <= din[7] ? enables | (din[6:0] & 7'h3b)
                                         : enables & ~din[6:0];
                    default: ;
                endcase
            end
        end
    end
    always @* begin
        case (regnum)
            0: pseudo_data = orb & ddrb;
            1, 15: pseudo_data = slots_n;
            2: pseudo_data = ddrb;
            3: pseudo_data = ddra;
            8: pseudo_data = latched;
            11: pseudo_data = acr;
            12: pseudo_data = pcr;
            13: pseudo_data = {irq2, flags};
            14: pseudo_data = {1'b1, enables};
            default: pseudo_data = 0;
        endcase
    end

    wire [7:0] pb_drive;
    wire cb2_out, cb2_drive;
    wire tip = !pb_drive[5] || pb_out[5];
    wire tack = !pb_drive[4] || pb_out[4];
    wire use_cuda = WITH_CUDA && cuda_enable;
    if (WITH_CUDA) begin : cuda_host
        wire sda_release;
        cuda_link cuda (
            .clk, .reset(cuda_power_reset || !cuda_enable), .tip, .tack,
            .via_data_release(!cb2_drive || cb2_out),
            .treq(cuda_treq), .via_clock(cuda_cb1), .via_data(cuda_cb2),
            .host_reset_n(cuda_host_reset_n),
            .i2c_sda_release(sda_release), .i2c_scl(cuda_i2c_scl), .i2c_sda(cuda_i2c_sda)
        );
        dfac2_i2c dfac (
            .clk, .reset(cuda_power_reset || !cuda_enable),
            .scl(cuda_i2c_scl), .sda(cuda_i2c_sda), .sda_release
        );
    end else begin : no_cuda
        assign {cuda_treq, cuda_cb1, cuda_cb2, cuda_host_reset_n} = 4'b1111;
        assign {cuda_i2c_scl, cuda_i2c_sda} = 2'b11;
    end

    via6522 via1 (
        .clock(clk), .reset, .rising, .falling, .timer_tick(falling),
        .addr(bus_addr[12:9]), .wen(via_write), .ren(via_read),
        .data_in(din), .data_out(dout), .phi2_ref(),
        .port_a_i(pa_in), .port_a_o(pa_out), .port_a_t(),
        .port_b_i(use_cuda ? {pb_in[7:6], tip, tack, cuda_treq, pb_in[2:0]} : pb_in),
        .port_b_o(pb_out), .port_b_t(pb_drive),
        .ca1_i(ca1), .ca2_i(ca2), .ca2_o(), .ca2_t(),
        .cb1_i(use_cuda ? cuda_cb1 : cb1), .cb1_o(), .cb1_t(),
        .cb2_i(use_cuda ? cuda_cb2 : cb2), .cb2_o(cb2_out), .cb2_t(cb2_drive),
        .ca2_lvl_i(1'b0), .cb2_lvl_i(1'b0), .irq, .dbg_irq_state(),
        .sr_active(), .sr_ext_complete(1'b0), .sr_ext_load(1'b0), .sr_ext_data(8'd0)
    );
endmodule
