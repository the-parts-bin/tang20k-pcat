// HDMI output for a picture that brings its own timing: the VGA's dots,
// blanking and sync pulses go out as they come, a dot a pixel clock, in
// whatever mode the software programmed (640 x 400 at 70 Hz, 640 x 480 at
// 60 Hz, ...). Built on Sameer Puri's HDMI modules (hdl-util/hdmi: the TMDS
// encoder, the packets), in place of its hdmi.sv, which makes one fixed
// CEA format from counters of its own.
//
// What HDMI adds to the picture is placed from the picture itself:
// - The video preamble (8 pixels) and guard band (2) before each line's
//   first pixel: the picture is delayed by ten pixels here, so that a line's
//   start is seen that far ahead.
// - With AUDIO, one data island a line, started by the horizontal sync
//   pulse's leading edge: preamble (8), guard band (2), one packet (32),
//   guard band (2). The VGA's modes have 120 pixels or more between that
//   edge and the next line's first pixel. It is not started without 12
//   blanked pixels before it and none of the picture in the ten pixels
//   ahead; should the picture start during one anyway (a CRTC programmed
//   with next to no back porch, or not yet programmed), the island is cut
//   short and that packet is lost (only that one).
//   The packets: the sound, two stereo samples each (48 kHz from the
//   machine, here in a small queue); the Audio Clock Regeneration packet
//   about every millisecond; once a frame the Audio and the Auxiliary Video
//   InfoFrames.
// Without AUDIO the signal is DVI: no preambles, guard bands or islands.
//
// hs and vs are positive pulses; pol ({vertical, horizontal}, 1 negative)
// is the polarity the monitor gets, as the VGA's software set it.
//
// tmds: the three channels' 10-bit characters (blue with the syncs, green,
// red) for the serialisers.
`default_nettype none

module hdmi_out #(
    parameter bit AUDIO = 1
) (
    input  wire         clk,            // the pixel clock
    input  wire         rst,

    input  wire  [23:0] rgb,
    input  wire         blank,
    input  wire         hs,
    input  wire         vs,
    input  wire   [1:0] pol,

    input  wire         aud_valid,
    input  wire  [15:0] aud_l,
    input  wire  [15:0] aud_r,

    output logic  [9:0] tmds [2:0]
);
    // ---------------------------------------------------------------------
    // The picture, delayed: d[0] this clock's, d[i] the one i clocks ago

    typedef struct packed {
        logic [23:0] rgb;
        logic        de;
        logic        hs;
        logic        vs;
    } px_t;
    px_t d [0:11];

    always_ff @(posedge clk) begin
        d[0] <= '{rgb: rgb, de: !blank, hs: hs, vs: vs};
        for (int i = 1; i < 12; i++)
            d[i] <= d[i-1];
        if (rst)
            for (int i = 0; i < 12; i++)
                d[i] <= '0;
    end

    logic near_de;                      // a picture pixel in d[0..10]
    always_comb begin
        near_de = 0;
        for (int i = 0; i <= 10; i++)
            near_de |= d[i].de;
    end

    // ---------------------------------------------------------------------
    // The data island of this line

    logic [5:0] ic;                     // 0: none; 1-8 preamble, 9-10 guard, 11-42 packet, 43-44 guard
    logic [3:0] blank_run;              // blanked pixels in a row (up to 12)
    wire        hs_edge = d[10].hs && !d[11].hs;
    wire        vs_edge = d[10].vs && !d[11].vs;
    wire        island_now = ic >= 6'd11 && ic <= 6'd42;
    wire        packet_enable = ic == 6'd11;

    always_ff @(posedge clk) begin
        if (d[10].de)
            blank_run <= 0;
        else if (blank_run != 4'd12)
            blank_run <= blank_run + 1'b1;
        if (ic != 0)
            ic <= ic == 6'd44 || d[8].de ? 6'd0 : ic + 1'b1;
        else if (AUDIO && hs_edge && blank_run == 4'd12 && !near_de)
            ic <= 6'd1;
        if (rst) begin
            ic <= 0;
            blank_run <= 0;
        end
    end

    // ---------------------------------------------------------------------
    // Sound: a queue of samples, two a packet

    logic [31:0] aq [8];
    logic  [3:0] a_wp, a_rp;
    logic  [6:0] a_frame;               // the IEC 60958 frame of the next pair, in pairs
    wire   [3:0] a_n = a_wp - a_rp;
    wire         audio_ready = a_n >= 4'd2 && a_n <= 4'd8;
    wire         audio_used;
    logic [15:0] audio_sample_data [1:0] [1:0];
    wire  [31:0] aq0 = aq[a_rp[2:0]];
    wire  [31:0] aq1 = aq[3'(a_rp[2:0] + 3'd1)];
    always_comb begin
        audio_sample_data[0][0] = aq0[15:0];
        audio_sample_data[0][1] = aq0[31:16];
        audio_sample_data[1][0] = aq1[15:0];
        audio_sample_data[1][1] = aq1[31:16];
    end

    always_ff @(posedge clk) begin
        if (aud_valid && a_n != 4'd8) begin
            aq[a_wp[2:0]] <= {aud_r, aud_l};
            a_wp <= a_wp + 1'b1;
        end
        if (audio_used) begin
            a_rp <= a_rp + 4'd2;
            a_frame <= a_frame == 7'd95 ? 7'd0 : a_frame + 1'b1;
        end
        if (rst) begin
            a_wp <= 0;
            a_rp <= 0;
            a_frame <= 0;
        end
    end

    // ---------------------------------------------------------------------
    // Packets

    logic [23:0] header;
    logic [55:0] sub [3:0];
    logic  [4:0] packet_pixel_counter;
    logic  [8:0] packet_data;
    logic        b_island;

    generate
    if (AUDIO) begin : g_packets
        packet_picker pp (
            .system_clk(clk), .reset(rst),
            .video_field_end(vs_edge), .packet_enable(packet_enable),
            .packet_pixel_counter(packet_pixel_counter),
            .audio_sample_data(audio_sample_data), .audio_sample_ready(audio_ready),
            .audio_sample_used(audio_used), .audio_frame_counter(a_frame),
            .header(header), .sub(sub)
        );
        // (held in reset between islands: an island cut short leaves its
        // counter where it was, and every packet after would be garbled)
        packet_assembler pa (
            .system_clk(clk), .reset(rst || !b_island), .data_island_period(b_island),
            .header(header), .sub(sub),
            .packet_data(packet_data), .counter(packet_pixel_counter)
        );
    end else begin : g_no_packets
        assign audio_used = 0;
        assign packet_data = 0;
        assign packet_pixel_counter = 0;
    end
    endgenerate

    // ---------------------------------------------------------------------
    // What each pixel is, then its TMDS character

    logic        b_video, b_vguard, b_vpre, b_iguard, b_ipre, b_hs, b_vs;
    logic [23:0] b_rgb;
    logic  [2:0] mode;
    logic [23:0] video_data;
    logic  [5:0] control_data;
    logic [11:0] data_island_data;

    always_ff @(posedge clk) begin
        b_video <= d[10].de;
        b_vguard <= AUDIO && !d[10].de && d[8].de;
        b_vpre <= AUDIO && !d[8].de && d[0].de;
        b_ipre <= ic >= 6'd1 && ic <= 6'd8;
        b_iguard <= ic == 6'd9 || ic == 6'd10 || ic == 6'd43 || ic == 6'd44;
        b_island <= island_now;
        b_hs <= d[10].hs ^ pol[0];
        b_vs <= d[10].vs ^ pol[1];
        b_rgb <= d[10].rgb;

        mode <= b_iguard ? 3'd4 : b_island ? 3'd3 : b_vguard ? 3'd2 : b_video ? 3'd1 : 3'd0;
        video_data <= b_rgb;
        control_data <= {{1'b0, b_ipre}, {1'b0, b_vpre || b_ipre}, {b_vs, b_hs}};
        data_island_data[11:4] <= packet_data[8:1];
        data_island_data[3] <= 1;
        data_island_data[2] <= packet_data[0];
        data_island_data[1:0] <= {b_vs, b_hs};
        if (rst) begin
            mode <= 0;
            b_island <= 0;
        end
    end

    generate
    for (genvar i = 0; i < 3; i++) begin : tmds_gen
        tmds_channel #(.CN(i)) ch (
            .clk_pixel(clk),
            .video_data(video_data[i*8 +: 8]),
            .data_island_data(data_island_data[i*4 +: 4]),
            .control_data(control_data[i*2 +: 2]),
            .mode(mode),
            .tmds(tmds[i])
        );
    end
    endgenerate
endmodule

`default_nettype wire
