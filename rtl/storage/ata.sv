// The F108's ATA interface and the interrupt status register beside it, on
// the 32-bit board bus. Behaviour after MAME's f108.cpp and iosb.cpp:
//
//   50F1A000-1F  ATA CS0, one register per word on bits 31:16. The two
//                bytes are swapped, so 8-bit registers are at bits 31:24.
//                A full-word access to offset 0 makes two data cycles.
//   50F1A020-3F  ATA CS1, likewise
//   50F1A040-4B  cycle timing: active count at +5, recovery count at +9
//   50F1A100-03  interrupt status: bit 7 any, 6 VBL, 5 ATA, 1:0 enables
//                (stored only), the same on both halfwords
//
// Cycles take the programmed active and recovery counts in 15.6672 MHz
// ticks plus MAME's measured bus overhead. With `fast` high they take as
// little time as the drive needs.
module ata #(
    parameter CLK_HZ = 75_000_000,
    parameter TICK_HZ = 15_667_200,
    parameter DIAG_US = 200
) (
    input  logic        clk, reset,
    input  logic        fast,
    input  logic        bus_valid, bus_we,
    input  logic [31:0] bus_addr, bus_wdata,
    input  logic [3:0]  bus_be,
    output logic        selected, ready, error,
    output logic [31:0] rdata,
    input  logic        vbl_irq,        // VBL interrupt level, active high
    output logic        ata_irq,        // level, active high
    input  logic        img_mounted, img_readonly,
    input  logic [63:0] img_size,
    output logic [31:0] sd_lba,
    output logic [5:0]  sd_blk_cnt,
    output logic        sd_rd, sd_wr,
    input  logic        sd_ack,
    input  logic [12:0] sd_buff_addr,
    input  logic [15:0] sd_buff_dout,
    output logic [15:0] sd_buff_din,
    input  logic        sd_buff_wr
);
    localparam integer CLK_KHZ = CLK_HZ / 1000;
    localparam [6:0] WAIT_READ = 7'(500 * CLK_KHZ / 1_000_000);
    localparam [6:0] WAIT_WRITE = 7'(393 * CLK_KHZ / 1_000_000);
    localparam [6:0] WAIT_IRQREG = 7'(525 * CLK_KHZ / 1_000_000);
    localparam [6:0] WAIT_TIMING = 7'(690 * CLK_KHZ / 1_000_000);
    localparam [23:0] TICK_INC = 24'((64'(TICK_HZ) << 24) / 64'(CLK_HZ));
    // The drive's read data follows a data access after four clocks
    localparam [2:0] SETTLE = 3'd5;

    wire in_page = bus_addr[31:12] == 20'h50f1a;
    wire hit_cs = bus_addr[11:6] == 6'd0;
    wire hit_tim = bus_addr[11:4] == 8'h04 && bus_addr[3:2] != 2'd3;
    wire hit_int = bus_addr[11:2] == 10'h040;
    assign selected = in_page && (hit_cs || hit_tim || hit_int);
    assign error = 1'b0;

    typedef enum logic [2:0] {
        B_IDLE, B_WAIT, B_RECOVER, B_ACTIVE, B_CYCLE, B_END
    } bstate_t;
    bstate_t st;
    logic        we, is_tim, is_int, wide, second, drive_cyc;
    logic [3:0]  be, areg;
    logic [1:0]  tsel;
    logic [31:0] wd;
    logic [6:0]  wait_cnt;
    logic [2:0]  settle;
    logic [5:0]  t_active;
    logic [3:0]  t_recovery;
    logic [1:0]  enables;
    logic [23:0] phase;
    logic [6:0]  active_cnt;
    logic [4:0]  recover_cnt;
    wire  [24:0] phase_sum = {1'b0, phase} + {1'b0, TICK_INC};
    wire         tick = phase_sum[24];
    wire  [6:0]  active_ticks = (t_active < 6'd2) ? {1'b1, t_active} :
                                                    {1'b0, t_active};
    wire  [4:0]  recover_ticks = (t_recovery == 0) ? 5'd16 :
                                 (t_recovery < 4'd3) ? 5'd3 :
                                                       {1'b0, t_recovery};

    logic        stb, vbl_q;
    logic [15:0] acc_wdata;
    wire  [15:0] acc_rdata;
    wire  [15:0] acc_swap = {acc_rdata[7:0], acc_rdata[15:8]};
    wire  [7:0]  int_status = {vbl_q || ata_irq, vbl_q, ata_irq, 3'd0, enables};
    assign acc_wdata = second ? {wd[7:0], wd[15:8]} : {wd[23:16], wd[31:24]};
    assign stb = st == B_CYCLE;

    always_ff @(posedge clk) begin
        ready <= 0;
        vbl_q <= vbl_irq;
        phase <= phase_sum[23:0];
        if (tick && st != B_ACTIVE && recover_cnt != 0)
            recover_cnt <= recover_cnt - 5'd1;
        if (settle != 0) settle <= settle - 3'd1;

        case (st)
            B_IDLE: if (bus_valid && selected && !ready) begin
                we <= bus_we;
                be <= bus_be;
                wd <= bus_wdata;
                areg <= bus_addr[5:2];
                tsel <= bus_addr[3:2];
                is_tim <= hit_tim;
                is_int <= hit_int;
                // Only bits 31:16 are wired, except for whole data words
                drive_cyc <= hit_cs && bus_be[3:2] != 0;
                wide <= hit_cs && bus_addr[5:2] == 0 && (&bus_be);
                second <= 0;
                rdata <= 0;
                settle <= SETTLE;
                wait_cnt <= fast ? 7'd0 :
                            hit_int ? WAIT_IRQREG :
                            hit_tim ? WAIT_TIMING :
                            bus_we ? WAIT_WRITE : WAIT_READ;
                st <= B_WAIT;
            end
            B_WAIT: begin
                if (wait_cnt != 0) wait_cnt <= wait_cnt - 7'd1;
                else st <= drive_cyc ? B_RECOVER : B_END;
            end
            B_RECOVER: if (recover_cnt == 0 || fast) begin
                recover_cnt <= 0;
                active_cnt <= active_ticks;
                phase <= 0;
                st <= B_ACTIVE;
            end
            B_ACTIVE: begin
                if (tick && active_cnt != 0) active_cnt <= active_cnt - 7'd1;
                if ((active_cnt == 0 || fast) && settle == 0) st <= B_CYCLE;
            end
            // One clock: the drive sees the access, read data is taken
            B_CYCLE: begin
                if (second) rdata[15:0] <= acc_swap;
                else rdata[31:16] <= acc_swap;
                recover_cnt <= recover_ticks;
                settle <= SETTLE;
                second <= 1;
                if (wide && !second) st <= B_RECOVER;
                else begin
                    ready <= 1;
                    st <= B_IDLE;
                end
            end
            default: begin                      // B_END: our own registers
                if (is_int) rdata <= {2{8'hff, int_status}};
                if (is_tim) case (tsel)
                    2'd0: rdata <= {2{8'hff, 8'h20}};
                    2'd1: rdata <= {2{8'hff, 2'b00, t_active}};
                    default: rdata <= {2{8'hff, 4'h0, t_recovery}};
                endcase
                if (we) begin
                    if (is_int && be[2]) enables <= wd[17:16];
                    if (is_int && be[0]) enables <= wd[1:0];
                    if (is_tim && tsel == 2'd1) begin
                        if (be[2]) t_active <= wd[21:16];
                        if (be[0]) t_active <= wd[5:0];
                    end
                    if (is_tim && tsel == 2'd2) begin
                        if (be[2]) t_recovery <= wd[19:16];
                        if (be[0]) t_recovery <= wd[3:0];
                    end
                end
                ready <= 1;
                st <= B_IDLE;
            end
        endcase

        if (reset) begin
            st <= B_IDLE;
            ready <= 0;
            t_active <= 0;
            t_recovery <= 0;
            enables <= 0;
            recover_cnt <= 0;
        end
    end

    wire unused = &{1'b0, bus_addr[1:0], be[3], be[1]};

    ata_disk #(.CLK_HZ(CLK_HZ), .DIAG_US(DIAG_US)) disk (
        .clk(clk), .reset(reset),
        .acc_reg(areg), .acc_stb(stb), .acc_we(we),
        .acc_wdata(acc_wdata), .acc_rdata(acc_rdata), .irq(ata_irq),
        .img_mounted(img_mounted), .img_readonly(img_readonly),
        .img_size(img_size),
        .sd_lba(sd_lba), .sd_blk_cnt(sd_blk_cnt),
        .sd_rd(sd_rd), .sd_wr(sd_wr), .sd_ack(sd_ack),
        .sd_buff_addr(sd_buff_addr), .sd_buff_dout(sd_buff_dout),
        .sd_buff_din(sd_buff_din), .sd_buff_wr(sd_buff_wr)
    );
endmodule
