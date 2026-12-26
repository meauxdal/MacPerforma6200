// Cuda's host link at the 75 MHz machine clock. ADB is idle.
module cuda_link #(
    parameter ROM_FILE = "cuda341s0788.hex"
) (
    input logic clk, reset,
    input logic tip, tack, via_data_release,
    output logic treq, via_clock, via_data, host_reset_n,
    input logic i2c_sda_release,
    output logic i2c_scl, i2c_sda
);
    cuda_board #(.CLK_HZ(75_000_000), .HOST_STORAGE(0), .ROM_FILE(ROM_FILE)) board (
        .clk, .power_reset_n(!reset), .ce(1'b1),
        .timestamp(33'd0), .pram_h_we(1'b0), .pram_h_addr(7'd0),
        .pram_h_wdata(16'd0), .pram_h_rdata(), .pram_wr_stb(), .storage_ready(),
        .tip, .tack, .via_data_release,
        .adb_device_release(1'b1), .adb_power_n(1'b1), .fast_reset_n(1'b1),
        .external_reset_n(1'b1), .external_nmi_n(1'b1), .iic_data_release(i2c_sda_release),
        .adb_line(), .treq, .via_clock, .via_data, .reset_n(host_reset_n), .nmi_n(),
        .iic_data(i2c_sda), .iic_clock(i2c_scl)
    );
endmodule
