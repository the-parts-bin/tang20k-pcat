// The IBM VGA, as this board runs it: kr260-pc's EGA/VGA (its
// rtl/video/ega/ega.sv) reduced to the VGA, with its video memory in SDRAM
// and its pipeline paced by an output FIFO.
//
// Structured after the EGA's chips: sequencer, CRTC, graphics controller,
// attribute controller, and the DAC (256 x 18 bits, pel mask), all registers
// readable.
//
// The CPU side: the I/O registers (3B0-3DF), and the CPU's reads and writes
// of video memory through the graphics controller (rotate, set/reset, logic
// function, bit mask, the latches, colour compare, write mode 3) and the
// sequencer (map mask, odd/even, chain 4). The address mapping is the
// hardware's as 86Box has it (vid_svga.c): odd/even clears A0, chain 4 picks
// the plane with A1-A0 and clears them, and the latches load from the CPU's
// address itself, before either.
//
// The display: characters of 8 dots (the sequencer's 9-dot setting is
// ignored), twice as long with the half dot clock; the CRTC counts
// characters, scan lines and character rows and gives the memory address of
// each character; the fetch reads the four planes there (and in text modes
// the glyph row); the serialiser and the attribute controller turn them into
// DAC indices (in 256-colour mode a byte a pixel, each half through the
// palette). A character comes out two character clocks after its fetch, the
// display enable delayed to match (the display enable skew is ignored, as
// on the VGA: FreeVGA, IBM).
//
// As built here:
// - One dot clock, 25.2 MHz (clk_o), whatever the miscellaneous output
//   register selects: with 8-dot characters the 720-dot text modes come out
//   640 dots wide at the same line and frame rates, so the picture can go to
//   an HDMI monitor as it is.
// - The display pipeline (sequencer, CRTC, fetch, attribute controller)
//   runs on clk, a dot whenever the output FIFO has room (and the next
//   character's fetch is done): the FIFO's dots go out on clk_o, through the
//   DAC, one a clock ("Output" below).
// - Video memory is outside, a 32-bit word per address (a byte a plane) in
//   SDRAM (rtl/mem/sdram.sv): the display's fetch on xm_disp_*, a word a
//   character, as soon as it can be had; the CPU's reads and writes one at
//   a time on xm_*. A CPU read takes one or two of those (mem_rdone when its
//   data is there), a write is on its way while mem_wbusy.
// - The text modes' glyphs, which the VGA reads from plane 2 with a second
//   fetch a character, the outside memory reads itself as part of the
//   display's fetch (from the character code and attribute it has just
//   read: xm_disp_info tells it the fonts and the row).

module vga (
    input  wire         clk,            // the CPU's side and the display pipeline
    input  wire         rst,
    input  wire         clk_o,          // the output's, the dot clock (25.2 MHz):
    input  wire         rst_o,          // the FIFO's dots go out there, one a clock

    // CPU I/O: ports 3B0-3DF. io_sel: the card answers a read of io_a.
    // Reads may be levels: side effects happen on the first cycle.
    input  wire         io_wr,
    input  wire         io_rd,
    input  wire   [9:0] io_a,
    input  wire   [7:0] io_wdata,
    output logic  [7:0] io_rdata,
    output logic        io_sel,

    // CPU memory, A0000-BFFFF. mem_sel: the card decodes mem_a (with the
    // RAM enabled). A read's data is on mem_rdata from mem_rdone (until
    // mem_rd falls); a write has yet to reach the memory while mem_wbusy.
    input  wire         mem_wr,
    input  wire         mem_rd,
    input  wire  [19:0] mem_a,
    input  wire   [7:0] mem_wdata,
    output logic  [7:0] mem_rdata,
    output logic        mem_sel,
    output logic        mem_rdone,
    output logic        mem_wbusy,
    // Video memory, the CPU's side (xm_req and the rest held until xm_ack,
    // which brings a read's word on xm_q) and the display's
    output logic        xm_req,
    output logic        xm_we,
    output logic [15:0] xm_a,
    output logic  [3:0] xm_be,
    output logic [31:0] xm_wd,
    input  wire         xm_ack,
    input  wire  [31:0] xm_q,
    output wire         xm_disp_req,
    output wire  [15:0] xm_disp_a,
    output wire  [11:0] xm_disp_info,   // {text, font A, font B, row}: the glyph's too
    input  wire         xm_disp_valid,
    input  wire  [31:0] xm_disp_q,
    input  wire   [7:0] xm_disp_g,      // text: the glyph's row
    // The sync polarities the software set (miscellaneous output bits 7-6:
    // vertical, horizontal; 1 negative); hs and vs are positive pulses
    output wire   [1:0] sync_pol,

    output logic        irq,            // vertical retrace interrupt (IRQ2)

    // The raster, on clk_o
    output logic        hs,
    output logic        vs,
    output logic        blank,
    output logic        de,             // display enable: the picture, not its border
    output logic [23:0] rgb,
    output logic        fx_under,       // a clock of clk_o with no dot (the FIFO empty)
    output logic        fx_low          // (on clk) the FIFO under half full (the fetch is behind)
);

    // ---------------------------------------------------------------------
    // Registers

    logic [7:0] misc;                   // miscellaneous output (3C2)
    logic [1:0] feature;                // feature control (3xA)
    logic [4:0] seq_a;                  // sequencer (3C4/3C5)
    logic [7:0] seq [0:4];
    logic [3:0] gc_a;                   // graphics controller (3CE/3CF)
    logic [7:0] gc [0:8];
    logic       ac_ff;                  // attribute controller: 0 address, 1 data
    logic [5:0] ac_a;                   // bit 5: palette address source
    logic [5:0] ac_pal [0:15];
    logic [7:0] ac_mode, ac_overscan, ac_plane_en, ac_pan, ac_csel;
    logic [5:0] crtc_a;                 // CRTC (3x4/3x5)
    logic [7:0] crtc [0:24];
    logic       vga_en;                 // video subsystem enable (3C3)
    // DAC: pel mask, write and read index, the component (0-2) of the entry
    // being written or read, the state (3C7: 0 written 3C8, 3 3C7)
    logic [7:0]  dac_mask, dac_wi, dac_ri;
    logic [1:0]  dac_wc, dac_rc, dac_state;
    logic [11:0] dac_rg;                // red and green, written
    logic [7:0]  dac_rq;                // the component read
    wire  [17:0] dac_rd;                // the entry at dac_ri (the clock after)

    wire colour = misc[0];              // CRTC and status at 3Dx, else 3Bx
    wire [9:0] crtc_base = colour ? 10'h3d0 : 10'h3b0;

    wire [3:0] map_mask    = seq[2][3:0];
    wire       seq_oe      = !seq[4][2];// odd/even writes
    wire       chain4      = seq[4][3];
    wire [3:0] set_reset   = gc[0][3:0];
    wire [3:0] en_set_reset= gc[1][3:0];
    wire [3:0] col_cmp     = gc[2][3:0];
    wire [2:0] rot_count   = gc[3][2:0];
    wire [1:0] rot_fn      = gc[3][4:3];
    wire [1:0] read_map    = gc[4][1:0];
    wire [1:0] write_mode  = gc[5][1:0];
    wire       read_mode   = gc[5][3];
    wire       gc_oe       = gc[5][4];  // odd/even reads
    wire       cga_shift   = gc[5][5];  // serialiser: CGA 2-bit pixels
    wire       shift256    = gc[5][6];  // serialiser: 8-bit pixels
    wire [1:0] mem_map     = gc[6][3:2];
    wire [3:0] col_dc      = gc[7][3:0];
    wire [7:0] bit_mask    = gc[8];

    // CRTC registers 0-7 are write-protected by 11h bit 7 (but for 7's line
    // compare bit)
    wire crtc_protect = crtc[17][7];

    // Reads: side effects (the DAC) once, on the first cycle of a read
    logic io_rd_d;
    always_ff @(posedge clk)
        io_rd_d <= io_rd;
    wire io_rd_first = io_rd && !io_rd_d;

    always_ff @(posedge clk) begin
        if (rst) begin
            misc <= 0;
            feature <= 0;
            seq_a <= 0;
            gc_a <= 0;
            ac_ff <= 0;
            ac_a <= 0;
            crtc_a <= 0;
            for (int i = 0; i < 5; i++)
                seq[i] <= 0;
            for (int i = 0; i < 9; i++)
                gc[i] <= 0;
            for (int i = 0; i < 25; i++)
                crtc[i] <= 0;
            ac_mode <= 0;
            ac_overscan <= 0;
            ac_plane_en <= 0;
            ac_pan <= 0;
            ac_csel <= 0;
            vga_en <= 1;
            dac_mask <= 8'hff;
            dac_wi <= 0;
            dac_ri <= 0;
            dac_wc <= 0;
            dac_rc <= 0;
            dac_state <= 0;
        end else begin
            if (io_wr)
                casez (io_a)
                10'h3c0:
                    if (!ac_ff) begin
                        ac_a <= io_wdata[5:0];
                        ac_ff <= 1;
                    end else begin
                        if (ac_a[4:0] < 16) begin
                            if (!ac_a[5])
                                ac_pal[ac_a[3:0]] <= io_wdata[5:0];
                        end else
                            case (ac_a[4:0])
                            5'h10: ac_mode <= io_wdata;
                            5'h11: ac_overscan <= io_wdata;
                            5'h12: ac_plane_en <= io_wdata;
                            5'h13: ac_pan <= io_wdata;
                            5'h14: ac_csel <= io_wdata;
                            default: ;
                            endcase
                        ac_ff <= 0;
                    end
                10'h3c2: misc <= io_wdata;
                10'h3c3: vga_en <= io_wdata[0];
                10'h3c4: seq_a <= io_wdata[4:0];
                10'h3c5: if (seq_a < 5) seq[seq_a[2:0]] <= io_wdata;
                10'h3c6: dac_mask <= io_wdata;
                10'h3c7: begin
                    dac_ri <= io_wdata;
                    dac_rc <= 0;
                    dac_state <= 2'd3;
                end
                10'h3c8: begin
                    dac_wi <= io_wdata;
                    dac_wc <= 0;
                    dac_state <= 2'd0;
                end
                10'h3c9: begin
                    // (the entry itself: vga_dac, below)
                    case (dac_wc)
                    2'd0: dac_rg[11:6] <= io_wdata[5:0];
                    2'd1: dac_rg[5:0] <= io_wdata[5:0];
                    default: dac_wi <= dac_wi + 1'b1;
                    endcase
                    dac_wc <= dac_wc == 2'd2 ? 2'd0 : dac_wc + 1'b1;
                end
                10'h3ce: gc_a <= io_wdata[3:0];
                10'h3cf: if (gc_a < 9) gc[gc_a] <= io_wdata;
                default:
                    if (io_a == crtc_base + 4)
                        crtc_a <= io_wdata[5:0];
                    else if (io_a == crtc_base + 5) begin
                        if (crtc_a < 25) begin
                            if (crtc_protect && crtc_a < 7)
                                ;
                            else if (crtc_protect && crtc_a == 7)
                                crtc[7][4] <= io_wdata[4];
                            else
                                crtc[crtc_a[4:0]] <= io_wdata;
                        end
                    end else if (io_a == crtc_base + 10)
                        feature <= io_wdata[1:0];
                endcase
            // Input status 1 resets the attribute controller's flip-flop
            if (io_rd && io_a == crtc_base + 10)
                ac_ff <= 0;
            // DAC reads: the component, then the next
            if (io_rd_first && io_a == 10'h3c9) begin
                case (dac_rc)
                2'd0: dac_rq <= {2'b00, dac_rd[17:12]};
                2'd1: dac_rq <= {2'b00, dac_rd[11:6]};
                default: dac_rq <= {2'b00, dac_rd[5:0]};
                endcase
                if (dac_rc == 2'd2) begin
                    dac_rc <= 0;
                    dac_ri <= dac_ri + 1'b1;
                end else
                    dac_rc <= dac_rc + 1'b1;
            end
        end
    end

    // ---------------------------------------------------------------------
    // CPU memory: the mapping

    logic [15:0] cpu_off;               // where the data goes or comes from
    logic [15:0] latch_off;             // where reads load the latches
    always_comb begin
        case (mem_map)
        2'd0: mem_sel = mem_a[19:17] == 3'b101;         // A0000, 128K
        2'd1: mem_sel = mem_a[19:16] == 4'ha;           // A0000, 64K
        2'd2: mem_sel = mem_a[19:15] == 5'b10110;       // B0000, 32K
        2'd3: mem_sel = mem_a[19:15] == 5'b10111;       // B8000, 32K
        endcase
        mem_sel = mem_sel && misc[1] && vga_en;
        cpu_off = mem_map[1] ? {1'b0, mem_a[14:0]} : mem_a[15:0];
        latch_off = cpu_off;
        // Writes: odd/even by the sequencer; reads by the graphics
        // controller; chain 4 for both
        if (chain4)
            cpu_off[1:0] = 0;
        else if (mem_wr ? seq_oe : gc_oe)
            cpu_off[0] = 0;
    end

    // Write data per plane (the graphics controller)
    function automatic logic [7:0] logic_fn(logic [7:0] d, logic [7:0] latch, logic [7:0] mask);
        case (rot_fn)
        2'd0: return (d & mask) | (latch & ~mask);
        2'd1: return (d | ~mask) & latch;
        2'd2: return (d & mask) | latch;
        default: return (d & mask) ^ latch;
        endcase
    endfunction

    logic [7:0]  latch [0:3];
    logic [31:0] wr_q;
    logic [3:0]  wr_en;
    always_comb begin
        logic [7:0] rot;
        rot = 8'((({mem_wdata, mem_wdata}) >> rot_count));
        if (chain4)
            wr_en = map_mask & (4'b0001 << mem_a[1:0]);
        else
            wr_en = map_mask & (seq_oe ? (4'b0101 << mem_a[0]) : 4'hf);
        for (int p = 0; p < 4; p++)
            case (write_mode)
            2'd0: wr_q[p*8 +: 8] = logic_fn(en_set_reset[p] ? {8{set_reset[p]}} : rot, latch[p], bit_mask);
            2'd1: wr_q[p*8 +: 8] = latch[p];
            2'd2: wr_q[p*8 +: 8] = logic_fn({8{mem_wdata[p]}}, latch[p], bit_mask);
            // set/reset through the bit mask and the rotated data
            default: wr_q[p*8 +: 8] = logic_fn({8{set_reset[p]}}, latch[p], bit_mask & rot);
            endcase
    end

    // ---------------------------------------------------------------------
    // The CPU's side of the video memory.
    //
    // One access at a time on xm_*, in this order of preference: a write
    // (mem_wr's, taken when it comes with its address, planes and data as
    // the graphics controller makes them then), a read's one or two words
    // (the data's address, then the latches' if it is another: odd/even and
    // chain 4). Reads return one plane in read mode 0 (odd/even: the pair's
    // plane by A0, chain 4: by A1-A0), the colour compare of the latches in
    // read mode 1.

    localparam logic [1:0] OP_W = 0, OP_RD = 1, OP_RL = 2;
    // The CPU's writes, done (planes, masks) and queued, four: the CPU goes
    // on while the memory takes them; reads wait for the queue (each entry
    // its own registers with plain enables)
    logic [15:0] wf_a [4];
    logic  [3:0] wf_be [4];
    logic [31:0] wf_d [4];
    logic  [1:0] wf_h;
    logic  [2:0] wf_n;
    wire         w_pend = wf_n != 0;
    wire         wf_push = mem_wr && mem_sel && wr_en != 0;
    wire   [1:0] wf_in = 2'(wf_h + 2'(wf_n));
    for (genvar e = 0; e < 4; e++) begin : g_wf
        always_ff @(posedge clk)
            if (wf_push && wf_in == 2'(e)) begin
                wf_a[e] <= cpu_off;
                wf_be[e] <= wr_en;
                wf_d[e] <= wr_q;
            end
    end
    logic  [2:0] r_st;                  // 1 data wanted, 2 under way, 3 latches wanted, 4 under way
    logic [15:0] r_a, r_la;
    logic  [1:0] rd_a;
    logic  [1:0] op;
    logic        rd_lvl;

    function automatic logic [7:0] rd_byte(logic [31:0] w, logic [1:0] ra);
        logic [1:0] plane;
        if (chain4)
            plane = ra;
        else if (gc_oe)
            plane = {read_map[1], ra[0]};
        else
            plane = read_map;
        return w[{plane, 3'b000} +: 8];
    endfunction
    function automatic logic [7:0] rd_diff(logic [31:0] w);
        logic [7:0] diff;
        diff = 0;
        for (int p = 0; p < 4; p++)
            diff |= (w[p*8 +: 8] ^ {8{col_cmp[p]}}) & {8{col_dc[p]}};
        return diff;
    endfunction

    assign mem_wbusy = wf_n == 3'd4;

    always_ff @(posedge clk) begin
        logic wf_pop;
        rd_lvl <= mem_rd && mem_sel;

        // The CPU's requests (writes: the queue above)
        wf_pop = 0;
        if (mem_rd && mem_sel && !rd_lvl) begin
            r_st <= 3'd1;
            r_a <= cpu_off;
            r_la <= latch_off;
            rd_a <= mem_a[1:0];
        end
        if (!mem_rd)
            mem_rdone <= 0;

        // The memory
        if (!xm_req) begin
            if (w_pend) begin
                xm_req <= 1;
                xm_we <= 1;
                xm_a <= wf_a[wf_h];
                xm_be <= wf_be[wf_h];
                xm_wd <= wf_d[wf_h];
                op <= OP_W;
            end else if (r_st == 3'd1 || r_st == 3'd3) begin
                xm_req <= 1;
                xm_we <= 0;
                xm_a <= r_st == 3'd1 ? r_a : r_la;
                op <= r_st == 3'd1 ? OP_RD : OP_RL;
                r_st <= r_st + 1'b1;
            end
        end else if (xm_ack) begin
            xm_req <= 0;
            case (op)
            OP_W: begin
                wf_pop = 1;
                wf_h <= wf_h + 1'b1;
            end
            OP_RD: begin
                if (!read_mode)
                    mem_rdata <= rd_byte(xm_q, rd_a);
                if (r_la == r_a) begin
                    for (int p = 0; p < 4; p++)
                        latch[p] <= xm_q[p*8 +: 8];
                    if (read_mode)
                        mem_rdata <= ~rd_diff(xm_q);
                    r_st <= 0;
                    mem_rdone <= mem_rd;
                end else
                    r_st <= 3'd3;
            end
            default: begin                  // OP_RL
                for (int p = 0; p < 4; p++)
                    latch[p] <= xm_q[p*8 +: 8];
                if (read_mode)
                    mem_rdata <= ~rd_diff(xm_q);
                r_st <= 0;
                mem_rdone <= mem_rd;
            end
            endcase
        end

        wf_n <= wf_n + 3'(wf_push) - 3'(wf_pop);
        if (rst) begin
            wf_h <= 0;
            wf_n <= 0;
            r_st <= 0;
            mem_rdone <= 0;
            xm_req <= 0;
            xm_we <= 0;
        end
    end

    // ---------------------------------------------------------------------
    // Sequencer: dots and characters

    logic      dce;                     // a dot now (fx_go: the output FIFO, below)
    wire       half    = seq[1][3];     // dot clock / 2
    wire       screen_off = seq[1][5];
    logic      hph;                     // half clock phase
    logic [2:0] dot;                    // dot within the character
    wire       pce     = dce && (!half || hph);   // a pixel
    wire       cclk    = pce && dot == 3'd7;

    always_ff @(posedge clk)
        if (rst) begin
            hph <= 0;
            dot <= 0;
        end else if (dce) begin
            hph <= !hph;
            if (pce)
                dot <= dot + 1'b1;
        end

    // ---------------------------------------------------------------------
    // CRTC

    wire [9:0] vt   = {crtc[7][5], crtc[7][0], crtc[6]};
    wire [9:0] vde  = {crtc[7][6], crtc[7][1], crtc[18]};
    wire [9:0] vrs  = {crtc[7][7], crtc[7][2], crtc[16]};
    wire [9:0] svb  = {crtc[9][5], crtc[7][3], crtc[21]};
    wire [9:0] lcmp = {crtc[9][6], crtc[7][4], crtc[24]};
    wire [8:0] htot = 9'(crtc[0]) + 9'd4;   // the last character of a line
    wire [1:0] hskew = crtc[5][6:5];    // horizontal retrace delay
    wire [15:0] start_a = {crtc[12], crtc[13]} + 16'(crtc[8][6:5]);
    wire [15:0] row_step = {7'd0, crtc[19], 1'b0};     // a row's memory: twice the offset
    wire [15:0] cursor_a = {crtc[14], crtc[15]};
    wire [7:0] mode_ctl = crtc[23];
    wire       dword = crtc[20][6];
    wire       count4 = crtc[20][5];
    wire       dbl_scan = crtc[9][7];
    wire [4:0] max_scan = crtc[9][4:0];
    wire [4:0] underline = crtc[20][4:0];

    logic [8:0]  hc;                    // character in the line
    logic [9:0]  vc;                    // scan line
    logic [4:0]  rs;                    // row scan (line in the character row)
    logic        rs_half;               // scan doubling: the second line
    logic [15:0] ma_row;                // memory address of the row
    logic [15:0] sa_latch;              // start address, latched at vertical retrace
    logic        hblank, hsync, vblank, vsync, vint;
    logic        split;                 // past the line compare this frame
    logic [4:0]  frame;                 // blink counter

    // Cursor rows: start to end, none when start > end or 0Ah bit 5 set
    function automatic logic cursor_row(logic [4:0] r);
        return !crtc[10][5] && r >= crtc[10][4:0] && r <= crtc[11][4:0];
    endfunction

    // The address of character n of the row
    function automatic logic [15:0] crtc_addr(logic [15:0] ma, logic [4:0] row);
        logic [15:0] a;
        a = ma;
        if (dword)                      // doubleword mode
            a = {ma[13:0], ma[15:14]};
        else if (!mode_ctl[6])          // word mode
            a = {ma[14:0], mode_ctl[5] ? ma[15] : ma[13]};
        if (!mode_ctl[0])               // CGA: A13 from row scan bit 0
            a[13] = row[0];
        if (!mode_ctl[1])               // Hercules: A14 from row scan bit 1
            a[14] = row[1];
        return a;
    endfunction

    // Per character: the CRTC's outputs at its fetch
    typedef struct packed {
        logic de;                       // display enable
        logic blank;
        logic cursor;
    } cflags_t;

    cflags_t cf [0:2];                  // cf[0] the newest character
    logic [15:0] fetch_a;
    logic [4:0]  fetch_rs;

    always_ff @(posedge clk) begin
        if (rst) begin
            hc <= 0;
            vc <= 0;
            rs <= 0;
            rs_half <= 0;
            ma_row <= 0;
            sa_latch <= 0;
            hblank <= 0;
            hsync <= 0;
            vblank <= 0;
            vsync <= 0;
            vint <= 0;
            split <= 0;
            frame <= 0;
        end else begin
            if (!crtc[17][4])            // 11h bit 4 clear: cleared
                vint <= 0;
            if (cclk) begin
                logic [8:0]  nhc;
                logic [9:0]  nvc;
                logic [4:0]  nrs;
                logic        nhalf;
                logic [15:0] nrow, ma;
                logic        nhb, nhs, nvb, nvs, line;
                nvc = vc;
                nrs = rs;
                nhalf = rs_half;
                nrow = ma_row;
                nvb = vblank;
                nvs = vsync;
                line = hc == htot;
                nhc = line ? 9'd0 : hc + 1'b1;
                if (line) begin
                    if (vc == vt) begin
                        // A new frame
                        nvc = 0;
                        nrs = crtc[8][4:0];
                        nhalf = 0;
                        nrow = sa_latch;
                        split <= 0;
                        frame <= frame + 1'b1;
                    end else begin
                        nvc = vc + 1'b1;
                        if (dbl_scan && !rs_half)
                            nhalf = 1;
                        else begin
                            nhalf = 0;
                            if (rs == max_scan) begin
                                nrs = 0;
                                nrow = ma_row + row_step;
                            end else
                                nrs = rs + 1'b1;
                        end
                    end
                    if (nvc == lcmp) begin
                        nrow = 0;
                        nrs = 0;
                        nhalf = 0;
                        split <= 1;
                    end
                    if (nvc == svb)
                        nvb = 1;
                    else if (vblank && nvc[7:0] == crtc[22])
                        nvb = 0;
                    if (nvc == vrs) begin
                        nvs = 1;
                        sa_latch <= start_a;
                        if (!crtc[17][5] && crtc[17][4])
                            vint <= 1;
                    end else if (vsync && nvc[3:0] == crtc[17][3:0])
                        nvs = 0;
                end
                nhb = hblank;
                if (nhc == 9'(crtc[2]))
                    nhb = 1;
                else if (hblank && nhc[5:0] == {crtc[5][7], crtc[3][4:0]})
                    nhb = 0;
                nhs = hsync;
                if (nhc == 9'(crtc[4]) + 9'(hskew))
                    nhs = 1;
                else if (hsync && 5'(nhc - 9'(hskew)) == crtc[5][4:0])
                    nhs = 0;
                hc <= nhc;
                vc <= nvc;
                rs <= nrs;
                rs_half <= nhalf;
                ma_row <= nrow;
                hblank <= nhb;
                hsync <= nhs;
                vblank <= nvb;
                vsync <= nvs;

                // This character's fetch
                ma = nrow + (count4 ? 16'(nhc[8:2]) : mode_ctl[3] ? 16'(nhc[8:1]) : 16'(nhc));
                fetch_a <= crtc_addr(ma, nrs);
                fetch_rs <= nrs;
                for (int i = 2; i > 0; i--)
                    cf[i] <= cf[i-1];
                cf[0].de <= nhc <= 9'(crtc[1]) && nvc <= vde;
                cf[0].blank <= nhb || nvb;
                cf[0].cursor <= !ac_mode[0] && ma == cursor_a + 16'(crtc[11][6:5]) &&
                                cursor_row(nrs) && frame[3];
            end
        end
    end

    // ---------------------------------------------------------------------
    // Fetch: the four planes at the character's address, and in text modes
    // the glyph's row, which the outside memory reads itself (from the
    // character and attribute it has just read: rtl/mem/sdram.sv). Character
    // maps: 8, the third select bit for the 8K half. Only characters shown
    // are fetched, and the one after them, which pel panning can show part
    // of: the border and the blanking need none.

    logic [1:0]  fst;                   // 1 fetch_a set, 2 the memory's
    logic [31:0] f_planes;
    logic [7:0]  f_glyph;
    logic [4:0]  f_rs;
    wire  [2:0]  font_a = {seq[3][5], seq[3][3:2]};
    wire  [2:0]  font_b = {seq[3][4], seq[3][1:0]};
    wire   fx_fetch = cf[0].de || cf[1].de;
    assign xm_disp_req = fst == 2'd1 && fx_fetch;
    assign xm_disp_a = fetch_a;
    assign xm_disp_info = {!ac_mode[0], font_a, font_b, fetch_rs};

    always_ff @(posedge clk)
        if (rst)
            fst <= 0;
        else if (cclk)
            fst <= 1;                           // fetch_a is set now
        else
            case (fst)
            2'd1: fst <= fx_fetch ? 2'd2 : 2'd0;
            2'd2:
                if (xm_disp_valid) begin
                    // The planes and (text) the glyph's row
                    f_planes <= xm_disp_q;
                    f_glyph <= xm_disp_g;
                    f_rs <= fetch_rs;
                    fst <= 0;
                end
            default: fst <= 0;
            endcase

    // ---------------------------------------------------------------------
    // Serialiser and attribute controller: per character, eight DAC indices

    logic [7:0] s_dots [0:7];           // the character being shifted out
    logic [7:0] n_dots [0:7];           // the next one (for pel panning)
    wire        text_blink = frame[4];  // the blink phase for attribute bit 7

    // A 4-bit colour through the palette: the DAC index, its top bits from
    // the colour select register
    function automatic logic [7:0] palette(logic [3:0] idx);
        logic [5:0] p;
        p = ac_a[5] ? ac_pal[idx] : 6'd0;
        return {ac_csel[3:2], ac_mode[7] ? ac_csel[1:0] : p[5:4], p[3:0]};
    endfunction

    // 256 colours: each half of the byte through the palette's low bits
    function automatic logic [7:0] palette8(logic [7:0] b);
        logic [5:0] hi, lo;
        hi = ac_a[5] ? ac_pal[b[7:4]] : 6'd0;
        lo = ac_a[5] ? ac_pal[b[3:0]] : 6'd0;
        return {hi[3:0], lo[3:0]};
    endfunction

    always_ff @(posedge clk)
        if (cclk) begin
            logic [7:0] g, attr;
            logic [3:0] fg, bg, idx;
            logic       blink_mode;
            for (int i = 0; i < 8; i++)
                s_dots[i] <= n_dots[i];
            if (!ac_mode[0]) begin
                // Text: glyph row, attribute, cursor, underline, blink
                attr = f_planes[15:8];
                g = f_glyph;
                blink_mode = ac_mode[3];
                fg = attr[3:0];
                bg = blink_mode ? {1'b0, attr[6:4]} : attr[7:4];
                if (ac_mode[1] && f_rs == underline && attr[2:0] == 3'b001)
                    g = 8'hff;
                if (blink_mode && attr[7] && !text_blink)
                    g = 0;
                if (cf[0].cursor)
                    g = 8'hff;
                for (int i = 0; i < 8; i++)
                    n_dots[i] <= palette(g[7-i] ? fg : bg);
            end else if (shift256) begin
                // 256 colours: a byte per plane, a pixel two dots wide
                for (int i = 0; i < 8; i++)
                    n_dots[i] <= palette8(f_planes[(i / 2) * 8 +: 8]);
            end else begin
                // Graphics: 4-bit pixels from the planes, or 2-bit
                // CGA pixels (two bits from each of planes 0/1 and 2/3)
                for (int i = 0; i < 8; i++) begin
                    if (cga_shift) begin
                        logic [7:0] lo, hi;
                        lo = i < 4 ? f_planes[7:0] : f_planes[15:8];
                        hi = i < 4 ? f_planes[23:16] : f_planes[31:24];
                        idx = {hi[7 - (i % 4) * 2 -: 2], lo[7 - (i % 4) * 2 -: 2]};
                    end else
                        idx = {f_planes[24 + 7 - i], f_planes[16 + 7 - i],
                               f_planes[8 + 7 - i], f_planes[7 - i]};
                    n_dots[i] <= palette(idx & ac_plane_en[3:0]);
                end
            end
        end

    // ---------------------------------------------------------------------
    // Output: the dot (pel panning across into the next character), the
    // border, blanking

    // (attribute mode bit 5, pel panning compatibility, leaves the lines
    // after the line compare unpanned)
    wire [2:0] pan = ac_mode[5] && split ? 3'd0 : ac_pan[2:0];

    logic [7:0] cidx;                   // the dot's DAC index
    cflags_t    of;                     // the output character's flags
    always_comb begin
        logic [3:0] k;
        k = 4'(dot) + 4'(pan);
        of = cf[2];
        cidx = k[3] ? n_dots[k[2:0]] : s_dots[k[2:0]];
        if (!of.de)
            cidx = ac_overscan;
    end

    // The DAC's 6-bit components to 8 bits
    function automatic logic [23:0] dac_rgb(logic [17:0] e);
        return {e[17:12], e[17:16], e[11:6], e[11:10], e[5:0], e[5:4]};
    endfunction

    // The output FIFO. The pipeline above runs on clk, a dot whenever dce:
    // the FIFO has room, and at a character's end its successor's fetch is
    // done (the fetch takes as long as it takes: the FIFO covers it). Each
    // dot goes in as it would have gone out: its DAC index (masked), black,
    // blank, display enable, the syncs. On clk_o, a dot a clock comes out,
    // through the DAC; it starts once the FIFO is half full, after which it
    // is never empty (the pipeline makes dots faster than 25.2 MHz on
    // average). The syncs travel with the dots, so the raster's timing is the
    // pipeline's. The picture is the FIFO's depth (64 dots, about 2.5 us)
    // behind what the pipeline and the status registers see.
    localparam int FD = 64, FA = 6;
    logic [FA:0] fo_wp, fo_rp;          // binary, one bit more than the index
    logic [FA:0] fo_wg, fo_rg;          // gray copies, crossing
    logic [FA:0] fo_rg_s1, fo_rg_s2, fo_wg_s1, fo_wg_s2;
    function automatic logic [FA:0] g2b(logic [FA:0] g);
        logic [FA:0] b;
        b[FA] = g[FA];
        for (int i = FA - 1; i >= 0; i--)
            b[i] = b[i + 1] ^ g[i];
        return b;
    endfunction
    wire [FA:0] fo_n_w = fo_wp - g2b(fo_rg_s2);        // (on clk: an overestimate)
    wire        fo_room = fo_n_w < (FA+1)'(FD - 2);
    always_ff @(posedge clk)
        fx_low <= fo_n_w < (FA+1)'(FD / 2);
    // (the dot that would be a character clock waits for the fetch)
    wire        last_dot = (!half || hph) && dot == 3'd7;
    assign dce = fo_room && !(last_dot && fst != 2'd0);
    always_ff @(posedge clk) begin
        if (dce)
            fo_wp <= fo_wp + 1'b1;
        fo_wg <= fo_wp ^ (fo_wp >> 1);
        fo_rg_s1 <= fo_rg;
        fo_rg_s2 <= fo_rg_s1;
        if (rst) begin
            fo_wp <= 0;
            fo_wg <= 0;
        end
    end

    logic        fo_run;
    wire  [12:0] fo_q;
    logic        fo_v;
    // The palette (vga_dac): the CPU's writes, and its reads at dac_ri (one
    // clock before a read's first: dac_ri has been still longer); the
    // output's read of fo_q's index, its entry the clock after
    wire  [17:0] dac_bq;
    logic        fo_v2;
    logic  [4:0] fo_q2;
    wire         dac_we = !rst && io_wr && io_a == 10'h3c9 && dac_wc == 2'd2;
    vga_dac dac (
        .clk(clk), .a_we(dac_we), .a_a(dac_we ? dac_wi : dac_ri),
        .a_d({dac_rg, io_wdata[5:0]}), .a_q(dac_rd),
        .clk_o(clk_o), .b_a(fo_q[7:0]), .b_q(dac_bq)
    );
    wire  [FA:0] fo_n_r = g2b(fo_wg_s2) - fo_rp;       // (on clk_o: an underestimate)
    // The FIFO's memory (vga_fifo_ram: a block RAM): a dot in each dce
    // clock; one out each clock of clk_o that fo_re, on fo_q the clock after
    wire         fo_re = fo_run && fo_n_r != 0;
    vga_fifo_ram fifo (
        .clk_d(clk), .we(dce), .w_a(fo_wp[FA-1:0]),
        .w_d({of.blank || screen_off, of.blank, of.de, hsync, vsync, cidx & dac_mask}),
        .clk_o(clk_o), .re(fo_re), .r_a(fo_rp[FA-1:0]), .r_q(fo_q)
    );
    always_ff @(posedge clk_o) begin
        fo_wg_s1 <= fo_wg;
        fo_wg_s2 <= fo_wg_s1;
        fo_v <= 0;
        if (fo_n_r >= (FA+1)'(FD / 2))
            fo_run <= 1;
        if (fo_re) begin
            fo_v <= 1;
            fo_rp <= fo_rp + 1'b1;
        end
        fo_rg <= fo_rp ^ (fo_rp >> 1);
        // The DAC (its entry here a clock after fo_q), and the dot out
        fo_v2 <= fo_v;
        if (fo_v)
            fo_q2 <= fo_q[12:8];
        if (fo_v2) begin
            hs <= fo_q2[1];
            vs <= fo_q2[0];
            blank <= fo_q2[3];
            de <= fo_q2[2];
            rgb <= fo_q2[4] ? 24'd0 : dac_rgb(dac_bq);
        end
        fx_under <= fo_run && fo_n_r == 0;
        if (rst_o) begin
            fo_run <= 0;
            fo_rp <= 0;
            fo_rg <= 0;
            fo_v <= 0;
            fo_v2 <= 0;
            fx_under <= 0;
        end
    end

    assign irq = vint;

    // ---------------------------------------------------------------------
    // Readable registers: all, and input status 0 and 1 (the display's state
    // two clocks late)

    logic [1:0] diag;                   // the diagnostic colour bits
    always_comb
        case (ac_plane_en[5:4])
        2'd0: diag = {cidx[0], cidx[2]};
        2'd1: diag = {cidx[3], cidx[5]};
        2'd2: diag = {cidx[1], cidx[4]};
        default: diag = 0;
        endcase
    logic [5:0] st_s1, st_s2;
    wire        vint_s = st_s2[5], vsync_s = st_s2[3], de_s = st_s2[2];
    wire  [1:0] diag_s = st_s2[1:0];
    always_ff @(posedge clk) begin
        st_s1 <= {vint, vblank, vsync, of.de, diag};
        st_s2 <= st_s1;
    end
    assign sync_pol = misc[7:6];

    always_comb begin
        io_sel = 1;
        io_rdata = 8'hff;
        case (io_a)
        10'h3c0: io_rdata = {2'b00, ac_a};
        10'h3c1:
            if (ac_a[4:0] < 16)
                io_rdata = {2'b00, ac_pal[ac_a[3:0]]};
            else
                case (ac_a[4:0])
                5'h10: io_rdata = ac_mode;
                5'h11: io_rdata = ac_overscan;
                5'h12: io_rdata = ac_plane_en;
                5'h13: io_rdata = ac_pan;
                5'h14: io_rdata = ac_csel;
                default: io_rdata = 8'h00;
                endcase
        10'h3c2: io_rdata = {vint_s, 2'b00, 1'b1, 4'h0};      // monitor sense: colour
        10'h3c3: io_rdata = {7'd0, vga_en};
        10'h3c4: io_rdata = {3'b000, seq_a};
        10'h3c5: io_rdata = seq_a < 5 ? seq[seq_a[2:0]] : 8'hff;
        10'h3c6: io_rdata = dac_mask;
        10'h3c7: io_rdata = {6'd0, dac_state};
        10'h3c8: io_rdata = dac_wi;
        10'h3c9: io_rdata = dac_rq;
        10'h3ca: io_rdata = {6'd0, feature};
        10'h3cc: io_rdata = misc;
        10'h3ce: io_rdata = {4'h0, gc_a};
        10'h3cf: io_rdata = gc_a < 9 ? gc[gc_a] : 8'hff;
        default:
            if (io_a == crtc_base + 10)
                io_rdata = {2'b00, diag_s, vsync_s, 2'b00, !de_s};
            else if (io_a == crtc_base + 4)
                io_rdata = {2'b00, crtc_a};
            else if (io_a == crtc_base + 5)
                io_rdata = crtc_a < 25 ? crtc[crtc_a[4:0]] : 8'hff;
            else
                io_sel = 0;
        endcase
    end

endmodule
