// SDRAM controller for the GW2AR-18's embedded 64 Mbit SDRAM (2M x 32:
// 4 banks x 2048 rows x 256 columns) on its own clock, clk: 100.8 MHz from
// pll_main (rtl/top.sv). Single-word READs and WRITEs (burst length 1), CAS
// latency 2 (which the chip is rated for up to 100 MHz: 0.8% beyond).
//
// The machine reaches it through rtl/mem/sdram_bridge.sv; here every port
// is on clk.
//
// Pins: the command, address, DQM and write data registers here (in the
// fabric: the DQ pins' I/O cells have their IDDRs) go to the pins on clk,
// and the SDRAM's clock pin is clk itself (top.sv, as m20's): it takes a
// command a clock after it leaves. Its read data comes back through an
// IODELAY and an IDDR in each DQ pin's I/O cell (top.sv): the IDDR's rising
// edge sample (sd_q0) and the falling edge's after it (sd_q1) come at the
// next rising edge, and dq takes one of them a clock later. Where to
// sample was measured on the board (a sweep of h, below, from 2 to 13):
// the READ's word is there at h = 6 and 7, not at 5 or 8 (with no delay
// in the IODELAYs); H = 7 is what the sweep chose and the board runs with.
//
// One command is decided each clock (it is on the pins the clock after).
// Two ports:
//
// - The display's: the VGA fetches one word a character (on average every
//   30 clocks or so: its output FIFO paces it). d_req (a clock, with d_a and
//   d_info) asks for it, d_take comes when the word is on d_q; in text modes
//   (d_info) the glyph's row is read next, from the character code and
//   attribute in that word, and d_take comes when it is on q. Each read
//   goes first: ACTIVE at once (bank 3 is closed then), READ two clocks
//   later, PRECHARGE when tRAS lets it; the word 2 + H / 2 + 1 clocks after
//   the READ.
//
// - The general one (CPU memory, the VGA's memory for the CPU, DMA, the ROM
//   loader): g_req with g_we, g_a, g_be, g_wd and g_len held until g_done
//   (g_req falls the clock after it; g_a is there a clock before g_req:
//   hit_r, b3_r and the like are registered from it). A read is of g_len + 1 words (1-4)
//   from g_a, the column counting up within g_a's group of four (a cache
//   line, its word wanted first); each word comes on q with g_qv, g_done
//   with the last. A write's g_done comes the clock after its WRITE.
//
// Banks 0-2 (the PC's RAM up to 6 MB) keep their rows open: an access to a
// bank's open row is a READ or WRITE alone, any other a PRECHARGE first,
// then ACTIVE. Bank 3 (the VGA's planes and RAM above 6 MB) is closed
// again after every access (explicitly: a READ or WRITE with auto-precharge
// two clocks after ACTIVE would close it before tRAS), and its accesses
// and the refresh start only in windows of the display's character (dk,
// the clocks since its ACTIVE: 7 to 18, or 33 to 49 in a 16-dot one, or
// any time without the display), so that they end before its next ACTIVE,
// 29 clocks or more after the last. Also:
//
// - no WRITE in the three clocks after a READ is decided (its data and the
//   write's would meet on DQ);
// - the banks' timing counted per bank: tRCD (ACTIVE to READ/WRITE, two
//   clocks), tRAS (ACTIVE to PRECHARGE, five), tWR (WRITE to PRECHARGE,
//   two), tRP (PRECHARGE to ACTIVE, two), tRC (ACTIVE to ACTIVE, six),
//   tRFC (REFRESH to ACTIVE, seven); and tRRD (ACTIVE to ACTIVE in another
//   bank, two);
// - a refresh every 15 us first: PRECHARGE ALL, then REFRESH.
//
// Addresses are words: {bank[1:0], row[10:0], column[7:0]}. be: the bytes a
// write changes.
`default_nettype none

module sdram #(
    parameter int CLK_HZ = 96_000_000,
    // The read data's sample point: the half clocks from a READ leaving to
    // its sample (even: the IDDR's rising edge, odd: its falling edge)
    parameter int H = 7,
    // 1: the sample points measured first (see sweep)
    parameter bit SWEEP = 0
) (
    input  wire         clk,
    input  wire         rst,            // power-up and the button (synchronous to clk)
    output logic        ready,
    // SWEEP: after the initialisation, four words of test patterns written
    // to bank 3's last row (the end of the VGA's planes, which the BIOS sets
    // again) and read back at h = 2 to 13; the points that passed (h = 2 in
    // bit 0)
    output logic [11:0] sweep,

    input  wire         d_req,
    input  wire  [20:0] d_a,
    // {text, font A, font B, row}: in text modes the glyph's row too
    input  wire  [11:0] d_info,
    output logic        d_take,
    output logic [31:0] d_q,            // the word at d_a (q: the glyph's, text)
    input  wire         d_low,          // the display is behind: no general access to bank 3 starts

    input  wire         g_req,
    input  wire         g_we,
    input  wire  [20:0] g_a,
    input  wire   [3:0] g_be,
    input  wire  [31:0] g_wd,
    input  wire   [1:0] g_len,          // a read's words - 1
    output logic        g_qv,           // a read's word on q
    output logic        g_done,
    output logic [31:0] q,

    // The SDRAM's pins (registers here, to be placed in the I/O cells)
    output logic  [3:0] sd_cmd,         // {cs_n, ras_n, cas_n, we_n}
    output logic [10:0] sd_a,
    output logic  [1:0] sd_ba,
    output logic  [3:0] sd_dqm,
    output logic [31:0] sd_dq_out,
    output logic        sd_dq_oe,
    input  wire  [31:0] sd_q0,          // the IDDRs: the rising edge's sample
    input  wire  [31:0] sd_q1           // and the falling edge's after it
);
    localparam logic [3:0] C_NOP = 4'b0111, C_ACT = 4'b0011, C_RD = 4'b0101, C_WR = 4'b0100,
                           C_PRE = 4'b0010, C_REF = 4'b0001, C_MRS = 4'b0000;
    // CL 2, sequential, burst length 1 (reads and writes)
    localparam logic [10:0] MODE = 11'b000_0_010_0_000;
    // 200 us after power-up before the first command
    localparam int POWER_CLKS = CLK_HZ / 5000 + 16;
    // 4096 rows in 64 ms: one refresh every 15.6 us at most
    localparam int REF_CLKS = CLK_HZ / 1000 * 15 / 1000;
    // Waits: the clocks between two commands, less one
    localparam logic [2:0] W_RCD = 3'd1, W_RAS = 3'd4, W_WR = 3'd1, W_RP = 3'd1,
                           W_RC = 3'd5, W_RFC = 3'd6;

    // ---------------------------------------------------------------------
    // Read data: the sample point's IDDR output, a clock later

    logic  [3:0] h_n;                   // (SWEEP: the point being tried, h - 2)
    wire   [3:0] h_cur = SWEEP ? h_n + 4'd2 : 4'(H);
    logic [31:0] dq;
    always_ff @(posedge clk)
        dq <= h_cur[0] ? sd_q1 : sd_q0;

    // READs on their way (rd_sr[k]: decided k clocks ago) and whose (0 the
    // general port, 1 the display); the word is on dq at
    // rd_sr[TAKE], and on q with g_qv or d_take the clock after
    logic  [TAKE:0] rd_sr;
    logic  [1:0] rd_who [TAKE + 1];
    localparam int TAKE = SWEEP ? 8 : 2 + H / 2;   // (rd_sr's length)
    wire   [3:0] take_i = SWEEP ? 4'd2 + {1'b0, h_cur[3:1]} : 4'(TAKE);
    wire         take = rd_sr[take_i];
    wire   [1:0] take_who = rd_who[take_i];

    // ---------------------------------------------------------------------
    // State

    logic [14:0] init_t;
    logic        init_z;                // init_t at 0 (registered: from 1)
    logic  [3:0] init_n;
    logic  [2:0] st;                    // 0-2 initialisation, 4 SWEEP, 5 running
    logic [10:0] ref_t;
    logic        ref_due;

    logic  [3:0] open_b;
    logic [10:0] row_b [4];
    logic  [2:0] w_act [4], w_rw [4], w_pre [4];
    logic  [3:0] ok_act, ok_rw, ok_pre;  // those at 0 (registered: from 1)
    logic        w_rrd;                 // an ACTIVE last clock
    logic  [2:0] rdh;                   // READs decided 1, 2, 3 clocks ago
    logic        rw_ok;                 // !g_we || rdh == 0, registered (from the
                                        // clock before's g_we and its rdh to come)
    logic        chg;                   // a bank opened or closed, or REFRESH, last
                                        // clock (hit_r and okg_* are a clock late)

    // The display
    logic        d_pend;
    logic  [1:0] d_st;                  // 1 its ACTIVE done, 2 its READ (PRECHARGE next)
    logic  [4:0] d_sr;                  // its ACTIVE decided 0-4 clocks ago: READ at 1,
                                        // PRECHARGE at 4 (tRCD, tRAS)
    logic [20:0] d_a_r;
    logic [11:0] d_info_r;
    logic        d_glyph;               // the glyph's read is the one under way
    logic  [5:0] dk;
    // (registered: from the clock before's dk; true once more after the
    // display's ACTIVE resets dk, when bank 3 is open and nothing can use it)
    logic        win, win_ref;

    // The general request: the words decided, and taken
    logic  [2:0] n_dec, n_got;
    logic  [1:0] b3_st;                 // bank 3: 1 its ACTIVE done, 2 its accesses (PRECHARGE next)
    wire   [1:0] ba = g_a[20:19];
    wire  [10:0] ra = g_a[18:8];
    logic  [1:0] col_lo;                // g_a[1:0] + n_dec, a register
    wire   [7:0] col = {g_a[7:2], col_lo};
    wire   [2:0] n_all = g_we ? 3'd1 : {1'b0, g_len} + 3'd1;
    logic  [2:0] dec_left;              // words still to decide (n_all - n_dec),
    logic        has_left;              // and not 0: registers
    wire         more = g_req && has_left && !g_done;
    logic        hit_r, open_r;         // (a clock late: not used after chg)
    logic        b3_r;                  // ba == 3, a clock late (g_a is held a
                                        // clock before g_req: rtl/mem/sdram_bridge.sv)
    logic        okg_act, okg_rw, okg_pre;  // ok_*[ba], a clock late likewise
    // (w_pre[ba] < W_WR now, from a clock before: the timer counts down, and
    // no general access comes the clock after its bank's ACTIVE, chg)
    logic        wpre_lt;

    // SWEEP
    logic  [2:0] s_st, s_i, s_wait;
    logic  [1:0] s_got;
    logic        s_wr, s_ok;
    function automatic logic [31:0] pat(input logic [1:0] i);
        case (i)
        2'd0: pat = 32'hffffffff;
        2'd1: pat = 32'h00000000;
        2'd2: pat = 32'ha55a5aa5;
        default: pat = 32'h5aa5a55a;
        endcase
    endfunction

    always_ff @(posedge clk) begin
        logic       rd_now;
        rd_now = 0;
        sd_cmd <= C_NOP;
        sd_dq_oe <= 0;
        sd_dqm <= 4'b0000;
        d_take <= 0;
        g_qv <= 0;
        g_done <= 0;
        chg <= 0;
        w_rrd <= 0;
        rd_sr <= {rd_sr[TAKE - 1:0], 1'b0};
        for (int i = TAKE; i > 0; i--)
            rd_who[i] <= rd_who[i - 1];
        for (int b = 0; b < 4; b++) begin
            if (w_act[b] != 0) w_act[b] <= w_act[b] - 1'b1;
            if (w_rw[b] != 0)  w_rw[b]  <= w_rw[b] - 1'b1;
            if (w_pre[b] != 0) w_pre[b] <= w_pre[b] - 1'b1;
            ok_act[b] <= w_act[b] <= 3'd1;
            ok_rw[b] <= w_rw[b] <= 3'd1;
            ok_pre[b] <= w_pre[b] <= 3'd1;
        end
        if (dk != 6'd63)
            dk <= dk + 1'b1;
        win <= (dk >= 6'd6 && dk <= 6'd17) || (dk >= 6'd32 && dk <= 6'd48) || dk >= 6'd62;
        win_ref <= (dk >= 6'd6 && dk <= 6'd19) || (dk >= 6'd32 && dk <= 6'd50) || dk >= 6'd62;
        init_z <= init_t == 15'd1 || init_t == 15'd0;
        if (ref_t == 11'(REF_CLKS)) begin
            ref_t <= 0;
            ref_due <= 1;
        end else
            ref_t <= ref_t + 1'b1;
        col_lo <= g_a[1:0] + n_dec[1:0];
        if (n_dec == 0) begin
            dec_left <= n_all;
            has_left <= 1;
        end
        hit_r <= open_b[ba] && row_b[ba] == ra;
        open_r <= open_b[ba];
        b3_r <= ba == 2'd3;
        okg_act <= w_act[ba] <= 3'd1;
        okg_rw <= w_rw[ba] <= 3'd1;
        okg_pre <= w_pre[ba] <= 3'd1;
        wpre_lt <= w_pre[ba] <= W_WR;
        d_sr <= {d_sr[3:0], 1'b0};
        if (d_req) begin
            d_pend <= 1;
            d_a_r <= d_a;
            d_info_r <= d_info;
        end

        // The words read
        if (take)
            q <= dq;
        if (take)
            case (take_who)
            2'd0: begin
                g_qv <= 1;
                n_got <= n_got + 1'b1;
                if (n_got + 3'd1 == n_all) begin
                    g_done <= 1;
                    n_dec <= 0;
                    n_got <= 0;
                end
            end
            2'd1:
                if (!d_glyph) begin
                    d_q <= dq;
                    if (d_info_r[11]) begin
                        // Text: the glyph's row next, in plane 2 of the
                        // font the attribute (bit 3) selects, at {map,
                        // character, row}
                        logic [2:0] f;
                        f = dq[11] && d_info_r[10:8] != d_info_r[7:5] ? d_info_r[10:8] : d_info_r[7:5];
                        d_a_r <= {5'b11111, f[1:0], f[2], dq[7:0], d_info_r[4:0]};
                        d_pend <= 1;
                        d_glyph <= 1;
                    end else
                        d_take <= 1;
                end else begin
                    d_glyph <= 0;
                    d_take <= 1;
                end
            default:
                if (dq != pat(s_got))
                    s_ok <= 0;
            endcase
        if (take && take_who == 2'd2)
            s_got <= s_got + 1'b1;

        case (st)
        // -----------------------------------------------------------------
        // Initialisation: the power-up wait, PRECHARGE ALL, 8 REFRESH, MODE
        // REGISTER SET
        3'd0:
            if (!init_z)
                init_t <= init_t - 1'b1;
            else begin
                sd_cmd <= C_PRE;
                sd_a <= 11'h400;
                init_t <= 15'd8;
                init_z <= 0;
                init_n <= 4'd8;
                st <= 3'd1;
            end
        3'd1:
            if (!init_z)
                init_t <= init_t - 1'b1;
            else if (init_n != 0) begin
                sd_cmd <= C_REF;
                init_n <= init_n - 1'b1;
                init_t <= 15'd8;
                init_z <= 0;
            end else begin
                sd_cmd <= C_MRS;
                sd_a <= MODE;
                sd_ba <= 2'd0;
                init_t <= 15'd4;
                init_z <= 0;
                st <= 3'd2;
            end
        3'd2:
            if (!init_z)
                init_t <= init_t - 1'b1;
            else if (SWEEP) begin
                st <= 3'd4;
                s_st <= 0;
                s_i <= 0;
            end else begin
                st <= 3'd5;
                ready <= 1;
            end

        // -----------------------------------------------------------------
        // SWEEP: the patterns written (ACTIVE, four WRITEs, PRECHARGE), then
        // at each point ACTIVE, four READs, PRECHARGE and their words
        3'd4:
            case (s_st)
            3'd0: begin
                sd_cmd <= C_ACT;
                sd_ba <= 2'd3;
                sd_a <= 11'h7ff;
                s_wait <= 3'd2;
                s_st <= 3'd1;
            end
            3'd1:
                if (s_wait != 0)
                    s_wait <= s_wait - 1'b1;
                else begin
                    sd_cmd <= s_wr ? C_WR : C_RD;
                    sd_ba <= 2'd3;
                    sd_a <= {5'b00011, 4'hc, s_i[1:0]};
                    sd_dq_out <= pat(s_i[1:0]);
                    sd_dq_oe <= s_wr;
                    if (!s_wr) begin
                        rd_sr[0] <= 1;
                        rd_who[0] <= 2'd2;
                        rd_now = 1;
                    end
                    s_i <= s_i + 1'b1;
                    if (s_i == 3'd3) begin
                        s_wait <= 3'd4;
                        s_st <= 3'd2;
                    end
                end
            3'd2:
                if (s_wait != 0)
                    s_wait <= s_wait - 1'b1;
                else begin
                    sd_cmd <= C_PRE;
                    sd_ba <= 2'd3;
                    sd_a <= 11'h000;
                    s_st <= 3'd3;
                end
            3'd3:
                if (rd_sr == 0 && s_wait == 0) begin
                    if (!s_wr)
                        sweep[h_n] <= s_ok;
                    if (!s_wr && h_n == 4'd11) begin
                        h_n <= 4'(H - 2);
                        st <= 3'd5;
                        ready <= 1;
                    end else begin
                        if (!s_wr)
                            h_n <= h_n + 1'b1;
                        s_wr <= 0;
                        s_ok <= 1;
                        s_i <= 0;
                        s_st <= 3'd0;
                    end
                end else if (s_wait != 0)
                    s_wait <= s_wait - 1'b1;
            default: ;
            endcase

        // -----------------------------------------------------------------
        // Running
        default:
            if (d_sr[1]) begin
                // The display's READ
                sd_cmd <= C_RD;
                sd_ba <= 2'd3;
                sd_a <= {3'b000, d_a_r[7:0]};
                rd_sr[0] <= 1;
                rd_who[0] <= 2'd1;
                rd_now = 1;
                d_st <= 2'd2;
            end else if (d_sr[4]) begin
                // and its PRECHARGE
                sd_cmd <= C_PRE;
                sd_ba <= 2'd3;
                sd_a <= 11'h000;
                open_b[3] <= 0;
                w_act[3] <= W_RP;
                ok_act[3] <= 0;
                d_st <= 2'd0;
            end else if (d_pend && d_st == 2'd0 && b3_st == 2'd0 && !open_b[3] && ok_act[3] &&
                         !w_rrd) begin
                // The display's ACTIVE
                sd_cmd <= C_ACT;
                sd_ba <= 2'd3;
                sd_a <= d_a_r[18:8];
                open_b[3] <= 1;
                w_rw[3] <= W_RCD;
                ok_rw[3] <= 0;
                w_pre[3] <= W_RAS;
                ok_pre[3] <= 0;
                w_rrd <= 1;
                d_pend <= 0;
                d_st <= 2'd1;
                d_sr[0] <= 1;
                dk <= 0;
            end else if (b3_st == 2'd1) begin
                // Bank 3's READs or WRITE
                if (ok_rw[3] && rw_ok) begin
                    sd_ba <= 2'd3;
                    sd_a <= {3'b000, col};
                    if (g_we) begin
                        sd_cmd <= C_WR;
                        sd_dq_out <= g_wd;
                        sd_dq_oe <= 1;
                        sd_dqm <= ~g_be;
                        if (w_pre[3] < W_WR) begin
                            w_pre[3] <= W_WR;
                            ok_pre[3] <= 0;
                        end
                        g_done <= 1;
                        n_dec <= 0;
                        dec_left <= dec_left - 1'b1;
                        has_left <= dec_left != 3'd1;
                        b3_st <= 2'd2;
                    end else begin
                        sd_cmd <= C_RD;
                        rd_now = 1;
                        rd_sr[0] <= 1;
                        rd_who[0] <= 2'd0;
                        n_dec <= n_dec + 1'b1;
                        col_lo <= col_lo + 1'b1;
                        dec_left <= dec_left - 1'b1;
                        has_left <= dec_left != 3'd1;
                        if (dec_left == 3'd1)
                            b3_st <= 2'd2;
                    end
                end
            end else if (b3_st == 2'd2) begin
                // and its PRECHARGE
                if (ok_pre[3]) begin
                    sd_cmd <= C_PRE;
                    sd_ba <= 2'd3;
                    sd_a <= 11'h000;
                    open_b[3] <= 0;
                    w_act[3] <= W_RP;
                    ok_act[3] <= 0;
                    b3_st <= 2'd0;
                end
            end else if (ref_due && win_ref && d_st == 2'd0) begin
                // Refresh: the open banks closed first (when they may be),
                // then REFRESH
                if (open_b != 0) begin
                    if (win && ok_pre[0] && ok_pre[1] && ok_pre[2] && ok_pre[3]) begin
                        sd_cmd <= C_PRE;
                        sd_a <= 11'h400;
                        open_b <= 0;
                        chg <= 1;
                        for (int b = 0; b < 4; b++)
                            w_act[b] <= W_RP;
                        ok_act <= 4'h0;
                    end
                end else if (ok_act[0] && ok_act[1] && ok_act[2] && ok_act[3]) begin
                    sd_cmd <= C_REF;
                    ref_due <= 0;
                    chg <= 1;
                    for (int b = 0; b < 4; b++)
                        w_act[b] <= W_RFC;
                    ok_act <= 4'h0;
                end
            end else if (ref_due || chg) begin
                ;                       // (no new access while a refresh waits;
                                        // hit_r is a clock late)
            end else if (more && b3_r) begin
                // Bank 3: ACTIVE, in the display's window
                if (win && !d_low && !open_b[3] && ok_act[3] && !w_rrd && d_st == 2'd0 && !d_pend) begin
                    sd_cmd <= C_ACT;
                    sd_ba <= 2'd3;
                    sd_a <= ra;
                    open_b[3] <= 1;
                    w_rw[3] <= W_RCD;
                    ok_rw[3] <= 0;
                    w_pre[3] <= W_RAS;
                    ok_pre[3] <= 0;
                    w_rrd <= 1;
                    b3_st <= 2'd1;
                end
            end else if (more) begin
                if (hit_r) begin
                    // The open row: READ or WRITE
                    if (okg_rw && rw_ok) begin
                        sd_ba <= ba;
                        sd_a <= {3'b000, col};
                        if (g_we) begin
                            sd_cmd <= C_WR;
                            sd_dq_out <= g_wd;
                            sd_dq_oe <= 1;
                            sd_dqm <= ~g_be;
                            if (wpre_lt) begin
                                w_pre[ba] <= W_WR;
                                ok_pre[ba] <= 0;
                            end
                            g_done <= 1;
                            n_dec <= 0;
                            dec_left <= dec_left - 1'b1;
                            has_left <= dec_left != 3'd1;
                        end else begin
                            sd_cmd <= C_RD;
                            rd_now = 1;
                            rd_sr[0] <= 1;
                            rd_who[0] <= 2'd0;
                            n_dec <= n_dec + 1'b1;
                            col_lo <= col_lo + 1'b1;
                            dec_left <= dec_left - 1'b1;
                            has_left <= dec_left != 3'd1;
                        end
                    end
                end else if (open_r) begin
                    // Another row: PRECHARGE
                    if (okg_pre) begin
                        sd_cmd <= C_PRE;
                        sd_ba <= ba;
                        sd_a <= 11'h000;
                        open_b[ba] <= 0;
                        w_act[ba] <= W_RP;
                        ok_act[ba] <= 0;
                        chg <= 1;
                    end
                end else if (okg_act && !w_rrd && !(d_pend && d_st == 2'd0)) begin
                    // ACTIVE (not when the display's is due: tRRD)
                    sd_cmd <= C_ACT;
                    sd_ba <= ba;
                    sd_a <= ra;
                    open_b[ba] <= 1;
                    row_b[ba] <= ra;
                    w_rw[ba] <= W_RCD;
                    ok_rw[ba] <= 0;
                    w_pre[ba] <= W_RAS;
                    ok_pre[ba] <= 0;
                    w_act[ba] <= W_RC;
                    ok_act[ba] <= 0;
                    w_rrd <= 1;
                    chg <= 1;
                end
            end
        endcase
        rdh <= {rdh[1:0], rd_now};
        rw_ok <= !g_we || (rdh[1:0] == 2'd0 && !rd_now);

        if (rst) begin
            ready <= 0;
            st <= 0;
            init_t <= 15'(POWER_CLKS);
            init_z <= 0;
            init_n <= 0;
            rd_sr <= 0;
            rdh <= 0;
            rw_ok <= 0;
            d_take <= 0;
            g_qv <= 0;
            g_done <= 0;
            ref_t <= 0;
            ref_due <= 0;
            open_b <= 0;
            b3_st <= 0;
            d_st <= 0;
            d_sr <= 0;
            d_pend <= 0;
            d_glyph <= 0;
            h_n <= 0;
            sweep <= 0;
            s_wr <= 1;
            s_ok <= 1;
            s_got <= 0;
            dk <= 6'd63;
            n_dec <= 0;
            n_got <= 0;
            for (int b = 0; b < 4; b++) begin
                w_act[b] <= 0;
                w_rw[b] <= 0;
                w_pre[b] <= 0;
            end
            ok_act <= 4'hf;
            ok_rw <= 4'hf;
            ok_pre <= 4'hf;
            sd_cmd <= C_NOP;
            sd_dq_oe <= 0;
        end
    end
endmodule

`default_nettype wire
