// USB keyboard and mouse reports (the boot protocol's, from usb_hid_host)
// to what the PC has: the XT keyboard's scan codes and a Microsoft serial
// mouse's bytes.
//
// rpt_valid (a clock) brings a report of port rpt_port: bytes 0-5 in rpt,
// byte 0 lowest. typ is what each port has ({port 1, port 0}: 1 a keyboard,
// 2 a mouse); a keyboard that goes away has all its keys released.
//
// Keyboard: the report lists the keys held (modifiers in byte 0, up to four
// keys in bytes 2-5). Each change becomes a make code or a break code (the
// make code with bit 7 set) of the 83-key XT keyboard. The keys that
// keyboard does not have send the code of the key that does the same
// there: the arrow and editing keys those of the numeric keypad (which is
// what they are with Num Lock off, the BIOS's start), the right Ctrl and
// Alt the left ones', keypad Enter and / the main ones'. The last key
// pressed repeats while held, after half a second, 11 times a second, as
// the XT keyboard itself does.
//
// Speed: Ctrl+Alt+minus (main or keypad) a step slower, Ctrl+Alt+plus (the
// main keyboard's =/+ or keypad +) a step faster, as the key goes down: 0
// about an XT's (4.77 MHz), 1 a Turbo XT's (8 MHz), 2 full speed. The keys
// still go to the PC as well. speed starts at 2 (TURBO) or 0.
//
// Reports from the computer (ext_*, rtl/serial/serial_link.sv, tools/remote)
// are taken as a keyboard's or a mouse's on a third port. The computer's
// keyboard counts as there for 1.5 s after its last report (the tool
// repeats its report while it runs), so its keys come up if it stops.
//
// Mouse: byte 0 the buttons (bit 0 left, bit 1 right), bytes 1 and 2 the
// motion. Motion adds up between packets, since the serial mouse's 1200
// baud carries 40 packets a second at most; a packet is three bytes:
// 01LRyyxx (the motions' top two bits), 00xxxxxx, 00yyyyyy.
`default_nettype none

module hid_input #(
    parameter int CLK_HZ = 25_200_000,
    parameter bit TURBO = 1
) (
    input  wire         clk,
    input  wire         rst,

    input  wire         rpt_valid,
    input  wire         rpt_port,
    input  wire  [47:0] rpt,
    input  wire   [3:0] typ,

    input  wire         ext_valid,
    input  wire         ext_kbd,
    input  wire  [47:0] ext_rpt,

    output wire         kbd_valid,
    output wire   [7:0] kbd_data,
    input  wire         kbd_ready,

    output logic        mouse_valid,
    output logic  [7:0] mouse_data,
    input  wire         mouse_ready,

    output logic  [1:0] speed
);
    // HID keyboard usage to XT make code (0: none)
    function automatic logic [6:0] scan(logic [7:0] u);
        case (u)
        8'h04: return 7'h1e; 8'h05: return 7'h30; 8'h06: return 7'h2e; 8'h07: return 7'h20;
        8'h08: return 7'h12; 8'h09: return 7'h21; 8'h0a: return 7'h22; 8'h0b: return 7'h23;
        8'h0c: return 7'h17; 8'h0d: return 7'h24; 8'h0e: return 7'h25; 8'h0f: return 7'h26;
        8'h10: return 7'h32; 8'h11: return 7'h31; 8'h12: return 7'h18; 8'h13: return 7'h19;
        8'h14: return 7'h10; 8'h15: return 7'h13; 8'h16: return 7'h1f; 8'h17: return 7'h14;
        8'h18: return 7'h16; 8'h19: return 7'h2f; 8'h1a: return 7'h11; 8'h1b: return 7'h2d;
        8'h1c: return 7'h15; 8'h1d: return 7'h2c;                       // A-Z
        8'h1e: return 7'h02; 8'h1f: return 7'h03; 8'h20: return 7'h04; 8'h21: return 7'h05;
        8'h22: return 7'h06; 8'h23: return 7'h07; 8'h24: return 7'h08; 8'h25: return 7'h09;
        8'h26: return 7'h0a; 8'h27: return 7'h0b;                       // 1-9, 0
        8'h28: return 7'h1c;    // Enter
        8'h29: return 7'h01;    // Esc
        8'h2a: return 7'h0e;    // Backspace
        8'h2b: return 7'h0f;    // Tab
        8'h2c: return 7'h39;    // Space
        8'h2d: return 7'h0c;    // -
        8'h2e: return 7'h0d;    // =
        8'h2f: return 7'h1a;    // [
        8'h30: return 7'h1b;    // ]
        8'h31: return 7'h2b;    // backslash
        8'h32: return 7'h2b;    // (non-US #)
        8'h33: return 7'h27;    // ;
        8'h34: return 7'h28;    // '
        8'h35: return 7'h29;    // `
        8'h36: return 7'h33;    // ,
        8'h37: return 7'h34;    // .
        8'h38: return 7'h35;    // /
        8'h39: return 7'h3a;    // Caps Lock
        8'h3a: return 7'h3b; 8'h3b: return 7'h3c; 8'h3c: return 7'h3d; 8'h3d: return 7'h3e;
        8'h3e: return 7'h3f; 8'h3f: return 7'h40; 8'h40: return 7'h41; 8'h41: return 7'h42;
        8'h42: return 7'h43; 8'h43: return 7'h44;                       // F1-F10
        8'h44: return 7'h57;    // F11
        8'h45: return 7'h58;    // F12
        8'h46: return 7'h37;    // Print Screen (the XT's PrtSc *)
        8'h47: return 7'h46;    // Scroll Lock
        8'h49: return 7'h52;    // Insert
        8'h4a: return 7'h47;    // Home
        8'h4b: return 7'h49;    // Page Up
        8'h4c: return 7'h53;    // Delete
        8'h4d: return 7'h4f;    // End
        8'h4e: return 7'h51;    // Page Down
        8'h4f: return 7'h4d;    // Right
        8'h50: return 7'h4b;    // Left
        8'h51: return 7'h50;    // Down
        8'h52: return 7'h48;    // Up
        8'h53: return 7'h45;    // Num Lock
        8'h54: return 7'h35;    // keypad /
        8'h55: return 7'h37;    // keypad *
        8'h56: return 7'h4a;    // keypad -
        8'h57: return 7'h4e;    // keypad +
        8'h58: return 7'h1c;    // keypad Enter
        8'h59: return 7'h4f; 8'h5a: return 7'h50; 8'h5b: return 7'h51; 8'h5c: return 7'h4b;
        8'h5d: return 7'h4c; 8'h5e: return 7'h4d; 8'h5f: return 7'h47; 8'h60: return 7'h48;
        8'h61: return 7'h49;                                            // keypad 1-9
        8'h62: return 7'h52;    // keypad 0
        8'h63: return 7'h53;    // keypad .
        8'h64: return 7'h56;    // (non-US backslash)
        default: return 7'h00;
        endcase
    endfunction

    // ---------------------------------------------------------------------
    // The computer's reports: each waits for a clock without a USB report

    logic        e_pend, e_kbd;
    logic [47:0] e_rpt;
    logic [25:0] e_alive;
    wire         e_take = e_pend && !rpt_valid;
    localparam int ALIVE = CLK_HZ * 3 / 2;
    always_ff @(posedge clk) begin
        if (e_take)
            e_pend <= 0;
        if (ext_valid) begin
            e_pend <= 1;
            e_kbd <= ext_kbd;
            e_rpt <= ext_rpt;
        end
        if (e_take && e_kbd)
            e_alive <= 26'(ALIVE);
        else if (e_alive != 0)
            e_alive <= e_alive - 1'b1;
        if (rst) begin
            e_pend <= 0;
            e_alive <= 0;
        end
    end

    // ---------------------------------------------------------------------
    // Keyboard

    wire kbd_port_gone = typ[1:0] != 2'd1 && typ[3:2] != 2'd1 && e_alive == 0;
    wire u_kbd = rpt_valid && typ[{rpt_port, 1'b0} +: 2] == 2'd1;
    wire e_kbd_take = e_take && e_kbd;

    // The modifiers as the XT has them: Ctrl, left Shift, right Shift, Alt
    function automatic logic [3:0] mods4(logic [7:0] m);
        return {m[2] | m[6], m[5], m[1], m[0] | m[4]};
    endfunction
    function automatic logic [6:0] mod_scan(logic [1:0] i);
        case (i)
        2'd0: return 7'h1d;
        2'd1: return 7'h2a;
        2'd2: return 7'h36;
        default: return 7'h38;
        endcase
    endfunction

    logic  [3:0] o_mods, n_mods;
    logic  [7:0] o_keys [4];
    logic  [7:0] n_keys [4];
    logic        k_run, k_new;          // comparing; a report waits
    logic [47:0] k_rpt;
    logic  [3:0] step;                  // 0-3 modifiers, 4-7 old keys, 8-11 new keys
    logic  [6:0] rep_code;              // the key that repeats (0: none)
    logic [23:0] rep_t;
    localparam int REP_DELAY = CLK_HZ / 2;
    localparam int REP_RATE = CLK_HZ / 11;

    // The scan codes' queue
    logic  [7:0] fifo [16];
    logic  [4:0] f_wp, f_rp;
    wire         f_full = f_wp[3:0] == f_rp[3:0] && f_wp[4] != f_rp[4];
    assign kbd_valid = f_wp != f_rp;
    assign kbd_data = fifo[f_rp[3:0]];

    always_ff @(posedge clk) begin
        logic       put;
        logic [7:0] code;
        logic [7:0] key;
        logic       held;
        put = 0;
        code = 0;
        key = 0;
        held = 0;

        if (kbd_valid && kbd_ready)
            f_rp <= f_rp + 1'b1;
        if (rep_t != 0)
            rep_t <= rep_t - 1'b1;

        // A keyboard's report (not a rollover error's), or none left: all up
        if (u_kbd && rpt[23:16] != 8'h01) begin
            k_rpt <= rpt;
            k_new <= 1;
        end else if (e_kbd_take && e_rpt[23:16] != 8'h01) begin
            k_rpt <= e_rpt;
            k_new <= 1;
        end else if (kbd_port_gone && (o_mods != 0 || o_keys[0] != 0 || o_keys[1] != 0 ||
                                       o_keys[2] != 0 || o_keys[3] != 0) && !k_run && !k_new) begin
            k_rpt <= 0;
            k_new <= 1;
        end

        // Speed: Ctrl (either) and Alt (either) with minus or plus, newly
        // down (a report repeated while they are held changes nothing)
        if (k_new && !k_run && (k_rpt[0] | k_rpt[4]) && (k_rpt[2] | k_rpt[6]))
            for (int i = 0; i < 4; i++) begin
                key = k_rpt[16 + 8 * i +: 8];
                held = 0;
                for (int j = 0; j < 4; j++)
                    held |= o_keys[j] == key;
                if (!held && (key == 8'h2d || key == 8'h56) && speed != 2'd0)
                    speed <= speed - 2'd1;
                if (!held && (key == 8'h2e || key == 8'h57) && speed != 2'd2)
                    speed <= speed + 2'd1;
            end
        key = 0;
        held = 0;

        if (!k_run) begin
            if (k_new) begin
                k_new <= 0;
                k_run <= 1;
                step <= 0;
                n_mods <= mods4(k_rpt[7:0]);
                for (int i = 0; i < 4; i++)
                    n_keys[i] <= k_rpt[16 + 8 * i +: 8];
            end else if (rep_code != 0 && rep_t == 0 && !f_full) begin
                put = 1;
                code = {1'b0, rep_code};
                rep_t <= 24'(REP_RATE);
            end
        end else if (!f_full) begin
            step <= step + 1'b1;
            if (step < 4'd4) begin
                if (n_mods[step[1:0]] != o_mods[step[1:0]]) begin
                    put = 1;
                    code = {!n_mods[step[1:0]], mod_scan(step[1:0])};
                end
            end else if (step < 4'd8) begin
                // A key no longer held
                key = o_keys[step[1:0]];
                for (int i = 0; i < 4; i++)
                    held |= n_keys[i] == key;
                if (key != 0 && !held && scan(key) != 0) begin
                    put = 1;
                    code = {1'b1, scan(key)};
                    if (scan(key) == rep_code)
                        rep_code <= 0;
                end
            end else begin
                // A key newly held
                key = n_keys[step[1:0]];
                for (int i = 0; i < 4; i++)
                    held |= o_keys[i] == key;
                if (key != 0 && !held && scan(key) != 0) begin
                    put = 1;
                    code = {1'b0, scan(key)};
                    rep_code <= scan(key);
                    rep_t <= 24'(REP_DELAY);
                end
                if (step == 4'd11) begin
                    k_run <= 0;
                    o_mods <= n_mods;
                    for (int i = 0; i < 4; i++)
                        o_keys[i] <= n_keys[i];
                end
            end
        end

        if (put) begin
            fifo[f_wp[3:0]] <= code;
            f_wp <= f_wp + 1'b1;
        end

        if (rst) begin
            f_wp <= 0;
            f_rp <= 0;
            k_run <= 0;
            k_new <= 0;
            o_mods <= 0;
            for (int i = 0; i < 4; i++)
                o_keys[i] <= 0;
            rep_code <= 0;
            rep_t <= 0;
            speed <= TURBO ? 2'd2 : 2'd0;
        end
    end

    // ---------------------------------------------------------------------
    // Mouse

    logic signed [9:0] ax, ay;          // motion not sent yet
    logic  [1:0] btn, btn_sent;
    logic  [1:0] m_st;                  // 0 idle, 1-3 the packet's bytes
    logic signed [7:0] px, py;

    function automatic logic signed [9:0] sat_add(logic signed [9:0] a, logic signed [7:0] d);
        logic signed [10:0] s;
        s = 11'(a) + 11'(d);
        if (s > 11'sd511)
            return 10'sd511;
        if (s < -11'sd512)
            return -10'sd512;
        return s[9:0];
    endfunction
    function automatic logic signed [7:0] clamp(logic signed [9:0] a);
        if (a > 10'sd127)
            return 8'sd127;
        if (a < -10'sd127)
            return -8'sd127;
        return a[7:0];
    endfunction

    always_ff @(posedge clk) begin
        logic signed [9:0] nx, ny;
        logic signed [7:0] cx, cy;
        cx = 0;
        cy = 0;
        nx = ax;
        ny = ay;
        if (rpt_valid && typ[{rpt_port, 1'b0} +: 2] == 2'd2) begin
            btn <= rpt[1:0];
            nx = sat_add(nx, rpt[15:8]);
            ny = sat_add(ny, rpt[23:16]);
        end else if (e_take && !e_kbd) begin
            btn <= e_rpt[1:0];
            nx = sat_add(nx, e_rpt[15:8]);
            ny = sat_add(ny, e_rpt[23:16]);
        end
        case (m_st)
        2'd0:
            if (nx != 0 || ny != 0 || btn != btn_sent) begin
                cx = clamp(nx);
                cy = clamp(ny);
                px <= cx;
                py <= cy;
                nx = nx - 10'(cx);
                ny = ny - 10'(cy);
                btn_sent <= btn;
                mouse_data <= {2'b01, btn[0], btn[1], cy[7:6], cx[7:6]};
                mouse_valid <= 1;
                m_st <= 2'd1;
            end
        2'd1:
            if (mouse_ready) begin
                mouse_data <= {2'b00, px[5:0]};
                m_st <= 2'd2;
            end
        2'd2:
            if (mouse_ready) begin
                mouse_data <= {2'b00, py[5:0]};
                m_st <= 2'd3;
            end
        default:
            if (mouse_ready) begin
                mouse_valid <= 0;
                m_st <= 2'd0;
            end
        endcase
        ax <= nx;
        ay <= ny;
        if (rst) begin
            ax <= 0;
            ay <= 0;
            btn <= 0;
            btn_sent <= 0;
            m_st <= 0;
            mouse_valid <= 0;
        end
    end
endmodule

`default_nettype wire
