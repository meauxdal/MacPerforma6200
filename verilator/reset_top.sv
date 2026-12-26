// Simulation only. Keep trace taps into the pinned donor out of board RTL.
module reset_top (
    input logic clk, reset, tb_tick,
    input logic bus_ready, bus_error,
    input logic [31:0] bus_rdata,
    output logic bus_valid, bus_we, bus_rom, bus_ram, bus_line,
    output logic [31:0] bus_addr, bus_wdata,
    output logic [3:0] bus_be,
    output logic fault, overlay,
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
    logic [255:0] mem_wdata, mem_rdata;

    DSPPC603 cpu (
        .clk, .reset, .reset_pc(32'hfff00100), .ext_irq(1'b0), .tb_tick,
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

    capella bridge (
        .clk, .reset, .mem_req, .mem_we, .mem_line, .mem_addr, .mem_be,
        .mem_wdata, .mem_ack, .mem_rdata, .fault, .overlay,
        .bus_valid, .bus_we, .bus_addr, .bus_be, .bus_wdata, .bus_rom, .bus_ram,
        .bus_line, .bus_ready, .bus_rdata, .bus_error
    );
endmodule
