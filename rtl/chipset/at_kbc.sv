// The AT's 8042 keyboard controller as the software sees it: port 60h
// (data) and 64h (status, commands), the keyboard behind it.
//
// Scan codes come in already as set 1 (rtl/input/hid_input.sv), what an
// 8042 translating the keyboard's set 2 gives the software; with
// translation off (command byte bit 6) they still come as set 1.
//
// Controller commands: 20h read / 60h write the command byte, A7h A8h
// (the mouse port: there is none) A9h (its test: no mouse), AAh self test
// (55h), ABh interface test (00h), ADh AEh disable / enable the keyboard,
// C0h input port, D0h D1h read / write the output port (bit 1: A20, bit 0:
// low resets the CPU), DDh DFh A20 off / on (as some controllers have), E0h,
// F0h-FFh pulse output lines (bit 0 low: reset the CPU). Keyboard commands
// (bytes to port 60h): FFh reset (FAh AAh), F2h identify (FAh ABh 41h),
// EDh LEDs and F3h typematic (FAh, and FAh for the byte after), EEh echo,
// F0h scan code set (FAh FAh; set 1 reported), the rest FAh.
//
// IRQ 1 is the output buffer full while the command byte enables it.
`default_nettype none

module at_kbc (
    input  wire        clk,
    input  wire        rst,             // the machine's reset
    input  wire        sel,             // 60h or 64h
    input  wire        a2,              // 64h
    input  wire        rd,              // a clock: a read (its data is rdata)
    input  wire        wr,              // a clock
    input  wire  [7:0] wdata,
    output logic [7:0] rdata,

    input  wire        kbd_valid,
    input  wire  [7:0] kbd_data,
    output wire        kbd_ready,

    output wire        irq1,
    output logic       a20,             // output port bit 1
    output logic       a20_wr,          // (a clock: a20 was written, changed or not)
    output logic       cpu_reset        // a clock
);
    logic [7:0] obuf, cmd;
    logic       obf, last_cmd, kbd_off, kbd_dis, sys;
    logic [7:0] pend;                   // a controller command waiting for its data byte
    logic [7:0] kpend;                  // a keyboard command waiting for its byte
    // Answers waiting: up to four bytes, which go before scan codes
    logic [7:0] rq [4];
    logic [2:0] rqn;

    wire take_scan = !obf && rqn == 0 && !kbd_off && !kbd_dis && kbd_valid;
    assign kbd_ready = take_scan;
    assign irq1 = obf && cmd[0];

    always_comb
        rdata = a2 ? {3'b000, 1'b1, last_cmd, sys, 1'b0, obf} : obuf;

    always_ff @(posedge clk) begin
        logic [7:0] q [4];
        logic [2:0] n;
        q = rq;
        n = rqn;
        cpu_reset <= 0;
        a20_wr <= 0;

        if (rd && !a2)
            obf <= 0;
        // The next byte into the output buffer: answers first, then scan
        // codes
        if (!obf && !(rd && !a2)) begin
            if (n != 0) begin
                obuf <= q[0];
                obf <= 1;
                q[0] = q[1];
                q[1] = q[2];
                q[2] = q[3];
                n = n - 3'd1;
            end else if (take_scan) begin
                obuf <= kbd_data;
                obf <= 1;
            end
        end

        if (wr && a2) begin
            last_cmd <= 1;
            pend <= 0;
            case (wdata)
                8'h20: begin q[2'(n)] = cmd; n = n + 3'd1; end
                8'h60, 8'hd1: pend <= wdata;
                8'ha9: begin q[2'(n)] = 8'hff; n = n + 3'd1; end
                8'haa: begin q[2'(n)] = 8'h55; n = n + 3'd1; sys <= 1; end
                8'hab: begin q[2'(n)] = 8'h00; n = n + 3'd1; end
                8'had: kbd_off <= 1;
                8'hae: kbd_off <= 0;
                8'hc0: begin q[2'(n)] = 8'hbf; n = n + 3'd1; end
                8'hd0: begin q[2'(n)] = {6'b110111, a20, 1'b1}; n = n + 3'd1; end
                8'hdd: begin a20 <= 0; a20_wr <= 1; end
                8'hdf: begin a20 <= 1; a20_wr <= 1; end
                default:
                    if (wdata[7:4] == 4'hf && !wdata[0])
                        cpu_reset <= 1;
            endcase
        end else if (wr) begin
            last_cmd <= 0;
            if (pend == 8'h60) begin
                cmd <= wdata;
                sys <= wdata[2];
                pend <= 0;
            end else if (pend == 8'hd1) begin
                a20 <= wdata[1];
                a20_wr <= 1;
                if (!wdata[0])
                    cpu_reset <= 1;
                pend <= 0;
            end else if (kpend != 0) begin
                // The keyboard command's parameter byte
                q[2'(n)] = 8'hfa;
                n = n + 3'd1;
                kpend <= 0;
            end else begin
                kbd_off <= 0;
                n = 0;              // (a command flushes what the keyboard had to say)
                case (wdata)
                    8'hff: begin
                        q[0] = 8'hfa;
                        q[1] = 8'haa;
                        n = 3'd2;
                        kbd_dis <= 0;
                    end
                    8'hf2: begin
                        q[0] = 8'hfa;
                        q[1] = 8'hab;
                        q[2] = 8'h41;
                        n = 3'd3;
                    end
                    8'hee: begin q[0] = 8'hee; n = 3'd1; end
                    8'hed, 8'hf3, 8'hf0: begin
                        q[0] = 8'hfa;
                        n = 3'd1;
                        kpend <= wdata;
                    end
                    8'hf5: begin q[0] = 8'hfa; n = 3'd1; kbd_dis <= 1; end
                    8'hf4: begin q[0] = 8'hfa; n = 3'd1; kbd_dis <= 0; end
                    default: begin q[0] = 8'hfa; n = 3'd1; end
                endcase
            end
        end

        rq <= q;
        rqn <= n;

        if (rst) begin
            obf <= 0;
            obuf <= 0;
            cmd <= 8'h45;
            last_cmd <= 0;
            kbd_off <= 0;
            kbd_dis <= 0;
            sys <= 0;
            pend <= 0;
            kpend <= 0;
            rqn <= 0;
            a20 <= 0;                   // (A20 off for DOS, as pcat.sv's gate)
        end
    end
endmodule

`default_nettype wire
