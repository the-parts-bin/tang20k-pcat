// The whole system but the board's clocks and pins (rtl/top.sv has those;
// sim/ runs this with models of the SDRAM, the flash and the SD card): the
// PC (pcat.sv), its memory in SDRAM, the ROM loader, the SD card as its
// disk, USB reports to its keyboard and mouse, its picture and sound to
// HDMI, and the link to the computer at the board's serial port.
//
// Reset: rst (power-up, the button) starts the SDRAM's initialisation; the
// ROMs are then loaded from the flash and the SD card is tried; the machine
// leaves reset when both are done.
`default_nettype none

module pc_sys #(
    parameter int CLK_HZ = 50_400_000,  // clk
    parameter bit LA = 1,               // the logic analyser (rtl/pcat.sv)
    parameter bit PERF = 1,             // the performance counters (rtl/pcat.sv)
    parameter int MEM_HZ = 100_800_000,  // clk_mem
    parameter bit HDMI_AUDIO = 1,
    parameter logic [23:0] FLASH_BASE = 24'h100000,
    parameter string UCODE0 = "ucode0.hex",
    parameter string UCODE1 = "ucode1.hex",
    parameter string OPTAB = "optab.hex",
    parameter bit STATUS = 0,           // the status line also while the PC runs
    parameter bit SDRAM_SWEEP = 0       // the SDRAM's read sample points measured
                                        // (rtl/mem/sdram.sv), on the status line
) (
    input  wire         clk,            // the machine's (CLK_HZ)
    input  wire         rst,
    input  wire         clk_vid,        // the dot clock, 25.2 MHz: the VGA's output,
                                        // the HDMI output (tmds, vid_*, aud_*)
    input  wire         clk_mem,        // the SDRAM controller's (rtl/mem/sdram.sv)

    // SDRAM (on clk_mem): the pins' registers, the read data's IDDRs and
    // IODELAYs (top.sv)
    output wire   [3:0] sd_cmd,
    output wire  [10:0] sd_a,
    output wire   [1:0] sd_ba,
    output wire   [3:0] sd_dqm,
    output wire  [31:0] sd_dq_out,
    output wire         sd_dq_oe,
    input  wire  [31:0] sd_q0,
    input  wire  [31:0] sd_q1,

    // SPI flash, SD card
    output wire         flash_clk,
    output wire         flash_cs_n,
    output wire         flash_mosi,
    input  wire         flash_miso,
    output wire         sdc_clk,
    output wire         sdc_cs_n,
    output wire         sdc_mosi,
    input  wire         sdc_miso,

    // USB reports (see rtl/input/hid_input.sv)
    input  wire         rpt_valid,
    input  wire         rpt_port,
    input  wire  [47:0] rpt,
    input  wire   [3:0] typ,

    // HDMI: the three channels' TMDS characters; the picture and the sound
    // before that (for the simulation)
    output wire   [9:0] tmds [2:0],
    output wire         vid_hs,
    output wire         vid_vs,
    output wire         vid_blank,
    output wire  [23:0] vid_rgb,
    output wire         aud_valid,
    output wire  [15:0] aud_l,
    output wire  [15:0] aud_r,

    // The board's USB serial port: the PC's link (and port E9h's bytes)
    input  wire         uart_rx,
    output wire         uart_tx,
    output wire   [2:0] link_rate,

    // Status
    output wire         sdram_ready,
    output wire         rom_done,
    output wire         rom_error,
    output wire         card_ok,
    output wire         disk_busy,
    output wire         machine_rst,
    output wire   [7:0] post_code,
    output wire         e9_valid,
    output wire   [7:0] e9_data,
    output wire         dbg_inst        // an instruction begins
);
    // ---------------------------------------------------------------------
    // SDRAM, on clk_mem through the bridge: the loader has the general port
    // until it is done

    wire        disp_req, disp_valid, mem_ack, mem_qv;
    wire  [1:0] m_len;
    wire [20:0] disp_a;
    wire [31:0] disp_q, mem_q;
    wire [11:0] disp_info, md_info;
    wire  [7:0] disp_g;
    wire [31:0] md_q;
    wire        m_req, m_we, l_req;
    wire [20:0] m_a, l_a;
    wire  [3:0] m_be, l_be;
    wire [31:0] m_wd, l_wd;

    // clk_mem's reset: rst, synchronised (released on clk_mem)
    logic [1:0] rst_ms;
    always_ff @(posedge clk_mem or posedge rst)
        if (rst)
            rst_ms <= 2'b11;
        else
            rst_ms <= {rst_ms[0], 1'b0};
    wire rst_m = rst_ms[1];

    wire        mg_req, mg_we, mg_qv, mg_done, md_req, md_take, m_ready;
    wire [20:0] mg_a, md_a;
    wire  [3:0] mg_be;
    wire [31:0] mg_wd, mq;
    wire  [1:0] mg_len;
    // clk_vid's reset: rst, synchronised the same way
    logic [1:0] rst_vs;
    always_ff @(posedge clk_vid or posedge rst)
        if (rst)
            rst_vs <= 2'b11;
        else
            rst_vs <= {rst_vs[0], 1'b0};
    wire rst_v = rst_vs[1];

    sdram_bridge bridge (
        .clk(clk), .rst(rst), .clk_m(clk_mem), .rst_m(rst_m),
        .req(rom_done ? m_req : l_req), .we(rom_done ? m_we : 1'b1),
        .a(rom_done ? m_a : l_a), .be(rom_done ? m_be : l_be), .wd(rom_done ? m_wd : l_wd),
        .len(rom_done ? m_len : 2'd0),
        .ack(mem_ack), .qv(mem_qv), .q(mem_q),
        .disp_req(disp_req), .disp_a(disp_a), .disp_info(disp_info), .disp_valid(disp_valid),
        .disp_q(disp_q), .disp_g(disp_g),
        .m_greq(mg_req), .m_gwe(mg_we), .m_ga(mg_a), .m_gbe(mg_be), .m_gwd(mg_wd),
        .m_glen(mg_len), .m_gqv(mg_qv), .m_gdone(mg_done), .m_q(mq),
        .m_dreq(md_req), .m_da(md_a), .m_dinfo(md_info), .m_dtake(md_take), .m_dq(md_q)
    );

    wire        vid_low;                // (the VGA's FIFO under half full: rtl/mem/sdram.sv)
    logic       vid_low_m;              // (on clk_mem)
    always_ff @(posedge clk_mem)
        vid_low_m <= vid_low;
    wire [11:0] sdram_sweep;
    sdram #(.CLK_HZ(MEM_HZ), .SWEEP(SDRAM_SWEEP)) ram (
        .clk(clk_mem), .rst(rst_m), .ready(m_ready), .sweep(sdram_sweep),
        .d_req(md_req), .d_a(md_a), .d_info(md_info), .d_take(md_take), .d_q(md_q),
        .d_low(vid_low_m),
        .g_req(mg_req), .g_we(mg_we), .g_a(mg_a), .g_be(mg_be), .g_wd(mg_wd), .g_len(mg_len),
        .g_qv(mg_qv), .g_done(mg_done), .q(mq),
        .sd_cmd(sd_cmd), .sd_a(sd_a), .sd_ba(sd_ba), .sd_dqm(sd_dqm),
        .sd_dq_out(sd_dq_out), .sd_dq_oe(sd_dq_oe), .sd_q0(sd_q0), .sd_q1(sd_q1)
    );

    // (ready, to clk)
    logic [1:0] ready_s;
    always_ff @(posedge clk)
        ready_s <= rst ? 2'b00 : {ready_s[0], m_ready};
    assign sdram_ready = ready_s[1];

    rom_loader #(.FLASH_BASE(FLASH_BASE), .CLK_HZ(CLK_HZ)) loader (
        .clk(clk), .rst(rst), .start(sdram_ready), .done(rom_done), .error(rom_error),
        .flash_clk(flash_clk), .flash_cs_n(flash_cs_n), .flash_mosi(flash_mosi),
        .flash_miso(flash_miso),
        .req(l_req), .a(l_a), .be(l_be), .wd(l_wd), .ack(mem_ack && !rom_done)
    );

    // ---------------------------------------------------------------------
    // The SD card

    wire [27:0] hd_sectors;
    wire        sd_init_done;
    wire        b_req, b_write, b_done, b_err, b_idle, b_we;
    wire  [3:0] b_count;
    wire [31:0] b_lba;
    wire [11:0] b_addr;
    wire  [7:0] b_wdata, b_rdata;

    sd_card #(.CLK_HZ(CLK_HZ)) card (
        .clk(clk), .rst(rst),
        .sd_clk(sdc_clk), .sd_cs_n(sdc_cs_n), .sd_mosi(sdc_mosi), .sd_miso(sdc_miso),
        .sectors(hd_sectors), .init_done(sd_init_done), .card_ok(card_ok),
        .m_req(b_req), .m_write(b_write), .m_count(b_count), .m_lba(b_lba),
        .m_done(b_done), .m_err(b_err), .m_idle(b_idle),
        .m_addr(b_addr), .m_we(b_we), .m_wdata(b_wdata), .m_rdata(b_rdata),
        .dbg_st()
    );
    assign disk_busy = b_req;

    // ---------------------------------------------------------------------
    // The machine, out of reset a little after the ROMs are in and the
    // card has been tried

    logic [7:0] rst_cnt;
    logic       mrst;
    always_ff @(posedge clk) begin
        if (rst || !rom_done || !sd_init_done) begin
            rst_cnt <= 0;
            mrst <= 1;
        end else if (rst_cnt != 8'hff)
            rst_cnt <= rst_cnt + 1'b1;
        else
            mrst <= 0;
    end
    assign machine_rst = mrst;

    // The serial port's status line: three times a second while the
    // machine is in reset, "R" and a digit (its bits: 0 the SDRAM ready, 1
    // the ROMs loaded, 2 no ROMs in the flash, 3 the SD card tried); with
    // STATUS set, also every 5 s while it runs: "@", the CPU's next code byte's
    // linear address and the POST code in hex (between the PC's own bytes,
    // which it may garble)
    wire        pc_tx;
    wire [31:0] dbg_fetch;
    logic       st_tx, st_on;
    logic [26:0] st_t;
    logic  [9:0] st_div;
    logic  [3:0] st_bit;
    logic  [4:0] st_n;                  // bytes left
    logic  [8:0] st_sh;
    logic  [7:0] st_msg [24];           // (a message: its last st_n bytes)
    // (STATUS: the CPU's last 16 data cycles at 0FFE0h-0FFFFh, frozen at the first
    // instruction below A0000h, sent every 5 s after that as "#" lines: R/W
    // memory, I/O in or out, byte enables, address, data)
    wire        dbg_bus_v, dbg_inta;
    // (and on the "@" line: the last interrupt's vector, interrupts since the last line)
    logic  [7:0] st_vec;
    logic [15:0] st_icnt;
    wire [61:0] dbg_bus;
    logic [61:0] hist [16];
    logic  [3:0] hist_p, dump_i;
    logic        frozen, dumped;
    always_ff @(posedge clk) begin
        if (STATUS && dbg_bus_v && !frozen && !mrst) begin
            hist[hist_p] <= dbg_bus;
            hist_p <= hist_p + 1'b1;
        end
        if (STATUS && dbg_inst && !mrst && dbg_fetch == 32'h000fe9e6)
            frozen <= 1;
        if (rst || mrst) begin
            hist_p <= 0;
            frozen <= 0;
        end
    end
    function automatic logic [7:0] hexd(input logic [3:0] v);
        return v < 4'd10 ? 8'h30 + 8'(v) : 8'h57 + 8'(v);
    endfunction
    wire [61:0] he = hist[hist_p + dump_i];
    always_ff @(posedge clk) begin
        st_div <= st_div + 1'b1;
        if (st_div == 10'(CLK_HZ / 115200 - 1)) begin
            st_div <= 0;
            if (st_bit != 0) begin
                st_tx <= st_sh[0];
                st_sh <= {1'b1, st_sh[8:1]};
                st_bit <= st_bit - 1'b1;
            end else if (st_n != 0) begin
                st_tx <= 0;                         // start bit
                st_sh <= {1'b1, st_msg[5'd24 - st_n]};
                st_bit <= 4'd9;
                st_n <= st_n - 1'b1;
            end else begin
                st_tx <= 1;
                st_on <= 0;
            end
        end
        st_t <= st_t + 1'b1;
        if (dbg_inta) begin
            st_vec <= dbg_bus[7:0];
            if (st_icnt != 16'hffff)
                st_icnt <= st_icnt + 1'b1;
        end
        if ((frozen && !dumped ? st_t[16:0] == 0 : mrst ? st_t[22:0] == 0 : st_t == 0) && st_n == 0 && st_bit == 0 && (mrst || STATUS)) begin
            st_on <= 1;
            st_msg[22] <= 8'h0d;
            st_msg[23] <= 8'h0a;
            if (mrst) begin
                st_msg[22] <= "R";
                st_msg[23] <= {4'h3, sd_init_done, rom_error, rom_done, sdram_ready};
                st_n <= 5'd2;
                if (SDRAM_SWEEP) begin
                    // (and the SDRAM's sample points that passed, from h = 2)
                    st_msg[9] <= "R";
                    st_msg[10] <= {4'h3, sd_init_done, rom_error, rom_done, sdram_ready};
                    st_msg[11] <= " ";
                    for (int k = 0; k < 12; k++)
                        st_msg[12 + k] <= sdram_sweep[k] ? "1" : "0";
                    st_n <= 5'd15;
                end
            end else if (frozen && !dumped) begin
                st_msg[3] <= "#";
                st_msg[4] <= he[61] ? (he[60] ? "O" : "W") : (he[60] ? "I" : "R");
                st_msg[5] <= hexd(he[59:56]);
                st_msg[6] <= " ";
                for (int k = 0; k < 6; k++)
                    st_msg[7 + k] <= hexd(he[52 - 4 * k +: 4]);
                st_msg[13] <= " ";
                for (int k = 0; k < 8; k++)
                    st_msg[14 + k] <= hexd(he[28 - 4 * k +: 4]);
                st_n <= 5'd21;
                dump_i <= dump_i + 1'b1;
                if (dump_i == 4'd15)
                    dumped <= 1;
            end else begin
                st_msg[2] <= "@";
                for (int k = 0; k < 8; k++)
                    st_msg[3 + k] <= hexd(dbg_fetch[28 - 4 * k +: 4]);
                st_msg[11] <= " ";
                st_msg[12] <= hexd(post_code[7:4]);
                st_msg[13] <= hexd(post_code[3:0]);
                st_msg[14] <= " ";
                st_msg[15] <= hexd(st_vec[7:4]);
                st_msg[16] <= hexd(st_vec[3:0]);
                st_msg[17] <= " ";
                for (int k = 0; k < 4; k++)
                    st_msg[18 + k] <= hexd(st_icnt[12 - 4 * k +: 4]);
                st_icnt <= 0;
                st_n <= 5'd22;
                dumped <= 0;                        // (the history again next time)
            end
        end
        if (rst || mrst) begin
            dump_i <= 0;
            dumped <= 0;
        end
        if (rst) begin
            st_bit <= 0;
            st_n <= 0;
            st_t <= 1;
            st_tx <= 1;
            st_on <= 0;
        end
    end
    assign uart_tx = st_on ? st_tx : pc_tx;

    wire        kbd_valid, kbd_ready, mouse_valid, mouse_ready;
    wire  [7:0] kbd_data, mouse_data;
    wire  [1:0] vid_pol;
    wire        vid_under;              // (for the simulation: the VGA's FIFO ran dry)
    wire        rin_valid, rin_kbd;
    wire [47:0] rin_rpt;

    // (the machine's reset on clk_vid)
    logic [1:0] mrst_vs;
    always_ff @(posedge clk_vid or posedge mrst)
        if (mrst)
            mrst_vs <= 2'b11;
        else
            mrst_vs <= {mrst_vs[0], 1'b0};
    wire mrst_v = mrst_vs[1];

    wire        c_aud_valid;
    wire [15:0] c_aud_l, c_aud_r;
    pcat #(.CLK_HZ(CLK_HZ), .LA(LA), .PERF(PERF), .UCODE0(UCODE0), .UCODE1(UCODE1), .OPTAB(OPTAB)) pc (
        .clk(clk), .rst(mrst), .por(rst), .clk_v(clk_vid), .rst_v(mrst_v),
        .mem_req(m_req), .mem_we(m_we), .mem_a(m_a), .mem_be(m_be), .mem_wd(m_wd), .mem_len(m_len),
        .mem_qv(mem_qv && rom_done),
        .mem_ack(mem_ack && rom_done), .mem_q(mem_q),
        .disp_req(disp_req), .disp_a(disp_a), .disp_info(disp_info), .disp_valid(disp_valid),
        .disp_q(disp_q), .disp_g(disp_g),
        .kbd_valid(kbd_valid), .kbd_data(kbd_data), .kbd_ready(kbd_ready),
        .mouse_valid(mouse_valid), .mouse_data(mouse_data), .mouse_ready(mouse_ready),
        .e9_valid(e9_valid), .e9_data(e9_data),
        .uart_rx(uart_rx), .uart_tx(pc_tx), .link_rate(link_rate),
        .rin_valid(rin_valid), .rin_kbd(rin_kbd), .rin_rpt(rin_rpt),
        .vid_hs(vid_hs), .vid_vs(vid_vs), .vid_blank(vid_blank), .vid_rgb(vid_rgb),
        .vid_pol(vid_pol), .vid_under(vid_under), .vid_low(vid_low),
        .hd_sectors(hd_sectors),
        .m_blk_req(b_req), .m_blk_write(b_write), .m_blk_count(b_count), .m_blk_lba(b_lba),
        .m_blk_done(b_done), .m_blk_err(b_err), .m_blk_idle(b_idle),
        .m_blk_addr(b_addr), .m_blk_we(b_we), .m_blk_wdata(b_wdata), .m_blk_rdata(b_rdata),
        .speaker(), .aud_valid(c_aud_valid), .aud_l(c_aud_l), .aud_r(c_aud_r),
        .post_code(post_code), .dbg_inst(dbg_inst), .dbg_fetch(dbg_fetch),
        .dbg_bus_v(dbg_bus_v), .dbg_bus(dbg_bus), .dbg_inta(dbg_inta)
    );

    hid_input #(.CLK_HZ(CLK_HZ)) hid (
        .clk(clk), .rst(mrst),
        .rpt_valid(rpt_valid), .rpt_port(rpt_port), .rpt(rpt), .typ(typ),
        .ext_valid(rin_valid), .ext_kbd(rin_kbd), .ext_rpt(rin_rpt),
        .kbd_valid(kbd_valid), .kbd_data(kbd_data), .kbd_ready(kbd_ready),
        .mouse_valid(mouse_valid), .mouse_data(mouse_data), .mouse_ready(mouse_ready),
        .speed()
    );

    // The sound's samples (48 kHz), to clk_vid: a toggle, the sample held
    // until the next
    logic        a_tog = 0;
    logic  [2:0] a_s = 0;
    logic [15:0] a_l, a_r;
    always_ff @(posedge clk)
        if (c_aud_valid) begin
            a_tog <= !a_tog;
            a_l <= c_aud_l;
            a_r <= c_aud_r;
        end
    always_ff @(posedge clk_vid)
        a_s <= {a_s[1:0], a_tog};
    assign aud_valid = a_s[2] != a_s[1];
    assign aud_l = a_l;
    assign aud_r = a_r;

    // (in reset: a blanked picture with no syncs)
    hdmi_out #(.AUDIO(HDMI_AUDIO)) hdmi (
        .clk(clk_vid), .rst(rst_v),
        .rgb(vid_rgb), .blank(vid_blank || mrst_v), .hs(vid_hs && !mrst_v), .vs(vid_vs && !mrst_v),
        .pol(vid_pol),
        .aud_valid(aud_valid && !mrst_v), .aud_l(aud_l), .aud_r(aud_r),
        .tmds(tmds)
    );

endmodule

`default_nettype wire
