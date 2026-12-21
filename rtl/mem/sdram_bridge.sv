// Between the machine (clk) and the SDRAM controller (clk_m, 96 MHz,
// rtl/mem/sdram.sv).
//
// clk_m is three times clk, from the same PLL (rtl/top.sv), and the two
// cross synchronously, timed (top.sdc: one clock group). But clk's rising
// edges are clk_m's falling ones (the PLL's divide by 3, CLKOUTD3, measured
// on the board): a crossing has half a clk_m period. So each signal crosses
// from a register on one side to a register on the other, nothing between:
// what clk_m sets that clk's logic looks at is taken into a register of
// clk's first, and what clk sets, into one of clk_m's. The words (wbuf,
// disp_q, disp_g; m_da, m_dinfo) are read only once a register so taken
// says they are there, a clock of the reader's or more after they were
// written (top.sdc gives those paths two of its clocks).
//
// - The general port, on clk. req with we, a, be, wd and len, held
//   until ack: the request crosses as a toggle (s_tog), and its fields are
//   taken on clk_m when it does (g_req a clock later). A read is of len + 1 words, each on q
//   with qv (as soon as it is here, the first, the word wanted, before the
//   others arrive: a clock may go without one), ack with the last; a
//   write's ack comes once it is done. The requester drops or changes req
//   in the clock after ack.
//
// - The display's, on clk too, crossing the same way: disp_req (a clock,
//   with disp_a and disp_info), then disp_valid (a clock) with the word on
//   disp_q and in text modes the glyph's row on disp_g, which stay until
//   the next. The VGA waits for it (its output FIFO covers the
//   wait: rtl/video/vga.sv).
`default_nettype none

module sdram_bridge (
    input  wire         clk,
    input  wire         rst,
    input  wire         clk_m,
    input  wire         rst_m,

    // The machine's side
    input  wire         req,
    input  wire         we,
    input  wire  [20:0] a,
    input  wire   [3:0] be,
    input  wire  [31:0] wd,
    input  wire   [1:0] len,
    output logic        ack,
    output logic        qv,
    output logic [31:0] q,
    input  wire         disp_req,
    input  wire  [20:0] disp_a,
    input  wire  [11:0] disp_info,      // (rtl/mem/sdram.sv's d_info)
    output wire         disp_valid,
    output logic [31:0] disp_q,
    output logic  [7:0] disp_g,         // text: the glyph's row

    // The controller's
    output logic        m_greq,
    output wire         m_gwe,
    output wire  [20:0] m_ga,
    output wire   [3:0] m_gbe,
    output wire  [31:0] m_gwd,
    output wire   [1:0] m_glen,
    input  wire         m_gqv,
    input  wire         m_gdone,
    input  wire  [31:0] m_q,
    output wire         m_dreq,
    output logic [20:0] m_da,
    output logic [11:0] m_dinfo,
    input  wire         m_dtake,
    input  wire  [31:0] m_dq
);
    // ---------------------------------------------------------------------
    // The general port

    // On clk: s_i the words passed on; f_nc, f_togc: f_n and f_tog taken;
    // f_seen, f_togc a clock ago; s_new, the request's first clock (f_nc
    // is still the last request's then)
    logic        s_tog = 0, s_busy, s_hold, s_rd, s_new, f_seen = 0, f_togc = 0;
    logic  [2:0] s_i, f_nc;
    // On clk_m: s_tc, s_tog taken; s_prev, s_tc a clock ago (g_req rises
    // the clock after the fields are taken: the controller looks at g_a a
    // clock ahead); f_n the words arrived; f_tog toggles when a write is done
    logic        s_tc = 0, s_prev = 0, s_go, f_tog = 0, f_we;
    logic  [2:0] f_n;
    logic [31:0] wbuf [4];
    logic [20:0] g_a;
    logic  [3:0] g_be;
    logic [31:0] g_wd;
    logic  [1:0] g_len;

    assign m_gwe = f_we;
    assign m_ga = g_a;
    assign m_gbe = g_be;
    assign m_gwd = g_wd;
    assign m_glen = g_len;

    always_ff @(posedge clk) begin
        ack <= 0;
        qv <= 0;
        s_hold <= 0;
        s_new <= 0;
        f_nc <= f_n;
        f_togc <= f_tog;
        f_seen <= f_togc;
        if (req && !s_busy && !s_hold) begin
            s_tog <= !s_tog;
            s_busy <= 1;
            s_new <= 1;
            s_rd <= !we;
            s_i <= 0;
        end
        // (f_n is set to 0 on clk_m a clk_m period and a half after s_tog
        // changes: f_nc has it a clock later, after s_new)
        if (s_busy && s_rd && !s_new && s_i != f_nc) begin
            q <= wbuf[s_i[1:0]];
            qv <= 1;
            s_i <= s_i + 1'b1;
            if (s_i[1:0] == len) begin
                ack <= 1;
                s_busy <= 0;
                s_hold <= 1;
            end
        end
        if (s_busy && !s_rd && f_togc != f_seen) begin
            ack <= 1;
            s_busy <= 0;
            s_hold <= 1;
        end
        if (rst) begin
            s_busy <= 0;
            ack <= 0;
            qv <= 0;
        end
    end

    always_ff @(posedge clk_m) begin
        s_tc <= s_tog;
        s_prev <= s_tc;
        s_go <= s_tc != s_prev;
        if (s_go)
            m_greq <= 1;
        if (s_tc != s_prev) begin
            f_n <= 0;
            f_we <= we;
            g_a <= a;
            g_be <= be;
            g_wd <= wd;
            g_len <= len;
        end
        if (m_gqv) begin
            wbuf[f_n[1:0]] <= m_q;
            f_n <= f_n + 1'b1;
        end
        if (m_gdone) begin
            m_greq <= 0;
            if (f_we)
                f_tog <= !f_tog;
        end
        if (rst_m) begin
            m_greq <= 0;
            s_go <= 0;
        end
    end

    // ---------------------------------------------------------------------
    // The display's: d_tog toggles with a request (on clk), m_dreq is a clock
    // of clk_m when d_tc (it, taken) has; v_tog toggles with the word (on
    // clk_m), disp_valid a clock of clk when v_togc (it, taken) has

    logic d_tog = 0, d_tc = 0, d_prev = 0, v_tog = 0, v_togc = 0, v_seen = 0;

    always_ff @(posedge clk) begin
        if (disp_req) begin
            d_tog <= !d_tog;
            m_da <= disp_a;
            m_dinfo <= disp_info;
        end
        v_togc <= v_tog;
        v_seen <= v_togc;
    end
    assign disp_valid = v_togc != v_seen;

    always_ff @(posedge clk_m) begin
        d_tc <= d_tog;
        d_prev <= d_tc;
        if (m_dtake) begin
            disp_q <= m_dq;
            disp_g <= m_q[23:16];
            v_tog <= !v_tog;
        end
    end
    assign m_dreq = d_tc != d_prev;
endmodule

`default_nettype wire
