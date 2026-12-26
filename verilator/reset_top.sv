// Simulation only. Keep trace taps into the pinned donor out of board RTL.
module reset_top (
    input logic clk, reset, tb_tick,
    input logic bus_ready, bus_error,
    input logic [31:0] bus_rdata,
    output logic bus_valid, bus_we, bus_rom, bus_ram, bus_line,
    output logic [31:0] bus_addr, bus_wdata,
    output logic [3:0] bus_be,
    output logic fault, overlay,
    output logic ext_irq, irq_selected,
    output logic [31:0] irq_rdata,
    output logic via_selected, via_ready, via_error,
    output logic [31:0] via_rdata,
    output logic [7:0] via_pa,
    input logic cuda_enable, cuda_power_reset, cuda_warming,
    output logic cuda_treq, cuda_cb1, cuda_cb2, cuda_host_reset_n,
    output logic cuda_i2c_scl, cuda_i2c_sda,
    output logic via_sr_active, via_sr_irq,
    output logic [7:0] via_sr_data,
    output logic [31:2] mem_addr,
    output logic [3:0] mem_be,
    output logic mem_we, mem_line,
    output logic trace_valid, trace_last, trace_fold, trace_reg_we,
    output logic [6:0] trace_reg_idx,
    output logic [63:0] trace_reg_val,
    output logic [31:0] trace_pc, trace_insn, trace_fold_insn,
    output logic exception,
    output logic [31:0] srr0, srr1, msr
);
    logic mem_req, mem_ack;
    logic via_irq, via_irq2;
    wire [2:0] ipl = via_irq2 ? 3'd2 : via_irq ? 3'd1 : 3'd0;
    logic [255:0] mem_wdata, mem_rdata;
    // The PPC and bridge have already sampled reset before Cuda warmup.
    wire host_clk = clk && !cuda_warming;

    DSPPC603 cpu (
        .clk(host_clk), .reset, .reset_pc(32'hfff00100), .ext_irq, .tb_tick,
        .mem_req, .mem_we, .mem_line, .mem_addr, .mem_be, .mem_wdata,
        .mem_ack, .mem_rdata,
        .snoop_req(1'b0), .snoop_we(1'b0), .snoop_addr('0), .snoop_ack(),
        .trace_valid, .trace_last, .trace_pc, .trace_insn, .trace_fold, .trace_fold_insn,
        .trace_reg_we, .trace_reg_idx, .trace_reg_val,
        .trace_reg2_we(), .trace_reg2_idx(), .trace_reg2_val(),
        .trace_cr(), .trace_xer(), .trace_lr(), .trace_ctr(), .trace_fpscr(), .trace_msr(),
        .trace_dreq(), .trace_dwe(), .trace_dkind(), .trace_daddr(), .trace_dbe(), .trace_dwdata(),
        .perf_cnt(), .dbg_dense(1'b0), .dbg_ev(), .dbg_rec(), .dbg_capflags()
    );

    always_ff @(posedge clk) exception <= !reset && cpu.dbg_exc;
    assign srr0 = cpu.srr0;
    assign srr1 = cpu.srr1;
    assign msr = cpu.msr;

`ifdef RESET_WITH_CUDA
    localparam WITH_CUDA = 1;
`else
    localparam WITH_CUDA = 0;
`endif

    assign via_sr_active = io.via1.sr_active;
    assign via_sr_irq = io.via1.irq_flags[2];
    assign via_sr_data = io.via1.shift_reg;
    primetime #(.WITH_CUDA(WITH_CUDA)) io (
        .clk, .reset, .bus_valid, .bus_we, .bus_addr, .bus_be, .bus_wdata,
        .selected(via_selected), .ready(via_ready), .error(via_error), .rdata(via_rdata),
        .pa_in(8'h80), .pb_in(8'h08), .ca1(1'b1), .ca2(1'b1), .cb1(1'b1), .cb2(1'b1),
        .pa_out(via_pa), .pb_out(), .cuda_enable, .cuda_power_reset,
        .cuda_treq, .cuda_cb1, .cuda_cb2, .cuda_host_reset_n, .cuda_i2c_scl, .cuda_i2c_sda,
        .irq(via_irq),
        .slots_n(8'hff), .buttons(8'h00), .scsi_irq(1'b0), .scsi_drq(1'b0),
        .sound_irq(1'b0), .irq2(via_irq2)
    );

    capella bridge (
        .clk(host_clk), .reset, .mem_req, .mem_we, .mem_line, .mem_addr, .mem_be,
        .mem_wdata, .mem_ack, .mem_rdata, .fault, .overlay,
        .ipl, .ext_irq, .irq_selected, .irq_rdata,
        .bus_valid, .bus_we, .bus_addr, .bus_be, .bus_wdata, .bus_rom, .bus_ram,
        .bus_line, .bus_ready(irq_selected || (via_selected ? via_ready : bus_ready)),
        .bus_rdata(irq_selected ? irq_rdata : via_selected ? via_rdata : bus_rdata),
        .bus_error(!irq_selected && (via_selected ? via_error : bus_error))
    );
endmodule
