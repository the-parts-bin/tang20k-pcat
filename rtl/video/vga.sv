// The IBM VGA (and EGA) of the kr260-pc project (its rtl/video/ega/ega.sv),
// with one addition for the Tang Nano 20K, FIXED = 1 (see "FIXED" below);
// the ET4000 and S3 extensions described here are kept but not built.
//
// FIXED: the card as this board runs it.
// - One dot clock, 25.2 MHz (clk_o), whatever the miscellaneous output
//   register selects, and characters of 8 dots whatever the sequencer says:
//   the 720-dot text modes come out 640 dots wide at the same line and
//   frame rates, so the picture can go to an HDMI monitor as it is.
// - The display pipeline (sequencer, CRTC, fetch, attribute controller)
//   runs on clk_d = clk, the CPU's side's clock, a dot whenever the output
//   FIFO has room (and the next character's fetch is done): the FIFO's dots
//   go out on clk_o, through the DAC, one a clock ("Output" below).
// - Video memory is outside, a 32-bit word per address (a byte a plane) in
//   SDRAM (rtl/mem/sdram.sv): the display's fetch on xm_disp_*, a word a
//   character, as soon as it can be had; the CPU's reads and writes one at
//   a time on xm_*. A CPU read takes one or two of those (mem_rdone when its
//   data is there), a write is on its way while mem_wbusy.
// - The text modes' glyphs, which the VGA reads from plane 2 with a second
//   fetch a character, the outside memory reads itself as part of the
//   display's fetch (from the character code and attribute it has just
//   read: xm_disp_info tells it the fonts and the row).
//
// IBM EGA, and with VGA = 1 the IBM VGA (docs/M3.md), structured after the
// EGA's chips: sequencer, CRTC, graphics controller (two chips on the card,
// one unit here), attribute controller, with 256K of video RAM (four 64K
// planes); the VGA adds the DAC.
//
// The CPU side: the I/O registers, and the CPU's reads and writes of video
// memory through the graphics controller (rotate, set/reset, logic
// function, bit mask, the latches, colour compare) and the sequencer (map
// mask, odd/even). The CPU address mapping is the hardware's as 86Box has
// it: on the EGA (from the card's schematics) in chain odd/even mode CPU A0
// picks the even or odd plane and is itself replaced by the inverted page
// bit (miscellaneous output bit 5), or by A16 with the 128K map; on the VGA
// odd/even clears A0, and chain 4 picks the plane with A1-A0 and clears
// them (86Box's vid_svga.c, which also loads the latches from the CPU's
// address itself, before either). MartyPC (the golden model of the rest)
// keeps A0 there.
//
// The VGA's further registers: all readable, the attribute controller's
// colour select, the CRTC's wider fields (10-bit vertical, 6-bit end of
// horizontal blanking), scan doubling, doubleword addressing, the register
// protection, the DAC (256 x 18 bits, pel mask) and write mode 3.
//
// The display: the dot clock (EGA: 14.318 or 16.257 MHz, VGA: 25.175 or
// 28.322 MHz) divided into characters of 8 or 9 dots (twice as long with
// the half dot clock) by the sequencer; the CRTC counts characters, scan
// lines and character rows and gives the memory address of each character;
// the fetch reads the four planes there (and in text modes the glyph row
// from plane 2); the serialiser and the attribute controller turn them into
// 6-bit colours (EGA) or DAC indices (VGA; in 256-colour mode a byte per
// pixel, each half through the palette). A character comes out two
// character clocks after its fetch, the display enable delayed by one plus
// the display enable skew (CRTC 3 bits 5-6, 1 in the EGA's standard modes)
// to match; the VGA ignores the skew (FreeVGA: "always programmed to 0",
// IBM: "not adjustable") and delays it by two.
//
// Video RAM is one 64K x 32 RAM, a byte per plane: the CPU path on one port,
// the display fetch (all four planes at once) on the other.
//
// With ET4000 = 1 (and VGA) the Tseng ET4000AX's registers (its 1990
// databook): the KEY that unlocks them (3BFh = 03h, then 3x8h = A0h; any
// other write to 3x8h locks them again), segment select (3CDh, usable once
// the KEY has been set), the sequencer's 6 and 7, the CRTC's 30h-37h (33h
// and 35h writable without the KEY, 35h's bits but 4 and 7 under 11h's
// protection), the attribute controller's 16h, the Video Subsystem Enable
// at 46E8h instead of 3C3h (CRTC 34h bit 3). Its 1 MB of memory (128K x 64
// in UltraRAM: two words of four planes a row): the CPU's accesses get the
// write or read segment above their 16-bit plane offset (the planes are
// 256K: its two low bits), or, with chain 4, the linear byte system: plane
// offset {segment, A15-A2}, plane A1-A0 (the databook's memory sizing sets
// only TS 4 = 0Ch for it). The display (as 86Box's et4000/svga): eight dot
// clocks (a common clock chip's: 25.175, 28.322, 32.514, 36, 40, 44.9,
// 31.5, 37.5 MHz) by CRTC 34h bit 1 and the miscellaneous output's bits
// 3-2; 18-bit start address (CRTC 33h bits 0-1), offset bit 8 (CRTC 3Fh
// bit 7), the vertical overflow bits of CRTC 35h; with chain 4 a linear
// address (plane offset: the row's, plus one a character, two in the
// high-resolution 256-colour modes); those (256 colours, the attribute
// controller's 8-bit mode clear) send a byte a dot straight to the DAC,
// eight a character from one 64-bit row; the horizontal overflow bits of
// CRTC 3Fh (total, blank start, sync start: bits 0, 2, 4); interlace (CRTC
// 35h bit 7, see the CRTC); with the Sierra HiColor DAC (below), 15- and
// 16-bit colour (two bytes a dot).
//
// With S3 = 1 (and VGA) the S3 Trio64V+'s (86C765) VGA core as 86Box has it
// (vid_s3.c, the Trio64V+), the PCI card around it in rtl/video/s3: the
// extended CRTC registers 30h-6Fh (30h-3Fh unlocked by CR38 = 48h, 40h on
// by CR39 = A0h, 36h by A5h; 2Dh-2Fh and 30h the chip's identification),
// the sequencer's 08h-1Ch (SR12/SR13 the DCLK PLL), 1 MB as the ET4000's
// (CR36's strap). The CPU's accesses: the 64K bank (CR35, CR51, CR6A;
// with CR31 bit 0 or the enhanced modes) above the window's offset (chain
// 4: the byte address, else the plane offset in 16K steps), CR31 bit 3
// the window at A0000 (64K); mem_lin a linear framebuffer access (the
// card decodes it): mem_a the byte offset into video memory, chain 4's
// mapping. The display: the start address bits 16-17 (CR31, CR51, CR69),
// the offset's bits 8-9 (CR51, CR43), the overflow bits of CR5D/CR5E;
// CR3A bit 4 the enhanced modes (a byte a dot, linear, as the ET4000's
// high-resolution 256 colours; CR67 15- and 16-bit colour, two bytes a
// dot at half the DCLK). The dot clocks: 25.175 and 28.322 MHz, or the
// PLL's (14.318 MHz x (M + 2) / (N1 + 2) / 2^N2, at most clk's).

module vga #(
    parameter bit VGA = 0,
    parameter bit ET4000 = 0,           // (with VGA)
    parameter bit S3 = 0,               // (with VGA)
    parameter int S3_MB = 1,            // S3: its memory (4: past 1 MB in DDR)
    parameter bit FIXED = 0,            // (with VGA) see above
    parameter int CLK_HZ = 57272727,    // clk (ET4000: its dot clocks)
    parameter logic [3:0] SWITCHES = 4'b1001    // EGA, enhanced colour monitor
) (
    input  wire         clk,            // the CPU's side (registers, memory)
    input  wire         rst,
    input  wire         clk_d,          // the display pipeline's (FIXED: clk itself, the
    input  wire         rst_d,          // dots paced by the output FIFO below)
    input  wire         clk_o,          // FIXED: the output's, the dot clock (25.2 MHz):
    input  wire         rst_o,          // the FIFO's dots go out there, one a clock
    input  wire         dce14,          // EGA: 14.31818 MHz dot clock enable
    input  wire         dce16,          // EGA: 16.257 MHz
    input  wire         dce25,          // VGA: 25.175 MHz
    input  wire         dce28,          // VGA: 28.322 MHz

    // CPU I/O: ports 3B0-3DF. io_sel: the card answers a read of io_a.
    // Reads may be levels: side effects happen on the first cycle.
    input  wire         io_wr,
    input  wire         io_rd,
    input  wire   [9:0] io_a,
    input  wire   [7:0] io_wdata,
    output logic  [7:0] io_rdata,
    output logic        io_sel,
    // ET4000: a write to 46E8h (the Video Subsystem Enable there, CRTC 34h
    // bit 3: bit 3 enables the card), data on io_wdata
    input  wire         vse46_wr,

    // CPU memory, A0000-BFFFF. mem_sel: the card decodes mem_a (with the
    // RAM enabled); mem_rdata is valid three cycles after mem_rd rises (a
    // level is fine). S3: mem_lin, mem_a the offset in video memory.
    input  wire         mem_wr,
    input  wire         mem_rd,
    input  wire         mem_lin,
    input  wire  [19:0] mem_a,
    input  wire   [1:0] mem_a_hi,       // S3: linear, bits 21-20
    input  wire   [7:0] mem_wdata,
    output logic  [7:0] mem_rdata,
    output logic        mem_sel,
    // FIXED: a read's data is on mem_rdata (until mem_rd falls); a write
    // has yet to reach the memory
    output logic        mem_rdone,
    output logic        mem_wbusy,
    // FIXED: video memory, the CPU's side (xm_req and the rest held until
    // xm_ack, which brings a read's word on xm_q) and the display's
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
    // S3: the registers of its memory map, for the card's decode: CR59,
    // CR5A (the linear framebuffer's base), CR58 (its size, enable), CR53
    output logic [31:0] s3_map,
    // S3: CR50, CR40, CR31, CR3A (the graphics engine's)
    output logic [31:0] s3_cfg,
    // S3: a configuration write of the BAR's top byte, which is CR59
    input  wire         s3_bar_wr,
    input  wire   [7:0] s3_bar_d,
    // S3: the graphics engine's access to video memory (eng_go a clock: the
    // row, its bytes to write, or none to read: eng_q the row a clock later)
    input  wire         eng_go,
    input  wire  [18:0] eng_row,
    input  wire   [7:0] eng_be,
    input  wire  [63:0] eng_wd,
    output logic [63:0] eng_q,
    // S3: every write of video memory, as the RAM has it (the DDR's copy)
    output logic        vm_go,
    output logic [18:0] vm_row,
    output logic  [7:0] vm_be,
    output logic [63:0] vm_wd,
    // S3: a CPU read past 1 MB, of the DDR's copy (vr_req until vr_done;
    // vr_wait: the read is not to be counted on meanwhile)
    output logic        vr_req,
    output logic [18:0] vr_row,
    input  wire  [63:0] vr_q,
    input  wire         vr_done,
    output logic        vr_wait,
    // S3: the display past 1 MB (s3_scanout)
    output logic        sc_go,
    output logic        sc_cur,
    output logic [21:4] sc_cur_line,
    output logic [21:4] sc_line,
    output logic  [8:0] sc_beats,
    output logic        sc_bank,
    output logic        sc_start,       // a clock a line
    input  wire         sc_wr,
    input  wire   [8:0] sc_a,
    input  wire         sc_cur_wr,
    input  wire [127:0] sc_d,

    // The raster
    output logic        ce,             // dot clock enable
    output logic        hs,
    output logic        vs,
    output logic        blank,
    output logic        de,             // display enable: the picture, not its border
    output logic [23:0] rgb,
    output logic        fx_under,       // FIXED: a clock of clk_o with no dot (the FIFO empty)
    output logic        fx_low,         // FIXED: the FIFO under half full (the fetch is behind)

    // Test access to video RAM through the CPU port (the CPU idle):
    // test_q is the four planes at test_a one cycle later
    input  wire         test_en,
    input  wire  [15:0] test_a,
    output logic [31:0] test_q,

    // Debug: the registers as the software left them (for the host, through
    // the machine's peek port): 00 MISC, 01 the Sierra's command, 02 pel
    // mask, 03 its 3C6h read count, 04 its register 10h; 10-14 TS 0-4,
    // 16-17 TS 6-7; 20-38 CRTC 0-18h; 40-47 CRTC 30h-37h, 48 3Fh; 50-58 GDC
    // 0-8; 60-6F ATC palette, 70-74 ATC 10h-14h, 76 ATC 16h; S3: 80-BF
    // CR30-6F, C8-DF SR08-1F
    input  wire   [7:0] dbg_a,
    output logic  [7:0] dbg_q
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
    logic [6:0] crtc_a;                 // CRTC (3x4/3x5; 30h-37h: the ET4000's)
    logic [7:0] crtc [0:24];
    logic       vga_en;                 // VGA: video subsystem enable (3C3)
    // ET4000: the KEY (and whether it has been set since reset), the last
    // 3BFh written, segment select, the extended registers
    logic       et_key, et_key_once;
    logic [7:0] et_herc, et_seg, et_seq6, et_seq7, et_atc16;
    logic [7:0] et_crtc [0:7];          // CRTC 30h-37h
    logic [7:0] et_crtc3f;              // CRTC 3Fh
    // S3: CRTC 30h-6Fh, SR08-SR1F, the bank (CR35/CR51/CR6A) and the start
    // address's bits 16-20 (CR31/CR51/CR69) as the chip keeps them, the
    // hardware cursor's colour stacks (CR4A/CR4B: three writes each, read
    // of CR45 resets them)
    logic [7:0] s3_cr [0:63];
    logic [7:0] s3_sr [8:31];
    logic [6:0] s3_bank;
    logic [4:0] s3_maext;
    logic [23:0] s3_hc_fg, s3_hc_bg;
    logic [1:0] s3_fg_pos, s3_bg_pos;
    function automatic logic [7:0] cr(logic [6:0] i);      // CR30-CR6F
        return s3_cr[6'(i - 7'h30)];
    endfunction
    wire s3_unl1 = (s3_cr[6'h08] & 8'hcc) == 8'h48;            // 30h-3Fh writable
    wire s3_unl2 = (s3_cr[6'h09] & 8'he0) == 8'ha0;            // 40h-6Fh
    // VGA DAC: pel mask, write and read index, the component (0-2) of the
    // entry being written or read, the state (3C7: 0 written 3C8, 3 3C7)
    logic [7:0]  dac_mask, dac_wi, dac_ri;
    // ET4000: a Sierra HiColor DAC (SC1502x, as 86Box pairs with the
    // ET4000AX): the command register behind four reads of 3C6h (bit 7 High
    // Color, bit 6 16-bit 5:6:5 rather than 15-bit 5:5:5, bit 4 the extended
    // registers at 3C7h/3C8h: index, data; 9-0Ch its identification)
    logic [2:0]  sc_state;              // reads of 3C6h in a row (4: the next is it)
    logic [7:0]  sc_ctrl, sc_idx, sc_r8, sc_r10;
    logic [1:0]  dac_wc, dac_rc, dac_state;
    logic [11:0] dac_rg;                // red and green, written
    logic [17:0] dac [0:255];
    logic [7:0]  dac_rq;                // the component read

    wire colour = misc[0];              // CRTC and status at 3Dx, else 3Bx
    wire [9:0] crtc_base = colour ? 10'h3d0 : 10'h3b0;

    wire [3:0] map_mask    = seq[2][3:0];
    wire       ext_mem     = VGA || seq[4][1];     // more than 64K installed
    wire       seq_oe      = !seq[4][2];// odd/even writes
    wire       chain4      = VGA && seq[4][3];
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
    wire       shift256    = VGA && gc[5][6];      // serialiser: 8-bit pixels
    wire       chain_oe    = gc[6][1];
    wire [1:0] mem_map     = gc[6][3:2];
    wire [3:0] col_dc      = gc[7][3:0];
    wire [7:0] bit_mask    = gc[8];

    // VGA: CRTC registers 0-7 are write-protected by 11h bit 7 (but for
    // 7's line compare bit)
    wire crtc_protect = VGA && crtc[17][7];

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
            et_key <= 0;
            et_key_once <= 0;
            et_herc <= 0;
            et_seg <= 0;
            et_seq6 <= 0;
            et_seq7 <= 8'hbc;           // power-up: VGA mode, the 32K ROM
            et_atc16 <= 0;
            for (int i = 0; i < 8; i++)
                et_crtc[i] <= 0;
            et_crtc[6] <= 8'h40;        // 36h: 16-bit memory interface
            et_crtc[7] <= 8'h0f;        // 37h: 1 MB (8 x 256K x 4, 32 bits)
            et_crtc3f <= 0;
            for (int i = 0; i < 64; i++)
                s3_cr[i] <= 0;
            s3_cr[6'h06] <= S3_MB == 4 ? 8'h1e : 8'hde; // CR36: PCI, 4 or 1 MB (the straps)
            s3_cr[6'h07] <= 8'he5;      // CR37
            s3_cr[6'h23] <= 8'h08;      // CR53: (the Trio64V+'s new MMIO on)
            for (int i = 8; i < 32; i++)
                s3_sr[i] <= 0;
            s3_bank <= 0;
            s3_maext <= 0;
            s3_hc_fg <= 0;
            s3_hc_bg <= 0;
            s3_fg_pos <= 0;
            s3_bg_pos <= 0;
            dac_mask <= 8'hff;
            dac_wi <= 0;
            dac_ri <= 0;
            dac_wc <= 0;
            dac_rc <= 0;
            dac_state <= 0;
            sc_state <= 0;
            sc_ctrl <= 0;
            sc_idx <= 0;
            sc_r8 <= 0;
            sc_r10 <= 0;
        end else begin
            if (io_wr)
                casez (io_a)
                10'h3c0, 10'h3c1:
                    if (io_a == 10'h3c1 && VGA)
                        ;                       // VGA: read only
                    else if (!ac_ff) begin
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
                            5'h14: if (VGA) ac_csel <= io_wdata;
                            5'h16: if (ET4000 && et_key) et_atc16 <= io_wdata;
                            default: ;
                            endcase
                        ac_ff <= 0;
                    end
                10'h3c2: misc <= io_wdata;
                10'h3c3: if (VGA && !(ET4000 && et_crtc[4][3])) vga_en <= io_wdata[0];
                10'h3c4: seq_a <= io_wdata[4:0];
                10'h3c5:
                    if (seq_a < 5)
                        seq[seq_a[2:0]] <= io_wdata;
                    else if (S3 && seq_a >= 5'd8)
                        case (seq_a)
                        5'h08: s3_sr[8] <= io_wdata & 8'h0f;
                        5'h09, 5'h0a: s3_sr[seq_a] <= io_wdata & 8'h80;
                        5'h0d: if (s3_sr[8] == 8'h06) s3_sr[13] <= io_wdata;
                        default: s3_sr[seq_a] <= io_wdata;
                        endcase
                    else if (ET4000 && et_key && seq_a == 5'd6)
                        et_seq6 <= io_wdata;
                    else if (ET4000 && et_key && seq_a == 5'd7)
                        et_seq7 <= io_wdata;
                10'h3bf: if (ET4000) et_herc <= io_wdata;
                10'h3cd: if (ET4000 && et_key_once) et_seg <= io_wdata;
                10'h3c6: if (ET4000 && (sc_state == 3'd4 || sc_ctrl[4])) begin
                    sc_ctrl <= io_wdata;
                    sc_state <= 0;
                end else if (VGA) begin
                    dac_mask <= io_wdata;
                    sc_state <= 0;
                end
                10'h3c7: if (ET4000 && sc_ctrl[4]) begin
                    sc_idx <= io_wdata;
                    sc_state <= 0;
                end else if (VGA) begin
                    dac_ri <= io_wdata;
                    dac_rc <= 0;
                    dac_state <= 2'd3;
                    sc_state <= 0;
                end
                10'h3c8: if (ET4000 && sc_ctrl[4]) begin
                    if (sc_idx == 8'h08) sc_r8 <= io_wdata;
                    if (sc_idx == 8'h10) sc_r10 <= io_wdata;
                    sc_state <= 0;
                end else if (VGA) begin
                    sc_state <= 0;
                    dac_wi <= io_wdata;
                    dac_wc <= 0;
                    dac_state <= 2'd0;
                end
                10'h3c9: if (VGA) begin
                    sc_state <= 0;
                    case (dac_wc)
                    2'd0: dac_rg[11:6] <= io_wdata[5:0];
                    2'd1: dac_rg[5:0] <= io_wdata[5:0];
                    default: begin
                        dac[dac_wi] <= {dac_rg, io_wdata[5:0]};
                        dac_wi <= dac_wi + 1'b1;
                    end
                    endcase
                    dac_wc <= dac_wc == 2'd2 ? 2'd0 : dac_wc + 1'b1;
                end
                10'h3ce: gc_a <= io_wdata[3:0];
                10'h3cf: if (gc_a < 9) gc[gc_a] <= io_wdata;
                default:
                    if (io_a == crtc_base + 4)
                        crtc_a <= S3 ? io_wdata[6:0] : {1'b0, io_wdata[5:0]};
                    else if (io_a == crtc_base + 8) begin
                        if (ET4000) begin
                            et_key <= et_herc == 8'h03 && io_wdata == 8'ha0;
                            if (et_herc == 8'h03 && io_wdata == 8'ha0)
                                et_key_once <= 1;
                        end
                    end else if (io_a == crtc_base + 5) begin
                        if (S3 && crtc_a >= 7'h30) begin
                            // (36h: CR39 = A5h; 38h, 39h always)
                            if (crtc_a >= 7'h70)
                                ;
                            else if (crtc_a == 7'h36 ? s3_cr[6'h09] == 8'ha5 :
                                crtc_a == 7'h38 || crtc_a == 7'h39 ? 1'b1 :
                                crtc_a < 7'h40 ? s3_unl1 : s3_unl2) begin
                                s3_cr[6'(crtc_a - 7'h30)] <= io_wdata;
                                case (crtc_a)
                                7'h31: s3_maext[1:0] <= io_wdata[5:4];
                                7'h35: s3_bank[3:0] <= io_wdata[3:0];
                                7'h4a: begin
                                    s3_hc_fg[8 * s3_fg_pos +: 8] <= io_wdata;
                                    s3_fg_pos <= s3_fg_pos == 2'd2 ? 2'd0 : s3_fg_pos + 1'b1;
                                end
                                7'h4b: begin
                                    s3_hc_bg[8 * s3_bg_pos +: 8] <= io_wdata;
                                    s3_bg_pos <= s3_bg_pos == 2'd2 ? 2'd0 : s3_bg_pos + 1'b1;
                                end
                                7'h51: begin
                                    s3_bank[5:4] <= io_wdata[3:2];
                                    s3_maext[3:2] <= io_wdata[1:0];
                                end
                                7'h69: s3_maext <= io_wdata[4:0];
                                7'h6a: s3_bank <= io_wdata[6:0];
                                default: ;
                                endcase
                            end
                        end else if (S3 && crtc_a >= 7'd25) begin
                            ;                   // (2Dh-2Fh: the identification)
                        end else if (ET4000 && crtc_a[5:3] == 3'b110) begin
                            if (crtc_a[2:0] == 3'd5 && crtc_protect)
                                {et_crtc[5][7], et_crtc[5][4]} <= {io_wdata[7], io_wdata[4]};
                            else if (et_key || crtc_a[2:0] == 3'd3 || crtc_a[2:0] == 3'd5)
                                et_crtc[crtc_a[2:0]] <= io_wdata;
                        end else if (ET4000 && crtc_a == 6'h3f) begin
                            if (et_key)
                                et_crtc3f <= io_wdata;
                        end else if (crtc_a < 25) begin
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
            if (ET4000 && vse46_wr && et_crtc[4][3])
                vga_en <= io_wdata[3];
            // Input status 1 resets the attribute controller's flip-flop
            if (io_rd && io_a == crtc_base + 10)
                ac_ff <= 0;
            if (S3 && s3_bar_wr)
                s3_cr[6'h29] <= s3_bar_d & 8'hfc;
            // S3: a read of CR45, the cursor's colour stacks
            if (S3 && io_rd_first && io_a == crtc_base + 5 && crtc_a == 7'h45) begin
                s3_fg_pos <= 0;
                s3_bg_pos <= 0;
            end
            // The Sierra's reads of 3C6h counted; other DAC ports reset it
            if (ET4000 && io_rd_first) begin
                if (io_a == 10'h3c6 && sc_state != 3'd4)
                    sc_state <= sc_state + 1'b1;
                if (io_a == 10'h3c7 || io_a == 10'h3c8 || io_a == 10'h3c9)
                    sc_state <= 0;
            end
            // VGA DAC reads: the component, then the next
            if (VGA && io_rd_first && io_a == 10'h3c9) begin
                case (dac_rc)
                2'd0: dac_rq <= {2'b00, dac[dac_ri][17:12]};
                2'd1: dac_rq <= {2'b00, dac[dac_ri][11:6]};
                default: dac_rq <= {2'b00, dac[dac_ri][5:0]};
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

    // Plane offsets: 16 bits, 18 with the ET4000's and the S3's 256K planes
    localparam bit BIG = S3 && S3_MB > 1;
    localparam int VA = BIG ? 20 : ET4000 || S3 ? 18 : 16;
    // S3: the enhanced modes (CR3A bit 4); the bank, with CR31 bit 0 or
    // in them; CR31 bit 3: the window at A0000, 64K; a linear framebuffer
    // access takes chain 4's mapping
    wire       s3_enh = S3 && s3_cr[6'h0a][4];
    wire [6:0] s3_bk = S3 && (s3_cr[6'h01][0] || s3_enh) ? s3_bank : 7'd0;
    wire [1:0] cpu_map = S3 && s3_cr[6'h01][3] ? 2'd1 : mem_map;
    wire       lin = S3 && mem_lin;
    wire       c4 = chain4 || lin;
    logic [VA-1:0] cpu_off;             // where the data goes or comes from
    logic [VA-1:0] latch_off;           // where reads load the latches
    // S3: past its memory (the bank's high bits): nothing there, as on a real
    // card (writes go nowhere, reads give FFh); the BIOS sizes the memory by
    // a bank's contents
    logic          s3_oor;
    always_comb begin
        mem_sel = 0;
        s3_oor = 0;
        case (cpu_map)
        2'd0: mem_sel = mem_a[19:17] == 3'b101;         // A0000, 128K
        2'd1: mem_sel = mem_a[19:16] == 4'ha;           // A0000, 64K
        2'd2: mem_sel = mem_a[19:15] == 5'b10110;       // B0000, 32K
        2'd3: mem_sel = mem_a[19:15] == 5'b10111;       // B8000, 32K
        endcase
        mem_sel = mem_sel && misc[1] && (!VGA || vga_en) || lin;
        cpu_off = VA'(cpu_map[1] ? {1'b0, mem_a[14:0]} : mem_a[15:0]);
        latch_off = cpu_off;
        if (VGA) begin
            logic [19:0] ca, la;
            logic [20:0] bk_c, bk_l;
            logic  [3:0] seg;
            // Writes: odd/even by the sequencer; reads by the graphics
            // controller; chain 4 for both
            if (c4)
                cpu_off[1:0] = 0;
            else if (mem_wr ? seq_oe : gc_oe)
                cpu_off[0] = 0;
            // ET4000: the segment (the write one for writes, the read one
            // for reads and the latches)
            seg = mem_wr ? et_seg[3:0] : et_seg[7:4];
            ca = {seg[1:0], 16'(cpu_off)};
            la = {et_seg[5:4], 16'(latch_off)};
            if (chain4) begin                   // the linear byte system
                ca = {seg, mem_a[15:2]};
                la = {et_seg[7:4], mem_a[15:2]};
            end
            if (ET4000) begin
                cpu_off = VA'(ca);
                latch_off = VA'(la);
            end
            // S3: the bank, 64K of video memory: the byte address's (chain
            // 4) or 16K plane offsets; linear: the offset's
            if (S3) begin
                if (lin) begin
                    ca = {BIG ? mem_a_hi : 2'd0, mem_a[19:2]};
                    la = ca;
                end else if (chain4) begin
                    ca = {BIG ? s3_bk[5:4] : 2'd0, s3_bk[3:0], mem_a[15:2]};
                    la = ca;
                    s3_oor = BIG ? s3_bk[6] : s3_bk[6:4] != 0;
                end else begin
                    bk_c = 21'(cpu_off[15:0]) + {s3_bk, 14'd0};
                    bk_l = 21'(latch_off[15:0]) + {s3_bk, 14'd0};
                    ca = BIG ? bk_c[19:0] : {2'd0, bk_c[17:0]};
                    la = BIG ? bk_l[19:0] : {2'd0, bk_l[17:0]};
                    s3_oor = bk_c >= (BIG ? 21'h100000 : 21'h40000);
                end
                cpu_off = VA'(ca);
                latch_off = VA'(la);
            end
        end else begin
            if (chain_oe)
                cpu_off[0] = mem_map == 0 ? mem_a[16] : !misc[5];
            if (!ext_mem)
                cpu_off[15:14] = 0;
            latch_off = cpu_off;
        end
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
        if (c4)
            wr_en = map_mask & (4'b0001 << mem_a[1:0]);
        else
            wr_en = map_mask & (seq_oe ? (4'b0101 << mem_a[0]) : 4'hf);
        for (int p = 0; p < 4; p++)
            case (write_mode)
            2'd0: wr_q[p*8 +: 8] = logic_fn(en_set_reset[p] ? {8{set_reset[p]}} : rot, latch[p], bit_mask);
            2'd1: wr_q[p*8 +: 8] = latch[p];
            2'd2: wr_q[p*8 +: 8] = logic_fn({8{mem_wdata[p]}}, latch[p], bit_mask);
            // VGA: set/reset through the bit mask and the rotated data
            default: wr_q[p*8 +: 8] = logic_fn({8{set_reset[p]}}, latch[p], bit_mask & rot);
            endcase
        if (write_mode == 2'd3 && !VGA)
            wr_en = 0;
    end

    // ---------------------------------------------------------------------
    // Video RAM

    logic [31:0] cpu_q, disp_q;
    logic [63:0] disp_q64;              // ET4000: the whole row (two addresses)
    logic [VA-1:0] disp_a;
    // S3 past 1 MB: the enhanced modes show the line buffer (line a beat
    // apart from the line's start, the bank the one not being filled)
    wire           lb_on = BIG && s3_enh && ac_mode[0];
    logic [19:2]   lb_start;
    logic          lb_bank;
    logic [1:0]  rd_st;                 // read: 1 data read, 2 latch read, 3 DDR's row
    logic        rd_big;                // read: the row is DDR's
    wire  [VA-1:0] cpu_ram_a = test_en ? VA'(test_a) : rd_st == 2'd1 ? latch_off : cpu_off;
    generate
    if (FIXED) begin : g_vram_ext
        // (the memory is outside: g_fixed, below)
        assign cpu_q = xm_q;
        assign disp_q = xm_disp_q;
        assign disp_q64 = {32'd0, xm_disp_q};
        assign eng_q = 0;
        assign vm_go = 0;
        assign vm_row = 0;
        assign vm_be = 0;
        assign vm_wd = 0;
    end else if (ET4000 || S3) begin : g_vram_et
        // 1 MB: 128K rows of two 4-plane words (UltraRAM is 4K x 72)
        (* ram_style = "ultra" *) logic [63:0] vram [0:131071];
        logic [63:0] cpu_row, disp_row;
        logic        cpu_hi, disp_hi;
        // (UltraRAM: byte writes, no read in a write's cycle; S3: the
        // graphics engine's accesses on the same port, between the CPU's)
        wire        e = S3 && eng_go;
        wire [19:0] cpu_w = 20'(cpu_ram_a);
        wire [18:0] row = e ? eng_row : cpu_w[19:1];
        wire [7:0] wr_be = e ? eng_be : !(mem_wr && mem_sel && !s3_oor) ? 8'h00 :
                           cpu_ram_a[0] ? {wr_en, 4'b0000} : {4'b0000, wr_en};
        wire [63:0] wr_q2 = e ? eng_wd : {wr_q, wr_q};
        // (past 1 MB only DDR has it)
        wire [7:0] ram_be = row[18:17] == 0 ? wr_be : 8'h00;
        assign vm_go = S3 && wr_be != 0;
        assign vm_row = row;
        assign vm_be = wr_be;
        assign vm_wd = wr_q2;
        always_ff @(posedge clk) begin
            for (int b = 0; b < 8; b++)
                if (ram_be[b])
                    vram[row[16:0]][b*8 +: 8] <= wr_q2[b*8 +: 8];
            // (the read exactly when no write: UltraRAM takes nothing else, and
            // a write past 1 MB's read here is never looked at)
            if (ram_be == 0)
                cpu_row <= vram[row[16:0]];
            cpu_hi <= cpu_ram_a[0];
        end
        assign eng_q = cpu_row;
        wire [63:0] rd_row = BIG && rd_big ? vr_q : cpu_row;
        always_ff @(posedge clk) begin
            disp_row <= vram[disp_a[17:1]];
            disp_hi <= disp_a[0];
        end
        assign cpu_q = cpu_hi ? rd_row[63:32] : rd_row[31:0];
        logic [63:0] lb_row;
        if (BIG) begin : g_lb
            (* ram_style = "block" *) logic [127:0] lb [0:511];
            logic [127:0] lb_q;
            logic         lb_half;
            wire    [7:0] beat = 8'(20'(disp_a) >> 2) - 8'(lb_start);
            always_ff @(posedge clk) begin
                if (sc_wr)
                    lb[sc_a] <= sc_d;
                lb_q <= lb[{lb_bank, beat}];
                lb_half <= disp_a[1];
            end
            assign lb_row = lb_half ? lb_q[127:64] : lb_q[63:0];
        end else begin : g_no_lb
            assign lb_row = 0;
        end
        wire [63:0] disp_r = lb_on ? lb_row : disp_row;
        assign disp_q = disp_hi ? disp_r[63:32] : disp_r[31:0];
        assign disp_q64 = disp_r;
    end else begin : g_vram
        (* ram_style = "block" *) logic [31:0] vram [0:65535];
        always_ff @(posedge clk) begin
            if (mem_wr && mem_sel)
                for (int p = 0; p < 4; p++)
                    if (wr_en[p])
                        vram[cpu_ram_a][p*8 +: 8] <= wr_q[p*8 +: 8];
            cpu_q <= vram[16'(cpu_ram_a)];
        end
        always_ff @(posedge clk)
            disp_q <= vram[disp_a];
        assign disp_q64 = {32'd0, disp_q};
        assign eng_q = 0;
        assign vm_go = 0;
        assign vm_row = 0;
        assign vm_be = 0;
        assign vm_wd = 0;
    end
    endgenerate
    assign test_q = cpu_q;

    // Reads, once per read (a level is fine): the data from cpu_off, then
    // the latches from latch_off (the same on the EGA); read mode 0 returns
    // one plane (odd/even: the pair's plane by A0, chain 4: by A1-A0), read
    // mode 1 the colour compare
    logic       rd_lvl;
    wire [19:0] cpu_ram_w = 20'(cpu_ram_a);
    wire        cpu_ram_big = cpu_ram_w[19:18] != 0;
    assign vr_wait = rd_st == 2'd3;
    logic       rd_oor;
    logic [1:0] rd_a;
    generate
    if (!FIXED) begin : g_rd
    always_ff @(posedge clk) begin
        rd_lvl <= mem_rd && mem_sel;
        case (rd_st)
        2'd0:
            if (mem_rd && mem_sel && !rd_lvl) begin
                rd_st <= 2'd1;
                rd_a <= mem_a[1:0];
                rd_oor <= s3_oor;
                if (BIG && cpu_ram_big && !s3_oor) begin
                    rd_st <= 2'd3;
                    vr_req <= 1;
                    vr_row <= 19'(20'(cpu_ram_a) >> 1);
                end
            end
        2'd3:
            if (vr_done) begin
                vr_req <= 0;
                rd_big <= 1;
                rd_st <= 2'd1;
            end
        2'd1: begin
            // cpu_q: the data's address
            logic [7:0] diff;
            logic [1:0] plane;
            diff = 0;
            for (int p = 0; p < 4; p++)
                diff |= (cpu_q[p*8 +: 8] ^ {8{col_cmp[p]}}) & {8{col_dc[p]}};
            if (c4)
                plane = rd_a;
            else if (gc_oe)
                plane = {read_map[1], rd_a[0]};
            else
                plane = read_map;
            // (read mode 1 compares the latches, loaded next)
            if (!read_mode)
                mem_rdata <= rd_oor ? 8'hff : cpu_q[{plane, 3'b000} +: 8];
            rd_st <= 2'd2;
        end
        2'd2: begin
            // cpu_q: the latches' address
            logic [7:0] diff;
            diff = 0;
            for (int p = 0; p < 4; p++) begin
                latch[p] <= cpu_q[p*8 +: 8];
                diff |= (cpu_q[p*8 +: 8] ^ {8{col_cmp[p]}}) & {8{col_dc[p]}};
            end
            if (read_mode)
                mem_rdata <= rd_oor ? 8'hff : ~diff;
            rd_st <= 2'd0;
            rd_big <= 0;
        end
        endcase
        if (rst) begin
            rd_st <= 0;
            rd_big <= 0;
            vr_req <= 0;
        end
    end
    assign mem_rdone = 0;
    assign mem_wbusy = 0;
    end
    endgenerate

    // ---------------------------------------------------------------------
    // Sequencer: dots and characters
    wire       et_hires8;               // (ET4000 high-resolution 256 colours: below)

    // ET4000: its eight clocks, a phase accumulator on clk
    function automatic logic [31:0] et_inc(int sel);
        longint hz;
        case (sel)
        0: hz = 25175000;
        1: hz = 28322000;
        2: hz = 32514000;
        3: hz = 36000000;
        4: hz = 40000000;
        5: hz = 44900000;
        6: hz = 31500000;
        default: hz = 37500000;
        endcase
        return 32'((hz << 32) / CLK_HZ);
    endfunction
    localparam logic [31:0] ET_INC [0:7] = '{et_inc(0), et_inc(1), et_inc(2), et_inc(3),
                                             et_inc(4), et_inc(5), et_inc(6), et_inc(7)};
    logic [31:0] et_phase, et_step;
    logic        et_dce;
    always_ff @(posedge clk_d) begin
        et_step <= ET_INC[{et_crtc[4][1], misc[3:2]}];
        {et_dce, et_phase} <= {1'b0, et_phase} + {1'b0, et_step};
    end

    // S3: clock select 0 and 1 the VGA's, 2 and 3 the PLL's, its step
    // 2^32 x 14.318 MHz / clk x (M + 2) / (N1 + 2) / 2^N2 (at most 1: a dot
    // a clock), divided whenever SR12/SR13 change; halved in 15- and 16-bit
    // colour (two DCLKs a dot)
    localparam logic [37:0] S3_REF = 38'((longint'(14318180) << 32) / CLK_HZ);
    logic [37:0] s3_num, s3_rem;
    logic [37:0] s3_den;
    logic  [5:0] s3_div_n;              // the divider's steps left
    logic [37:0] s3_quo;
    logic [31:0] s3_pll_step;
    logic [15:0] s3_pll_regs;           // SR12, SR13 the step is for
    wire  [15:0] s3_pll_now = {s3_sr[18], s3_sr[19]};
    wire         s3_hicolor;            // (15- or 16-bit colour: below)
    always_ff @(posedge clk_d)
        if (rst_d) begin
            s3_div_n <= 0;
            s3_pll_regs <= 16'hffff;
            s3_pll_step <= ET_INC[0];
        end else if (s3_div_n != 0) begin
            // A restoring division, a bit a clock
            logic [37:0] r;
            r = {s3_rem[36:0], s3_num[37]};
            s3_num <= {s3_num[36:0], 1'b0};
            if (r >= s3_den) begin
                s3_rem <= r - s3_den;
                s3_quo <= {s3_quo[36:0], 1'b1};
            end else begin
                s3_rem <= r;
                s3_quo <= {s3_quo[36:0], 1'b0};
            end
            s3_div_n <= s3_div_n - 1'b1;
        end else if (s3_pll_regs != s3_pll_now) begin
            // (the result of the last division in s3_quo)
            s3_pll_regs <= s3_pll_now;
            s3_num <= S3_REF * 38'(s3_sr[19][6:0] + 8'd2);
            s3_den <= 38'(s3_sr[18][4:0] + 6'd2) << s3_sr[18][6:5];
            s3_rem <= 0;
            s3_quo <= 0;
            s3_div_n <= 6'd38;
        end else
            s3_pll_step <= s3_quo[37:32] != 0 ? 32'hffffffff : s3_quo[31:0];
    logic [31:0] s3_phase, s3_step;
    logic        s3_dce;
    always_ff @(posedge clk_d) begin
        logic [31:0] st;
        st = misc[3:2] == 2'd0 ? ET_INC[0] : misc[3:2] == 2'd1 ? ET_INC[1] : s3_pll_step;
        s3_step <= s3_hicolor ? st >> 1 : st;
        {s3_dce, s3_phase} <= {1'b0, s3_phase} + {1'b0, s3_step};
    end

    logic dce;
    logic fx_go;                        // FIXED: a dot now (below)
    always_comb
        if (ET4000)
            dce = et_dce;
        else if (S3)
            dce = s3_dce;
        else if (FIXED)
            dce = fx_go;
        else if (VGA)
            dce = misc[3:2] == 2'b01 ? dce28 : dce25;
        else
            dce = misc[3:2] == 2'b01 ? dce16 : dce14;
    wire       dots8   = FIXED || seq[1][0];    // else 9-dot characters
    wire       half    = seq[1][3];     // dot clock / 2
    wire       screen_off = VGA && seq[1][5];
    logic      hph;                     // half clock phase
    logic [3:0] dot;                    // dot within the character
    wire       pce     = dce && (!half || hph);   // a pixel
    // ET4000 High Color (the Sierra DAC's command bit 7, in the linear
    // 256-colour mode): the BIOS doubles the CRTC's horizontal timing and the
    // dot clock (TS 7 bit 6, MCLK/2, clear); here the dot clock stays and a
    // dot takes two bytes, so a character's 8 bytes are 4 dots
    // (S3: CR67's colour mode 3, 15 bits, or 5, 16 bits, in the enhanced
    // modes)
    wire [3:0] s3_cmode = s3_cr[6'h37][7:4];
    assign     s3_hicolor = S3 && et_hires8 && (s3_cmode == 4'd3 || s3_cmode == 4'd5);
    wire       hicolor = ET4000 && et_hires8 && sc_ctrl[7] || s3_hicolor;
    wire       hc_g6 = S3 ? s3_cmode == 4'd5 : sc_ctrl[6];
    wire       cclk    = pce && dot == (hicolor ? 4'd3 : dots8 ? 4'd7 : 4'd8);

    always_ff @(posedge clk_d)
        if (rst_d) begin
            hph <= 0;
            dot <= 0;
        end else if (dce) begin
            hph <= !hph;
            if (pce)
                dot <= cclk ? 4'd0 : dot + 1'b1;
        end

    // ---------------------------------------------------------------------
    // CRTC

    // (ET4000: bit 10 of each from CRTC 35h)
    logic [10:0] vt, vde, vrs, svb, lcmp;
    logic [8:0] htot;                   // the last character of a line
    always_comb
        if (VGA) begin
            // (S3: bit 10 of each from CR5E)
            vt   = {ET4000 && et_crtc[5][1] || S3 && s3_cr[6'h2e][0], crtc[7][5], crtc[7][0], crtc[6]};
            vde  = {ET4000 && et_crtc[5][2] || S3 && s3_cr[6'h2e][1], crtc[7][6], crtc[7][1], crtc[18]};
            vrs  = {ET4000 && et_crtc[5][3] || S3 && s3_cr[6'h2e][4], crtc[7][7], crtc[7][2], crtc[16]};
            svb  = {ET4000 && et_crtc[5][0] || S3 && s3_cr[6'h2e][2], crtc[9][5], crtc[7][3], crtc[21]};
            lcmp = {ET4000 && et_crtc[5][4] || S3 && s3_cr[6'h2e][6], crtc[9][6], crtc[7][4], crtc[24]};
            // (ET4000: bit 8 from CRTC 3Fh bit 0, S3: CR5D bit 0; FFh + 5
            // needs it anyway)
            htot = {ET4000 && et_crtc3f[0] || S3 && s3_cr[6'h2d][0], crtc[0]} + 9'd4;
            // ET4000 interlaced: the registers count the frame's lines, a
            // field half of them
            if (ET4000 && et_crtc[5][7]) begin
                vt = vt >> 1;
                vde = vde >> 1;
                vrs = vrs >> 1;
                svb = svb >> 1;
                lcmp = lcmp >> 1;
            end
        end else begin
            vt   = {2'b0, crtc[7][0], crtc[6]};
            vde  = {2'b0, crtc[7][1], crtc[18]};
            vrs  = {2'b0, crtc[7][2], crtc[16]};
            svb  = {2'b0, crtc[7][3], crtc[21]};
            lcmp = {2'b0, crtc[7][4], crtc[24]};
            htot = 9'(crtc[0]) + 9'd1;
        end
    wire [1:0] hskew = crtc[5][6:5];    // horizontal retrace delay
    wire [1:0] deskew = crtc[3][6:5];   // display enable skew
    wire [VA-1:0] start_a = VA'({BIG ? s3_maext[3:2] : 2'b00,
                                 ET4000 ? et_crtc[3][1:0] : S3 ? s3_maext[1:0] : 2'b00,
                                 crtc[12], crtc[13]}) + (VGA ? VA'(crtc[8][6:5]) : VA'(0));
    // A row's memory: twice the offset (ET4000: its bit 8 in CRTC 3Fh; S3:
    // bits 8-9 in CR51 bits 4-5, else bit 8 in CR43 bit 2)
    wire [1:0] ofs_hi = ET4000 ? {1'b0, et_crtc3f[7]} :
                        !S3 ? 2'b00 : s3_cr[6'h21][5:4] != 0 ? s3_cr[6'h21][5:4] : {1'b0, s3_cr[6'h13][2]};
    wire [VA-1:0] row_step = VA'({ofs_hi, crtc[19], 1'b0});
    // ET4000: the linear address for 256 colours with doubleword
    // addressing (mode 13h, the Tseng modes; byte mode, Mode X, keeps the
    // VGA's); with the attribute controller's 8-bit mode clear, the
    // high-resolution 256 colours (a byte a dot). (From the display's own
    // registers, not chain 4: that is the CPU's mapping, and drivers turn
    // it off for unchained fills mid-frame: Windows 95's lines came from
    // elsewhere in its 256-colour modes.)
    // (S3 the same, its chain 4 the same linear bytes, as 86Box's
    // force_old_addr: mode 13h came out as four quarter-width copies; and
    // the enhanced modes, CR3A bit 4 in graphics)
    wire       et_linear = (ET4000 || S3) && shift256 && crtc[20][6] || s3_enh && ac_mode[0];
    assign     et_hires8 = ET4000 && shift256 && !ac_mode[6] || s3_enh && ac_mode[0];
    wire [15:0] cursor_a = {crtc[14], crtc[15]};
    wire [7:0] mode_ctl = crtc[23];
    wire       dword = VGA && crtc[20][6];
    wire       count4 = VGA && crtc[20][5];
    wire       dbl_scan = VGA && crtc[9][7];
    wire [4:0] max_scan = crtc[9][4:0];
    wire [4:0] underline = crtc[20][4:0];

    logic        hblank_d;
    wire         hblank_rise;           // (S3: the cursor's fetch)
    logic [8:0]  hc;                    // character in the line
    logic [10:0] vc;                    // scan line
    logic [4:0]  rs;                    // row scan (line in the character row)
    logic        rs_half;               // scan doubling: the second line
    logic [VA-1:0] ma_row;              // memory address of the row
    logic [VA-1:0] sa_latch;            // start address, latched at vertical retrace
    logic        hblank, hsync, vblank, vsync, vint;
    logic        split;                 // past the line compare this frame
    // ET4000 interlace (CRTC 35h bit 7): the vertical timing is a field's;
    // field 0 shows rows 0, 2, 4 ..., field 1 rows 1, 3, 5 ..., a line two
    // rows on, and field 1's vsync comes half a line late (as interlaced
    // video marks its fields: the capture weaves them by it). S3: CR42 bit
    // 5, the same, its registers already the field's (the BIOS's 1024 x 768
    // at 87 Hz: 384 lines a field)
    wire         et_ilace = ET4000 && et_crtc[5][7];
    wire         ilace = et_ilace || S3 && s3_cr[6'h12][5];
    logic        field;
    logic        vs_mid;                // vsync, half a line later
    logic [4:0]  frame;                 // blink counter

    // Cursor rows. EGA (MartyPC's update_cursor_data): end is one past the
    // last row; start > end gives a split cursor. VGA: start to end, none
    // when start > end or 0Ah bit 5 set.
    function automatic logic cursor_row(logic [4:0] r);
        logic [4:0] cs, ce_;
        cs = crtc[10][4:0];
        ce_ = crtc[11][4:0];
        if (VGA)
            return !crtc[10][5] && r >= cs && r <= ce_;
        if (cs > max_scan)
            return 0;
        if (cs == ce_)
            return r == cs;
        if (cs < ce_)
            return r >= cs && r < ce_;
        if (ce_[3:0] == cs[3:0])
            return r == cs;
        return 6'(r) + 6'd1 < 6'(ce_) || r >= cs;
    endfunction

    // The address of character n of the row
    function automatic logic [15:0] crtc_addr(logic [15:0] ma, logic [4:0] row);
        logic [15:0] a;
        a = ma;
        if (dword)                      // VGA doubleword mode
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
        logic de;                       // display enable (before the skew)
        logic blank;
        logic cursor;
    } cflags_t;

    cflags_t cf [0:4];                  // cf[0] the newest character
    logic [VA-1:0] fetch_a;
    logic [4:0]  fetch_rs;

    always_ff @(posedge clk_d) begin
        if (rst_d) begin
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
            field <= 0;
            vs_mid <= 0;
        end else begin
            if (!crtc[17][4])            // 11h bit 4 clear: cleared
                vint <= 0;
            if (cclk) begin
                logic [8:0]  nhc;
                logic [10:0] nvc;
                logic [4:0]  nrs;
                logic        nhalf;
                logic [VA-1:0] nrow, ma;
                logic        nhb, nhs, nvb, nvs, line;
                nhc = hc;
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
                        nrow = sa_latch + (ilace && !field ? row_step : VA'(0));
                        split <= 0;
                        frame <= frame + 1'b1;
                        field <= ilace && !field;
                        // synthesis translate_off
                        if ($test$plusargs("fieldtrace"))
                            $display("FIELD new frame: ilace=%0d field(old)=%0d sa=%0x row_step=%0x nrow=%0x vt=%0d",
                                     ilace, field, sa_latch, row_step, nrow, vt);
                        // synthesis translate_on
                    end else begin
                        nvc = vc + 1'b1;
                        if (dbl_scan && !rs_half)
                            nhalf = 1;
                        else begin
                            nhalf = 0;
                            if (rs == max_scan) begin
                                nrs = 0;
                                nrow = ma_row + (ilace ? VA'(row_step << 1) : row_step);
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
                    // synthesis translate_off
                    if (lb_on && sc_seen && nrow != sc_row)
                        $display("ega: line %0d at %h, fetched %h", nvc, nrow, sc_row);
                    // synthesis translate_on
                    // (ET4000: a line later, as its horizontal blank: the BIOS's
                    // 1024 x 768 starts it at the display end and shows 768 lines)
                    if (nvc == svb + 11'(ET4000))
                        nvb = 1;
                    else if (vblank && (et_ilace ? {nvc[6:0], 1'b0} == crtc[22] || {nvc[6:0], 1'b1} == crtc[22] ||
                                                // (the field's start, too: the BIOS's 1024 x 768
                                                // sets the end past the total)
                                                nvc == 0 :
                                        VGA ? nvc[7:0] == crtc[22] : nvc[4:0] == crtc[22][4:0]))
                        nvb = 0;
                    if (nvc == vrs) begin
                        nvs = 1;
                        sa_latch <= start_a;
                        if (!crtc[17][5] && crtc[17][4])
                            vint <= 1;
                    end else if (vsync && (et_ilace ? {nvc[2:0], 1'b0} == crtc[17][3:0] ||
                                                   {nvc[2:0], 1'b1} == crtc[17][3:0] :
                                                   nvc[3:0] == crtc[17][3:0]))
                        nvs = 0;
                end
                nhb = hblank;
                // (ET4000: horizontal blank and sync start bit 8, CRTC 3Fh bits 2,
                // 4; its blank a character later: the BIOS's 1024 x 768 starts
                // it at the display end, 7Fh, and shows all 1024 dots)
                if (nhc == {ET4000 && et_crtc3f[2] || S3 && s3_cr[6'h2d][2], crtc[2]} + 9'(ET4000))
                    nhb = 1;
                else if (hblank && (VGA ? nhc[5:0] == {crtc[5][7], crtc[3][4:0]}
                                        : nhc[4:0] == crtc[3][4:0]))
                    nhb = 0;
                nhs = hsync;
                if (nhc == {ET4000 && et_crtc3f[4] || S3 && s3_cr[6'h2d][4], crtc[4]} + 9'(hskew))
                    nhs = 1;
                else if (hsync && 5'(nhc - 9'(hskew)) == crtc[5][4:0])
                    nhs = 0;
                // Half a line on: vsync again (field 1 shows this one)
                if (nhc == htot >> 1)
                    vs_mid <= nvs;
                hc <= nhc;
                vc <= nvc;
                rs <= nrs;
                rs_half <= nhalf;
                ma_row <= nrow;
                hblank <= nhb;
                hsync <= nhs;
                vblank <= nvb;
                vsync <= nvs;

                // This character's fetch (ET4000, chain 4: linear)
                if (et_linear)
                    ma = nrow + (et_hires8 ? VA'({nhc, 1'b0}) : VA'(nhc));
                else
                    ma = nrow + (count4 ? VA'(nhc[8:2]) : mode_ctl[3] ? VA'(nhc[8:1]) : VA'(nhc));
                if (et_linear)
                    fetch_a <= ma;
                else
                    fetch_a <= VA'({ma >> 16, crtc_addr(ma[15:0], nrs)});   // (the bits above the 16)
                fetch_rs <= nrs;
                for (int i = 4; i > 0; i--)
                    cf[i] <= cf[i-1];
                cf[0].de <= nhc <= {S3 && s3_cr[6'h2d][1], crtc[1]} && nvc <= vde;
                cf[0].blank <= nhb || nvb;
                cf[0].cursor <= !ac_mode[0] && ma[15:0] == cursor_a + 16'(crtc[11][6:5]) &&
                                cursor_row(nrs) && frame[3];
            end
        end
    end

    // ---------------------------------------------------------------------
    // Fetch: the four planes at the character's address, then in text modes
    // the glyph row from plane 2. Character maps: EGA 4 at 16K steps; VGA 8,
    // the third select bit for the 8K half. ET4000 high-resolution 256
    // colours: the four planes at the next address instead (eight bytes;
    // from an even address both come in one read of the RAM's row).

    // S3: the hardware cursor (CR45 bit 0): 64 x 64 dots, an AND and an XOR
    // word (the high byte first) for each 16 dots, 16 bytes a line from CR4C/
    // CR4D x 1K; at CR46/CR47, CR48/CR49 on the screen, from its column
    // CR4E and line CR4F. The next line's 16 bytes are read in the
    // horizontal blank (the RAM's two rows, in blanked characters' fetches),
    // shown from the next line's display enable.
    wire        hc_on = S3 && s3_cr[6'h15][0];
    wire [10:0] hc_x = {s3_cr[6'h16][2:0], s3_cr[6'h17]};
    wire [10:0] hc_y = {s3_cr[6'h18][2:0], s3_cr[6'h19]};
    logic [1:0]  hc_pend;               // the rows still to read
    logic [21:4] hc_line_a;             // the line's 16 bytes
    logic [127:0] hc_buf;               // the next line's
    logic        hc_buf_vis;

    logic [2:0]  fst;
    logic [31:0] f_planes;
    logic [31:0] f_next;                // ET4000: the next address's four planes
    logic [7:0]  f_glyph;
    logic [4:0]  f_rs;
    wire  [2:0]  font_a = {VGA && seq[3][5], seq[3][3:2]};
    wire  [2:0]  font_b = {VGA && seq[3][4], seq[3][1:0]};
    // FIXED: the outside memory reads the glyph's row itself in text modes
    // (from the character and attribute it has just read: rtl/mem/sdram.sv)
    // (only characters shown, and the one after them, which pel panning
    // can show part of: the border and the blanking need no fetch)
    wire   fx_fetch = cf[0].de || cf[1].de;
    assign xm_disp_req = FIXED && fst == 3'd1 && fx_fetch;
    assign xm_disp_a = 16'(fetch_a);
    assign xm_disp_info = {!ac_mode[0], font_a, font_b, fetch_rs};

    always_ff @(posedge clk_d) begin
        if (rst_d)
            fst <= 0;
        else if (cclk)
            fst <= 1;                           // fetch_a is set now
        else
            case (fst)
            3'd1:
                if (S3 && cf[0].blank && hc_pend != 0) begin
                    // (blanked: the cursor's row instead)
                    disp_a <= VA'({hc_line_a, 2'b00} + {hc_pend == 2'd1, 1'b0});
                    fst <= 6;
                end else if (FIXED && !fx_fetch)
                    fst <= 0;
                else begin
                    disp_a <= fetch_a;
                    fst <= 2;
                end
            3'd6:
                fst <= 7;
            3'd7: begin
                if (hc_pend == 2'd2)
                    hc_buf[63:0] <= disp_q64;
                else
                    hc_buf[127:64] <= disp_q64;
                fst <= 0;
            end
            3'd2:                               // the RAM reads
                if (!FIXED)
                    fst <= 3;
                else if (xm_disp_valid) begin
                    // The planes and (text) the glyph's row
                    f_planes <= xm_disp_q;
                    f_glyph <= xm_disp_g;
                    f_rs <= fetch_rs;
                    fst <= 0;
                end
            3'd3: begin
                logic [2:0] font;
                f_planes <= disp_q;
                f_rs <= fetch_rs;
                font = disp_q[11] && font_a != font_b ? font_a : font_b;
                if (et_hires8 && !fetch_a[0]) begin
                    // Both addresses in the row just read: done (in High
                    // Color, 4 dots a character, two reads would not fit)
                    f_next <= disp_q64[63:32];
                    fst <= 0;
                end else begin
                    if (et_hires8)
                        disp_a <= fetch_a + 1'b1;
                    else
                        disp_a <= VA'({font[1:0], font[2], disp_q[7:0], fetch_rs});
                    fst <= 4;
                end
            end
            3'd4: fst <= 5;
            3'd5: begin
                f_glyph <= disp_q[23:16];
                f_next <= disp_q;
                fst <= 0;
            end
            default: fst <= 0;
            endcase
        // S3: at a line's horizontal blank, the next line's cursor (its
        // rows read in states 6-7)
        if (rst_d)
            hc_pend <= 0;
        else if (hblank_rise) begin
            logic [10:0] nl, j;
            nl = vc == vt ? 11'd0 : vc + 1'b1;
            // (interlaced: the frame's line, the field's two apart; the
            // field changes with line 0)
            if (ilace)
                nl = {nl[9:0], vc == vt ? !field : field};
            j = nl - hc_y + 11'(s3_cr[6'h1f][5:0]);
            hc_buf_vis <= hc_on && nl >= hc_y && j < 11'd64;
            hc_line_a <= {s3_cr[6'h1c][3:0], s3_cr[6'h1d], 6'd0} + 18'(j[5:0]);
            hc_pend <= S3 && !BIG ? 2'd2 : 2'd0;
        end else if (fst == 3'd7 && !cclk)
            hc_pend <= hc_pend - 1'b1;
        if (BIG && sc_cur_wr)
            hc_buf <= sc_d;
    end

    // ---------------------------------------------------------------------
    // FIXED: the CPU's side of the outside memory.
    //
    // One access at a time on xm_*, in this order of preference: a write
    // (mem_wr's, taken when it comes with its address, planes and data as
    // the graphics controller makes them then), a read's one or two words
    // (the data's address, then the latches' if it is another: VGA odd/even
    // and chain 4).
    generate
    if (FIXED) begin : g_fixed
        localparam logic [1:0] OP_W = 0, OP_RD = 1, OP_RL = 2;
        // The CPU's writes, done (planes, masks) and queued, four: the CPU
        // goes on while the memory takes them; reads wait for the queue
        // (each entry its own registers with plain enables)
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
                    wf_a[e] <= 16'(cpu_off);
                    wf_be[e] <= wr_en;
                    wf_d[e] <= wr_q;
                end
        end
        logic  [2:0] r_st;              // 1 data wanted, 2 under way, 3 latches wanted, 4 under way
        logic [15:0] r_a, r_la;
        logic  [1:0] op;
        logic        rd_lvl_x;

        function automatic logic [7:0] rd_byte(logic [31:0] w, logic [1:0] ra);
            logic [1:0] plane;
            if (c4)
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
        assign vr_req = 0;
        assign vr_row = 0;
        assign rd_st = 0;
        assign rd_big = 0;

        always_ff @(posedge clk) begin
            logic wf_pop;
            rd_lvl_x <= mem_rd && mem_sel;

            // The CPU's requests (writes: the queue above)
            wf_pop = 0;
            if (mem_rd && mem_sel && !rd_lvl_x) begin
                r_st <= 3'd1;
                r_a <= 16'(cpu_off);
                r_la <= 16'(latch_off);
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
    end else begin : g_no_fixed
        assign xm_req = 0;
        assign xm_we = 0;
        assign xm_a = 0;
        assign xm_be = 0;
        assign xm_wd = 0;
    end
    endgenerate

    // S3 past 1 MB: at the blank, the next line (as the CRTC will have it:
    // the check above) and the cursor's 16 bytes, from DDR. A clock on, as
    // hc_line_a is set at the blank. The bank changes with the line.
    logic         sc_fill;              // the bank being filled
    logic         sc_seen;              // this line's fetch has been asked for
    logic [VA-1:0] sc_row;
    logic [VA-1:0] sc_next;
    always_comb begin
        sc_next = ma_row;
        if (vc == vt)
            sc_next = sa_latch + (ilace && !field ? row_step : VA'(0));
        else if (!(dbl_scan && !rs_half) && rs == max_scan)
            sc_next = ma_row + (ilace ? VA'(row_step << 1) : row_step);
        if ((vc == vt ? 11'd0 : vc + 1'b1) == lcmp)
            sc_next = 0;
    end
    wire [9:0] sc_de = 10'({S3 && s3_cr[6'h2d][1], crtc[1]}) + 10'd1;      // characters of 8 bytes
    wire [9:0] sc_want = (sc_de + 10'd1) / 2 + 10'd1;      // and an odd start
    always_ff @(posedge clk_d) begin
        sc_go <= BIG && hblank_rise;
        if (rst_d) begin
            sc_fill <= 0;
            sc_seen <= 0;
            lb_bank <= 0;
        end else begin
            if (hblank_rise) begin
                sc_fill <= !sc_fill;
                sc_seen <= 1;
                sc_row <= sc_next;
            end
            if (cclk && hc == htot) begin
                sc_seen <= 0;
                lb_bank <= sc_fill;
                lb_start <= 18'(20'(sc_row) >> 2);
            end
        end
    end
    assign sc_cur = hc_buf_vis;
    assign sc_cur_line = hc_line_a;
    assign sc_line = 18'(20'(sc_row) >> 2);
    assign sc_beats = !lb_on ? 9'd0 : sc_want > 10'd256 ? 9'd256 : 9'(sc_want);
    assign sc_bank = sc_fill;
    assign sc_start = BIG && cclk && hc == htot;

    // ---------------------------------------------------------------------
    // Serialiser and attribute controller: per character, nine dots (EGA: a
    // 6-bit colour, VGA: an 8-bit DAC index)

    logic [7:0] s_dots [0:8];           // the character being shifted out
    logic [7:0] n_dots [0:8];           // the next one (for pel panning)
    logic       text_blink;             // the blink phase for attribute bit 7

    always_comb text_blink = frame[4];

    // A 4-bit colour through the palette: EGA the 6-bit colour; VGA the DAC
    // index, its top bits from the colour select register
    function automatic logic [7:0] palette(logic [3:0] idx);
        logic [5:0] p;
        p = ac_a[5] ? ac_pal[idx] : 6'd0;
        if (!VGA)
            return {2'b00, p};
        return {ac_csel[3:2], ac_mode[7] ? ac_csel[1:0] : p[5:4], p[3:0]};
    endfunction

    // VGA 256 colours: each half of the byte through the palette's low bits
    function automatic logic [7:0] palette8(logic [7:0] b);
        logic [5:0] hi, lo;
        hi = ac_a[5] ? ac_pal[b[7:4]] : 6'd0;
        lo = ac_a[5] ? ac_pal[b[3:0]] : 6'd0;
        return {hi[3:0], lo[3:0]};
    endfunction

    always_ff @(posedge clk_d)
        if (cclk) begin
            logic [7:0] g, attr;
            logic [3:0] fg, bg, idx;
            logic       blink_mode, d8;
            for (int i = 0; i < 9; i++)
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
                d8 = ac_mode[2] && f_planes[7:5] == 3'b110 ? g[0] : 1'b0;
                for (int i = 0; i < 8; i++)
                    n_dots[i] <= palette(g[7-i] ? fg : bg);
                n_dots[8] <= palette(d8 ? fg : bg);
            end else if (et_hires8) begin
                // ET4000 high resolution: a byte a dot, straight to the DAC
                for (int i = 0; i < 8; i++)
                    n_dots[i] <= i < 4 ? f_planes[i*8 +: 8] : f_next[(i - 4)*8 +: 8];
                n_dots[8] <= f_next[31:24];
            end else if (shift256) begin
                // VGA 256 colours: a byte per plane, a pixel two dots wide
                for (int i = 0; i < 8; i++)
                    n_dots[i] <= palette8(f_planes[(i / 2) * 8 +: 8]);
                n_dots[8] <= palette8(f_planes[31:24]);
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
                    if (i == 7)
                        n_dots[8] <= palette(idx & ac_plane_en[3:0]);
                end
            end
        end

    // ---------------------------------------------------------------------
    // Output: the dot (pel panning across into the next character), the
    // border, blanking, the monitor's colours

    // (VGA: attribute mode bit 5, pel panning compatibility, leaves the
    // lines after the line compare unpanned)
    logic [3:0] pan;
    always_comb
        if (VGA && ac_mode[5] && split)
            pan = 0;
        else if (dots8)
            pan = {1'b0, ac_pan[2:0]};
        else
            pan = ac_pan[3:0] >= 8 ? 4'd0 : ac_pan[3:0] + 1'b1;

    logic [7:0] cidx;                   // the dot: EGA 6-bit colour, VGA DAC index
    cflags_t    of;                     // the output character's flags
    always_comb begin
        logic [4:0] k;
        logic [3:0] w;
        w = dots8 ? 4'd8 : 4'd9;
        k = 5'(dot) + 5'(pan);
        // (the VGA ignores the display enable skew: FreeVGA, IBM)
        of = VGA ? cf[2] : cf[1 + deskew];
        if (k < 5'(w))
            cidx = s_dots[k[3:0]];
        else
            cidx = n_dots[4'(k - 5'(w))];
        if (!of.de)
            cidx = VGA ? ac_overscan : {2'b00, ac_overscan[5:0]};
    end
    wire [5:0] c6 = cidx[5:0];

    // EGA: 350-line monitors take six colour bits; at 200 lines the monitor
    // is RGBI with intensity on bit 4 (and makes brown from dark yellow)
    function automatic logic [23:0] to_rgb(logic [5:0] c, logic six);
        logic [7:0] r, g, b;
        if (six) begin
            r = (c[2] ? 8'haa : 8'h00) + (c[5] ? 8'h55 : 8'h00);
            g = (c[1] ? 8'haa : 8'h00) + (c[4] ? 8'h55 : 8'h00);
            b = (c[0] ? 8'haa : 8'h00) + (c[3] ? 8'h55 : 8'h00);
        end else begin
            r = (c[2] ? 8'haa : 8'h00) + (c[4] ? 8'h55 : 8'h00);
            g = (c[1] ? 8'haa : 8'h00) + (c[4] ? 8'h55 : 8'h00);
            b = (c[0] ? 8'haa : 8'h00) + (c[4] ? 8'h55 : 8'h00);
            if (c[2:0] == 3'b110 && !c[4])
                g = 8'h55;
        end
        return {r, g, b};
    endfunction

    // VGA: the DAC's 6-bit components to 8 bits
    function automatic logic [23:0] dac_rgb(logic [17:0] e);
        return {e[17:12], e[17:16], e[11:6], e[11:10], e[5:0], e[5:4]};
    endfunction

    // The Sierra's High Color pixel (the low byte first) to 8-bit
    // components: 5:6:5 with command bit 6, else 5:5:5
    function automatic logic [23:0] hc_rgb(logic [15:0] p, logic g6);
        logic [4:0] r, b;
        logic [7:0] g;
        b = p[4:0];
        if (g6) begin
            r = p[15:11];
            g = {p[10:5], p[10:9]};
        end else begin
            r = p[14:10];
            g = {p[9:5], p[9:7]};
        end
        return {r, r[4:2], g, b, b[4:2]};
    endfunction

    // S3: the cursor's line being shown, the dot in the line, the cursor's
    // colours (the DAC's entries, or 15/16-bit; one looked up a clock)
    logic [127:0] hc_cur;
    logic        hc_cur_vis, hc_sel;
    logic [10:0] px;
    logic [23:0] hc_fg_rgb, hc_bg_rgb;
    always_ff @(posedge clk_d) begin
        hc_sel <= !hc_sel;
        if (hc_sel)
            hc_fg_rgb <= hicolor ? hc_rgb(s3_hc_fg[15:0], hc_g6) : dac_rgb(dac[s3_hc_fg[7:0]]);
        else
            hc_bg_rgb <= hicolor ? hc_rgb(s3_hc_bg[15:0], hc_g6) : dac_rgb(dac[s3_hc_bg[7:0]]);
    end
    // The cursor's dot here: 0 none, 1 background, 2 foreground, 3 inverted
    logic [1:0] hc_dot;
    always_comb begin
        logic [10:0] i;
        logic  [1:0] g;
        logic [15:0] aw, xw;
        i = px - hc_x + 11'(s3_cr[6'h1e][5:0]);
        g = i[5:4];
        aw = {hc_cur[8 * (4 * g) +: 8], hc_cur[8 * (4 * g + 1) +: 8]};
        xw = {hc_cur[8 * (4 * g + 2) +: 8], hc_cur[8 * (4 * g + 3) +: 8]};
        hc_dot = 0;
        if (S3 && hc_cur_vis && of.de && i < 11'd64)
            hc_dot = !aw[~i[3:0]] ? (xw[~i[3:0]] ? 2'd2 : 2'd1) : xw[~i[3:0]] ? 2'd3 : 2'd0;
    end

    generate
    if (FIXED) begin : g_out_fifo
        // FIXED: the output FIFO. The pipeline above runs on clk_d (clk), a dot
        // whenever fx_go: the FIFO has room, and at a character's end its
        // successor's fetch is done (the fetch takes as long as it takes:
        // the FIFO covers it). Each dot goes in as it would have gone out:
        // its DAC index (masked), black, blank, display enable, the syncs.
        // On clk_o, a dot a clock comes out, through the DAC; it starts once
        // the FIFO is half full, after which it is never empty (the pipeline
        // makes dots faster than 25.2 MHz on average). The syncs travel with
        // the dots, so the raster's timing is the pipeline's, as it was. The
        // picture is the FIFO's depth (64 dots, about 2.5 us) behind what the
        // pipeline and the status registers see.
        localparam int FD = 64, FA = 6;
        (* syn_ramstyle = "distributed_ram" *) logic [12:0] fo_mem [FD];
        logic [FA:0] fo_wp, fo_rp;      // binary, one bit more than the index
        logic [FA:0] fo_wg, fo_rg;      // gray copies, crossing
        logic [FA:0] fo_rg_s1, fo_rg_s2, fo_wg_s1, fo_wg_s2;
        function automatic logic [FA:0] g2b(logic [FA:0] g);
            logic [FA:0] b;
            b[FA] = g[FA];
            for (int i = FA - 1; i >= 0; i--)
                b[i] = b[i + 1] ^ g[i];
            return b;
        endfunction
        wire [FA:0] fo_n_w = fo_wp - g2b(fo_rg_s2);    // (on clk: an overestimate)
        wire        fo_room = fo_n_w < (FA+1)'(FD - 2);
        always_ff @(posedge clk_d)
            fx_low <= fo_n_w < (FA+1)'(FD / 2);
        // (the dot that would be a character clock waits for the fetch)
        wire       last_dot = (!half || hph) && dot == (hicolor ? 4'd3 : dots8 ? 4'd7 : 4'd8);
        assign fx_go = fo_room && !(last_dot && fst != 3'd0);
        always_ff @(posedge clk_d) begin
            ce <= dce;
            if (dce) begin
                fo_mem[fo_wp[FA-1:0]] <= {of.blank || screen_off, of.blank, of.de, hsync, vsync,
                                       cidx & dac_mask};
                fo_wp <= fo_wp + 1'b1;
            end
            fo_wg <= fo_wp ^ (fo_wp >> 1);
            fo_rg_s1 <= fo_rg;
            fo_rg_s2 <= fo_rg_s1;
            if (rst_d) begin
                fo_wp <= 0;
                fo_wg <= 0;
            end
        end

        logic        fo_run;
        logic [12:0] fo_q;
        logic        fo_v;
        wire  [FA:0] fo_n_r = g2b(fo_wg_s2) - fo_rp;   // (on clk_o: an underestimate)
        always_ff @(posedge clk_o) begin
            fo_wg_s1 <= fo_wg;
            fo_wg_s2 <= fo_wg_s1;
            fo_v <= 0;
            if (fo_n_r >= (FA+1)'(FD / 2))
                fo_run <= 1;
            if (fo_run && fo_n_r != 0) begin
                fo_q <= fo_mem[fo_rp[FA-1:0]];
                fo_v <= 1;
                fo_rp <= fo_rp + 1'b1;
            end
            fo_rg <= fo_rp ^ (fo_rp >> 1);
            // The DAC, and the dot out
            if (fo_v) begin
                hs <= fo_q[9];
                vs <= fo_q[8];
                blank <= fo_q[11];
                de <= fo_q[10];
                rgb <= fo_q[12] ? 24'd0 : dac_rgb(dac[fo_q[7:0]]);
            end
            fx_under <= fo_run && fo_n_r == 0;
            if (rst_o) begin
                fo_run <= 0;
                fo_rp <= 0;
                fo_rg <= 0;
                fo_v <= 0;
                fx_under <= 0;
            end
        end
    end else begin : g_out
        assign fx_under = 0;
        assign fx_low = 0;
        assign fx_go = 0;
        always_ff @(posedge clk_d) begin
            ce <= dce;
            if (dce) begin
                logic [23:0] c;
                hs <= hsync;
                // Interlaced: the vsync ending field 0 (field 1 next) half a line late
                vs <= ilace && !field ? vs_mid : vsync;
                blank <= of.blank;
                de <= of.de;
                if (hicolor && of.de)
                    c = hc_rgb({s_dots[{dot[1:0], 1'b1}], s_dots[{dot[1:0], 1'b0}]}, hc_g6);
                else if (VGA)
                    c = dac_rgb(dac[cidx & dac_mask]);
                else
                    c = to_rgb(c6, misc[7]);
                case (hc_dot)
                2'd1: c = hc_bg_rgb;
                2'd2: c = hc_fg_rgb;
                2'd3: c = ~c;
                default: ;
                endcase
                rgb <= of.blank || screen_off ? 24'd0 : c;
                // (S3: the cursor)
                px <= of.de ? px + 1'b1 : 11'd0;
                if (!of.de) begin
                    hc_cur <= hc_buf;
                    hc_cur_vis <= hc_buf_vis;
                end
            end
        end
    end
    endgenerate

    assign irq = vint;                  // (on clk_d)

    // The display's state the CPU reads (input status 0 and 1), to clk
    logic [1:0] diag_d;                 // (the diagnostic colour bits, on clk_d)
    always_comb
        case (ac_plane_en[5:4])
        2'd0: diag_d = {c6[0], c6[2]};
        2'd1: diag_d = {c6[3], c6[5]};
        2'd2: diag_d = {c6[1], c6[4]};
        default: diag_d = 0;
        endcase
    logic [5:0] st_s1, st_s2;
    wire        vint_s = st_s2[5], vblank_s = st_s2[4], vsync_s = st_s2[3], de_s = st_s2[2];
    wire  [1:0] diag_s = st_s2[1:0];
    always_ff @(posedge clk) begin
        st_s1 <= {vint, vblank, vsync, of.de, diag_d};
        st_s2 <= st_s1;
    end
    assign sync_pol = misc[7:6];
    always_ff @(posedge clk_d)
        hblank_d <= hblank;
    assign hblank_rise = hblank && !hblank_d;

    always_comb begin
        dbg_q = 8'h00;
        unique casez (dbg_a)
            8'h00: dbg_q = misc;
            8'h01: dbg_q = sc_ctrl;
            8'h02: dbg_q = dac_mask;
            8'h03: dbg_q = {5'd0, sc_state};
            8'h04: dbg_q = sc_r10;
            8'h10, 8'h11, 8'h12, 8'h13, 8'h14: dbg_q = seq[dbg_a[2:0]];
            8'h16: dbg_q = et_seq6;
            8'h17: dbg_q = et_seq7;
            8'b001?_????: dbg_q = dbg_a[4:0] < 5'd25 ? crtc[dbg_a[4:0]] : 8'h00;
            8'h38: dbg_q = crtc[24];
            8'b0100_0???: dbg_q = et_crtc[dbg_a[2:0]];
            8'h48: dbg_q = et_crtc3f;
            8'b0101_????: dbg_q = dbg_a[3:0] < 4'd9 ? gc[dbg_a[3:0]] : 8'h00;
            8'b0110_????: dbg_q = {2'b00, ac_pal[dbg_a[3:0]]};
            8'h70: dbg_q = ac_mode;
            8'h71: dbg_q = ac_overscan;
            8'h72: dbg_q = ac_plane_en;
            8'h73: dbg_q = ac_pan;
            8'h74: dbg_q = ac_csel;
            8'h76: dbg_q = et_atc16;
            8'b10??_????: dbg_q = S3 ? s3_cr[dbg_a[5:0]] : 8'h00;
            8'b110?_????: dbg_q = S3 && dbg_a[4:3] != 0 ? s3_sr[dbg_a[4:0]] : 8'h00;
            default: ;
        endcase
    end

    // ---------------------------------------------------------------------
    // Readable registers. EGA: input status 0 (switch sense, retrace), input
    // status 1 (display disabled, vertical retrace, the diagnostic colour
    // bits), CRTC start address, cursor location and light pen. VGA: all.

    // S3: CR2Dh-6Fh as read: the identification (Trio64V+, revision 40h;
    // 30h only unlocked), the bank and start address bits where the chip
    // keeps them, 5Ch's clock select bits, 6Bh/6Ch the base's mirrors (the
    // Phoenix BIOS reads them)
    logic [7:0] s3_crtc_q;
    always_comb begin
        s3_crtc_q = crtc_a >= 7'h30 && crtc_a < 7'h70 ? cr(crtc_a) : 8'h00;
        case (crtc_a)
        7'h2d: s3_crtc_q = 8'h88;
        7'h2e: s3_crtc_q = 8'h11;
        7'h2f: s3_crtc_q = 8'h40;
        7'h30: s3_crtc_q = s3_unl1 || s3_unl2 ? 8'he1 : 8'hff;
        7'h31: s3_crtc_q = {s3_cr[6'h01][7:6], s3_maext[1:0], s3_cr[6'h01][3:0]};
        7'h35: s3_crtc_q = {s3_cr[6'h05][7:4], s3_bank[3:0]};
        7'h51: s3_crtc_q = {s3_cr[6'h21][7:4], s3_bank[5:4], s3_maext[3:2]};
        7'h5c: s3_crtc_q = {s3_cr[6'h2c][7:4], misc[3:2] == 2'd3 ? s3_cr[6'h12][3:0] : {2'b00, misc[3:2]}};
        7'h69: s3_crtc_q = {3'd0, s3_maext};
        7'h6a: s3_crtc_q = {1'b0, s3_bank};
        7'h6b: s3_crtc_q = s3_cr[6'h23][3] ? s3_cr[6'h29] & 8'hfc : s3_cr[6'h29];
        7'h6c: s3_crtc_q = s3_cr[6'h23][3] ? 8'h00 : s3_cr[6'h2a] & 8'h80;
        default: ;
        endcase
    end
    assign s3_map = {s3_cr[6'h29], s3_cr[6'h2a], s3_cr[6'h28], s3_cr[6'h23]};
    assign s3_cfg = {s3_cr[6'h20], s3_cr[6'h10], s3_cr[6'h01], s3_cr[6'h0a]};

    always_comb begin
        io_sel = 0;
        io_rdata = 8'hff;
        if (io_a == 10'h3c2) begin
            io_sel = 1;
            if (VGA)
                io_rdata = {vint_s, 2'b00, 1'b1, 4'h0};  // monitor sense: colour
            else
                io_rdata = {!vblank_s, feature, SWITCHES[3 - misc[3:2]], 4'hf};
        end else if (io_a == crtc_base + 10) begin
            io_sel = 1;
            io_rdata = {2'b00, diag_s, vsync_s, 2'b00, !de_s};
        end else if (io_a == crtc_base + 5 && crtc_a >= 6'h0c && crtc_a <= 6'h11 && !VGA) begin
            io_sel = 1;
            io_rdata = crtc[crtc_a[4:0]];
        end else if (VGA) begin
            io_sel = 1;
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
                    5'h16: io_rdata = ET4000 ? et_atc16 : 8'h00;
                    default: io_rdata = 8'h00;
                    endcase
            10'h3c3: if (ET4000 && et_crtc[4][3]) io_sel = 0; else io_rdata = {7'd0, vga_en};
            10'h3c4: io_rdata = {3'b000, seq_a};
            10'h3c5: io_rdata = seq_a < 5 ? seq[seq_a[2:0]] :
                                S3 && seq_a >= 5'd8 ? s3_sr[seq_a] :
                                ET4000 && seq_a == 5'd6 ? et_seq6 :
                                ET4000 && seq_a == 5'd7 ? et_seq7 : 8'hff;
            10'h3cd: if (ET4000) io_rdata = et_seg; else io_sel = 0;
            10'h3c6: io_rdata = ET4000 && sc_state == 3'd4 ? sc_ctrl : dac_mask;
            10'h3c7: io_rdata = {6'd0, dac_state};
            10'h3c8: if (ET4000 && sc_ctrl[4])
                         unique case (sc_idx)
                             8'h08: io_rdata = sc_r8;
                             8'h09: io_rdata = 8'h53;
                             8'h0a: io_rdata = 8'h3a;
                             8'h0b: io_rdata = 8'hb1;
                             8'h0c: io_rdata = 8'h41;
                             8'h10: io_rdata = sc_r10;
                             default: io_rdata = 8'h00;
                         endcase
                     else
                         io_rdata = dac_wi;
            10'h3c9: io_rdata = ET4000 && sc_ctrl[4] ? sc_idx : dac_rq;
            10'h3ca: io_rdata = {6'd0, feature};
            10'h3cc: io_rdata = misc;
            10'h3ce: io_rdata = {4'h0, gc_a};
            10'h3cf: io_rdata = gc_a < 9 ? gc[gc_a] : 8'hff;
            default:
                if (io_a == crtc_base + 4)
                    io_rdata = {1'b0, crtc_a};
                else if (io_a == crtc_base + 5)
                    io_rdata = crtc_a < 25 ? crtc[crtc_a[4:0]] :
                               S3 ? s3_crtc_q :
                               ET4000 && crtc_a[5:3] == 3'b110 ? et_crtc[crtc_a[2:0]] :
                               ET4000 && crtc_a == 6'h3f ? et_crtc3f : 8'hff;
                else
                    io_sel = 0;
            endcase
        end
    end

endmodule
