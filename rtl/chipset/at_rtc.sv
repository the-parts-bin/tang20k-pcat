// The AT's MC146818 real-time clock and CMOS memory: ports 70h (the index;
// bit 7 the NMI mask) and 71h.
//
// The clock runs from INIT_* at power-up (there is no battery): seconds to
// year, BCD or binary (register B bit 2), 24-hour (the 12-hour mode is not
// there: hours always read 0-23); register A's UIP for the last 2 ms
// before each update; register B's SET stops it. Register C's flags: the
// update (each second), the alarm (seconds, minutes, hours, C0h-FFh
// matching any) and the periodic interrupt (register A's rate); IRQ 8 while
// one is set that register B enables, until register C is read.
//
// The CMOS memory (0Eh-7Fh, the alarm registers too) keeps its contents
// across resets of the machine; at power-up, what the BIOS needs for this
// machine: no floppy drives, the hard disk found by the BIOS (ATA), 640K
// base memory and EXT_KB extended, booting from the hard disk.
`default_nettype none

module at_rtc #(
    parameter int CLK_HZ = 25_200_000,
    parameter int EXT_KB = 6912,
    parameter int INIT_YEAR = 26, INIT_MONTH = 12, INIT_DAY = 11,
    parameter int INIT_DOW = 6,             // 1 Sunday
    parameter int INIT_HOUR = 12
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        sel,             // 70h or 71h
    input  wire        a0,              // 71h
    input  wire        rd,              // a clock
    input  wire        wr,              // a clock
    input  wire  [7:0] wdata,
    output logic [7:0] rdata,
    output wire        irq8,
    output logic       nmi_mask
);
    // 32768 Hz
    localparam logic [31:0] OSC_INC = 32'((longint'(32768) << 32) / CLK_HZ);
    logic [31:0] osc_phase;
    logic        osc;
    always_ff @(posedge clk)
        {osc, osc_phase} <= {1'b0, osc_phase} + {1'b0, OSC_INC};

    // The CMOS memory. Its power-up contents are written in the first 128
    // clocks after the FPGA starts (fill counts them; the machine is still
    // in reset then), the checksum over 10h-2Dh added up on the way.
    function automatic logic [7:0] nv_init(input logic [6:0] a);
        case (a)
        7'h15: return 8'h80;                // 640K
        7'h16: return 8'h02;
        7'h17, 7'h30: return 8'(EXT_KB);
        7'h18, 7'h31: return 8'(EXT_KB >> 8);
        7'h32: return 8'h20;                // the century
        7'h39: return 8'h01;                // the first ATA disk: LBA translation
        7'h3d: return 8'h02;                // boot from the hard disk
        7'h3f: return 8'h01;                // no F12 boot menu (and its wait)
        default: return 8'h00;
        endcase
    endfunction

    // (one block RAM, a Gowin SP given explicitly; in LUT RAM it was 16
    // RAM16 cells, some 100 of the logic, and their read multiplexer)
    logic [7:0] fill = 8'd0;            // (bit 7: done)
    logic [15:0] fill_sum = 16'd0;
    logic [6:0] idx;
    wire  [7:0] nv_q;                   // the byte at idx (the clock after)
    wire  [6:0] fa = fill[6:0];
    wire  [7:0] fv = fa == 7'h2e ? fill_sum[15:8] : fa == 7'h2f ? fill_sum[7:0] : nv_init(fa);
    wire        nv_we = !fill[7] || (sel && wr && a0 && idx >= 7'h0e);
    wire  [6:0] nv_a = !fill[7] ? fa : idx;
    wire  [7:0] nv_d = !fill[7] ? fv : wdata;
    always_ff @(posedge clk)
        if (!fill[7]) begin
            if (fa >= 7'h10 && fa <= 7'h2d)
                fill_sum <= fill_sum + 16'(fv);
            fill <= fill + 1'b1;
        end
`ifdef VERILATOR
    logic [7:0] nv [0:127];
    logic [7:0] nv_r;
    always_ff @(posedge clk)
        if (nv_we) begin
            nv[nv_a] <= nv_d;
            nv_r <= nv_d;               // (the block RAM's normal write mode)
        end else
            nv_r <= nv[nv_a];
    assign nv_q = nv_r;
`else
    wire [31:0] nv_do;
    SP #(
        .READ_MODE(1'b0), .WRITE_MODE(2'b00), .BIT_WIDTH(8),
        .BLK_SEL(3'b000), .RESET_MODE("SYNC")
    ) nv (
        .DO(nv_do), .DI({24'd0, nv_d}), .BLKSEL(3'b000),
        .AD({4'b0000, nv_a, 3'b000}), .WRE(nv_we), .CLK(clk),
        .CE(1'b1), .OCE(1'b1), .RESET(1'b0)
    );
    assign nv_q = nv_do[7:0];
`endif

    // The clock (binary inside)
    logic [5:0] sec, min;
    logic [4:0] hour, day;
    logic [2:0] dow;
    logic [3:0] mon;
    logic [6:0] year;
    logic [7:0] reg_a, reg_b;
    logic [7:0] al_sec, al_min, al_hour;    // the alarm
    logic       pf, af, uf;
    logic [14:0] div;                   // 32768ths of a second

    function automatic logic [7:0] to_reg(input logic [6:0] v);
        return reg_b[2] ? {1'b0, v} : {4'(v / 7'd10), 4'(v % 7'd10)};
    endfunction
    function automatic logic [6:0] from_reg(input logic [7:0] v);
        return reg_b[2] ? v[6:0] : 7'(v[7:4] * 4'd10 + v[3:0]);
    endfunction
    function automatic logic [4:0] mdays(input logic [3:0] m, input logic [6:0] y);
        case (m)
            4'd2: return y[1:0] == 2'd0 ? 5'd29 : 5'd28;
            4'd4, 4'd6, 4'd9, 4'd11: return 5'd30;
            default: return 5'd31;
        endcase
    endfunction

    wire uip = !reg_b[7] && div >= 15'd32702;     // the last 2 ms of a second
    always_comb
        case (idx)
            7'h00: rdata = to_reg({1'b0, sec});
            7'h02: rdata = to_reg({1'b0, min});
            7'h04: rdata = to_reg({2'b0, hour});
            7'h06: rdata = to_reg({4'b0, dow});
            7'h07: rdata = to_reg({2'b0, day});
            7'h08: rdata = to_reg({3'b0, mon});
            7'h09: rdata = to_reg(year);
            7'h01: rdata = al_sec;
            7'h03: rdata = al_min;
            7'h05: rdata = al_hour;
            7'h0a: rdata = {uip, reg_a[6:0]};
            7'h0b: rdata = reg_b;
            7'h0c: rdata = {(pf && reg_b[6]) || (af && reg_b[5]) || (uf && reg_b[4]), pf, af, uf, 4'd0};
            7'h0d: rdata = 8'h80;
            default: rdata = nv_q;
        endcase
    assign irq8 = (pf && reg_b[6]) || (af && reg_b[5]) || (uf && reg_b[4]);

    // The periodic interrupt's rate: 32768 >> (RS - 1) Hz, RS 1 and 2 256
    // and 128 Hz
    wire [3:0] rs = reg_a[3:0] == 4'd1 ? 4'd8 : reg_a[3:0] == 4'd2 ? 4'd9 : reg_a[3:0];
    wire [14:0] pmask = 15'((16'd1 << (rs - 4'd1)) - 16'd1);

    function automatic logic amatch(input logic [7:0] alarm, input logic [6:0] now);
        return alarm[7:6] == 2'b11 || from_reg(alarm) == now;
    endfunction

    always_ff @(posedge clk) begin
        if (sel && wr && !a0) begin
            idx <= wdata[6:0];
            nmi_mask <= wdata[7];
        end
        if (sel && rd && a0 && idx == 7'h0c) begin
            pf <= 0;
            af <= 0;
            uf <= 0;
        end
        if (osc) begin
            div <= div + 1'b1;
            if (rs != 4'd0 && (div & pmask) == 15'd0)
                pf <= 1;
            if (div == 15'h7fff && !reg_b[7]) begin
                // The update
                uf <= 1;
                if (sec != 6'd59)
                    sec <= sec + 1'b1;
                else begin
                    sec <= 0;
                    if (min != 6'd59)
                        min <= min + 1'b1;
                    else begin
                        min <= 0;
                        if (hour != 5'd23)
                            hour <= hour + 1'b1;
                        else begin
                            hour <= 0;
                            dow <= dow == 3'd7 ? 3'd1 : dow + 1'b1;
                            if (day != mdays(mon, year))
                                day <= day + 1'b1;
                            else begin
                                day <= 5'd1;
                                if (mon != 4'd12)
                                    mon <= mon + 1'b1;
                                else begin
                                    mon <= 4'd1;
                                    year <= year == 7'd99 ? 7'd0 : year + 1'b1;
                                end
                            end
                        end
                    end
                end
                if (amatch(al_sec, {1'b0, sec}) && amatch(al_min, {1'b0, min}) &&
                    amatch(al_hour, {2'b0, hour}))
                    af <= 1;
            end
        end
        if (sel && wr && a0)
            case (idx)
                7'h00: sec <= 6'(from_reg(wdata));
                7'h01: al_sec <= wdata;
                7'h03: al_min <= wdata;
                7'h05: al_hour <= wdata;
                7'h02: min <= 6'(from_reg(wdata));
                7'h04: hour <= 5'(from_reg(wdata));
                7'h06: dow <= 3'(from_reg(wdata));
                7'h07: day <= 5'(from_reg(wdata));
                7'h08: mon <= 4'(from_reg(wdata));
                7'h09: year <= from_reg(wdata);
                7'h0a: reg_a <= {1'b0, wdata[6:0]};
                7'h0b: reg_b <= wdata;
                default: ;
            endcase
        if (rst) begin
            idx <= 0;
            nmi_mask <= 1;
            pf <= 0;
            af <= 0;
            uf <= 0;
        end
    end

    // Power-up: the clock and its control registers
    initial begin
        sec = 0;
        min = 0;
        hour = 5'(INIT_HOUR);
        day = 5'(INIT_DAY);
        mon = 4'(INIT_MONTH);
        year = 7'(INIT_YEAR);
        dow = 3'(INIT_DOW);
        reg_a = 8'h26;
        al_sec = 0;
        al_min = 0;
        al_hour = 0;
        reg_b = 8'h02;
        div = 0;
        osc_phase = 0;
    end
endmodule

`default_nettype wire
