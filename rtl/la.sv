// A logic analyser for the running machine, reached through the board's
// USB serial port (rtl/serial/serial_link.sv passes it the bytes of an
// F5h 'L' escape and sends its replies; tools/la.py is the computer's
// side). After k26-pc's (rtl/common/logic_analyzer.sv there).
//
// Four probe sets of 64 bits, each with its strobe (when an entry may be
// stored), chosen when armed; their layouts are in pcat.sv. The ring holds
// N entries of {the clocks since the entry before (1-255), the probes}. A
// pause of 256 clocks or more costs one gap entry first: delta 0 and the
// clock count in bits 31-0 (the entry after it is then at that time; its
// own delta, 1, is to be ignored).
//
// Trigger: an entry of the set whose probes equal MATCH where MASK has
// ones; or at once when armed (flags bit 0); or by hand (force). Then POST
// entries more and it stops; the rest of the ring is what came before.
// Storage filter: only entries equal to QMATCH where QMASK has ones are
// stored (QMASK 0: every one). Reset only at power-up, so a capture can
// span the machine's reset.
//
// Commands: 40 bytes after F5h 'L' (the link counts them):
//   0      'A' arm, 'F' force the trigger, 'S' status, 'D' dump, 'X' stop
//   1      the set (0-3), 2 the flags (bit 0: trigger at once)
//   3-4    POST, little-endian
//   5-12   MASK, 13-20 MATCH, 21-28 QMASK, 29-36 QMATCH (little-endian)
//   37-39  unused
// Replies (to S and D): 'L' 'A' then the op, the state (0 idle, 1 armed,
// 2 triggered, 3 done), the set, the trigger's entry (2 bytes), the next
// entry to be written (2), the entries held (2); for D then the entries
// held, oldest first, 9 bytes each, little-endian (byte 8 the delta).
`default_nettype none

module la #(
    parameter int N = 1024              // entries (a power of two)
) (
    input  wire         clk,
    input  wire         rst,            // power-up only

    input  wire  [63:0] p0, p1, p2, p3, // the probe sets
    input  wire   [3:0] s,              // their strobes

    input  wire         cmd_valid,      // a byte of a command
    input  wire   [7:0] cmd_byte,
    input  wire         cmd_first,      // (its byte 0)

    output logic        tx_valid,       // a byte of a reply
    output logic  [7:0] tx_byte,
    input  wire         tx_ready        // (taken this clock)
);
    localparam int AW = $clog2(N);

    // ---------------------------------------------------------------------
    // The command

    logic   [7:0] cb [40];
    logic   [5:0] ci;
    logic         cmd_go;               // the command's last byte is in
    always_ff @(posedge clk) begin
        cmd_go <= 0;
        if (cmd_valid) begin
            logic [5:0] i;
            i = cmd_first ? 6'd0 : ci;
            cb[i] <= cmd_byte;
            ci <= i + 1'b1;
            if (i == 6'd39)
                cmd_go <= 1;
        end
    end
    function automatic logic [63:0] cb64(input int at);
        logic [63:0] v;
        for (int k = 0; k < 8; k++)
            v[8 * k +: 8] = cb[at + k];
        return v;
    endfunction

    // ---------------------------------------------------------------------
    // Capture

    logic   [1:0] state;                // 0 idle, 1 armed, 2 triggered, 3 done
    logic   [1:0] set;
    logic  [15:0] post, post_n;
    logic  [63:0] mask, match, qmask, qmatch;
    logic [AW-1:0] wp, trig;
    logic  [AW:0] held;
    logic  [31:0] dt;                   // clocks since the last entry

    // The set's probes and strobe, a clock late (for timing)
    logic  [63:0] pr;
    logic         st;
    always_ff @(posedge clk) begin
        case (set)
        2'd0: pr <= p0;
        2'd1: pr <= p1;
        2'd2: pr <= p2;
        default: pr <= p3;
        endcase
        st <= s[set];
    end
    wire hit  = st && ((pr ^ match) & mask) == 64'd0;
    wire keep = st && ((pr ^ qmatch) & qmask) == 64'd0;

    (* ram_style = "block" *) logic [71:0] ring [0:N-1];
    logic         w_en;
    logic [AW-1:0] w_a;
    logic  [71:0] w_d;
    logic  [63:0] pend;                 // an entry after a gap entry
    logic         pend_v;
    logic         go_dump;
    always_ff @(posedge clk) begin
        if (w_en)
            ring[w_a] <= w_d;
    end

    always_ff @(posedge clk) begin
        logic       put;
        logic [71:0] e;
        put = 0;
        e = 72'd0;
        go_dump <= 0;
        if (dt != 32'hffffffff)
            dt <= dt + 1'b1;

        if (state == 2'd1 || state == 2'd2) begin
            if (pend_v) begin
                put = 1;
                e = {8'd1, pend};
                pend_v <= 0;
            end else if (keep) begin
                put = 1;
                if (dt >= 32'd255) begin
                    e = {8'd0, 32'd0, dt + 1'b1};
                    pend <= pr;
                    pend_v <= 1;
                end else
                    e = {dt[7:0] + 8'd1, pr};
            end
            if (state == 2'd1 && hit) begin
                state <= 2'd2;
                // (the entry this one is stored at: after its gap entry)
                trig <= put && !pend_v && dt >= 32'd255 ? wp + 1'b1 : wp;
            end
        end
        if (put) begin
            wp <= wp + 1'b1;
            dt <= 0;
            if (held != (AW + 1)'(N))
                held <= held + 1'b1;
            if (state == 2'd2) begin
                post_n <= post_n + 1'b1;
                if (post_n == post)
                    state <= 2'd3;
            end
        end
        w_en <= put;
        w_a <= wp;
        w_d <= e;

        if (cmd_go)
            case (cb[0])
            "A": begin
                set <= cb[1][1:0];
                post <= {cb[4], cb[3]};
                mask <= cb64(5);
                match <= cb64(13);
                qmask <= cb64(21);
                qmatch <= cb64(29);
                wp <= 0;
                held <= 0;
                post_n <= 0;
                pend_v <= 0;
                dt <= 0;
                trig <= 0;
                state <= cb[2][0] ? 2'd2 : 2'd1;
            end
            "F": if (state == 2'd1) begin
                state <= 2'd2;
                trig <= wp;
            end
            "X": if (state != 2'd0) state <= 2'd3;
            "D": begin
                if (state == 2'd1 || state == 2'd2)
                    state <= 2'd3;
                go_dump <= 1;
            end
            default: ;
            endcase

        if (rst) begin
            state <= 0;
            set <= 0;
            wp <= 0;
            held <= 0;
            trig <= 0;
            pend_v <= 0;
            dt <= 0;
            w_en <= 0;
        end
    end

    // ---------------------------------------------------------------------
    // Replies

    logic   [3:0] r_st;                 // 0 idle, 1 header, 2 entries
    logic   [3:0] r_i;
    logic   [7:0] hdr [12];
    logic   [AW:0] r_n;
    logic [AW-1:0] rp;
    logic  [71:0] rq;
    logic         r_dump;
    always_ff @(posedge clk)
        rq <= ring[rp];

    always_ff @(posedge clk) begin
        if (tx_valid && tx_ready)
            tx_valid <= 0;
        if ((cmd_go && cb[0] == "S") || go_dump) begin
            hdr[0] <= "L";
            hdr[1] <= "A";
            hdr[2] <= go_dump ? "D" : "S";
            hdr[3] <= {6'd0, go_dump ? 2'd3 : state};
            hdr[4] <= {6'd0, set};
            hdr[5] <= 8'(trig);
            hdr[6] <= 8'(trig >> 8);
            hdr[7] <= 8'(wp);
            hdr[8] <= 8'(wp >> 8);
            hdr[9] <= 8'(held);
            hdr[10] <= 8'(held >> 8);
            r_dump <= go_dump;
            r_n <= held;
            rp <= wp - AW'(held);
            r_i <= 0;
            r_st <= 4'd1;
        end else if (!tx_valid || tx_ready) begin
            case (r_st)
            4'd1: begin
                tx_valid <= 1;
                tx_byte <= hdr[r_i];
                r_i <= r_i + 1'b1;
                if (r_i == 4'd10) begin
                    r_i <= 0;
                    r_st <= r_dump && r_n != 0 ? 4'd2 : 4'd0;
                end
            end
            4'd2: r_st <= 4'd3;             // (the ring's read)
            4'd3: begin
                tx_valid <= 1;
                tx_byte <= rq[8 * r_i +: 8];
                r_i <= r_i + 1'b1;
                if (r_i == 4'd8) begin
                    r_i <= 0;
                    rp <= rp + 1'b1;
                    r_n <= r_n - 1'b1;
                    r_st <= r_n == 1 ? 4'd0 : 4'd2;
                end
            end
            default: ;
            endcase
        end
        if (rst) begin
            r_st <= 0;
            tx_valid <= 0;
        end
    end
endmodule

`default_nettype wire
