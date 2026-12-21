// The CPU's opcode dispatch table (tools/uasm.py: optab.hex), 512 x 16 bits,
// read at two addresses each clock: a registered read on each port, as an
// inferred ROM's. On the board one Gowin DPB, given explicitly: inferred,
// a second read of the table (or a copy of it) became a second block ROM
// that left the dispatch wrong on the board. Verilator: a plain model.
`default_nettype none

module optab_rom #(
    parameter string OPTAB = "optab.hex"
) (
    input  wire         clk,
    input  wire   [8:0] a_a,
    input  wire   [8:0] b_a,
    output wire  [15:0] a_q,
    output wire  [15:0] b_q
);
`ifdef VERILATOR
    logic [15:0] m [0:511];
    initial $readmemh(OPTAB, m);
    logic [15:0] qa, qb;
    always_ff @(posedge clk) begin
        qa <= m[a_a];
        qb <= m[b_a];
    end
    assign a_q = qa;
    assign b_q = qb;
`else
    DPB #(
        .READ_MODE0(1'b0), .READ_MODE1(1'b0),
        .WRITE_MODE0(2'b00), .WRITE_MODE1(2'b00),
        .BIT_WIDTH_0(16), .BIT_WIDTH_1(16),
        .BLK_SEL_0(3'b000), .BLK_SEL_1(3'b000),
        `include "optab_init.svh"
        .RESET_MODE("SYNC")
    ) rom (
        .DOA(a_q), .DOB(b_q), .DIA(16'd0), .DIB(16'd0),
        .BLKSELA(3'b000), .BLKSELB(3'b000),
        .ADA({1'b0, a_a, 4'b0000}), .ADB({1'b0, b_a, 4'b0000}),
        .WREA(1'b0), .WREB(1'b0), .CLKA(clk), .CLKB(clk),
        .CEA(1'b1), .CEB(1'b1), .OCEA(1'b1), .OCEB(1'b1),
        .RESETA(1'b0), .RESETB(1'b0)
    );
`endif
endmodule

`default_nettype wire
