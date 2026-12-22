// The cpu386 core alone in the FPGA, for its size and speed: 8 KB of block
// RAM at the top of the address space (where the reset vector is), I/O
// writes onto the LEDs. Not a useful machine, only something that keeps
// all of the core's logic.
`default_nettype none
module cpu_top (
    input  wire       ext_clk,
    input  wire       btn,
    output logic [5:0] led
);
    logic [3:0] rst_cnt = 4'd0;
    wire rst = !rst_cnt[3];
    always_ff @(posedge ext_clk)
        if (!rst_cnt[3] || btn)
            rst_cnt <= btn ? 4'd0 : rst_cnt + 4'd1;

    wire        m_req, m_we, m_io, m_code, halted;
    wire [31:0] m_addr, m_wdata;
    wire  [3:0] m_be;
    logic [31:0] m_rdata;
    logic       m_ack;

    cpu386 cpu (
        .clk(ext_clk), .rst(rst),
        .m_req(m_req), .m_we(m_we), .m_io(m_io), .m_code(m_code), .m_inta(), .m_addr(m_addr),
        .m_be(m_be),
        .m_wdata(m_wdata), .m_abort(), .m_ack(m_ack), .m_rdata(m_rdata),
        .m_ackg(1'b0), .m_ackw(1'b0),   // (no acknowledge guesses: a clock more a guess)
        .intr(1'b0), .nmi(1'b0), .halted(halted)
    );

    logic [31:0] ram [0:2047];
    always_ff @(posedge ext_clk) begin
        m_ack <= m_req && !m_ack;
        if (m_req && !m_io) begin
            for (int i = 0; i < 4; i++)
                if (m_we && m_be[i])
                    ram[m_addr[12:2]][8*i +: 8] <= m_wdata[8*i +: 8];
            m_rdata <= ram[m_addr[12:2]];
        end
        if (m_req && m_io && m_we && !m_ack)
            led <= ~m_wdata[5:0] ^ {5'd0, halted};
    end
endmodule
