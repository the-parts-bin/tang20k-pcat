// The PC: an AT-class machine with a 386 and a VGA, for the Tang Nano 20K.
//
// Two clocks: clk_v, 25.2 MHz, the dot clock, for the VGA's output alone (a
// FIFO's dots through the DAC: rtl/video/vga.sv); and clk (CLK_HZ) for
// everything else, with clock enables:
//   PIT   1.193182 MHz  a phase accumulator on clk, exact on average
//   OPL   3.579545 MHz  the same way
//
// CPU: rtl/cpu386/cpu386.sv at the full clock, on its own 32-bit bus. The
// machine keeps the bus 32 bits wide everywhere it can (memory, the IDE
// data port, as a local-bus PC would), and only the 8-bit chips get byte
// cycles. There is no attempt at an AT's timing.
//
// Memory, all of it in SDRAM through one port (mem_*, rtl/mem/sdram.sv), at
// physical addresses of 24 bits (as a 386SX: A24-A31 are not decoded; A20
// through the gate):
//   000000-09FFFF  RAM
//   0A0000-0BFFFF  the VGA's (its planes in the SDRAM's top 256K)
//   0C0000-0C7FFF  ROM: the VGA BIOS
//   0F0000-0FFFFF  ROM: the system BIOS (also at F00000-FFFFFF, for the
//                  reset vector)
//   100000-7BFFFF  RAM: 6912K of extended memory
// The ROMs are loaded from the board's flash before the machine leaves
// reset (rtl/rom_loader.sv); the machine cannot write them.
//
// The CPU's memory (all but the VGA's) is behind an 8 KiB cache: direct
// mapped, a 4-byte SDRAM word a line, write-through. A read that hits takes
// two clocks; a miss waits for the SDRAM. A write takes two clocks into a
// queue of four SDRAM words, which the SDRAM empties in the background.
//
// I/O: 00-0F 8237 DMA (rtl/chipset/at_dma.sv: transfers on channel 1, the
// Sound Blaster's, alone), 20-21 and A0-A1 the
// two 8259s (rtl/chipset/at_pic.sv), 40-43 8253 PIT, 60 and 64 the 8042
// (rtl/chipset/at_kbc.sv), 61 port B, 70-71 the RTC and CMOS
// (rtl/chipset/at_rtc.sv), 80-8F DMA page registers (80: the POST code),
// 92 A20 and fast reset, C0-DF the second 8237 (writes ignored: nothing on
// its channels), 1F0-1F7 and 3F6 the IDE disk (IRQ 14), 220-22F Sound
// Blaster 2.0 (IRQ 7, DMA 1; 228-229 its OPL2), 388-389 AdLib (OPL2), 2E0-
// 2E7 the link to the computer at the board's USB serial port, 3B0-3DF VGA,
// 3F8-3FF COM1 (IRQ 4) with a Microsoft serial mouse, E9 and 402-403 the
// debug ports (their bytes out that link).
`default_nettype none

module pcat #(
    parameter int CLK_HZ = 25_200_000,
    parameter bit LA = 1,               // the logic analyser (rtl/la.sv) built in
    parameter bit PERF = 1,             // the performance counters (2C0-2C7) built in
    parameter string UCODE0 = "ucode0.hex",
    parameter string UCODE1 = "ucode1.hex",
    parameter string OPTAB = "optab.hex"
) (
    input  wire         clk,
    input  wire         rst,
    input  wire         por,            // power-up only (the link, the logic analyser)
    input  wire         clk_v,          // the VGA's output, the dot clock (and vid_*)
    input  wire         rst_v,          // rst on clk_v

    // Memory (the SDRAM's general port)
    output logic        mem_req,
    output logic        mem_we,
    output logic [20:0] mem_a,          // word: {bank, row, column}
    output logic  [3:0] mem_be,
    output logic [31:0] mem_wd,
    output logic  [1:0] mem_len,        // a read's words - 1 (a cache line's fill: 3)
    input  wire         mem_ack,
    input  wire         mem_qv,         // a read's word on mem_q
    input  wire  [31:0] mem_q,
    // The display's fetches (on clk)
    output wire         disp_req,
    output wire  [20:0] disp_a,
    output wire  [11:0] disp_info,
    input  wire         disp_valid,
    input  wire  [31:0] disp_q,
    input  wire   [7:0] disp_g,

    // Keyboard bytes (set 1 scan codes) and Microsoft serial mouse bytes
    input  wire         kbd_valid,
    input  wire   [7:0] kbd_data,
    output wire         kbd_ready,
    input  wire         mouse_valid,
    input  wire   [7:0] mouse_data,
    output wire         mouse_ready,

    // The board's USB serial port (rtl/serial/serial_link.sv), its rate
    input  wire         uart_rx,
    output wire         uart_tx,
    output wire   [2:0] link_rate,
    // Keyboard and mouse reports from the computer, through that link
    output wire         rin_valid,
    output wire         rin_kbd,
    output wire  [47:0] rin_rpt,

    // The picture (see rtl/video/vga.sv)
    output wire         vid_hs,
    output wire         vid_vs,
    output wire         vid_blank,
    output wire  [23:0] vid_rgb,
    output wire   [1:0] vid_pol,
    output wire         vid_under,      // a dot clock with no dot (the VGA's FIFO empty)
    output wire         vid_low,        // the VGA's FIFO under half full (on clk)

    // Disk mailbox, machine side
    input  wire  [27:0] hd_sectors,
    output wire         m_blk_req,
    output wire         m_blk_write,
    output wire   [3:0] m_blk_count,
    output wire  [31:0] m_blk_lba,
    input  wire         m_blk_done,
    input  wire         m_blk_err,
    input  wire         m_blk_idle,
    output wire  [11:0] m_blk_addr,
    output wire         m_blk_we,
    output wire   [7:0] m_blk_wdata,
    input  wire   [7:0] m_blk_rdata,

    output wire         speaker,
    output wire         aud_valid,      // 48 kHz stereo samples
    output wire  [15:0] aud_l,
    output wire  [15:0] aud_r,
    output logic  [7:0] post_code,
    output logic        e9_valid,       // a byte written to a debug port
    output logic  [7:0] e9_data,
    output wire         dbg_inst,       // an instruction begins
    output wire         dbg_inta,       // an interrupt acknowledged (its vector: dbg_bus[7:0])
    output wire  [31:0] dbg_fetch,      // the CPU's next code byte (linear)
    output wire         dbg_bus_v,      // a CPU data or I/O cycle done, and it:
    output wire  [61:0] dbg_bus         // {write, I/O, byte enables, address, data}
);
    // =====================================================================
    // Clock enables

    localparam logic [31:0] PIT_INC = 32'((longint'(2386364) << 32) / CLK_HZ);  // both edges
    localparam logic [31:0] OPL_INC = 32'((longint'(3579545) << 32) / CLK_HZ);
    logic [31:0] pit_phase, opl_phase;
    logic        pit_tick, opl_cen, timer_clk;

    always_ff @(posedge clk) begin
        {pit_tick, pit_phase} <= {1'b0, pit_phase} + {1'b0, PIT_INC};
        {opl_cen, opl_phase} <= {1'b0, opl_phase} + {1'b0, OPL_INC};
        if (pit_tick)
            timer_clk <= !timer_clk;
        if (rst) begin
            timer_clk <= 0;
            pit_phase <= 0;
            opl_phase <= 0;
        end
    end

    // =====================================================================
    // CPU

    logic        c_req, c_ack, c_io, c_we, c_code, c_inta, c_abort;
    wire         c_ackg;                // (an acknowledge likely now: a cache hit's clock)
    wire         c_ackw;                // (and a write's, posted, likely now)
    logic [31:0] c_addr, c_wd, c_rd;    // (c_wd: from a request's second clock)
    wire   [9:0] c_perf;
    logic  [3:0] c_be;
    logic        intr, cpu_rst;

    cpu386 #(.UCODE0(UCODE0), .UCODE1(UCODE1), .OPTAB(OPTAB)) cpu (
        .clk(clk), .rst(rst || cpu_rst),
        .m_req(c_req), .m_we(c_we), .m_io(c_io), .m_code(c_code), .m_inta(c_inta),
        .m_addr(c_addr), .m_be(c_be), .m_wdata(c_wd), .m_abort(c_abort), .m_ack(c_ack), .m_ackg(c_ackg), .m_ackw(c_ackw), .m_rdata(c_rd),
        .intr(intr), .nmi(1'b0), .halted(c_halted), .inst(dbg_inst), .fetch_at(dbg_fetch),
        .dbg_eip(c_eip), .dbg_sel(c_sel), .dbg_mode(c_mode), .dbg_vec(c_vec),
        .shutdown(c_shutdown), .perf(c_perf)
    );
    wire  [31:0] c_eip;
    wire  [63:0] c_sel;
    wire   [4:0] c_mode;
    wire   [7:0] c_vec;
    wire         c_shutdown, c_halted;

    assign dbg_bus_v = c_req && c_ack && !c_code;
    assign dbg_inta = pic_ack;
    assign dbg_bus = {c_we, c_io, c_be, c_addr[23:0], c_we ? c_wd : c_rd};

    // =====================================================================
    // The devices' bus. The CPU's I/O (and the VGA's memory) is made into
    // byte cycles: a cycle of type cyc_type at cyc_addr is active
    // (cyc_active) for a few clocks; a write is a strobe (wr_strobe, wr_cnt
    // counting 2, 1) with wr_data. Devices see every cycle's strobes rise
    // and fall (the 8253's LSB/MSB toggle, the disk's data register), with a
    // clock or more between cycles. io_rd_end is a read's last clock (when
    // its data is taken): the chips' read side effects happen then.

    localparam logic [2:0] S_IOR = 3'd1, S_IOW = 3'd2, S_MEMR = 3'd5, S_MEMW = 3'd6, S_PASV = 3'd7;
    logic  [2:0] cyc_type;
    logic [23:0] cyc_addr;
    logic        cyc_active, io_rd_end;
    logic  [7:0] wr_data;
    logic [15:0] wr_data16;             // the IDE data register's
    logic  [1:0] wr_cnt;
    wire         wr_strobe = wr_cnt != 0;
    logic  [7:0] din;                   // what a device's read gives
    wire         io_cyc = cyc_type == S_IOR || cyc_type == S_IOW;
    // (a read's strobe a clock after its address, as on the ISA bus)
    logic        cyc_active_d;
    always_ff @(posedge clk)
        cyc_active_d <= cyc_active;
    wire         io_rd = cyc_active && cyc_active_d && cyc_type == S_IOR;
    wire         io_wr = wr_strobe && cyc_type == S_IOW;
    wire         io_wr1 = io_wr && wr_cnt == 2;         // its first clock
    wire         mem_wr = wr_strobe && cyc_type == S_MEMW;     // (one clock: the VGA's only)
    wire  [15:0] port = cyc_addr[15:0];

    // I/O decode (10 bits, as ISA cards decode, but for the debug ports)
    wire sel_dma  = port[9:4] == 6'h00;
    wire sel_pic  = port[9:1] == 9'h010 || port[9:1] == 9'h050;    // 20-21, A0-A1
    wire sel_pit  = port[9:2] == 8'h10;
    wire sel_kbc  = port[9:0] == 10'h060 || port[9:0] == 10'h064;
    wire sel_pb   = port[9:0] == 10'h061;
    wire sel_rtc  = port[9:1] == 9'h038;
    wire sel_page = port[9:4] == 6'h08;
    wire sel_p92  = port[9:0] == 10'h092;
    wire sel_vgai = port[9:4] >= 6'h3b && port[9:4] <= 6'h3d;
    wire sel_ide  = port[9:3] == 7'h3e || port[9:1] == 9'h1fb;     // 1F0-1F7, 3F6-3F7
    wire sel_opl  = port[9:1] == 9'h1c4 || port[9:1] == 9'h114;    // 388-389, 228-229
    wire sel_sb   = port[9:4] == 6'h22;
    wire sel_com1 = port[9:3] == 7'h7f;
    wire sel_link = port[9:3] == 7'h5c;
    wire sel_dbg  = port == 16'h00e9 || port == 16'h0402 || port == 16'h0403;
    wire sel_perf = port[9:3] == 7'h58;      // 2C0-2C7: the performance counters

    // =====================================================================
    // Memory

    // A20: one gate, set by whichever wrote it last, the 8042's output port
    // or port 92h (as the Bochs BIOS expects: it uses port 92h only, while
    // the 8042 comes out of reset with A20 on). It was the OR of the two,
    // so port 92h could never turn it off, and DOS/4GW, finding it could
    // not, put its tables where they collide (Doom).
    logic a20, kbc_a20, kbc_a20_wr, p92_a20;
    // The CPU's physical address (24 bits, A20 through the gate; not at the
    // top megabyte, the BIOS's alias where the CPU starts, which A20 off would
    // otherwise move to nothing)
    wire [23:0] pa = {c_addr[23:21], c_addr[20] && (a20 || c_addr[23:20] == 4'hF),
                      c_addr[19:2], 2'b00};
    localparam logic [23:0] RAM_TOP = 24'h7c0000;
    function automatic logic is_ram(input logic [23:0] x);
        return x < 24'h0a0000 || (x >= 24'h100000 && x < RAM_TOP);
    endfunction
    function automatic logic is_rom(input logic [23:0] x);
        return x[23:15] == 9'h018 || x[23:16] == 8'h0f || x[23:20] == 4'hf;
    endfunction
    // The SDRAM word of RAM or ROM (the top alias is the BIOS at F0000)
    function automatic logic [20:0] sd_word(input logic [23:0] x);
        return x[23:20] == 4'hf ? {5'h0f, x[15:2]} : x[22:2];
    endfunction
    localparam logic [9:0] TAG_NONE = 10'h3e0;      // (the VGA's planes: never cached)

    wire c_ram = is_ram(pa);
    wire c_rom = is_rom(pa);
    wire c_vmem = pa[23:17] == 7'b0000101;
    wire [20:0] c_word = sd_word(pa);
    wire [9:0]  c_tag = c_word[20:11];

    // The cache: four byte lanes and the tags, read at the CPU's address
    // every clock; written by the bus below
    (* ram_style = "block" *) logic [7:0] cl0 [0:2047];
    (* ram_style = "block" *) logic [7:0] cl1 [0:2047];
    (* ram_style = "block" *) logic [7:0] cl2 [0:2047];
    (* ram_style = "block" *) logic [7:0] cl3 [0:2047];
    (* ram_style = "block" *) logic [9:0] ctag [0:2047];
    logic  [7:0] cq0, cq1, cq2, cq3;
    logic  [9:0] ctq;
    logic [10:0] cw_a;
    logic  [3:0] cw_lane;
    logic [31:0] cw_d;
    logic        cw_tag_we;
    logic  [9:0] cw_tag;
    wire  [10:0] cr_a = c_word[10:0];
    // The block RAMs are never read at the address being written (in the
    // FPGA that is not safe): the read waits, and B_CACHE reads again
    wire         cw_any = cw_lane != 0 || cw_tag_we;
    wire         cr_en = !(cw_any && cw_a == cr_a);
    always_ff @(posedge clk) begin
        if (cw_lane[0]) cl0[cw_a] <= cw_d[7:0];
        if (cr_en) cq0 <= cl0[cr_a];
    end
    always_ff @(posedge clk) begin
        if (cw_lane[1]) cl1[cw_a] <= cw_d[15:8];
        if (cr_en) cq1 <= cl1[cr_a];
    end
    always_ff @(posedge clk) begin
        if (cw_lane[2]) cl2[cw_a] <= cw_d[23:16];
        if (cr_en) cq2 <= cl2[cr_a];
    end
    always_ff @(posedge clk) begin
        if (cw_lane[3]) cl3[cw_a] <= cw_d[31:24];
        if (cr_en) cq3 <= cl3[cr_a];
    end
    always_ff @(posedge clk) begin
        if (cw_tag_we) ctag[cw_a] <= cw_tag;
        if (cr_en) ctq <= ctag[cr_a];
    end
    logic  c_coll;
    always_ff @(posedge clk)
        c_coll <= !cr_en;
    // (the request's word, its write and bytes, registered in B_IDLE: the
    // CPU holds them until the acknowledge, so B_CACHE's hit and its
    // acknowledge come from registers, not the CPU's address logic)
    // (and for a posted write, which the CPU has left: its address, where
    // it goes, and its data, from the clock after)
    logic [20:0] r_word;
    logic        r_we, r_ram, r_vmem;
    logic  [3:0] r_be;
    logic [23:0] r_pa;
    logic [31:0] r_wd;
    // (not while a posted write of the VGA's memory goes on to B_VGA: it
    // keeps its request)
    always_ff @(posedge clk) begin
        if (b_st == B_IDLE && !(wp_v && r_vmem)) begin
            r_word <= c_word;
            r_we <= c_we;
            r_be <= c_be;
            r_pa <= pa;
            r_ram <= c_ram;
            r_vmem <= c_vmem;
        end
        if (wp_v)
            r_wd <= c_wd;
    end
    wire   c_hit = ctq == r_word[20:11];
    wire [31:0] c_line = {cq3, cq2, cq1, cq0};

    // The bus for the CPU
    typedef enum logic [3:0] {B_CLR, B_IDLE, B_CACHE, B_FILL, B_IO, B_IOW, B_VGA, B_VGAW,
                              B_DONE} b_t;
    b_t          b_st;
    // (B_CACHE's acknowledge for a hit, B_DONE's: from registers only, for
    // the CPU's guesses)
    assign c_ackg = (b_st == B_CACHE && !c_coll) || b_st == B_DONE;
    // A memory write is posted: acknowledged in its first clock when the
    // write queue has room (from registers and the CPU's decode: not its
    // address); the clock after (wp_v), from the registered request, it
    // goes into the write queue (RAM), or B_VGA writes it, or nowhere,
    // while B_IDLE takes the next request (not a read at its line's index:
    // the cache's line is written the clock after). I/O waits.
    logic  wp_v;
    wire   post_ok = b_st == B_IDLE && !dma_inv && !(wp_v && r_vmem) &&
                     (wp_v ? wq_n < 3'd3 : wq_n != 3'd4);
    assign c_ackw = post_ok;
    wire   c_post = post_ok && c_req && c_we && !c_io && !c_inta;
    wire   wp_go = wp_v && !c_abort;    // (not withdrawn: a failed check)
    logic [31:0] b_rd;                  // a read's answer (I/O, VGA, nothing)
    logic  [2:0] io_t;
    logic  [1:0] lane;                  // the byte cycle's lane (I/O, VGA)
    logic        io16;                  // a 16-bit cycle (the IDE data register)
    // The write queue: four SDRAM words to write, oldest at wq_h; wb_run:
    // the oldest's write is under way. A write to the newest's word goes
    // into it unless that is the oldest, which may be starting.
    // (each entry its own registers with plain enables: GowinSynthesis
    // got the merge's indexed byte writes into arrays wrong)
    logic [20:0] wq_word [4];
    logic  [3:0] wq_be [4];
    logic [31:0] wq_data [4];
    logic  [1:0] wq_h;
    logic  [2:0] wq_n;
    logic        wb_run;
    wire   [1:0] wq_t = wq_h + 2'(wq_n - 3'd1);
    wire         wq_merge = wq_n >= 3'd2 && wq_word[wq_t] == r_word;
    logic        wq_has;
    always_comb begin
        wq_has = 0;
        for (int i = 0; i < 4; i++)
            if (3'(i) < wq_n && wq_word[2'(wq_h + 2'(i))][20:2] == r_word[20:2])
                wq_has = 1;             // (a write in the line a fill would read)
    end
    logic        fill_run, vg_run;
    // A miss fills the cache line (4 words), the word wanted first: fill_w
    // that word, fill_i the words come
    logic [20:0] fill_w;
    logic  [1:0] fill_i;
    wire         wq_wr = wp_go && r_ram;
    wire   [1:0] wq_in = wq_merge ? wq_t : 2'(wq_h + 2'(wq_n));
    wire  [31:0] wq_bm = {{8{r_be[3]}}, {8{r_be[2]}}, {8{r_be[1]}}, {8{r_be[0]}}};
    for (genvar e = 0; e < 4; e++) begin : g_wq
        always_ff @(posedge clk)
            if (wq_wr && wq_in == 2'(e)) begin
                if (wq_merge) begin
                    wq_be[e] <= wq_be[e] | r_be;
                    wq_data[e] <= (wq_data[e] & ~wq_bm) | (c_wd & wq_bm);
                end else begin
                    wq_word[e] <= r_word;
                    wq_be[e] <= r_be;
                    wq_data[e] <= c_wd;
                end
            end
    end

    // DMA (the Sound Blaster's channel 1), the memory's side
    logic        dma_ch1, dma_go_rd, dma_go_wr;
    logic [23:0] dma_addr;
    logic        dma_rd_pend, dma_wr_pend, dma_run, dma_inv;
    logic [20:0] dma_word;
    logic  [1:0] dma_lane;
    logic [10:0] dma_cidx;
    logic  [7:0] dma_byte, dma_wbyte, sb_dma_wdata;
    wire d_ram = is_ram(dma_addr);
    wire d_sd = d_ram || is_rom(dma_addr);
    wire [20:0] d_word = sd_word(dma_addr);

    // The VGA's memory port
    logic        xm_req, xm_we, xm_ack;
    logic [15:0] xm_a;
    logic  [3:0] xm_be;
    logic [31:0] xm_wd;
    logic        vga_rdone, vga_wbusy, vga_mem_sel, vga_io_sel;
    logic  [7:0] vga_mem_q;
    wire  [15:0] vga_disp_a;
    assign disp_a = {5'b11111, vga_disp_a};
    assign xm_ack = mem_ack && vg_run;
    wire   fill_qv = mem_qv && fill_run;

    // The interrupt controllers' vector for an acknowledge
    logic [7:0] pic_vec;
    wire        pic_ack = b_st == B_IDLE && c_req && c_inta;

    // The next lane of an I/O or VGA access after this one, if any
    function automatic logic [2:0] next_lane(input logic [3:0] be, input logic [1:0] l);
        for (int i = 1; i < 4; i++)
            if (2'(l) + 2'(i) > l && be[2'(l) + 2'(i)])     // (no wrap)
                return {1'b1, 2'(l) + 2'(i)};
        return 3'd0;
    endfunction
    logic [1:0] first_lane;
    always_comb begin
        first_lane = 2'd0;
        for (int i = 3; i >= 0; i--)
            if (c_be[i])
                first_lane = 2'(i);
    end
    wire [15:0] c_port = {c_addr[15:2], 2'b00};
    // The IDE data register takes 16 bits at a time (two cycles for 32)
    wire ide_data = c_port == 16'h01f0 && !lane[0] && c_be[lane + 2'd1];

    // (a request the CPU withdraws in its second clock, after B_IDLE took
    // it: back to B_IDLE, nothing done)
    wire b_abort = c_abort && b_st != B_IDLE && b_st != B_CLR;

    always_comb begin
        c_ack = 0;
        c_rd = b_rd;
        if (!b_abort)
        case (b_st)
            // (the data whatever the request: only an acknowledged read's
            // is taken, and it does not wait for the request's address)
            B_IDLE: begin
                c_rd = {4{pic_vec}};
                if ((c_req && c_inta) || c_post)
                    c_ack = 1;
            end
            B_CACHE: begin
                c_rd = c_line;
                if (!c_coll)
                    c_ack = c_hit;
            end
            B_FILL: begin
                c_ack = fill_qv && fill_i == 2'd0;      // (the CPU's word, the line's first)
                c_rd = mem_q;
            end
            B_DONE: c_ack = 1;
            default: ;
        endcase
    end

    always_ff @(posedge clk) begin
        logic wq_push, wq_pop;
        logic [2:0] nl;
        wq_push = 0;
        wq_pop = 0;
        cw_lane <= 0;
        cw_tag_we <= 0;
        io_rd_end <= 0;

        if (b_abort)
            b_st <= B_IDLE;
        else
        case (b_st)
            // (after reset: every tag cleared)
            B_CLR: begin
                cw_a <= cw_a + 1'b1;
                cw_tag <= TAG_NONE;
                cw_tag_we <= 1;
                if (cw_a == 11'h7ff)
                    b_st <= B_IDLE;
            end
            B_IDLE:
                if (wp_go && r_vmem)
                    b_st <= B_VGA;          // (a posted write of the VGA's memory)
                else if (dma_inv && !wp_v) begin
                    // (a DMA write went to the SDRAM: its line out of the cache)
                    cw_a <= dma_cidx;
                    cw_tag <= TAG_NONE;
                    cw_tag_we <= 1;
                    dma_inv <= 0;
                end else if (c_req && !c_inta && !(wp_v && !c_we && c_word[10:0] == r_word[10:0])) begin
                    b_rd <= 32'hffffffff;
                    lane <= first_lane;
                    if (c_io)
                        b_st <= B_IO;
                    else if (c_we)
                        ;                   // (posted: wp_v; or waits for room)
                    else if (c_ram || c_rom)
                        b_st <= B_CACHE;
                    else if (c_vmem)
                        b_st <= B_VGA;
                    else
                        b_st <= B_DONE;     // nothing there
                end
            B_CACHE:
                if (c_coll)
                    b_st <= B_IDLE;         // (read again: no write this clock)
                else if (c_hit)
                    b_st <= B_IDLE;
                else
                    b_st <= B_FILL;
            B_FILL: begin
                if (fill_qv) begin
                    cw_a <= {fill_w[10:2], fill_w[1:0] + fill_i};
                    cw_d <= mem_q;
                    cw_lane <= 4'b1111;
                    cw_tag <= fill_w[20:11];
                    cw_tag_we <= 1;
                    fill_i <= fill_i + 1'b1;
                end
                if (mem_ack && fill_run)
                    b_st <= B_IDLE;
            end
            // I/O: a byte cycle a lane (a 16-bit one for the IDE data
            // register), active six clocks, a read's data at its end
            B_IO: begin
                io16 <= ide_data;
                cyc_type <= c_we ? S_IOW : S_IOR;
                cyc_addr <= {8'h00, ide_data ? 16'h01f0 : c_port + 16'(lane)};
                cyc_active <= 1;
                wr_data <= c_wd[8*lane +: 8];
                wr_data16 <= lane[1] ? c_wd[31:16] : c_wd[15:0];
                if (c_we)
                    wr_cnt <= 2;
                io_t <= 3'd5;
                b_st <= B_IOW;
            end
            B_IOW:
                if (io_t != 0) begin
                    io_t <= io_t - 1'b1;
                    io_rd_end <= io_t == 3'd1 && cyc_type == S_IOR;
                end else begin
                    if (io16)
                        b_rd[16*lane[1] +: 16] <= ide_rdata;
                    else
                        b_rd[8*lane +: 8] <= din;
                    cyc_active <= 0;
                    nl = next_lane(c_be, io16 ? lane + 2'd1 : lane);
                    if (nl[2]) begin
                        lane <= nl[1:0];
                        b_st <= B_IO;
                    end else
                        b_st <= B_DONE;
                end
            // The VGA's memory: a byte at a time; a write once the VGA's
            // last has gone, a read until the VGA has its data
            // (from the registered request: a write is posted; it ends
            // without an acknowledge)
            B_VGA:
                if (r_we) begin
                    if (!vga_wbusy && !wr_strobe) begin
                        cyc_type <= S_MEMW;
                        cyc_addr <= r_pa + 24'(lane);
                        wr_data <= r_wd[8*lane +: 8];
                        wr_cnt <= 1;
                        nl = next_lane(r_be, lane);
                        if (nl[2])
                            lane <= nl[1:0];
                        else
                            b_st <= B_IDLE;
                    end
                end else if (!cyc_active) begin
                    cyc_type <= S_MEMR;
                    cyc_addr <= r_pa + 24'(lane);
                    cyc_active <= 1;
                    io_t <= 3'd1;
                    b_st <= B_VGAW;
                end
            B_VGAW:
                if (io_t != 0)
                    io_t <= io_t - 1'b1;
                else if (!vga_mem_sel || vga_rdone) begin
                    b_rd[8*lane +: 8] <= vga_mem_sel ? vga_mem_q : 8'hff;
                    cyc_active <= 0;
                    nl = next_lane(r_be, lane);
                    if (nl[2]) begin
                        lane <= nl[1:0];
                        b_st <= B_VGA;
                    end else
                        b_st <= B_DONE;
                end
            default: b_st <= B_IDLE;
        endcase
        if (wr_cnt != 0)
            wr_cnt <= wr_cnt - 1'b1;

        // A posted write, the clock after: into the write queue, and the
        // cache's line if it has the word (its tag read at a clock the
        // block RAMs were written: the line out, the write being queued)
        wp_v <= c_post;
        if (wp_go && r_ram) begin
            if (!wq_merge)
                wq_push = 1;
            cw_a <= r_word[10:0];
            if (c_coll) begin
                cw_tag <= TAG_NONE;
                cw_tag_we <= 1;
            end else if (c_hit) begin
                cw_d <= c_wd;
                cw_lane <= r_be;
            end
        end

        // DMA (channel 1) in the memory: a transfer's read of the SDRAM (the
        // DMA controller waits while dma_rd_pend, until it has the byte), or
        // its write (and the line out of the cache)
        if (dma_go_rd) begin
            if (d_sd) begin
                dma_rd_pend <= 1;
                dma_word <= d_word;
                dma_lane <= dma_addr[1:0];
            end else
                dma_byte <= 8'hff;
        end
        if (dma_go_wr && d_ram) begin
            dma_wr_pend <= 1;
            dma_word <= d_word;
            dma_lane <= dma_addr[1:0];
            dma_cidx <= d_word[10:0];
            dma_wbyte <= sb_dma_wdata;
        end

        // The SDRAM's general port: a miss's read first (but after a queued
        // write of its word, and after a DMA write), then the write queue,
        // then DMA's access, then the VGA
        if (mem_req) begin
            if (mem_ack) begin
                mem_req <= 0;
                fill_run <= 0;
                vg_run <= 0;
                if (wb_run) begin
                    wb_run <= 0;
                    wq_h <= wq_h + 1'b1;
                    wq_pop = 1;
                end
                if (dma_run) begin
                    dma_run <= 0;
                    if (dma_rd_pend) begin
                        dma_rd_pend <= 0;
                        dma_byte <= mem_q[{dma_lane, 3'b000} +: 8];
                    end else begin
                        dma_wr_pend <= 0;
                        dma_inv <= 1;
                    end
                end
            end
        end else if (b_st == B_FILL && !fill_run && !wq_has && !dma_inv) begin
            mem_req <= 1;
            mem_we <= 0;
            mem_a <= r_word;
            mem_len <= 2'd3;
            fill_w <= r_word;
            fill_i <= 0;
            fill_run <= 1;
        end else if (wq_n != 0) begin
            mem_req <= 1;
            mem_we <= 1;
            mem_a <= wq_word[wq_h];
            mem_len <= 2'd0;
            mem_be <= wq_be[wq_h];
            mem_wd <= wq_data[wq_h];
            wb_run <= 1;
        end else if (dma_rd_pend || dma_wr_pend) begin
            mem_req <= 1;
            mem_we <= dma_wr_pend && !dma_rd_pend;
            mem_a <= dma_word;
            mem_len <= 2'd0;
            mem_be <= 4'b0001 << dma_lane;
            mem_wd <= {4{dma_wbyte}};
            dma_run <= 1;
        end else if (xm_req) begin
            mem_req <= 1;
            mem_we <= xm_we;
            mem_a <= {5'b11111, xm_a};
            mem_len <= 2'd0;
            mem_be <= xm_be;
            mem_wd <= xm_wd;
            vg_run <= 1;
        end

        wq_n <= wq_n + 3'(wq_push) - 3'(wq_pop);

        if (rst) begin
            wp_v <= 0;
            b_st <= B_CLR;
            cw_a <= 0;
            cyc_type <= S_PASV;
            cyc_active <= 0;
            wr_cnt <= 0;
            mem_req <= 0;
            mem_we <= 0;
            wq_h <= 0;
            wq_n <= 0;
            wb_run <= 0;
            fill_run <= 0;
            vg_run <= 0;
            dma_rd_pend <= 0;
            dma_wr_pend <= 0;
            dma_run <= 0;
            dma_inv <= 0;
        end
    end

    // =====================================================================
    // Chipset

    logic [7:0] pic_q, pit_q, kbc_q, rtc_q, dma_q;
    logic [15:0] irq;
    logic [2:0] timer_out;
    logic       kbc_irq, rtc_irq, com1_irq, vga_irq, sb_irq, ide_irq;
    logic       kbc_reset, nmi_mask;
    wire io_read_n = !io_rd;
    wire io_write_n = !io_wr;

    at_pic pic (
        .clk(clk), .rst(rst),
        .sel_m(io_cyc && port[9:1] == 9'h010), .sel_s(io_cyc && port[9:1] == 9'h050),
        .a0(port[0]), .rd(io_rd && sel_pic), .wr(io_wr1 && sel_pic), .wdata(wr_data),
        .rdata(pic_q), .irq(irq), .intr(intr), .ack(pic_ack), .vec(pic_vec)
    );
    assign irq = {1'b0, ide_irq, 4'b0000, vga_irq, rtc_irq,
                  sb_irq, 2'b00, com1_irq, 1'b0, 1'b0, kbc_irq, timer_out[0]};

    // Port B (61h): timer 2's gate and the speaker; reads the refresh
    // toggle (every 15 us, for the BIOS's delays) and timer 2's output
    logic [1:0] pb;
    logic [8:0] refr_cnt;
    logic       refr;
    always_ff @(posedge clk) begin
        if (io_wr1 && sel_pb)
            pb <= wr_data[1:0];
        refr_cnt <= refr_cnt == 9'(CLK_HZ / 66667 - 1) ? 9'd0 : refr_cnt + 1'b1;
        if (refr_cnt == 0)
            refr <= !refr;
        if (rst) begin
            pb <= 0;
            refr_cnt <= 0;
        end
    end

    KF8253 pit (
        .clock(clk), .reset(rst),
        .chip_select_n(!(io_cyc && sel_pit)), .read_enable_n(io_read_n),
        .write_enable_n(io_write_n), .address(port[1:0]),
        .data_bus_in(wr_data), .data_bus_out(pit_q),
        .counter_0_clock(timer_clk), .counter_0_gate(1'b1), .counter_0_out(timer_out[0]),
        .counter_1_clock(timer_clk), .counter_1_gate(1'b1), .counter_1_out(timer_out[1]),
        .counter_2_clock(timer_clk), .counter_2_gate(pb[0]), .counter_2_out(timer_out[2])
    );
    assign speaker = timer_out[2] && pb[1];

    at_kbc kbc (
        .clk(clk), .rst(rst), .sel(io_cyc && sel_kbc), .a2(port[2]),
        .rd(io_rd_end && sel_kbc), .wr(io_wr1 && sel_kbc), .wdata(wr_data), .rdata(kbc_q),
        .kbd_valid(kbd_valid), .kbd_data(kbd_data), .kbd_ready(kbd_ready),
        .irq1(kbc_irq), .a20(kbc_a20), .a20_wr(kbc_a20_wr), .cpu_reset(kbc_reset)
    );

    at_rtc #(.CLK_HZ(CLK_HZ), .EXT_KB((RAM_TOP - 24'h100000) / 1024)) rtc (
        .clk(clk), .rst(rst), .sel(io_cyc && sel_rtc), .a0(port[0]),
        .rd(io_rd_end && sel_rtc), .wr(io_wr1 && sel_rtc), .wdata(wr_data), .rdata(rtc_q),
        .irq8(rtc_irq), .nmi_mask(nmi_mask)
    );

    // Port 92h: A20 (bit 1) and the fast reset (bit 0 rising); the CPU's
    // reset (the 8042's too) waits for the bus to be idle, and lasts four
    // clocks
    logic       p92_rst;
    logic       rst_pend;
    logic [1:0] rst_cnt;
    always_ff @(posedge clk) begin
        if (kbc_a20_wr)
            a20 <= kbc_a20;
        if (io_wr1 && sel_p92) begin
            a20 <= wr_data[1];
            p92_a20 <= wr_data[1];
            p92_rst <= wr_data[0];
            if (wr_data[0] && !p92_rst)
                rst_pend <= 1;
        end
        if (kbc_reset || c_shutdown)    // (a shutdown resets the CPU, as on an AT)
            rst_pend <= 1;
        cpu_rst <= 0;
        if (rst_cnt != 0) begin
            rst_cnt <= rst_cnt - 1'b1;
            cpu_rst <= 1;
        end else if (rst_pend && b_st == B_IDLE && !c_req) begin
            rst_pend <= 0;
            rst_cnt <= 2'd3;
            cpu_rst <= 1;
        end
        if (rst) begin
            a20 <= 0;                   // (off, as an AT's BIOS leaves it for DOS:
                                        // EXEPACK'd programs loaded low need the
                                        // wrap at 1 MB; the Bochs BIOS never
                                        // turns it off itself)
            p92_a20 <= 0;
            p92_rst <= 0;
            rst_pend <= 0;
            rst_cnt <= 0;
        end
    end

    // DMA controller (rtl/chipset/at_dma.sv: transfers on channel 1, the
    // Sound Blaster's, alone; they read or write the memory through the
    // SDRAM's port above)
    logic       sb_drq, dack1_d;
    logic [7:0] page [16];              // 80h-8Fh (83h: channel 1's address bits 23-16)
    wire   sb_dma_done = dack1_d && !dma_ch1;
    always_ff @(posedge clk)
        dack1_d <= dma_ch1 && !rst;

    at_dma dma (
        .clk(clk), .rst(rst), .sel(io_cyc && sel_dma), .a(port[3:0]),
        .rd(io_rd), .rd_end(io_rd_end), .wr(io_wr1), .wdata(wr_data), .rdata(dma_q),
        .drq1(sb_drq), .page1(page[3]), .dack1(dma_ch1), .go_rd(dma_go_rd), .go_wr(dma_go_wr),
        .addr(dma_addr), .busy(dma_rd_pend || dma_wr_pend)
    );

    always_ff @(posedge clk) begin
        if (io_wr1 && sel_page)
            page[port[3:0]] <= wr_data;
        if (io_wr1 && sel_page && port[3:0] == 4'd0)
            post_code <= wr_data;
        if (rst) begin
            post_code <= 0;
            for (int i = 0; i < 16; i++)
                page[i] <= 0;
        end
    end

    // The debug ports: to the board's serial port
    always_ff @(posedge clk) begin
        e9_valid <= io_wr1 && sel_dbg;
        e9_data <= wr_data;
    end

    // =====================================================================
    // Sound: the speaker, the AdLib's OPL2 (the Sound Blaster's too) and
    // the Sound Blaster's DSP

    logic        [7:0] opl_q;
    logic signed [15:0] opl_snd;
    jtopl2 opl (
        .rst(rst), .clk(clk), .cen(opl_cen),
        .din(wr_data), .addr(port[0]),
        .cs_n(!(io_cyc && sel_opl)), .wr_n(!(io_wr1 && sel_opl)),
        .dout(opl_q), .irq_n(), .snd(opl_snd), .sample()
    );

    logic        [7:0] sb_q;
    logic signed [15:0] sb_dac, snd;
    sb_dsp #(.CLK_HZ(CLK_HZ)) sb (
        .clk(clk), .rst(rst),
        .a(port[3:0]), .rd(io_rd && sel_sb), .wr(io_wr1 && sel_sb),
        .wdata(wr_data), .rdata(sb_q), .irq(sb_irq),
        .drq(sb_drq), .dack(dma_ch1), .dma_done(sb_dma_done), .dma_rdata(dma_byte),
        .dma_wdata(sb_dma_wdata), .dac(sb_dac)
    );
    always_ff @(posedge clk)
        snd <= (opl_snd >>> 1) + (sb_dac >>> 1);

    pcm_sampler #(.CLK_HZ(real'(CLK_HZ))) audio (
        .clk(clk), .rst(rst), .speaker(speaker), .snd_l(snd), .snd_r(snd),
        .valid(aud_valid), .left(aud_l), .right(aud_r)
    );

    // =====================================================================
    // The link to the computer (and the debug ports' bytes)

    logic [7:0] link_q;
    serial_link #(.CLK_HZ(CLK_HZ)) link (
        .clk(clk), .rst(rst), .por(por),
        .a(port[2:0]), .rd(io_rd && sel_link), .wr(io_wr1 && sel_link),
        .wdata(wr_data), .rdata(link_q),
        .e9_valid(e9_valid), .e9_data(e9_data),
        .rx(uart_rx), .tx(uart_tx),
        .rin_valid(rin_valid), .rin_kbd(rin_kbd), .rin_rpt(rin_rpt),
        .rate(link_rate),
        .la_cmd_valid(la_cmd_valid), .la_cmd_byte(la_cmd_byte), .la_cmd_first(la_cmd_first),
        .la_tx_valid(la_tx_valid), .la_tx_byte(la_tx_byte), .la_tx_ready(la_tx_ready)
    );

    // =====================================================================
    // The logic analyser (rtl/la.sv; tools/la.py). Its probe sets:
    //   0 bus  each CPU bus cycle as it ends:
    //          63 write, 62 I/O, 61 code, 60 INTA, 59-56 byte enables,
    //          55-32 address 23-0, 31-0 the data (written or read)
    //   1 pc   each instruction as it begins:
    //          63-48 CS, 47-16 EIP, 15-14 CPL, 13 PE, 12 VM, 11 IF,
    //          7-0 the last exception's (or interrupt's) vector
    //   2 bv   each CPU bus cycle as it ends, with the vector: 63-56 the
    //          last exception's (or interrupt's) vector, 55 write, 54 I/O,
    //          53 code, 52 PE, 51-48 byte enables, 47-24 address 23-0,
    //          23-0 the data's bits 23-0
    //   3 io   each I/O cycle as it ends, and each change of the lines:
    //          63-48 the port, 47-40 the byte, 39 write, 38 read,
    //          37-22 IRQ15-0, 21 INTR, 20 INTA, 19-18 a DMA read, write
    //          starting (rtl/chipset/at_dma.sv), 17 DACK1,
    //          16 the Sound Blaster's DRQ, 15 A20, 14 the CPU halted, 13 its
    //          bus request, 11-8 the bus's state (b_st), 7-0 the PIC's vector

    logic        la_cmd_valid, la_cmd_first, la_tx_valid, la_tx_ready;
    logic  [7:0] la_cmd_byte, la_tx_byte;
    logic [15:0] la_port;
    logic  [7:0] la_byte;
    logic  [1:0] la_dir;
    logic        la_io_ev;
    wire  [29:0] la_lines = {irq, intr, pic_ack, dma_go_rd, dma_go_wr, dma_ch1, sb_drq, a20,
                             c_halted, c_req, 1'b0, 4'(b_st)};
    logic [29:0] la_lines_d;
    always_ff @(posedge clk) begin
        la_io_ev <= 0;
        la_lines_d <= la_lines;
        if (io_wr1 && io_cyc) begin
            la_port <= port;
            la_byte <= wr_data;
            la_dir <= 2'b10;
            la_io_ev <= 1;
        end else if (io_rd_end) begin
            la_port <= port;
            la_byte <= din;
            la_dir <= 2'b01;
            la_io_ev <= 1;
        end
    end
    wire [63:0] la_p3 = {la_port, la_byte, la_dir, la_lines_d, pic_vec};

    // (without it, LA = 0, its commands go nowhere and nothing answers)
    generate
    if (LA) begin : g_la
        la #(.N(1024)) logic_analyser (
            .clk(clk), .rst(por),
            .p0({c_we, c_io, c_code, c_inta, c_be, c_addr[23:0], c_we ? c_wd : c_rd}),
            .p1({c_sel[31:16], c_eip, c_mode, 3'd0, c_vec}),
            .p2({c_vec, c_we, c_io, c_code, c_mode[2], c_be, c_addr[23:0], 24'(c_we ? c_wd : c_rd)}),
            .p3(la_p3),
            .s({la_io_ev || la_lines != la_lines_d, c_req && c_ack, dbg_inst, c_req && c_ack}),
            .cmd_valid(la_cmd_valid), .cmd_byte(la_cmd_byte), .cmd_first(la_cmd_first),
            .tx_valid(la_tx_valid), .tx_byte(la_tx_byte), .tx_ready(la_tx_ready)
        );
    end else begin : g_no_la
        assign la_tx_valid = 0;
        assign la_tx_byte = 0;
    end
    endgenerate

    // =====================================================================
    // COM1 and the mouse on it

    logic [7:0] com1_q, m_rx_data;
    logic       m_rx_valid, m_rx_ready, com1_dtr, com1_rts;
    uart8250 #(.CLK_HZ(real'(CLK_HZ))) com1 (
        .clk(clk), .rst(rst), .a(port[2:0]),
        .rd(io_rd && sel_com1), .wr(io_wr1 && sel_com1),
        .wdata(wr_data), .rdata(com1_q), .irq(com1_irq),
        .rx_valid(m_rx_valid), .rx_data(m_rx_data), .rx_ready(m_rx_ready),
        .tx_valid(), .tx_data(),
        .dtr(com1_dtr), .rts(com1_rts), .cts(1'b0), .dsr(1'b0), .ri(1'b0), .dcd(1'b0)
    );
    serial_mouse #(.CLK_HZ(real'(CLK_HZ))) mouse (
        .clk(clk), .rst(rst),
        .in_valid(mouse_valid), .in_data(mouse_data), .in_ready(mouse_ready),
        .dtr(com1_dtr), .rts(com1_rts),
        .rx_valid(m_rx_valid), .rx_data(m_rx_data), .rx_ready(m_rx_ready)
    );

    // =====================================================================
    // VGA (rtl/video/vga.sv, as tang20k-pcxt has it)

    logic [7:0] vga_io_q;
    wire vid_de, vga_blank;
    assign vid_blank = vga_blank || !vid_de;

    // (its interrupt, on clk)
    wire       vga_irq_v;
    assign vga_irq = vga_irq_v;

    vga #(.VGA(1), .FIXED(1), .CLK_HZ(CLK_HZ)) vga_card (
        .clk(clk), .rst(rst), .clk_d(clk), .rst_d(rst), .clk_o(clk_v), .rst_o(rst_v), .dce14(1'b0), .dce16(1'b0), .dce25(1'b1), .dce28(1'b0),
        .io_wr(io_wr1 && sel_vgai), .io_rd(io_rd && sel_vgai),
        .io_a(port[9:0]), .io_wdata(wr_data), .io_rdata(vga_io_q), .io_sel(vga_io_sel),
        .vse46_wr(1'b0),
        .mem_wr(mem_wr), .mem_rd(cyc_active && cyc_type == S_MEMR),
        .mem_lin(1'b0), .mem_a(cyc_addr[19:0]), .mem_a_hi(2'd0),
        .mem_wdata(wr_data), .mem_rdata(vga_mem_q), .mem_sel(vga_mem_sel),
        .mem_rdone(vga_rdone), .mem_wbusy(vga_wbusy),
        .xm_req(xm_req), .xm_we(xm_we), .xm_a(xm_a), .xm_be(xm_be), .xm_wd(xm_wd),
        .xm_ack(xm_ack), .xm_q(mem_q),
        .xm_disp_req(disp_req), .xm_disp_a(vga_disp_a),
        .xm_disp_info(disp_info), .xm_disp_valid(disp_valid), .xm_disp_q(disp_q),
        .xm_disp_g(disp_g),
        .sync_pol(vid_pol),
        .irq(vga_irq_v),
        .s3_map(), .s3_cfg(), .s3_bar_wr(1'b0), .s3_bar_d(8'd0),
        .eng_go(1'b0), .eng_row(19'd0), .eng_be(8'd0), .eng_wd(64'd0), .eng_q(),
        .vm_go(), .vm_row(), .vm_be(), .vm_wd(),
        .vr_req(), .vr_row(), .vr_q(64'd0), .vr_done(1'b0), .vr_wait(),
        .sc_go(), .sc_cur(), .sc_cur_line(), .sc_line(), .sc_beats(), .sc_bank(), .sc_start(),
        .sc_wr(1'b0), .sc_a(9'd0), .sc_cur_wr(1'b0), .sc_d(128'd0),
        .ce(), .hs(vid_hs), .vs(vid_vs), .blank(vga_blank), .de(vid_de), .rgb(vid_rgb),
        .fx_under(vid_under), .fx_low(vid_low),
        .test_en(1'b0), .test_a(16'd0), .test_q(),
        .dbg_a(8'd0), .dbg_q()
    );

    // =====================================================================
    // The IDE disk (1F0-1F7, 3F6-3F7)

    logic [15:0] ide_rdata;
    ata_disk hd (
        .clk(clk), .rst(rst), .sectors(hd_sectors),
        .cs1(io_cyc && port[9:3] == 7'h3e), .cs3(io_cyc && port[9:1] == 9'h1fb), .a(port[2:0]),
        .rd_n(!(io_rd && sel_ide)), .wr_n(!(io_wr && sel_ide)),
        .wdata(io16 ? wr_data16 : {8'h00, wr_data}), .rdata(ide_rdata), .irq(ide_irq),
        .m_lock(), .m_req(m_blk_req), .m_write(m_blk_write), .m_dev(),
        .m_count(m_blk_count), .m_lba(m_blk_lba), .m_done(m_blk_done),
        .m_err(m_blk_err), .m_idle(m_blk_idle), .m_addr(m_blk_addr),
        .m_we(m_blk_we), .m_wdata(m_blk_wdata), .m_rdata(m_blk_rdata)
    );

    // =====================================================================
    // Performance counters (2C0-2C7), 40 bits of clocks: write 2C0 with a
    // counter's index (80h: all cleared), read its bits 39-8 (units of 256
    // clocks) at 2C4-2C7. 0 clocks, 1 the
    // CPU waiting for data, 2 for a fetch's bytes, 3 the CPU's dropped
    // microinstructions (its pipeline's wrong guesses), 4 cache fills for
    // data, 5 for code, 6 writes waiting for the write queue, 7 the VGA's
    // memory cycles, 8 I/O cycles; 9 data waits behind a prefetch, 10
    // waits for a write, 11 data acknowledges, 12 of writes, 13 prefetches,
    // 14 slow conditions' clocks, 15 redirects (counts, not clocks, from 11);
    // none while the CPU is halted (HLT's loop: idle). Without them (PERF =
    // 0: about 1250 LUTs), the ports read FFh.

    wire   [7:0] perf_q;
    if (PERF) begin : g_perf
    logic [39:0] perf_n [16];
    logic  [3:0] perf_i;
    logic        fill_code;                 // (the fill under way is a fetch's)
    always_ff @(posedge clk) begin
        logic [15:0] ev;
        if (b_st == B_CACHE && !c_hit)
            fill_code <= c_code;
        ev = {c_perf[9:3], b_st == B_IO || b_st == B_IOW, b_st == B_VGA || b_st == B_VGAW,
              b_st == B_IDLE && c_req && c_we && !c_io && wq_n == 3'd4,
              b_st == B_FILL && fill_code, b_st == B_FILL && !fill_code,
              c_perf[2], c_perf[1], c_perf[0], 1'b1};
        for (int i = 0; i < 16; i++)
            if (ev[i] && !c_halted)     // (not while halted: idle)
                perf_n[i] <= perf_n[i] + 1'b1;
        if (io_wr1 && sel_perf && port[2:0] == 3'd0) begin
            perf_i <= wr_data[3:0];
            if (wr_data[7])
                for (int i = 0; i < 16; i++)
                    perf_n[i] <= 0;
        end
    end
    wire [31:0] perf_v = perf_n[perf_i][39:8];
    assign perf_q = port[2] ? perf_v[8 * port[1:0] +: 8] : {4'h0, perf_i};
    end else begin : g_no_perf
        assign perf_q = 8'hff;
    end

    // =====================================================================
    // A device's read data

    always_comb begin
        din = 8'hff;
        if (sel_pic)       din = pic_q;
        else if (sel_pit)  din = pit_q;
        else if (sel_kbc)  din = kbc_q;
        else if (sel_pb)   din = {2'b00, timer_out[2], refr, 2'b00, pb};
        else if (sel_rtc)  din = rtc_q;
        else if (sel_page) din = page[port[3:0]];
        else if (sel_p92)  din = {6'd0, a20, 1'b0};
        else if (sel_dma)  din = dma_q;
        else if (sel_vgai && vga_io_sel) din = vga_io_q;
        else if (sel_ide)  din = ide_rdata[7:0];
        else if (sel_opl)  din = opl_q;
        else if (sel_sb)   din = sb_q;
        else if (sel_com1) din = com1_q;
        else if (sel_link) din = link_q;
        else if (sel_perf) din = perf_q;
    end

    wire unused = &{1'b0, c_code, timer_out[1], nmi_mask};
endmodule

`default_nettype wire
