// The VGA DAC's palette, 256 x 18 bits, in one block RAM (Gowin DPX9B,
// given explicitly): port A the CPU's side (clk: a write, or else a read
// of a_a, its word on a_q the clock after), port B the output's (clk_o: a
// read of b_a, on b_q the clock after). In LUT RAM it was 64 RAM16 cells
// (some 400 of the logic) and their read multiplexers. Verilator: a plain
// model.
`default_nettype none

module vga_dac (
    input  wire         clk,
    input  wire         a_we,
    input  wire   [7:0] a_a,
    input  wire  [17:0] a_d,
    output wire  [17:0] a_q,
    input  wire         clk_o,
    input  wire   [7:0] b_a,
    output wire  [17:0] b_q
);
`ifdef VERILATOR
    logic [17:0] m [0:255];
    logic [17:0] qa, qb;
    always_ff @(posedge clk) begin
        if (a_we) begin
            m[a_a] <= a_d;
            qa <= a_d;                  // (the block RAM's normal write mode)
        end else
            qa <= m[a_a];
    end
    always_ff @(posedge clk_o)
        qb <= m[b_a];
    assign a_q = qa;
    assign b_q = qb;
`else
    DPX9B #(
        .READ_MODE0(1'b0), .READ_MODE1(1'b0),
        .WRITE_MODE0(2'b00), .WRITE_MODE1(2'b00),
        .BIT_WIDTH_0(18), .BIT_WIDTH_1(18),
        .BLK_SEL_0(3'b000), .BLK_SEL_1(3'b000),
        .RESET_MODE("SYNC")
    ) ram (
        .DOA(a_q), .DOB(b_q), .DIA(a_d), .DIB(18'd0),
        .BLKSELA(3'b000), .BLKSELB(3'b000),
        .ADA({2'b00, a_a, 4'b0011}), .ADB({2'b00, b_a, 4'b0000}),
        .WREA(a_we), .WREB(1'b0), .CLKA(clk), .CLKB(clk_o),
        .CEA(1'b1), .CEB(1'b1), .OCEA(1'b1), .OCEB(1'b1),
        .RESETA(1'b0), .RESETB(1'b0)
    );
`endif
endmodule

`default_nettype wire
