// A Sound Blaster's DSP, as on the Sound Blaster 2.0 (DSP 2.01: the first
// card's, with auto-init and high-speed transfers added), at register
// level: the reset, command and data ports, 8-bit mono DMA playback at the
// time constant's rate (single-cycle, auto-init, high speed), direct
// output, the silence block, pause and continue, the speaker switch, the
// identification and test commands (E2h's DMA identification too). The
// card's FM chip is outside (the machine decodes 2x8-2x9 to its OPL2).
// From kr260-pc's Sound Blaster Pro (rtl/audio/sb_pro.sv) without the
// Pro's mixer and stereo and the SB16's commands.
//
// Not modelled: ADPCM (its transfers take their bytes at the rate and
// raise their interrupts, the output stays silent), recording (the ADC
// gives silence, 80h, by DMA too), MIDI, the DSP's busy time after a write
// (it is always ready).
//
// The DMA side: drq rises when the DSP wants a byte and falls when dack
// comes; dma_done (a clock) ends the transfer, a read's byte on dma_rdata
// then; a write's byte is dma_wdata, valid while dack.
//
// Reads show the addressed port for as long as rd is high; their side
// effects (the data byte taken, the interrupt acknowledged) come when rd
// falls. wr is a one-clock pulse.
`default_nettype none

module sb_dsp #(
    parameter int CLK_HZ = 25_200_000
) (
    input  wire         clk,
    input  wire         rst,

    input  wire   [3:0] a,              // port - base (2x0-2xF)
    input  wire         rd,
    input  wire         wr,
    input  wire   [7:0] wdata,
    output logic  [7:0] rdata,
    output logic        irq,

    output logic        drq,
    input  wire         dack,
    input  wire         dma_done,
    input  wire   [7:0] dma_rdata,
    output logic  [7:0] dma_wdata,

    output logic signed [15:0] dac      // the DAC (0 with the speaker off)
);
    // A 1 MHz tick: the time constant counts microseconds
    localparam logic [31:0] US_INC = 32'((longint'(1000000) << 32) / CLK_HZ);
    logic [31:0] us_acc;
    logic        us_tick;
    always_ff @(posedge clk)
        {us_tick, us_acc} <= {1'b0, us_acc} + {1'b0, US_INC};

    // =====================================================================
    // DSP state

    logic       resetting;              // 1 written to 2x6, waiting for 0
    logic [7:0] cmd;
    logic [1:0] need, got;              // parameters of cmd: needed, received
    logic [7:0] p0;                     // the first parameter
    logic       hs_lock;                // high speed: no commands until reset

    logic [7:0] tc;                     // time constant: 256 - microseconds
    logic [15:0] block;                 // auto-init/high-speed length - 1
    logic       speaker;
    logic [7:0] test_reg;
    logic [7:0] e2_value;
    logic [1:0] e2_count;

    // The output queue (2xA)
    logic [7:0] q [0:3];
    logic [2:0] q_rd, q_wr;             // (one bit more than the index)
    wire  [2:0] q_n = q_wr - q_rd;
    logic [7:0] q_last;

    // Transfers
    logic        xf_on, xf_paused, xf_auto, xf_write, xf_silent, xf_exit;
    logic  [1:0] xf_spb;                // samples per byte - 1 (ADPCM: 1-3)
    logic  [1:0] xf_sub;
    logic [15:0] xf_count;              // bytes left - 1
    logic  [7:0] xf_us;                 // microseconds to the next sample
    logic        xf_want;               // a byte is due (DMA pending)
    logic        e2_pending;
    logic        dack_seen;             // this transfer's dack came
    logic  [7:0] dac_b;                 // the DAC, unsigned 8-bit

    // =====================================================================
    // Ports

    always_comb
        case (a)
        4'ha: rdata = q_n != 0 ? q[q_rd[1:0]] : q_last;
        4'hc: rdata = 8'h7f;                        // write: ready
        4'he: rdata = {q_n != 0, 7'h7f};            // read: data waiting
        default: rdata = 8'hff;
        endcase

    logic rd_d;
    always_ff @(posedge clk)
        rd_d <= rd;
    wire rd_end = rd_d && !rd;

    // Parameters each command takes
    function automatic logic [1:0] params(input logic [7:0] c);
        case (c)
        8'h10, 8'h40, 8'he0, 8'he2, 8'he4: return 2'd1;
        8'h14, 8'h16, 8'h17, 8'h24, 8'h48, 8'h74, 8'h75, 8'h76, 8'h77,
        8'h80: return 2'd2;
        default: return 2'd0;
        endcase
    endfunction

    // E2h: Creative's DMA identification, as the DSP computes it: a step
    // for each bit set, then a constant (8-bit two's complement)
    localparam logic [71:0] E2T0 = {8'h96, 8'h80, 8'h40, 8'h20, 8'hf0, 8'h08, 8'hfc, 8'hfe, 8'h01};
    localparam logic [71:0] E2T1 = {8'ha5, 8'h80, 8'h40, 8'he0, 8'h10, 8'h08, 8'hfc, 8'h02, 8'hff};
    localparam logic [71:0] E2T2 = {8'h69, 8'h80, 8'hc0, 8'he0, 8'h10, 8'hf8, 8'h04, 8'h02, 8'hff};
    localparam logic [71:0] E2T3 = {8'h5a, 8'h80, 8'hc0, 8'h20, 8'hf0, 8'hf8, 8'h04, 8'hfe, 8'h01};
    function automatic logic [7:0] e2_next(input logic [7:0] v, input logic [1:0] n,
                                           input logic [7:0] x);
        logic [71:0] t;
        logic  [7:0] r;
        case (n)
        2'd0: t = E2T0;
        2'd1: t = E2T1;
        2'd2: t = E2T2;
        default: t = E2T3;
        endcase
        r = v;
        for (int i = 0; i < 8; i++)
            if (x[i])
                r = r + t[8 * i +: 8];
        return r + t[64 +: 8];
    endfunction

    always_ff @(posedge clk) begin
        logic [7:0] c;

        // ---- the output queue: pops on a 2xA read
        if (rd_end && a == 4'ha && q_n != 0) begin
            q_last <= q[q_rd[1:0]];
            q_rd <= q_rd + 1'b1;
        end
        if (rd_end && a == 4'he)
            irq <= 0;

        // ---- writes
        if (wr) begin
            case (a)
            4'h6: if (wdata[0])
                    resetting <= 1;
                else if (resetting) begin
                    // The DSP's reset: transfers stop, the queue holds AAh
                    resetting <= 0;
                    hs_lock <= 0;
                    xf_on <= 0;
                    xf_want <= 0;
                    e2_pending <= 0;
                    need <= 0;
                    got <= 0;
                    irq <= 0;
                    speaker <= 0;
                    dac_b <= 8'h80;
                    q[q_wr[1:0]] <= 8'haa;
                    q_rd <= q_wr;
                    q_wr <= q_wr + 1'b1;
                end
            4'hc: if (!hs_lock) begin
                if (need == 0) begin
                    cmd <= wdata;
                    need <= params(wdata);
                    got <= 0;
                    c = wdata;
                end else begin
                    if (got == 0)
                        p0 <= wdata;
                    got <= got + 1'b1;
                    c = cmd;
                end
                // A command runs when its last parameter arrived
                if (need == 0 ? params(wdata) == 0 : got + 1'b1 == need) begin
                    need <= 0;
                    case (c)
                    8'h10: dac_b <= wdata;
                    8'h14: start({wdata, p0}, 0, 0, 0, 0, 2'd0);
                    8'h16, 8'h17: start({wdata, p0}, 0, 0, 0, 0, 2'd3);
                    8'h1c: start(block, 1, 0, 0, 0, 2'd0);
                    8'h1f: start(block, 1, 0, 0, 0, 2'd3);
                    8'h20: push(8'h80);
                    8'h24: start({wdata, p0}, 0, 0, 1, 0, 2'd0);
                    8'h2c: start(block, 1, 0, 1, 0, 2'd0);
                    8'h40: tc <= wdata;
                    8'h48: block <= {wdata, p0};
                    8'h74, 8'h75: start({wdata, p0}, 0, 0, 0, 0, 2'd1);
                    8'h76, 8'h77: start({wdata, p0}, 0, 0, 0, 0, 2'd2);
                    8'h7d: start(block, 1, 0, 0, 0, 2'd1);
                    8'h7f: start(block, 1, 0, 0, 0, 2'd2);
                    8'h80: start({wdata, p0}, 0, 0, 0, 1, 2'd0);
                    8'h90: start(block, 1, 1, 0, 0, 2'd0);
                    8'h91: start(block, 0, 1, 0, 0, 2'd0);
                    8'h98: start(block, 1, 1, 1, 0, 2'd0);
                    8'h99: start(block, 0, 1, 1, 0, 2'd0);
                    8'hd0: xf_paused <= 1;
                    8'hd1: speaker <= 1;
                    8'hd3: speaker <= 0;
                    8'hd4: xf_paused <= 0;
                    8'hd8: push(speaker ? 8'hff : 8'h00);
                    8'hda: xf_exit <= 1;
                    8'he0: push(~wdata);
                    8'he1: if (q_n <= 2) begin
                        q[q_wr[1:0]] <= 8'h02;
                        q[q_wr[1:0] + 2'd1] <= 8'h01;
                        q_wr <= q_wr + 3'd2;
                    end
                    8'he2: begin
                        e2_value <= e2_next(e2_value, e2_count, wdata);
                        e2_count <= e2_count + 1'b1;
                        e2_pending <= 1;
                    end
                    8'he4: test_reg <= wdata;
                    8'he8: push(test_reg);
                    8'hf2: irq <= 1;
                    default: ;
                    endcase
                end
            end
            default: ;
            endcase
        end

        // ---- transfers: a sample every 256 - tc microseconds
        if (xf_on && !xf_paused && us_tick) begin
            if (xf_us != 0)
                xf_us <= xf_us - 1'b1;
            else begin
                xf_us <= 8'd0 - tc - 1'b1;
                xf_sub <= xf_sub == xf_spb ? 2'd0 : xf_sub + 1'b1;
                if (xf_sub == 0) begin
                    if (xf_silent) begin
                        // The silence block: no DMA, the count runs down
                        xf_count <= xf_count - 1'b1;
                        if (xf_count == 0) begin
                            irq <= 1;
                            xf_on <= 0;
                        end
                    end else
                        xf_want <= 1;
                end
            end
        end
        if (dma_done && xf_want) begin
            xf_want <= 0;
            if (!xf_write && xf_spb == 0)
                dac_b <= dma_rdata;
            xf_count <= xf_count - 1'b1;
            if (xf_count == 0) begin
                irq <= 1;
                if (xf_auto && !xf_exit)
                    xf_count <= block;
                else begin
                    xf_on <= 0;
                    hs_lock <= 0;
                end
            end
        end else if (dma_done && e2_pending)
            e2_pending <= 0;

        if (rst) begin
            resetting <= 0;
            need <= 0;
            got <= 0;
            hs_lock <= 0;
            tc <= 8'd0;
            block <= 16'h07ff;
            speaker <= 0;
            test_reg <= 0;
            e2_value <= 8'haa;
            e2_count <= 0;
            irq <= 0;
            q_rd <= 0;
            q_wr <= 0;
            q_last <= 8'hff;
            xf_on <= 0;
            xf_want <= 0;
            e2_pending <= 0;
            dac_b <= 8'h80;
        end
    end

    task automatic push(input logic [7:0] b);
        if (q_n != 4) begin
            q[q_wr[1:0]] <= b;
            q_wr <= q_wr + 1'b1;
        end
    endtask

    // Starts a transfer of len + 1 bytes
    task automatic start(input logic [15:0] len, input logic auto_init, input logic hs,
                         input logic write, input logic silent, input logic [1:0] spb);
        xf_on <= 1;
        xf_paused <= 0;
        xf_auto <= auto_init;
        xf_write <= write;
        xf_silent <= silent;
        xf_exit <= 0;
        xf_spb <= spb;
        xf_sub <= 0;
        xf_count <= len;
        xf_us <= 8'd0 - tc - 1'b1;
        xf_want <= 0;
        hs_lock <= hs;
    endtask

    assign drq = (xf_want || e2_pending) && !dack_seen;
    assign dma_wdata = e2_pending && !xf_want ? e2_value : 8'h80;

    // drq falls with dack (the 8237's single transfer)
    always_ff @(posedge clk)
        if (rst || dma_done)
            dack_seen <= 0;
        else if (dack)
            dack_seen <= 1;

    always_ff @(posedge clk)
        dac <= speaker ? signed'({dac_b ^ 8'h80, 8'h00}) : 16'sd0;
endmodule

`default_nettype wire
