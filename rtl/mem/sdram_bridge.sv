// Between the machine (clk; the display's port on clk_d, the VGA's dot
// clock) and the SDRAM controller (clk_m, 96 MHz, rtl/mem/sdram.sv).
//
// - The general port, on clk: clk_m is three times clk, from the same PLL
//   (rtl/top.sv, top.sdc: one clock group), so it crosses synchronously,
//   each signal from a register on one side to a register on the other
//   (the timing tools check it). req with we, a, be, wd and len, held
//   until ack: the request crosses as a toggle (s_tog), and its fields are
//   taken on clk_m when it does (g_req a clock later). A read is of len + 1 words, each on q
//   with qv (as soon as it is here, the first, the word wanted, before the
//   others arrive: a clock may go without one), ack with the last; a
//   write's ack comes once it is done. The requester drops or changes req
//   in the clock after ack.
//
// - The display's, on clk_d (unrelated): each request crosses as a toggle,
//   through synchronisers; the address is held still until it has been
//   taken. disp_req (a clock, with disp_a), then disp_valid (a clock)
//   with the word on disp_q, which stays until the next. It has to come
//   in time for the VGA's character (rtl/video/vga.sv: five clocks):
//   disp_valid comes through a single register (it has most of a clock to
//   settle); about 115 ns from disp_req when the controller goes at once.
`default_nettype none

module sdram_bridge (
    input  wire         clk,
    input  wire         rst,
    input  wire         clk_d,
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
    output wire         disp_valid,
    output logic [31:0] disp_q,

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
    input  wire         m_dtake
);
    // ---------------------------------------------------------------------
    // The general port

    // On clk: s_i the words passed on; f_seen, f_tog a clock ago
    logic        s_tog = 0, s_busy, s_hold, s_rd, f_seen = 0;
    logic  [2:0] s_i;
    // On clk_m: s_prev, s_tog a clock ago (g_req rises the clock after the
    // fields are taken: the controller looks at g_a a clock ahead); f_n the
    // words arrived; f_tog toggles when a write is done
    logic        s_prev = 0, s_go, f_tog = 0, f_we;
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
        f_seen <= f_tog;
        if (req && !s_busy && !s_hold) begin
            s_tog <= !s_tog;
            s_busy <= 1;
            s_rd <= !we;
            s_i <= 0;
        end
        // (f_n is set to 0 on clk_m before this clock: the toggle is seen
        // in the first clk_m after the one s_tog changed at)
        if (s_busy && s_rd && s_i != f_n) begin
            q <= wbuf[s_i[1:0]];
            qv <= 1;
            s_i <= s_i + 1'b1;
            if (s_i[1:0] == len) begin
                ack <= 1;
                s_busy <= 0;
                s_hold <= 1;
            end
        end
        if (s_busy && !s_rd && f_tog != f_seen) begin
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
        s_prev <= s_tog;
        s_go <= s_tog != s_prev;
        if (s_go)
            m_greq <= 1;
        if (s_tog != s_prev) begin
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
    // The display's

    logic       d_tog = 0, v_tog = 0;
    logic [2:0] e_s = 0;
    logic [1:0] v_s = 0;

    always_ff @(posedge clk_d) begin
        if (disp_req) begin
            d_tog <= !d_tog;
            m_da <= disp_a;
        end
        v_s <= {v_s[0], v_tog};
    end
    assign disp_valid = v_s[1] != v_s[0];

    always_ff @(posedge clk_m) begin
        e_s <= {e_s[1:0], d_tog};
        if (m_dtake) begin
            disp_q <= m_q;
            v_tog <= !v_tog;
        end
    end
    assign m_dreq = e_s[2] != e_s[1];
endmodule

`default_nettype wire
