// Loads the ROMs from the board's SPI flash into SDRAM before the machine
// leaves reset: 256K for C0000-FFFFF (the option ROMs, upper memory's
// initial contents, the system BIOS), which scripts/mkrom.py puts together.
//
// In the flash at FLASH_BASE (above the bitstream): the eight bytes
// "PCATROM1", then the 256K. Without them (nothing written there yet) the
// loader tries again every half second and the machine stays in reset
// (error says so).
//
// SPI mode 0 at clk / 4, the READ command (03h): MOSI changes as SCK falls,
// MISO is taken as it rises. Each byte goes to the SDRAM's general port
// (req until ack) before the next is read.
`default_nettype none

module rom_loader #(
    parameter logic [23:0] FLASH_BASE = 24'h100000,
    parameter int CLK_HZ = 25_200_000
) (
    input  wire         clk,
    input  wire         rst,
    input  wire         start,          // the SDRAM is ready (a level)
    output logic        done,
    output logic        error,          // no ROMs in the flash (so far)

    output logic        flash_clk,
    output logic        flash_cs_n,
    output logic        flash_mosi,
    input  wire         flash_miso,

    output logic        req,
    output logic [20:0] a,
    output logic  [3:0] be,
    output logic [31:0] wd,
    input  wire         ack
);
    localparam int ROM_BYTES = 262144;
    localparam logic [63:0] MAGIC = "PCATROM1";
    localparam int RETRY = CLK_HZ / 2;

    typedef enum logic [2:0] {S_WAIT, S_CMD, S_BYTE, S_STORE, S_NEXT, S_DONE, S_RETRY} st_t;
    st_t         st;
    logic  [1:0] ph;                    // SCK: low 0-1, high 2-3
    logic  [5:0] bits;                  // left in this command or byte
    logic [31:0] sh;                    // out, MSB first
    logic  [7:0] rx;
    logic [18:0] n;                     // bytes read
    logic        bad;
    logic [24:0] t;
    wire  [19:0] addr = 20'hc0000 + 20'(n - 19'd8);

    always_ff @(posedge clk) begin
        case (st)
        S_WAIT:
            if (start) begin
                flash_cs_n <= 0;
                sh <= {8'h03, FLASH_BASE};
                bits <= 6'd32;
                ph <= 0;
                n <= 0;
                bad <= 0;
                st <= S_CMD;
            end
        S_CMD, S_BYTE: begin
            ph <= ph + 1'b1;
            case (ph)
            2'd0: flash_mosi <= sh[31];
            2'd1: begin
                flash_clk <= 1;
                rx <= {rx[6:0], flash_miso};
            end
            2'd3: begin
                flash_clk <= 0;
                sh <= {sh[30:0], 1'b0};
                bits <= bits - 1'b1;
                if (bits == 6'd1) begin
                    if (st == S_CMD) begin
                        bits <= 6'd8;
                        st <= S_BYTE;
                    end else
                        st <= S_STORE;
                end
            end
            default: ;
            endcase
        end
        S_STORE: begin
            if (n < 19'd8) begin
                if (rx != MAGIC[8 * (7 - n[2:0]) +: 8])
                    bad <= 1;
                st <= S_NEXT;
            end else if (bad)
                st <= S_NEXT;
            else begin
                req <= 1;
                a <= {3'b000, addr[19:2]};
                be <= 4'b0001 << addr[1:0];
                wd <= {4{rx}};
                if (req && ack) begin
                    req <= 0;
                    st <= S_NEXT;
                end
            end
        end
        S_NEXT: begin
            n <= n + 1'b1;
            bits <= 6'd8;
            ph <= 0;
            if (n == 19'd7 && bad) begin
                flash_cs_n <= 1;
                error <= 1;
                t <= 25'(RETRY);
                st <= S_RETRY;
            end else if (n == 19'(ROM_BYTES + 7)) begin
                flash_cs_n <= 1;
                error <= 0;
                st <= S_DONE;
            end else
                st <= S_BYTE;
        end
        S_DONE: done <= 1;
        S_RETRY:
            if (t != 0)
                t <= t - 1'b1;
            else
                st <= S_WAIT;
        default: st <= S_WAIT;
        endcase

        if (rst) begin
            st <= S_WAIT;
            done <= 0;
            error <= 0;
            req <= 0;
            flash_cs_n <= 1;
            flash_clk <= 0;
            flash_mosi <= 0;
        end
    end
endmodule

`default_nettype wire
