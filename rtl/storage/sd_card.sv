// The hard disk's sectors on the SD card, in SPI mode: the other side of
// the disk mailbox that the ATA disk (ata_disk.sv) talks to, which on the
// kr260-pc is Linux serving image files. Here the whole card is the disk:
// sector n of the disk is block n of the card.
//
// The machine raises m_req with the request (LBA, 1-8 sectors of 512
// bytes, direction) held stable; a write's data is in the 4 KiB buffer
// beforehand, a read's is there at m_done (one clock, with m_err), after
// which the machine drops m_req and m_idle says the next may come. The
// buffer is byte-addressed on the machine side, one clock of read latency.
//
// The card: initialised at reset as its specification's SPI mode has it,
// at about 400 kHz (CMD0, CMD8, ACMD41 until it is ready, CMD58 for the
// addressing, CMD16 for a byte-addressed card, CMD9 for its size), then
// single block reads and writes (CMD17, CMD24) at clk / 2 = 12.6 MHz.
// sectors is its size (0 until it is known, at most 2^28 - 1: what LBA28
// reaches); init_done rises when the first attempt has ended either way, so
// the machine can wait for it and find the disk at its first look. Without
// a card, or after a failed request, the initialisation runs again every
// quarter of a second; requests meanwhile wait, and fail if it fails.
//
// SPI mode 0: MOSI changes as SCK falls, MISO is taken as SCK rises.
`default_nettype none

module sd_card #(
    parameter int CLK_HZ = 25_200_000
) (
    input  wire         clk,
    input  wire         rst,

    output logic        sd_clk,
    output logic        sd_cs_n,
    output logic        sd_mosi,
    input  wire         sd_miso,

    output logic [27:0] sectors,
    output logic        init_done,
    output logic        card_ok,        // the card is initialised

    input  wire         m_req,
    input  wire         m_write,
    input  wire   [3:0] m_count,
    input  wire  [31:0] m_lba,
    output logic        m_done,
    output logic        m_err,
    output wire         m_idle,
    input  wire  [11:0] m_addr,
    input  wire         m_we,
    input  wire   [7:0] m_wdata,
    output logic  [7:0] m_rdata,

    output wire   [5:0] dbg_st
);
    // ---------------------------------------------------------------------
    // The sector buffer: the machine on one port, the card on the other

    logic [7:0]  buffer [0:4095];
    logic [11:0] b_addr;
    logic        b_we;
    logic [7:0]  b_wd, b_q;
    // (no read in a write's clock: the block RAM's two-port mode has no
    // read-before-write)
    always_ff @(posedge clk) begin
        if (m_we)
            buffer[m_addr] <= m_wdata;
        else
            m_rdata <= buffer[m_addr];
    end
    always_ff @(posedge clk) begin
        if (b_we)
            buffer[b_addr] <= b_wd;
        else
            b_q <= buffer[b_addr];
    end

    // ---------------------------------------------------------------------
    // The SPI byte engine: spi_go with spi_tx sends a byte and leaves the
    // one that came back in spi_rx; half an SCK period is HALF_SLOW clocks
    // during the initialisation and one clock after it.

    localparam int HALF_SLOW = (CLK_HZ + 799_999) / 800_000;    // at most 400 kHz
    logic        slow;
    logic        spi_go, spi_busy;
    logic  [7:0] spi_tx, spi_rx, sh;
    logic  [3:0] bit_n;
    logic  [6:0] half_t;
    wire         spi_idle = !spi_busy && !spi_go;

    always_ff @(posedge clk) begin
        if (spi_go) begin
            spi_busy <= 1;
            sh <= spi_tx;
            sd_mosi <= spi_tx[7];
            bit_n <= 4'd8;
            half_t <= slow ? 7'(HALF_SLOW - 1) : 7'd0;
            sd_clk <= 0;
        end else if (spi_busy) begin
            if (half_t != 0)
                half_t <= half_t - 1'b1;
            else begin
                half_t <= slow ? 7'(HALF_SLOW - 1) : 7'd0;
                if (!sd_clk) begin
                    sd_clk <= 1;
                    spi_rx <= {spi_rx[6:0], sd_miso};
                    sh <= {sh[6:0], 1'b1};
                    bit_n <= bit_n - 1'b1;
                end else begin
                    sd_clk <= 0;
                    sd_mosi <= sh[7];
                    if (bit_n == 0)
                        spi_busy <= 0;
                end
            end
        end
        if (rst) begin
            spi_busy <= 0;
            sd_clk <= 0;
            sd_mosi <= 1;
        end
    end

    // ---------------------------------------------------------------------
    // The sequence. A state runs when the byte engine is idle: it looks at
    // the byte the state before it got (spi_rx), sends the next (send()) or
    // none, and names the state that follows.

    typedef enum logic [5:0] {
        INIT0, INIT1, I_CMD0, I_CMD0R, I_CMD8, I_CMD8R, I_CMD8C,
        I_ACMD, I_55, I_41, I_41R, I_58, I_58R, I_58C, I_16, I_9, I_9R, I_9D, I_9C, I_OK,
        FAIL, FAILW,
        IDLE, R_CMD, R_R1, R_DATA, R_D1, R_CRC, R_END,
        W_CMD, W_R1, W_TOK, W_D, W_CRC1, W_CRC2, W_RESP, W_RESPC, W_BUSY, W_BUSYC,
        NEXT, DONE, DONEW, ERR,
        C_S0, C_S1, C_S2, C_S3, C_S4, C_S5, C_S6, C_S7, C_S8,
        DESEL, RDN, RDNB, TOK, TOKB
    } st_t;
    st_t st, c_ret, d_ret, n_ret, t_ret;
    assign dbg_st = st;

    logic  [5:0] c_cmd;
    logic [31:0] c_arg;
    logic  [7:0] c_crc, r1;
    logic  [4:0] poll;
    logic  [4:0] nb;                    // bytes for RDN
    logic [127:0] resp;                 // what RDN read, the last byte lowest
    logic        v2, block_addr;
    logic  [3:0] tries;
    logic [26:0] timer;                 // clocks (the ACMD41 limit, the retry wait)
    logic [20:0] tcnt;                  // bytes waited for a token or the end of busy
    logic  [9:0] n;                     // byte in the sector
    logic  [3:0] k;                     // sector in the request
    logic        was_err;
    wire  [31:0] lba_k = m_lba + 32'(k);

    localparam int ACMD41_CLKS = 3 * CLK_HZ;            // 3 s
    localparam int RETRY_CLKS = CLK_HZ / 4;
    localparam int TOKEN_BYTES = 400_000;               // 250 ms at 12.6 MHz
    localparam int BUSY_BYTES = 1_600_000;              // 1 s

    assign m_idle = st == IDLE && !m_req;

    task automatic send(input logic [7:0] b);
        spi_tx <= b;
        spi_go <= 1;
    endtask
    task automatic command(input logic [5:0] c, input logic [31:0] arg, input logic [7:0] crc,
                           input st_t ret);
        c_cmd <= c;
        c_arg <= arg;
        c_crc <= crc;
        c_ret <= ret;
        st <= C_S0;
    endtask

    always_ff @(posedge clk) begin
        spi_go <= 0;
        b_we <= 0;
        m_done <= 0;
        if (timer != 0)
            timer <= timer - 1'b1;

        if (spi_idle)
            case (st)
            // ---- Initialisation
            INIT0: begin
                sd_cs_n <= 1;
                slow <= 1;
                card_ok <= 0;
                nb <= 5'd10;
                tries <= 0;
                st <= INIT1;
            end
            INIT1: begin                        // 80 clocks with CS high
                send(8'hff);
                nb <= nb - 1'b1;
                if (nb == 5'd1)
                    st <= I_CMD0;
            end
            I_CMD0: command(6'd0, 32'd0, 8'h95, I_CMD0R);
            I_CMD0R:
                if (r1 == 8'h01) begin
                    d_ret <= I_CMD8;
                    st <= DESEL;
                end else if (tries == 4'd9)
                    st <= FAIL;
                else begin
                    tries <= tries + 1'b1;
                    d_ret <= I_CMD0;
                    st <= DESEL;
                end
            I_CMD8: command(6'd8, 32'h0000_01aa, 8'h87, I_CMD8R);
            I_CMD8R:
                if (r1 == 8'h01) begin
                    nb <= 5'd4;
                    n_ret <= I_CMD8C;
                    st <= RDN;
                end else begin                  // a version 1 card: no CMD8
                    v2 <= 0;
                    timer <= 27'(ACMD41_CLKS);
                    st <= I_ACMD;
                end
            I_CMD8C: begin
                v2 <= 1;
                timer <= 27'(ACMD41_CLKS);
                st <= resp[11:0] == 12'h1aa ? I_ACMD : FAIL;
            end
            // ACMD41 until the card leaves idle, CS released between tries
            I_ACMD: begin
                d_ret <= I_55;
                st <= DESEL;
            end
            I_55: command(6'd55, 32'd0, 8'h65, I_41);
            I_41: command(6'd41, v2 ? 32'h4000_0000 : 32'd0, 8'h77, I_41R);
            I_41R:
                if (r1 == 8'h00)
                    st <= I_58;
                else if (timer == 0)
                    st <= FAIL;
                else
                    st <= I_ACMD;
            I_58: command(6'd58, 32'd0, 8'h01, I_58R);
            I_58R:
                if (r1 == 8'h00) begin
                    nb <= 5'd4;
                    n_ret <= I_58C;
                    st <= RDN;
                end else
                    st <= FAIL;
            I_58C: begin
                block_addr <= v2 && resp[30];   // the OCR's card capacity status
                d_ret <= I_16;
                st <= DESEL;
            end
            I_16:
                if (block_addr)
                    st <= I_9;
                else
                    command(6'd16, 32'd512, 8'h01, I_9);
            I_9: command(6'd9, 32'd0, 8'h01, I_9R);
            I_9R:
                if (r1 == 8'h00) begin
                    t_ret <= I_9D;
                    tcnt <= 0;
                    st <= TOK;
                end else
                    st <= FAIL;
            I_9D: begin                         // the CSD's 16 bytes
                nb <= 5'd16;
                n_ret <= I_9C;
                st <= RDN;
            end
            I_9C: begin
                // (its two CRC bytes go by in the deselect's clocks and the
                // next command's lead-in)
                logic [31:0] s;
                if (resp[127:126] == 2'd1)
                    // Version 2: (C_SIZE + 1) x 512 KiB
                    s = (32'(resp[69:48]) + 32'd1) << 10;
                else
                    // Version 1: (C_SIZE + 1) x 2^(C_SIZE_MULT + 2) blocks of
                    // 2^READ_BL_LEN bytes
                    s = (32'(resp[73:62]) + 32'd1) << (5'(resp[49:47]) + 5'(resp[83:80]) - 5'd7);
                sectors <= s[31:28] != 0 ? 28'hfffffff : s[27:0];
                d_ret <= I_OK;
                st <= DESEL;
            end
            I_OK: begin
                slow <= 0;
                card_ok <= 1;
                init_done <= 1;
                st <= IDLE;
            end
            FAIL: begin
                sd_cs_n <= 1;
                card_ok <= 0;
                init_done <= 1;
                timer <= 27'(RETRY_CLKS);
                st <= FAILW;
            end
            FAILW:
                if (m_req) begin                // (no card: the request fails)
                    was_err <= 1;
                    st <= DONE;
                end else if (timer == 0)
                    st <= INIT0;

            // ---- Requests
            IDLE:
                if (m_req) begin
                    k <= 0;
                    was_err <= 0;
                    st <= m_write ? W_CMD : R_CMD;
                end
            R_CMD: command(6'd17, block_addr ? lba_k : lba_k << 9, 8'h01, R_R1);
            R_R1:
                if (r1 == 8'h00) begin
                    t_ret <= R_DATA;
                    tcnt <= 0;
                    st <= TOK;
                end else
                    st <= ERR;
            R_DATA: begin
                n <= 0;
                send(8'hff);
                st <= R_D1;
            end
            R_D1: begin
                b_addr <= {k[2:0], n[8:0]};
                b_wd <= spi_rx;
                b_we <= 1;
                n <= n + 1'b1;
                send(8'hff);                    // the next byte, or the first CRC byte
                if (n == 10'd511)
                    st <= R_CRC;
            end
            R_CRC: begin
                send(8'hff);
                st <= R_END;
            end
            R_END: begin
                d_ret <= NEXT;
                st <= DESEL;
            end
            W_CMD: command(6'd24, block_addr ? lba_k : lba_k << 9, 8'h01, W_R1);
            W_R1:
                if (r1 == 8'h00) begin
                    send(8'hff);
                    st <= W_TOK;
                end else
                    st <= ERR;
            W_TOK: begin
                send(8'hfe);
                n <= 0;
                b_addr <= {k[2:0], 9'd0};
                st <= W_D;
            end
            W_D: begin
                // (b_q: the buffer's byte at b_addr, set a byte time ago)
                send(b_q);
                b_addr <= {k[2:0], 9'(n + 10'd1)};
                n <= n + 1'b1;
                if (n == 10'd511)
                    st <= W_CRC1;
            end
            W_CRC1: begin
                send(8'hff);
                st <= W_CRC2;
            end
            W_CRC2: begin
                send(8'hff);
                st <= W_RESP;
            end
            W_RESP: begin
                send(8'hff);
                st <= W_RESPC;
            end
            W_RESPC:
                if (spi_rx[4:0] == 5'b00101) begin  // data accepted
                    tcnt <= 0;
                    st <= W_BUSY;
                end else
                    st <= ERR;
            W_BUSY: begin
                send(8'hff);
                st <= W_BUSYC;
            end
            W_BUSYC:
                if (spi_rx == 8'hff) begin
                    d_ret <= NEXT;
                    st <= DESEL;
                end else if (tcnt == 21'(BUSY_BYTES))
                    st <= ERR;
                else begin
                    tcnt <= tcnt + 1'b1;
                    send(8'hff);
                end
            NEXT:
                if (k + 4'd1 == m_count)
                    st <= DONE;
                else begin
                    k <= k + 1'b1;
                    st <= m_write ? W_CMD : R_CMD;
                end
            DONE: begin
                m_done <= 1;
                m_err <= was_err;
                st <= DONEW;
            end
            DONEW:
                if (!m_req)
                    st <= was_err ? INIT0 : IDLE;
            ERR: begin                          // the card again from the start, after
                was_err <= 1;
                d_ret <= DONE;
                st <= DESEL;
            end

            // ---- A command: its six bytes after one of clocks, then the
            // response R1 (the first byte with bit 7 clear) in r1, FFh if
            // none came
            C_S0: begin
                sd_cs_n <= 0;
                send(8'hff);
                st <= C_S1;
            end
            C_S1: begin send({2'b01, c_cmd}); st <= C_S2; end
            C_S2: begin send(c_arg[31:24]); st <= C_S3; end
            C_S3: begin send(c_arg[23:16]); st <= C_S4; end
            C_S4: begin send(c_arg[15:8]); st <= C_S5; end
            C_S5: begin send(c_arg[7:0]); st <= C_S6; end
            C_S6: begin send(c_crc); poll <= 0; st <= C_S7; end
            C_S7: begin send(8'hff); st <= C_S8; end
            C_S8:
                if (!spi_rx[7]) begin
                    r1 <= spi_rx;
                    st <= c_ret;
                end else if (poll == 5'd15) begin
                    r1 <= 8'hff;
                    st <= c_ret;
                end else begin
                    poll <= poll + 1'b1;
                    send(8'hff);
                end
            // CS high and eight clocks
            DESEL: begin
                sd_cs_n <= 1;
                send(8'hff);
                st <= d_ret;
            end
            // nb bytes into resp
            RDN: begin
                send(8'hff);
                st <= RDNB;
            end
            RDNB: begin
                resp <= {resp[119:0], spi_rx};
                nb <= nb - 1'b1;
                if (nb == 5'd1)
                    st <= n_ret;
                else
                    send(8'hff);
            end
            // A data block's start token
            TOK: begin
                send(8'hff);
                st <= TOKB;
            end
            TOKB:
                if (spi_rx == 8'hfe)
                    st <= t_ret;
                else if (spi_rx != 8'hff || tcnt == 21'(TOKEN_BYTES))
                    st <= t_ret == I_9D ? FAIL : ERR;   // an error token, or none
                else begin
                    tcnt <= tcnt + 1'b1;
                    send(8'hff);
                end
            default: st <= INIT0;
            endcase

        if (rst) begin
            st <= INIT0;
            sd_cs_n <= 1;
            slow <= 1;
            spi_go <= 0;
            sectors <= 0;
            init_done <= 0;
            card_ok <= 0;
            m_err <= 0;
            was_err <= 0;
            timer <= 0;
            v2 <= 0;
            block_addr <= 0;
        end
    end
endmodule

`default_nettype wire
