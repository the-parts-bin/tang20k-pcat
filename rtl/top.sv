// The PC on the Tang Nano 20K (GW2AR-LV18QN88C8/I7): the board's clocks and
// pins around rtl/pc_sys.sv.
//
// Clocks: the reference is 25.2 MHz from the board's MS5351 clock
// generator, its output 1 (pin 11; off as shipped: set it once per board in
// the BL616's console, `pll_clk O1=25200K -s`, or with tang20k-fw's
// tools/tang20k_clk.py set 1 25.2M --save: github.com/the-parts-bin/
// tang20k-fw), not the 27 MHz oscillator,
// from which no PLL makes 100.8 MHz (27 * 56 / 15: a 1.8 MHz PFD, below
// the 3 MHz minimum). pll_video makes 126 MHz from it, the TMDS
// serialisers' fast clock; clk, 25.2 MHz, is that through a CLKDIV / 5 (the
// serialisers' parallel clock has to be their fast clock divided): the dot
// clock, for the VGA's output and the HDMI output. pll_main makes clk_mem,
// 100.8 MHz, the SDRAM controller's (rtl/mem/sdram.sv; and the embedded
// SDRAM's clock pin's); clk_cpu, the machine's, is the PLL's CLKOUTD, clk_mem
// / 2 (50.4 MHz, twice the dot clock), its edges on clk_mem's rising ones (the board's phase probe:
// the PLL's divide by 3 and a CLKDIV / 2 lag, which the timing tools don't
// know). The USB host core's 12 MHz is pll_video's
// divide by 3 (42 MHz) through a CLKDIV / 3.5. The
// machine and the SDRAM controller cross synchronously
// (rtl/mem/sdram_bridge.sv); the dot clock and the USB core's through
// synchronisers (rtl/video/vga.sv, rtl/pc_sys.sv).
//
// Buttons: S1 resets (the SDRAM's contents stay, the ROMs are loaded again).
//
// LEDs (on = true), otherwise dark: 0 a short pulse every 1.3 s while all is
// well (blinking quickly instead: the SDRAM isn't ready, no ROMs in the
// flash, or no SD card), 4 for a second when a USB keyboard or mouse is found, 5 the disk
// is busy.
`default_nettype none

module top (
    input  wire        clk_ref,     // 25.2 MHz, the MS5351's output 1 (see above)
    input  wire        reset,       // button S1, active high
    input  wire        dump,        // button S2 (not used)
    input  wire        rxd,         // serial port (the BL616's USB): the PC's link,
    output wire        txd,         // rtl/serial/serial_link.sv
    output wire  [5:0] led,         // active low

    // SPI flash (W25Q64: the bitstream, the ROMs at 1 MB)
    output wire        flash_clk,
    output wire        flash_cs_n,
    output wire        flash_mosi,
    input  wire        flash_miso,

    // SD card (SPI mode; DAT1 and DAT2 held high)
    output wire        sd_clk,
    output wire        sd_cs_n,
    output wire        sd_mosi,
    input  wire        sd_miso,
    output wire        sd_dat1,
    output wire        sd_dat2,

    // USB, low speed: D- and D+ of two ports, with the host's pull-downs
    inout  wire        usb_dm,
    inout  wire        usb_dp,
    inout  wire        usb2_dm,
    inout  wire        usb2_dp,

    // HDMI
    output wire        tmds_clk_p,
    output wire        tmds_clk_n,
    output wire  [2:0] tmds_data_p,
    output wire  [2:0] tmds_data_n,

    // The embedded SDRAM (the GW2AR's internal connections: no pins)
    output wire        O_sdram_clk,
    output wire        O_sdram_cke,
    output wire        O_sdram_cs_n,
    output wire        O_sdram_ras_n,
    output wire        O_sdram_cas_n,
    output wire        O_sdram_wen_n,
    output wire  [3:0] O_sdram_dqm,
    output wire [10:0] O_sdram_addr,
    output wire  [1:0] O_sdram_ba,
    inout  wire [31:0] IO_sdram_dq
);
    // ---------------------------------------------------------------------
    // Clocks and reset

    wire clk_tmds, clk_v42, clk, clk_mem, clk_cpu, clk_usb, lock_video, lock_main;

    pll_video pll_video_inst (.clkout(clk_tmds), .clkoutd3(clk_v42), .lock(lock_video),
                              .clkin(clk_ref));
    // (the USB core's 12 MHz: 42 / 3.5)
    CLKDIV #(.DIV_MODE("3.5"), .GSREN("false")) usb_div (
        .HCLKIN(clk_v42), .RESETN(1'b1), .CALIB(1'b0), .CLKOUT(clk_usb)
    );
    CLKDIV #(.DIV_MODE("5"), .GSREN("false")) clk_div (
        .HCLKIN(clk_tmds), .RESETN(1'b1), .CALIB(1'b0), .CLKOUT(clk)
    );
    pll_main pll_main_inst (.clkout(clk_mem), .clkoutd(clk_cpu), .clkoutd3(),
                             .lock(lock_main), .clkin(clk_ref));


    // Reset for a few milliseconds after power-up and the button's release
    // (which this debounces too)
    logic [16:0] rst_cnt = 0;
    logic        rst = 1;
    wire         hard_reset = reset || !lock_video || !lock_main;
    always_ff @(posedge clk_cpu or posedge hard_reset)
        if (hard_reset) begin
            rst_cnt <= 0;
            rst <= 1;
        end else if (!rst_cnt[16])
            rst_cnt <= rst_cnt + 1'b1;
        else
            rst <= 0;

    // ---------------------------------------------------------------------
    // SDRAM pins (on clk_mem)

    wire  [3:0] sd_cmd;
    wire [31:0] dq_out, dq_raw, dq_dly, dq_q0, dq_q1;
    wire        dq_oe;

    // The clock itself, in phase (as m20's)
    assign O_sdram_clk = clk_mem;
    assign O_sdram_cke = 1'b1;
    assign {O_sdram_cs_n, O_sdram_ras_n, O_sdram_cas_n, O_sdram_wen_n} = sd_cmd;
    // DQ: each pin's input through an IODELAY (no delay) into an IDDR, both
    // in its I/O cell (m20's arrangement): the IDDR gives the rising edge's sample (Q0) and the
    // falling edge's after it (Q1) together at the next rising edge
    genvar dq_i;
    generate
        for (dq_i = 0; dq_i < 32; dq_i = dq_i + 1) begin : g_dq
            IOBUF dq_buf (.O(dq_raw[dq_i]), .IO(IO_sdram_dq[dq_i]), .I(dq_out[dq_i]), .OEN(!dq_oe));
            IODELAY #(.C_STATIC_DLY(0)) dq_dly_i (.DO(dq_dly[dq_i]), .DF(), .DI(dq_raw[dq_i]),
                                                .SDTAP(1'b0), .SETN(1'b0), .VALUE(1'b0));
            IDDR dq_ddr (.Q0(dq_q0[dq_i]), .Q1(dq_q1[dq_i]), .D(dq_dly[dq_i]), .CLK(clk_mem));
        end
    endgenerate

    // ---------------------------------------------------------------------
    // USB host: two ports, a keyboard or a mouse on each. The core runs on
    // its 12 MHz; a report crosses to clk_cpu as a toggle, its bytes holding
    // still until the next transaction (11 us or more).

    logic [13:0] usb_frame = 0;         // the core's 1 ms frame timer
    wire         usb_sof = usb_frame == 14'd12001;
    always_ff @(posedge clk_usb)
        usb_frame <= usb_sof ? 14'd0 : usb_frame + 1'b1;

    wire         usb_rst_src = rst || !lock_video;
    logic  [1:0] usb_rst_s = 0;
    always_ff @(posedge clk_usb or posedge usb_rst_src)
        if (usb_rst_src)
            usb_rst_s <= 0;
        else
            usb_rst_s <= {usb_rst_s[0], 1'b1};
    wire         usb_rst_n = usb_rst_s[1];

    wire  [9:0] usb_rom_adr;
    wire  [3:0] usb_rom_data, usb_typ;
    wire        usb_report, usb_report_port;
    wire [47:0] usb_rpt;
    usb_hid_host_rom usb_rom (.clk(clk_usb), .adr(usb_rom_adr), .data(usb_rom_data));
    usb_hid_host usb (
        .usbclk(clk_usb), .usbrst_n({usb_rst_n, usb_rst_n}), .sof(usb_sof),
        .usb_dm0(usb_dm), .usb_dp0(usb_dp), .usb_dm1(usb2_dm), .usb_dp1(usb2_dp),
        .typ(usb_typ), .report(usb_report), .report_port(usb_report_port), .conerr(),
        .rpt(usb_rpt), .dbg_ukp(),
        .rom_adr(usb_rom_adr), .rom_data(usb_rom_data)
    );

    logic usb_toggle, usb_port_r;
    always_ff @(posedge clk_usb or negedge usb_rst_n)
        if (!usb_rst_n)
            usb_toggle <= 0;
        else if (usb_report) begin
            usb_toggle <= !usb_toggle;
            usb_port_r <= usb_report_port;
        end

    logic  [2:0] tog_s;
    logic  [3:0] typ_s1, typ_s2;
    logic        rpt_valid, rpt_port;
    logic [47:0] rpt;
    always_ff @(posedge clk_cpu) begin
        tog_s <= {tog_s[1:0], usb_toggle};
        typ_s1 <= usb_typ;
        typ_s2 <= typ_s1;
        rpt_valid <= tog_s[2] != tog_s[1];
        if (tog_s[2] != tog_s[1]) begin
            rpt <= usb_rpt;
            rpt_port <= usb_port_r;
        end
        if (rst)
            rpt_valid <= 0;
    end

    // ---------------------------------------------------------------------
    // The system

    wire [9:0] tmds [2:0];
    wire       sdram_ready, rom_done, rom_error, card_ok, disk_busy;

    // (the logic analyser, LA, for debugging builds: about 850 LUTs, 930
    // registers and 4 block RAMs; the performance counters, PERF, about
    // 1250 LUTs)
    pc_sys #(.STATUS(0), .LA(0), .PERF(0), .CLK_HZ(50_400_000), .MEM_HZ(100_800_000)) sys (
        .clk(clk_cpu), .rst(rst), .clk_vid(clk), .clk_mem(clk_mem),
        .sd_cmd(sd_cmd), .sd_a(O_sdram_addr), .sd_ba(O_sdram_ba), .sd_dqm(O_sdram_dqm),
        .sd_dq_out(dq_out), .sd_dq_oe(dq_oe), .sd_q0(dq_q0), .sd_q1(dq_q1),
        .flash_clk(flash_clk), .flash_cs_n(flash_cs_n), .flash_mosi(flash_mosi),
        .flash_miso(flash_miso),
        .sdc_clk(sd_clk), .sdc_cs_n(sd_cs_n), .sdc_mosi(sd_mosi), .sdc_miso(sd_miso),
        .rpt_valid(rpt_valid), .rpt_port(rpt_port), .rpt(rpt), .typ(typ_s2),
        .tmds(tmds),
        .vid_hs(), .vid_vs(), .vid_blank(), .vid_rgb(),
        .aud_valid(), .aud_l(), .aud_r(),
        .uart_rx(rxd), .uart_tx(txd), .link_rate(),
        .sdram_ready(sdram_ready), .rom_done(rom_done), .rom_error(rom_error),
        .card_ok(card_ok), .disk_busy(disk_busy), .machine_rst(), .post_code(),
        .e9_valid(), .e9_data(), .dbg_inst()
    );
    assign sd_dat1 = 1'b1;
    assign sd_dat2 = 1'b1;

    // ---------------------------------------------------------------------
    // HDMI: the serialisers and the differential outputs

    // (its reset: rst, to clk; released once, before there is a picture)
    logic rst_px1, rst_px;
    always_ff @(posedge clk) begin
        rst_px1 <= rst;
        rst_px <= rst_px1;
    end
    wire [2:0] tmds_ser;
    wire       tmds_clk_ser;
    serializer ser (
        .clk_pixel(clk), .clk_pixel_x5(clk_tmds), .reset(rst_px),
        .tmds_internal(tmds), .tmds(tmds_ser), .tmds_clock(tmds_clk_ser)
    );
    ELVDS_OBUF tmds_b (.I(tmds_ser[0]), .O(tmds_data_p[0]), .OB(tmds_data_n[0]));
    ELVDS_OBUF tmds_g (.I(tmds_ser[1]), .O(tmds_data_p[1]), .OB(tmds_data_n[1]));
    ELVDS_OBUF tmds_r (.I(tmds_ser[2]), .O(tmds_data_p[2]), .OB(tmds_data_n[2]));
    ELVDS_OBUF tmds_c (.I(tmds_clk_ser), .O(tmds_clk_p), .OB(tmds_clk_n));

    // ---------------------------------------------------------------------
    // LEDs

    logic [24:0] beat = 0;
    always_ff @(posedge clk_cpu)
        beat <= beat + 1'b1;
    // A second's light for each USB device found (a port's type from none)
    logic [3:0] typ_d = 0;
    logic [25:0] usb_t = 0;
    always_ff @(posedge clk_cpu) begin
        typ_d <= typ_s2;
        if ((typ_s2[1:0] != 2'd0 && typ_d[1:0] == 2'd0) || (typ_s2[3:2] != 2'd0 && typ_d[3:2] == 2'd0))
            usb_t <= 26'd50_400_000;   // (a second of clk_cpu)
        else if (usb_t != 0)
            usb_t <= usb_t - 1'b1;
    end
    wire fault = !sdram_ready || rom_error || !card_ok;
    wire alive = fault ? beat[22] : beat[24:20] == 5'd0;    // (40 ms of 1.3 s)
    assign led = ~{disk_busy, usb_t != 0, 3'b000, alive};
    wire unused = &{1'b0, dump};
endmodule

`default_nettype wire
