// The VGA output FIFO's memory, 64 x 13 bits, in one block RAM (a Gowin
// SDPB, given explicitly): written on clk_d (we: w_d at w_a), read on clk_o
// (re: the word at r_a on r_q the clock after, held otherwise). In LUT RAM
// it was 64 RAM16 cells, some 400 of the logic. Verilator: a plain model.
`default_nettype none

module vga_fifo_ram (
    input  wire         clk_d,
    input  wire         we,
    input  wire   [5:0] w_a,
    input  wire  [12:0] w_d,
    input  wire         clk_o,
    input  wire         re,
    input  wire   [5:0] r_a,
    output wire  [12:0] r_q
);
`ifdef VERILATOR
    logic [12:0] m [0:63];
    logic [12:0] q;
    always_ff @(posedge clk_d)
        if (we)
            m[w_a] <= w_d;
    always_ff @(posedge clk_o)
        if (re)
            q <= m[r_a];
    assign r_q = q;
`else
    wire [31:0] dout;
    SDPB #(
        .READ_MODE(1'b0), .BIT_WIDTH_0(16), .BIT_WIDTH_1(16),
        .BLK_SEL_0(3'b000), .BLK_SEL_1(3'b000), .RESET_MODE("SYNC")
    ) ram (
        .DO(dout), .DI({19'd0, w_d}), .BLKSELA(3'b000), .BLKSELB(3'b000),
        .ADA({4'b0000, w_a, 4'b0011}), .ADB({4'b0000, r_a, 4'b0000}),
        .CLKA(clk_d), .CLKB(clk_o), .CEA(we), .CEB(re), .OCE(1'b1),
        .RESETA(1'b0), .RESETB(1'b0)
    );
    assign r_q = dout[12:0];
`endif
endmodule

`default_nettype wire
