// The AT's first 8237A DMA controller (00h-0Fh) as the software sees it,
// with transfers on channel 1 alone: the Sound Blaster's, the only device
// on the machine's DMA (no floppy controller; the second 8237 at C0h-DFh,
// the 16-bit channels, ignores writes in rtl/pcat.sv).
//
// The registers are all there, for every channel: base and current address
// and count (written as two bytes through the byte flip-flop, a write
// setting both; read back, current), the mode registers, the mask bits
// (single, all, clear), the command register's controller disable, the
// status register (terminal counts, cleared by its read; requests), master
// clear. A channel that never gets a request keeps its current registers
// equal to its base ones on a real 8237, so channels 0, 2 and 3 have one
// copy each; reading their current address or count gives what was written.
//
// Channel 1's transfers: single transfer mode (demand and block act the
// same with a device that asks for a byte at a time; cascade does
// nothing), read (memory to the device), write (the device to memory) or
// verify (no memory access), increment or decrement within the 64K page,
// auto-initialisation. The terminal count comes with the transfer after
// which the count has gone from 0 to FFFFh: the status bit, and the mask
// bit unless auto-initialising. Not there: memory to memory (channels 0
// and 1, command bit 0), software requests (the request register, 09h),
// the temporary register (0Dh reads 0), rotating priority, extended or
// compressed timing and the DREQ/DACK polarities (none of it matters here).
//
// The transfer, each a few clocks: dack (a level) rises as it begins; go_rd
// or go_wr (a clock, with addr: {page, current address}) starts the memory
// access in rtl/pcat.sv, which raises busy from the next clock until it is
// done (a read's byte then where the device takes it); dack falls after.
//
// Register access: sel (00h-0Fh) with a; rd a level (rdata while it is
// high), rd_end a read's last clock (its effects then: the flip-flop, the
// status's terminal counts), wr a clock.
`default_nettype none

module at_dma (
    input  wire         clk,
    input  wire         rst,
    input  wire         sel,
    input  wire   [3:0] a,
    input  wire         rd,
    input  wire         rd_end,
    input  wire         wr,
    input  wire   [7:0] wdata,
    output logic  [7:0] rdata,

    input  wire         drq1,           // channel 1's request
    input  wire   [7:0] page1,          // its page register (83h): address bits 23-16
    output logic        dack1,
    output wire         go_rd,
    output wire         go_wr,
    output wire  [23:0] addr,
    input  wire         busy
);
    // Current address and count: channels 0-3 (channel 1's as it counts);
    // channel 1's base registers apart
    logic [15:0] cur_a [4], cur_c [4];
    logic [15:0] base_a1, base_c1;
    logic  [5:0] mode1;                 // channel 1's mode register, bits 7-2
    logic  [3:0] mask, tc;
    logic        ff;                    // the byte flip-flop: 1 the high byte next
    logic        disable_c;             // command bit 2

    wire  [1:0] ch = a[2:1];
    wire        cnt = a[0];             // (0-7: even an address, odd a count)
    wire [15:0] cur_v = cnt ? cur_c[ch] : cur_a[ch];

    always_comb
        if (!a[3])
            rdata = ff ? cur_v[15:8] : cur_v[7:0];
        else
            case (a[2:0])
            3'd0: rdata = {2'b00, drq1, 1'b0, tc};          // status (requests: bit 5 channel 1's)
            3'd5: rdata = 8'h00;                            // temporary
            3'd7: rdata = {4'hf, mask};
            default: rdata = 8'hff;
            endcase

    // Channel 1's transfer: 0 idle, 1 go, 2 waiting for the memory, 3 done
    logic [1:0] st;
    wire [1:0] xtype = mode1[1:0];      // mode bits 3-2: 0 verify, 1 write, 2 read
    wire       auto_init = mode1[2];
    wire       decr = mode1[3];
    wire       cascade = mode1[5:4] == 2'b11;
    assign go_rd = st == 2'd1 && xtype == 2'd2;
    assign go_wr = st == 2'd1 && xtype == 2'd1;
    assign addr = {page1, cur_a[1]};

    always_ff @(posedge clk) begin
        // The registers
        if (sel && wr) begin
            if (!a[3]) begin
                if (cnt) begin
                    if (ff) cur_c[ch][15:8] <= wdata; else cur_c[ch][7:0] <= wdata;
                    if (ch == 2'd1) begin
                        if (ff) base_c1[15:8] <= wdata; else base_c1[7:0] <= wdata;
                    end
                end else begin
                    if (ff) cur_a[ch][15:8] <= wdata; else cur_a[ch][7:0] <= wdata;
                    if (ch == 2'd1) begin
                        if (ff) base_a1[15:8] <= wdata; else base_a1[7:0] <= wdata;
                    end
                end
                ff <= !ff;
            end else
                case (a[2:0])
                3'd0: disable_c <= wdata[2];
                3'd2: mask[wdata[1:0]] <= wdata[2];
                3'd3: if (wdata[1:0] == 2'd1) mode1 <= wdata[7:2];
                3'd4: ff <= 0;
                3'd5: begin                 // master clear
                    disable_c <= 0;
                    tc <= 0;
                    ff <= 0;
                    mask <= 4'hf;
                end
                3'd6: mask <= 4'h0;
                3'd7: mask <= wdata[3:0];
                default: ;
                endcase
        end
        if (sel && rd_end) begin
            if (!a[3])
                ff <= !ff;
            else if (a[2:0] == 3'd0)
                tc <= 0;
        end

        // Channel 1's transfers
        case (st)
        2'd0:
            if (drq1 && !mask[1] && !disable_c && !cascade) begin
                dack1 <= 1;
                st <= 2'd1;
            end
        2'd1:
            st <= 2'd2;
        2'd2:
            if (!busy) begin
                cur_a[1] <= decr ? cur_a[1] - 1'b1 : cur_a[1] + 1'b1;
                cur_c[1] <= cur_c[1] - 1'b1;
                if (cur_c[1] == 16'h0000) begin
                    tc[1] <= 1;
                    if (auto_init) begin
                        cur_a[1] <= base_a1;
                        cur_c[1] <= base_c1;
                    end else
                        mask[1] <= 1;
                end
                st <= 2'd3;
            end
        default: begin
            dack1 <= 0;
            st <= 2'd0;
        end
        endcase

        if (rst) begin
            disable_c <= 0;
            tc <= 0;
            ff <= 0;
            mask <= 4'hf;
            mode1 <= 0;
            dack1 <= 0;
            st <= 0;
        end
    end
endmodule

`default_nettype wire
