// The AT's two 8259A interrupt controllers, cascaded (the slave on the
// master's IR2), as the software programs them: ICW1-ICW4 (edge or level
// triggered, automatic EOI), the mask, non-specific and specific EOI (the
// rotations act as EOIs), reading IRR or ISR, poll. Fixed priority (IR0
// highest), fully nested; the special mask mode is not there.
//
// The CPU acknowledges an interrupt with one cycle (ack, a clock), which
// gives the vector at once (vec): the slave's when the master's highest
// request is IR2. A spurious request (gone by then) gives IR7's vector.
//
// Register access: sel_m / sel_s (20h-21h, A0h-A1h) with a0, rd (a level:
// the data is there while it is high) and wr (a clock).
`default_nettype none

module pic8259_core (
    input  wire        clk,
    input  wire        rst,
    input  wire        a0,
    input  wire        wr,
    input  wire  [7:0] wdata,
    output logic [7:0] rdata,
    input  wire  [7:0] ir,
    output logic       int_o,
    output logic [2:0] level,           // the request int_o is for
    input  wire        ack,             // acknowledge the request at level
    input  wire        poll_rd,         // a read in poll mode (acknowledges)
    output logic [4:0] vbase,           // ICW2's vector base
    output logic       poll             // OCW3 set poll mode
);
    logic [7:0] irr, isr, imr, ir_d;
    logic       ltim, aeoi, rr, ris;
    logic [1:0] icw;                    // the ICW expected next: 0 none, 2, 3, 4
    logic       ic4;

    // The highest request and the highest in service
    logic [7:0] req;
    logic       has_req, has_isr;
    logic [2:0] rlev, ilev;
    always_comb begin
        req = irr & ~imr;
        has_req = 0;
        rlev = 3'd7;
        for (int i = 7; i >= 0; i--)
            if (req[i]) begin
                has_req = 1;
                rlev = 3'(i);
            end
        has_isr = 0;
        ilev = 3'd7;
        for (int i = 7; i >= 0; i--)
            if (isr[i]) begin
                has_isr = 1;
                ilev = 3'(i);
            end
    end
    assign int_o = has_req && (!has_isr || rlev < ilev);
    assign level = rlev;

    always_comb
        if (poll)
            rdata = {int_o, 4'd0, rlev};
        else if (a0)
            rdata = imr;
        else
            rdata = ris ? isr : irr;

    always_ff @(posedge clk) begin
        ir_d <= ir;
        // Requests: a rising edge sets IRR until acknowledged (level
        // triggered: IRR is the level)
        for (int i = 0; i < 8; i++)
            if (ltim)
                irr[i] <= ir[i];
            else if (ir[i] && !ir_d[i])
                irr[i] <= 1;
        if ((ack || poll_rd) && has_req) begin
            irr[rlev] <= 0;
            if (!aeoi)
                isr[rlev] <= 1;
        end
        if (poll_rd)
            poll <= 0;

        if (wr) begin
            if (!a0 && wdata[4]) begin
                // ICW1
                ltim <= wdata[3];
                ic4 <= wdata[0];
                icw <= 2'd2;
                imr <= 0;
                isr <= 0;
                irr <= 0;
                rr <= 1;
                ris <= 0;
                aeoi <= 0;
                poll <= 0;
            end else if (a0 && icw == 2'd2) begin
                vbase <= wdata[7:3];
                icw <= 2'd3;            // (cascaded: ICW3 follows)
            end else if (a0 && icw == 2'd3)
                icw <= ic4 ? 2'd1 : 2'd0;       // 1: ICW4 next
            else if (a0 && icw == 2'd1) begin
                aeoi <= wdata[1];
                icw <= 2'd0;
            end else if (a0)
                imr <= wdata;           // OCW1
            else if (!wdata[3]) begin
                // OCW2: EOI (non-specific, specific; the rotations too)
                if (wdata[5]) begin
                    if (wdata[6])
                        isr[wdata[2:0]] <= 0;
                    else if (has_isr)
                        isr[ilev] <= 0;
                end
            end else begin
                // OCW3
                if (wdata[1]) begin
                    rr <= 1;
                    ris <= wdata[0];
                end
                poll <= wdata[2];
            end
        end

        if (rst) begin
            irr <= 0;
            isr <= 0;
            imr <= 8'hff;
            vbase <= 0;
            ltim <= 0;
            aeoi <= 0;
            rr <= 1;
            ris <= 0;
            poll <= 0;
            icw <= 0;
            ic4 <= 0;
        end
    end

    wire unused = &{1'b0, rr};
endmodule

module at_pic (
    input  wire        clk,
    input  wire        rst,
    input  wire        sel_m,
    input  wire        sel_s,
    input  wire        a0,
    input  wire        rd,
    input  wire        wr,
    input  wire  [7:0] wdata,
    output logic [7:0] rdata,
    input  wire [15:0] irq,             // IRQ0-15 (IRQ2 is the cascade: unused)
    output wire        intr,
    input  wire        ack,
    output logic [7:0] vec
);
    logic [7:0] m_q, s_q;
    logic [2:0] m_lev, s_lev;
    logic       m_int, s_int, m_poll, s_poll;
    logic [4:0] m_base, s_base;
    logic       rd_d;
    always_ff @(posedge clk)
        rd_d <= rd;
    wire rd_start = rd && !rd_d;

    wire m_slave = m_lev == 3'd2;
    pic8259_core master (
        .clk(clk), .rst(rst), .a0(a0), .wr(wr && sel_m), .wdata(wdata), .rdata(m_q),
        .ir({irq[7:3], s_int, irq[1:0]}), .int_o(m_int), .level(m_lev),
        .ack(ack), .poll_rd(rd_start && sel_m && !a0 && m_poll),
        .vbase(m_base), .poll(m_poll)
    );
    pic8259_core slave (
        .clk(clk), .rst(rst), .a0(a0), .wr(wr && sel_s), .wdata(wdata), .rdata(s_q),
        .ir(irq[15:8]), .int_o(s_int), .level(s_lev),
        .ack(ack && m_int && m_slave), .poll_rd(rd_start && sel_s && !a0 && s_poll),
        .vbase(s_base), .poll(s_poll)
    );

    assign intr = m_int;
    assign rdata = sel_s ? s_q : m_q;
    always_comb
        if (!m_int)
            vec = {m_base, 3'd7};
        else if (m_slave)
            vec = s_int ? {s_base, s_lev} : {s_base, 3'd7};
        else
            vec = {m_base, m_lev};
endmodule

`default_nettype wire
