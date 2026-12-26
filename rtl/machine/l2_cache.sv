// A second-level cache in front of main memory, for the 256 KB of SRAM on
// the 6200's ROM module. Direct mapped, 32-byte lines, write-through: main
// memory is always up to date, so nothing is lost by clearing the tags, which
// happens on every reset. Everything that reaches memory passes here.
//
// A read that hits is answered three clocks after its request. A write goes
// to memory at once and updates the line if it is here; a whole line, which
// is what the CPU's data cache writes back, is entered as well. A missed
// single word is not entered: those are uncached accesses.
module l2_cache #(
    parameter integer LINES_LOG2 = 12   // 4096 lines, 128 KB
) (
    input  logic         clk, reset,

    // from the machine: held until the acknowledge, lines from the top
    input  logic         req, we, line,
    input  logic [26:2]  addr,
    input  logic [3:0]   be,
    input  logic [255:0] wdata,
    output logic         ack,
    output logic [255:0] rdata,

    output logic         mem_req, mem_we, mem_line,
    output logic [26:2]  mem_addr,
    output logic [3:0]   mem_be,
    output logic [255:0] mem_wdata,
    input  logic         mem_ack,
    input  logic [255:0] mem_rdata
);
    localparam integer TAG_BITS = 27 - 5 - LINES_LOG2;
    typedef enum logic [2:0] { CLEAR, IDLE, LOOK, COMPARE, MISS, WRITE } state_t;
    state_t state;

    // ------------------------------------------------------------- storage
    logic [LINES_LOG2-1:0] sweep;
    logic [LINES_LOG2-1:0] index;
    logic                  tag_we;
    logic [TAG_BITS:0]     tag_d, tag_q;        // valid bit on top
    logic [7:0]            word_we;
    logic [3:0]            byte_we;
    logic [255:0]          data_d, data_q;
    (* ramstyle = "M10K, no_rw_check" *) logic [TAG_BITS:0] tags [0:(1<<LINES_LOG2)-1];
    always_ff @(posedge clk) begin
        if (tag_we) tags[index] <= tag_d;
        tag_q <= tags[index];
    end
    genvar g;
    generate for (g = 0; g < 32; g = g + 1) begin : bytes
        // byte 0 is bits 7:0; words count from the top
        (* ramstyle = "M10K, no_rw_check" *) logic [7:0] ram [0:(1<<LINES_LOG2)-1];
        always_ff @(posedge clk) begin
            if (word_we[7 - g / 4] && byte_we[g % 4]) ram[index] <= data_d[8*g +: 8];
            data_q[8*g +: 8] <= ram[index];
        end
    end endgenerate

    // The request is copied first, which keeps the RAMs' address paths short.
    logic [26:2]  a;
    logic         r_we, r_line;
    logic [255:0] picked;
    wire [TAG_BITS-1:0] tag = a[26 -: TAG_BITS];
    assign mem_we = r_we;
    assign mem_line = r_line;
    assign mem_addr = a;

    always_comb begin
        picked = data_q;
        if (!r_line) picked[31:0] = data_q[255 - 32*a[4:2] -: 32];
    end

    always_ff @(posedge clk) begin
        ack <= 1'b0;
        tag_we <= 1'b0;
        word_we <= 8'd0;
        case (state)
            CLEAR: begin
                tag_we <= 1'b1;
                tag_d <= '0;
                index <= sweep;
                sweep <= sweep + 1'b1;
                if (&sweep) state <= IDLE;
            end
            IDLE: if (req && !ack) begin
                a <= addr;
                index <= addr[5 +: LINES_LOG2];
                r_we <= we;
                r_line <= line;
                mem_be <= be;
                mem_wdata <= wdata;
                mem_req <= we;
                state <= LOOK;
            end
            LOOK: state <= COMPARE;             // the RAMs take the address
            COMPARE: begin
                rdata <= picked;
                if (r_we) begin
                    state <= WRITE;
                    if (mem_ack) mem_req <= 1'b0;
                    if (r_line || tag_q == {1'b1, tag}) begin
                        word_we <= r_line ? 8'hff : 8'd1 << a[4:2];
                        byte_we <= r_line ? 4'hf : mem_be;
                        data_d <= r_line ? mem_wdata : {8{mem_wdata[31:0]}};
                    end
                    tag_we <= r_line;
                    tag_d <= {1'b1, tag};
                end else if (tag_q == {1'b1, tag}) begin
                    ack <= 1'b1;
                    state <= IDLE;
                end else begin
                    mem_req <= 1'b1;
                    state <= MISS;
                end
            end
            MISS: if (mem_ack) begin
                mem_req <= 1'b0;
                rdata <= mem_rdata;
                ack <= 1'b1;
                word_we <= {8{r_line}};
                byte_we <= 4'hf;
                data_d <= mem_rdata;
                tag_we <= r_line;
                tag_d <= {1'b1, tag};
                state <= IDLE;
            end
            WRITE: begin
                if (mem_ack) mem_req <= 1'b0;
                if (!mem_req || mem_ack) begin
                    ack <= 1'b1;
                    state <= IDLE;
                end
            end
            default: state <= CLEAR;
        endcase
        if (state == LOOK && mem_ack) mem_req <= 1'b0;
        if (reset) begin
            // An access under way is dropped; memory finishes it by itself.
            state <= CLEAR;
            sweep <= '0;
            mem_req <= 1'b0;
            ack <= 1'b0;
        end
    end
endmodule
