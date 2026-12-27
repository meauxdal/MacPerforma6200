// Cuda and its two wires to the machine: VIA1's shift register and I2C.
// The MCU, its GPIO wiring and the ADB devices are the LC 475's.
module cuda_link #(
    parameter integer CLK_HZ = 75_000_000,
    parameter HOST_STORAGE = 1,
    parameter ROM_FILE = "cuda341s0788.hex"
) (
    input  logic clk, reset,            // power-on, not the machine's reset
    input  logic start,                 // the menu's reset
    input  logic tip, tack, via_data_release,
    output logic treq, via_clock, via_data,
    output logic host_reset_n, nmi_n,
    input  logic i2c_sda_release,
    output logic i2c_scl, i2c_sda,
    // the host: clock, PRAM image, input devices
    input  logic [32:0] timestamp,
    input  logic        pram_h_we,
    input  logic [6:0]  pram_h_addr,
    input  logic [15:0] pram_h_wdata,
    output logic [15:0] pram_h_rdata,
    output logic        pram_wr_stb, storage_ready,
    input  logic [10:0] ps2_key,
    input  logic [24:0] ps2_mouse
);
    logic adb_line, adb_release;
    // The lines from outside pass a register, a clock's delay on signals
    // that move in microseconds.
    logic tip_q, tack_q, data_q, sda_q, adb_q;
    always_ff @(posedge clk)
        {tip_q, tack_q, data_q, sda_q, adb_q} <= reset ? 5'h1f :
            {tip, tack, via_data_release, i2c_sda_release, adb_release};
    // The menu's reset is also the power key: after Shut Down, Cuda keeps the
    // Mac off until that key. It is held until the power is on, so a Cuda that
    // is running never sees it. A core just loaded starts by itself: its key
    // is held until Cuda has started the Mac.
    logic main_power, wake;
    wire started = main_power && storage_ready;
    always_ff @(posedge clk)
        wake <= reset || start || (wake && !started);
    wire key_n = !wake || started;
    cuda_board #(.CLK_HZ(CLK_HZ), .HOST_STORAGE(HOST_STORAGE), .ROM_FILE(ROM_FILE)) board (
        .clk, .power_reset_n(!reset), .ce(1'b1),
        .timestamp, .pram_h_we, .pram_h_addr, .pram_h_wdata, .pram_h_rdata,
        .pram_wr_stb, .storage_ready, .main_power,
        .tip(tip_q), .tack(tack_q), .via_data_release(data_q),
        .adb_device_release(adb_q), .adb_power_n(key_n), .fast_reset_n(1'b1),
        .external_reset_n(1'b1), .external_nmi_n(1'b1), .iic_data_release(sda_q),
        .adb_line, .treq, .via_clock, .via_data, .reset_n(host_reset_n), .nmi_n,
        .iic_data(i2c_sda), .iic_clock(i2c_scl)
    );
    adb_device #(.CLK_HZ(CLK_HZ)) adb (
        .clk, .reset, .host_line(adb_line), .dev_line(adb_release),
        .ps2_key, .ps2_mouse, .debug_mouse(), .debug_mouse_listen()
    );
endmodule
