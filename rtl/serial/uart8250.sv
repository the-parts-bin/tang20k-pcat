// The PC's serial port: an 8250/16450 UART (no FIFO) at register level, the
// line's timing from the divisor and the character format (a 1.8432 MHz
// reference clock, 16 per bit), so a character takes as long as on a real
// port. Received characters come from a device model (rx_*: one is taken
// when the line is free and lands in the receiver buffer a character time
// later); transmitted ones go out on tx_* when sent. MCR bit 4 loops the
// transmitter back to the receiver and the modem control outputs to the
// status inputs, as drivers use it to find the port. OUT2 gates the
// interrupt line, as the PC's serial adapters do.
//
// Reads show the addressed register for as long as rd is high; their side
// effects (the receiver buffer emptied, line status errors and modem status
// deltas cleared, the transmitter interrupt taken by an IIR read) come when
// rd falls, after the CPU has taken the byte. wr is a one-clock pulse.
`default_nettype none

module uart8250 #(
    parameter real CLK_HZ = 57272720.0
) (
    input  wire         clk,
    input  wire         rst,

    input  wire   [2:0] a,
    input  wire         rd,
    input  wire         wr,
    input  wire   [7:0] wdata,
    output logic  [7:0] rdata,
    output logic        irq,

    // The line: characters from the device (rx) and to it (tx)
    input  wire         rx_valid,
    input  wire   [7:0] rx_data,
    output logic        rx_ready,
    output logic        tx_valid,
    output logic  [7:0] tx_data,

    // Modem control outputs (MCR) and status inputs (MSR)
    output logic        dtr,
    output logic        rts,
    input  wire         cts,
    input  wire         dsr,
    input  wire         ri,
    input  wire         dcd
);
    // 1.8432 MHz from the clock
    localparam logic [31:0] REF_INC = 32'(longint'(1843200.0 / CLK_HZ * 4294967296.0));
    logic [31:0] ref_acc;
    logic        ref_tick;
    always_ff @(posedge clk)
        {ref_tick, ref_acc} <= {1'b0, ref_acc} + {1'b0, REF_INC};

    logic [15:0] div;
    logic  [7:0] ier, lcr, mcr, scr, rbr;
    logic        dr, oe, thre_int;
    logic  [3:0] msr_d;             // delta CTS, delta DSR, trailing RI, delta DCD

    wire dlab = lcr[7];
    wire loop = mcr[4];
    assign dtr = mcr[0] && !loop;
    assign rts = mcr[1] && !loop;

    // A character's time in reference clocks: 16 per bit, start, data,
    // parity, stop bits
    wire  [3:0] bits = 4'd1 + 4'(5 + lcr[1:0]) + 4'(lcr[3]) + (lcr[2] ? 4'd2 : 4'd1);
    wire [23:0] char_time = 24'(div == 0 ? 17'h10000 : 17'(div)) * 24'(bits) * 24'd16;

    // The modem status inputs (looped back: RTS to CTS, DTR to DSR, OUT1 to
    // RI, OUT2 to DCD)
    wire [3:0] ms_in = loop ? {mcr[3], mcr[2], mcr[0], mcr[1]} : {dcd, ri, dsr, cts};
    logic [3:0] ms_q;

    // Transmitter: the holding register, then the shift register
    logic        thr_full, tsr_busy;
    logic  [7:0] thr, tsr;
    logic [23:0] tx_cnt;

    // Receiver: a character on the line
    logic        rx_busy;
    logic  [7:0] rx_char;
    logic [23:0] rx_cnt;
    assign rx_ready = !rx_busy && !loop;

    // Interrupts by priority: line status, received data, transmitter
    // empty, modem status
    logic [2:0] iid;
    always_comb begin
        if (ier[2] && oe)                     iid = 3'b110;
        else if (ier[0] && dr)                iid = 3'b100;
        else if (ier[1] && thre_int)          iid = 3'b010;
        else if (ier[3] && msr_d != 0)        iid = 3'b000;
        else                                  iid = 3'b001;
    end
    assign irq = !iid[0] && mcr[3] && !loop;

    wire thre = !thr_full;
    wire temt = !thr_full && !tsr_busy;
    always_comb begin
        case (a)
        3'd0: rdata = dlab ? div[7:0] : rbr;
        3'd1: rdata = dlab ? div[15:8] : {4'd0, ier[3:0]};
        3'd2: rdata = {5'd0, iid};
        3'd3: rdata = lcr;
        3'd4: rdata = {3'd0, mcr[4:0]};
        3'd5: rdata = {1'b0, temt, thre, 1'b0, 2'b00, oe, dr};
        3'd6: rdata = {ms_q, msr_d};
        default: rdata = scr;
        endcase
    end

    logic       rd_d;
    logic [2:0] rd_a;
    logic [2:0] rd_iid;
    wire        rd_end = rd_d && !rd;

    always_ff @(posedge clk) begin
        rd_d <= rd;
        if (rd) begin
            rd_a <= a;
            rd_iid <= iid;
        end
        tx_valid <= 0;
        ms_q <= ms_in;
        // Modem status deltas
        if (ms_in[0] != ms_q[0]) msr_d[0] <= 1;
        if (ms_in[1] != ms_q[1]) msr_d[1] <= 1;
        if (!ms_in[2] && ms_q[2]) msr_d[2] <= 1;
        if (ms_in[3] != ms_q[3]) msr_d[3] <= 1;

        // Read side effects
        if (rd_end) begin
            case (rd_a)
            3'd0: if (!dlab) dr <= 0;
            3'd2: if (rd_iid == 3'b010) thre_int <= 0;
            3'd5: oe <= 0;
            3'd6: msr_d <= 0;
            default: ;
            endcase
        end

        // Writes
        if (wr) begin
            case (a)
            3'd0:
                if (dlab) div[7:0] <= wdata;
                else begin
                    thr <= wdata;
                    thr_full <= 1;
                    thre_int <= 0;
                end
            3'd1:
                if (dlab) div[15:8] <= wdata;
                else begin
                    ier <= {4'd0, wdata[3:0]};
                    // Enabling the transmitter interrupt with the holding
                    // register empty raises it
                    if (wdata[1] && !ier[1] && !thr_full)
                        thre_int <= 1;
                end
            3'd3: lcr <= wdata;
            3'd4: mcr <= {3'd0, wdata[4:0]};
            3'd7: scr <= wdata;
            default: ;
            endcase
        end

        // Transmitter: the holding register into the shift register, out a
        // character time later
        if (thr_full && !tsr_busy && !(wr && a == 3'd0 && !dlab)) begin
            tsr <= thr;
            tsr_busy <= 1;
            tx_cnt <= char_time;
            thr_full <= 0;
            thre_int <= 1;
        end else if (tsr_busy && ref_tick) begin
            if (tx_cnt <= 24'd1) begin
                tsr_busy <= 0;
                if (loop) begin
                    if (dr) oe <= 1;
                    rbr <= tsr;
                    dr <= 1;
                end else begin
                    tx_valid <= 1;
                    tx_data <= tsr;
                end
            end else
                tx_cnt <= tx_cnt - 1'b1;
        end

        // Receiver: a character from the device, in the buffer a character
        // time later
        if (rx_valid && rx_ready) begin
            rx_char <= rx_data;
            rx_busy <= 1;
            rx_cnt <= char_time;
        end else if (rx_busy && ref_tick) begin
            if (rx_cnt <= 24'd1) begin
                rx_busy <= 0;
                if (dr) oe <= 1;
                rbr <= rx_char;
                dr <= 1;
            end else
                rx_cnt <= rx_cnt - 1'b1;
        end

        if (rst) begin
            div <= 16'd12;          // 9600 baud
            ier <= 0;
            lcr <= 0;
            mcr <= 0;
            scr <= 0;
            rbr <= 0;
            dr <= 0;
            oe <= 0;
            thre_int <= 0;
            msr_d <= 0;
            thr_full <= 0;
            tsr_busy <= 0;
            rx_busy <= 0;
            rd_d <= 0;
        end
    end
endmodule

`default_nettype wire
