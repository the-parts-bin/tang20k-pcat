// The 8253 PIT (ports 40h-43h): three 16-bit counters, modes 0-5, binary
// or BCD, LSB, MSB or both, the counter latch command.
//
// Its behaviour is the KF8253's (from the KFPC-XT chipset of PCXT_MiSTer,
// with two fixes made here before: a count written LSB and MSB reloads as
// a whole, and a read after a control word returns the count), counter for
// counter; it was checked against it, clock for clock, with random bus
// cycles. One counting step is shared: the counters' clock edge (every 40
// clocks or so) is noted, with each gate's state then, and the three
// counters step on the next clocks, one a clock (a clock later while the
// bus writes or reads one). Three copies of the counting logic (BCD, the
// modes) were some 600 LUTs.
//
// A control word stops its counter (count 0, OUT at the mode's starting
// level) until the count is written, but a read in between returns the
// count it had (Second Reality times a frame that way); so does, in modes
// 0 and 4, both bytes' LSB. OUT and the reload follow the mode's counting
// rules on the counter clock's falling edge.
`default_nettype none

module at_pit (
    input  wire        clk,
    input  wire        rst,
    input  wire        cs,              // 40h-43h
    input  wire        rd,              // levels, while the cycle lasts
    input  wire        wr,
    input  wire  [1:0] a,
    input  wire  [7:0] wdata,
    output logic [7:0] rdata,
    input  wire        tclk,            // the counters' clock (they count on its fall)
    input  wire  [2:0] gate,
    output logic [2:0] out
);
    localparam logic [1:0] RL_LATCH = 2'b00, RL_LSB = 2'b01, RL_MSB = 2'b10, RL_BOTH = 2'b11;

    // The bus, as the KF8253's: the byte written kept, a write acted on at
    // its end (with the address of the clock before)
    logic [7:0] wd;
    logic       wr_d;
    logic [1:0] wa;
    always_ff @(posedge clk) begin
        if (cs && wr)
            wd <= wdata;
        wr_d <= cs && wr;
        wa <= a;
        if (rst) begin
            wd <= 0;
            wr_d <= 0;
            wa <= 0;
        end
    end
    wire       wend = wr_d && !(cs && wr);
    wire       w_ctl = wend && wa == 2'd3 && wd[7:6] != 2'd3;      // a control word
    wire [1:0] w_k = w_ctl ? wd[7:6] : wa;                         // its counter
    wire       w_cnt = wend && wa != 2'd3;                         // a count byte
    // Reads: the byte order moves on at a read's end
    wire [2:0] rd_k = {3{cs && rd}} & (3'b001 << a) & {a != 2'd3, 2'b11};
    logic [2:0] rd_kd;
    always_ff @(posedge clk)
        rd_kd <= rst ? 3'd0 : rd_k;
    wire [2:0] rend = rd_kd & ~rd_k;

    // Each counter's state
    logic [1:0]  rw [3];                // read/load: LSB, MSB, both
    logic [2:0]  mode [3];
    logic [2:0]  bcd;
    logic [2:0]  wstep, rstep;          // the LSB next (writes, reads)
    logic [7:0]  lsb [3];               // (both: the LSB, waiting for the MSB)
    logic [15:0] preset [3];
    logic [16:0] cnt [3];
    logic [15:0] hold [3];              // the count as read: it follows the count (a clock
                                        // late), but latched or stopped
    logic [2:0]  latched, run, null_c, first, pper;
    logic [2:0]  pgate;                 // the gate, as the edge saw it

    // The counter clock's fall: each counter's gate, gate edge noted
    logic       tclk_d;
    wire        edge_now = tclk_d && !tclk;
    logic [2:0] g_s, ge_s;
    logic [2:0] pend;                   // counters still to step
    always_ff @(posedge clk)
        tclk_d <= rst ? 1'b0 : tclk;
    // (the gate's edge as the KF8253 has it: since the last counter edge,
    // or while the gate is high, since the last clock)
    wire [2:0] gate_edge = (pgate ^ gate) & gate;

    // The counter stepping now: the lowest pending, but not while the bus
    // writes or reads one
    wire       bus_ev = wend || rend != 0;
    wire       go = pend != 0 && !bus_ev;
    wire [1:0] k = pend[0] ? 2'd0 : pend[1] ? 2'd1 : 2'd2;

    // The count less n (1 or 2), not below 0; BCD: a nibble that borrowed
    // loses 6 more (F to 9, E to 8). One subtraction: the KF8253 chained
    // two decrements for mode 3.
    function automatic logic [16:0] decrement(input logic [16:0] c, input logic n2, input logic is_bcd);
        logic [16:0] m;
        m = {15'd0, n2, !n2};
        if (is_bcd)
            for (int i = 0; i < 4; i++)
                if ((c & ((17'd1 << (4 * i + 4)) - 1'b1)) < {15'd0, n2, !n2})
                    m = m + (17'd6 << (4 * i));
        return c[16:2] == 0 && c[1:0] <= {n2, !n2} ? 17'd0 : c - m;
    endfunction

    // The step of counter k (the KF8253's count_next, count_period, OUT)
    wire [16:0] c_k = cnt[k];
    wire  [2:0] m_k = mode[k];
    wire        g_k = g_s[k], ge_k = ge_s[k];
    wire [15:0] p16 = rw[k] == RL_MSB ? {preset[k][15:8], 8'h00} :
                      rw[k] == RL_LSB ? {8'h00, preset[k][7:0]} : preset[k];
    wire [16:0] pl = {p16 == 0, p16};
    // (mode 3 counts down by two, but an odd count's first step, OUT high)
    wire        m3 = m_k[1:0] == 2'd3;
    wire [16:0] dec = decrement(c_k, m3 && !(c_k[0] && out[k]), bcd[k]);
    logic [16:0] nx;
    logic        per, o_n;
    always_comb begin
        nx = dec;
        per = 0;
        case (m_k)
        3'd0, 3'd4: begin
            if (!g_k) nx = c_k;
            if (null_c[k]) nx = pl;
        end
        3'd1, 3'd5:
            if (ge_k) nx = pl;
        3'd2, 3'd6: begin
            if (!g_k) nx = c_k;
            if (nx == 0) nx = pl;
            if (ge_k) nx = pl;
        end
        default: begin                  // 3, 7
            if (c_k[0] && !out[k])
                nx = {dec[16:1], 1'b0};
            if (!g_k) nx = c_k;
            if (nx == 0) begin
                per = !first[k];
                nx = pl;
            end
            if (ge_k) nx = pl;
        end
        endcase
        if (nx == 0)
            per = 1;
        case (m_k)
        3'd0, 3'd1: o_n = per;
        3'd2, 3'd6: o_n = !g_k || nx != 17'd1;
        3'd3, 3'd7: o_n = !g_k ? 1'b1 : per ? !out[k] : out[k];
        default:    o_n = !(per && !pper[k]);       // 4, 5
        endcase
    end

    // OUT while a counter is stopped: low in mode 0, else high
    function automatic logic idle_out(input logic [2:0] m);
        return m != 3'd0;
    endfunction

    always_ff @(posedge clk) begin
        if (edge_now) begin
            g_s <= gate;
            ge_s <= gate_edge;
            pend <= 3'b111;
        end
        // The gates: at the edge, and while high, followed
        for (int i = 0; i < 3; i++)
            if (edge_now || pgate[i])
                pgate[i] <= gate[i];

        // A counter's step
        if (go) begin
            pend[k] <= 0;
            null_c[k] <= 0;
            if (!run[k])
                first[k] <= 1;
            else begin
                first[k] <= 0;
                cnt[k] <= nx;
                pper[k] <= per;
                out[k] <= o_n;
            end
        end
        // Modes 2 and 3: OUT high while the gate is low
        for (int i = 0; i < 3; i++)
            if (run[i] && (mode[i][1:0] == 2'd2 || mode[i][1:0] == 2'd3) && (!gate[i] || !pgate[i]) &&
                !(go && k == 2'(i)))
                out[i] <= 1;

        // A control word: the counter latch command, or the counter's mode
        if (w_ctl) begin
            if (wd[5:4] == RL_LATCH) begin
                latched[w_k] <= 1;
            end else begin
                rw[w_k] <= wd[5:4];
                mode[w_k] <= wd[3:1];
                bcd[w_k] <= wd[0];
                if (rw[w_k] != wd[5:4]) begin
                    wstep[w_k] <= wd[5:4] != RL_MSB;
                    rstep[w_k] <= wd[5:4] != RL_MSB;
                end
                run[w_k] <= 0;
                cnt[w_k] <= 0;
                first[w_k] <= 1;
                pper[w_k] <= 1;
                out[w_k] <= idle_out(wd[3:1]);
            end
        end
        // A count byte
        if (w_cnt) begin
            null_c[w_k] <= 1;
            if (wstep[w_k])
                lsb[w_k] <= wd;
            if (!wstep[w_k])
                preset[w_k] <= {wd, rw[w_k] == RL_BOTH ? lsb[w_k] : preset[w_k][7:0]};
            else if (rw[w_k] != RL_BOTH)
                preset[w_k] <= {preset[w_k][15:8], wd};
            if (rw[w_k] == RL_BOTH)
                wstep[w_k] <= !wstep[w_k];
            if (rw[w_k] != RL_BOTH || !wstep[w_k])
                run[w_k] <= 1;              // (the count complete)
            else if (mode[w_k] == 3'd0 || mode[w_k] == 3'd4) begin
                // (modes 0 and 4: the LSB stops the counter)
                run[w_k] <= 0;
                cnt[w_k] <= 0;
                first[w_k] <= 1;
                pper[w_k] <= 1;
                out[w_k] <= idle_out(mode[w_k]);
            end
        end
        // A read's end: the next byte, the latch let go after its last
        for (int i = 0; i < 3; i++)
            if (rend[i]) begin
                if (rw[i] == RL_BOTH)
                    rstep[i] <= !rstep[i];
                if (latched[i] && (rw[i] != RL_BOTH || !rstep[i]))
                    latched[i] <= 0;
            end

        // The count as read
        for (int i = 0; i < 3; i++)
            if (!latched[i] && run[i])
                hold[i] <= cnt[i][15:0];

        if (rst) begin
            for (int i = 0; i < 3; i++) begin
                rw[i] <= RL_MSB;
                mode[i] <= 0;
                lsb[i] <= 0;
                preset[i] <= 0;
                cnt[i] <= 0;
                hold[i] <= 0;
            end
            bcd <= 0;
            wstep <= 0;
            rstep <= 0;
            latched <= 0;
            run <= 0;
            null_c <= 0;
            first <= 1;
            pper <= 1;
            out <= 0;
            pgate <= 0;
            pend <= 0;
            g_s <= 0;
            ge_s <= 0;
        end
    end

    // The read: the latched (or stopped) count, else the count itself
    wire [1:0]  ra = a;
    wire [15:0] rv = hold[ra];
    always_comb
        rdata = !(cs && rd) || a == 2'd3 ? 8'h00 : rstep[ra] ? rv[7:0] : rv[15:8];
endmodule

`default_nettype wire
