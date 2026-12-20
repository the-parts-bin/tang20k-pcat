// ATA hard disk (master only) whose sectors are the SD card's: transfers go
// through the disk mailbox (rtl/storage/sd_card.sv; on the kr260-pc, where
// this is from, Linux serves it from an image file), up to 8 sectors at a
// time, using its 4 KiB buffer as the drive's buffer.
//
// Register interface as on the IDE cable: cs1 selects the command block
// (1F0-1F7 on an AT), cs3 the control block (3F6/3F7), a[2:0] the
// register; the data register is 16 bits wide. rd_n/wr_n are the strobes:
// reads take effect (data pointer advance) and writes are latched when the
// strobe rises.
//
// Commands: IDENTIFY DEVICE, READ/WRITE SECTORS (and MULTIPLE, with or
// without retries), READ VERIFY, INITIALIZE DEVICE PARAMETERS, SET FEATURES,
// SET MULTIPLE MODE, RECALIBRATE, SEEK, EXECUTE DEVICE DIAGNOSTIC and the
// power management no-ops; anything else is aborted. SET FEATURES 01h/81h
// switch 8-bit data transfers (as CompactFlash cards support, for XT-CF
// adapters) on and off: the data register then moves one byte per access.
// LBA28 and CHS
// addressing, CHS with the geometry IDENTIFY reports (16 heads, 63 sectors
// per track). During and after a transfer the task file holds the address
// of the last sector transferred.
`default_nettype none

module ata_disk #(
    parameter logic [1:0] DEV = 2'd2     // mailbox device number
) (
    input  wire         clk,
    input  wire         rst,

    input  wire  [27:0] sectors,        // disk size, 0 = no disk

    input  wire         cs1,
    input  wire         cs3,
    input  wire   [2:0] a,
    input  wire         rd_n,
    input  wire         wr_n,
    input  wire  [15:0] wdata,
    output logic [15:0] rdata,
    output logic        irq,

    // Disk mailbox, machine side
    output logic        m_lock,         // the mailbox for a whole command (blk_arb)
    output logic        m_req,
    output logic        m_write,
    output logic  [1:0] m_dev,
    output logic  [3:0] m_count,
    output logic [31:0] m_lba,
    input  wire         m_done,
    input  wire         m_err,
    input  wire         m_idle,
    output logic [11:0] m_addr,
    output logic        m_we,
    output logic  [7:0] m_wdata,
    input  wire   [7:0] m_rdata
);
    localparam logic [7:0] ST_BSY = 8'h80, ST_DRDY = 8'h40, ST_DSC = 8'h10,
                           ST_DRQ = 8'h08, ST_ERR = 8'h01;
    localparam logic [7:0] ER_ABRT = 8'h04, ER_IDNF = 8'h10;
    localparam int HEADS = 16, SPT = 63;

    assign m_dev = DEV;

    // Task file
    logic [7:0] features, error, count, sect, cyl_lo, cyl_hi, drvhead, status;
    logic       nien, srst;
    logic       xfer8;          // 8-bit data transfers
    logic [3:0] mult;           // READ/WRITE MULTIPLE block size, 0: not set

    wire present = sectors != 0;
    wire drive1 = drvhead[4];
    wire lba_mode = drvhead[6];

    // ---------------------------------------------------------------------
    // Cylinders for the IDENTIFY geometry: sectors / (16 * 63), at most
    // 16383, computed by repeated subtraction whenever the size changes

    logic [15:0] cyls, c_cnt;
    logic [27:0] c_rem, c_size;
    logic        c_busy;
    always_ff @(posedge clk) begin
        if (sectors != c_size) begin
            c_size <= sectors;
            c_rem <= sectors;
            c_cnt <= 0;
            c_busy <= 1;
        end else if (c_busy) begin
            if (c_rem >= 28'(HEADS * SPT) && c_cnt != 16383) begin
                c_rem <= c_rem - 28'(HEADS * SPT);
                c_cnt <= c_cnt + 1'b1;
            end else begin
                cyls <= c_cnt;
                c_busy <= 0;
            end
        end
        if (rst) begin
            c_size <= 0;
            c_busy <= 0;
            cyls <= 0;
        end
    end

    // ---------------------------------------------------------------------
    // Register reads

    logic [15:0] data_word;     // next word of the data register
    always_comb begin
        rdata = 16'hffff;
        if (cs1) begin
            // (no second drive: its registers read 0, but the drive/head)
            if (drive1 && a != 3'd6)
                rdata = 16'h0000;
            else case (a)
            3'd0: rdata = data_word;
            3'd1: rdata = {8'h00, error};
            3'd2: rdata = {8'h00, count};
            3'd3: rdata = {8'h00, sect};
            3'd4: rdata = {8'h00, cyl_lo};
            3'd5: rdata = {8'h00, cyl_hi};
            3'd6: rdata = {8'h00, drvhead};
            3'd7: rdata = {8'h00, drive1 || !present ? 8'h00 : status};
            endcase
        end else if (cs3 && a == 3'd6) begin
            rdata = {8'h00, drive1 || !present ? 8'h00 : status};
        end
    end

    // ---------------------------------------------------------------------
    // Strobe edges

    logic rd_n_d, wr_n_d, cs1_d, cs3_d;
    logic [2:0] a_d;
    logic [15:0] wdata_d;
    always_ff @(posedge clk) begin
        rd_n_d <= rd_n;
        wr_n_d <= wr_n;
        if (!wr_n || !rd_n) begin
            a_d <= a;
            cs1_d <= cs1;
            cs3_d <= cs3;
        end
        if (!wr_n)
            wdata_d <= wdata;
    end
    wire rd_end = rd_n && !rd_n_d;
    wire wr_end = wr_n && !wr_n_d;
    wire data_rd = rd_end && cs1_d && a_d == 3'd0;
    wire data_wr = wr_end && cs1_d && a_d == 3'd0;
    wire status_rd = rd_end && cs1_d && a_d == 3'd7;

    // ---------------------------------------------------------------------
    // Command engine

    typedef enum logic [3:0] {
        IDLE,
        ID_FILL,        // writing IDENTIFY data into the buffer
        RD_REQ,         // asking for sectors
        RD_WAIT,
        PF0, PF1, PF2, PF3, // loading data_word from the buffer
        XFER_IN,        // host reads data (DRQ)
        WR_START,       // a write command: the mailbox first (BSY), then DRQ
        WR_DATA,        // host writes data (DRQ)
        WR_HI,          // storing the high byte of a written word
        WR_REQ,         // writing sectors
        WR_WAIT
    } state_t;
    state_t st;
    // The mailbox and its buffer are this command's from start to end
    assign m_lock = st != IDLE;

    logic [27:0] lba;           // next sector to transfer
    logic  [8:0] left;          // sectors left in the command (1..256)
    logic  [3:0] chunk;         // sectors in the buffer
    logic [11:0] ptr;           // byte in the buffer
    logic  [8:0] id_i;          // IDENTIFY byte pair
    logic        id_hi;
    logic        is_identify;
    logic        first;         // first sector of the command
    logic [15:0] id_word;

    // LBA of the current task file
    function automatic logic [27:0] tf_lba(logic [7:0] dh, logic [7:0] ch, logic [7:0] cl,
                                           logic [7:0] s);
        if (dh[6])
            return {dh[3:0], ch, cl, s};
        return (({ch, cl} * 28'(HEADS) + 28'(dh[3:0])) * 28'(SPT)) + 28'(s) - 1'b1;
    endfunction

    // IDENTIFY DEVICE data
    localparam logic [8*40-1:0] MODEL = "TANG NANO 20K PC SD CARD                ";
    localparam logic [8*20-1:0] SERIAL = "00000000000000000001";
    localparam logic [8*8-1:0]  FW = "1.0     ";
    logic [27:0] chs_size;
    always_comb begin
        chs_size = 28'(cyls) * 28'(HEADS * SPT);
        case (id_i[7:0]) inside
        8'd0:  id_word = 16'h0040;              // fixed disk
        8'd1:  id_word = cyls;
        8'd3:  id_word = 16'(HEADS);
        8'd5:  id_word = 16'd512;               // bytes a sector (obsolete: the Bochs BIOS reads it)
        8'd6:  id_word = 16'(SPT);
        [8'd10:8'd19]: id_word = SERIAL[8*20-1 - 16*(id_i[7:0]-10) -: 16];
        [8'd23:8'd26]: id_word = FW[8*8-1 - 16*(id_i[7:0]-23) -: 16];
        [8'd27:8'd46]: id_word = MODEL[8*40-1 - 16*(id_i[7:0]-27) -: 16];
        8'd47: id_word = 16'h8008;              // up to 8 sectors per block
        8'd48: id_word = 16'h0001;              // 32-bit transfers (the machine's bus does them)
        8'd49: id_word = 16'h0200;              // LBA
        8'd53: id_word = 16'h0001;              // words 54-58 valid
        8'd54: id_word = cyls;
        8'd55: id_word = 16'(HEADS);
        8'd56: id_word = 16'(SPT);
        8'd57: id_word = chs_size[15:0];
        8'd58: id_word = {4'd0, chs_size[27:16]};
        8'd59: id_word = mult != 0 ? {8'h01, 4'd0, mult} : 16'h0000;
        8'd60: id_word = sectors[15:0];
        8'd61: id_word = {4'd0, sectors[27:16]};
        default: id_word = 16'h0000;
        endcase
    end

    // Advance the task file by one sector
    task automatic tf_next();
        if (lba_mode) begin
            {drvhead[3:0], cyl_hi, cyl_lo, sect} <= {drvhead[3:0], cyl_hi, cyl_lo, sect} + 1'b1;
        end else if (sect != 8'(SPT)) begin
            sect <= sect + 1'b1;
        end else begin
            sect <= 1;
            if (drvhead[3:0] != 4'(HEADS - 1)) begin
                drvhead[3:0] <= drvhead[3:0] + 1'b1;
            end else begin
                drvhead[3:0] <= 0;
                {cyl_hi, cyl_lo} <= {cyl_hi, cyl_lo} + 1'b1;
            end
        end
    endtask

    // A sector boundary in a transfer: count and task file advance
    task automatic sector_done();
        left <= left - 1'b1;
        lba <= lba + 1'b1;
        if (!is_identify) begin
            count <= count - 1'b1;
            if (!first)
                tf_next();
        end
        first <= 0;
    endtask

    always_ff @(posedge clk) begin
        m_we <= 0;

        // Register writes
        if (wr_end && cs1_d) begin
            case (a_d)
            3'd1: features <= wdata_d[7:0];
            3'd2: count <= wdata_d[7:0];
            3'd3: sect <= wdata_d[7:0];
            3'd4: cyl_lo <= wdata_d[7:0];
            3'd5: cyl_hi <= wdata_d[7:0];
            3'd6: drvhead <= wdata_d[7:0] | 8'ha0;
            default: ;
            endcase
        end
        if (wr_end && cs3_d && a_d == 3'd6) begin
            nien <= wdata_d[1];
            srst <= wdata_d[2];
        end
        if (status_rd)
            irq <= 0;

        case (st)
        IDLE:
            if (srst) begin
                status <= ST_BSY;
            end else if (status == ST_BSY) begin
                // Out of reset: diagnostic passed, signature in the task file
                status <= ST_DRDY | ST_DSC;
                error <= 8'h01;
                count <= 1;
                sect <= 1;
                cyl_lo <= 0;
                cyl_hi <= 0;
                drvhead <= 8'ha0;
            end else if (wr_end && cs1_d && a_d == 3'd7 && !drive1 && present) begin
                error <= 0;
                status <= ST_BSY;
                lba <= tf_lba(drvhead, cyl_hi, cyl_lo, sect);
                left <= count == 0 ? 9'd256 : 9'(count);
                is_identify <= 0;
                first <= 1;
                casez (wdata_d[7:0])
                8'hec: begin                            // IDENTIFY DEVICE
                    is_identify <= 1;
                    id_i <= 0;
                    id_hi <= 0;
                    left <= 1;
                    st <= ID_FILL;
                end
                8'h20, 8'h21, 8'hc4:                    // READ SECTORS / MULTIPLE
                    st <= RD_REQ;
                8'h30, 8'h31, 8'hc5: begin              // WRITE SECTORS / MULTIPLE
                    ptr <= 0;
                    chunk <= 0;
                    status <= ST_BSY;
                    st <= WR_START;
                end
                8'h90: begin                            // EXECUTE DEVICE DIAGNOSTIC
                    error <= 8'h01;
                    status <= ST_DRDY | ST_DSC;
                    irq <= !nien;
                end
                8'hef: begin                            // SET FEATURES
                    if (features == 8'h01)
                        xfer8 <= 1;
                    else if (features == 8'h81)
                        xfer8 <= 0;
                    status <= ST_DRDY | ST_DSC;
                    irq <= !nien;
                end
                8'hc6: begin                            // SET MULTIPLE MODE
                    // Blocks up to the 8 sectors of the buffer, so the
                    // host polls at least at every buffer refill
                    if (count == 1 || count == 2 || count == 4 || count == 8) begin
                        mult <= count[3:0];
                        status <= ST_DRDY | ST_DSC;
                    end else begin
                        error <= ER_ABRT;
                        status <= ST_DRDY | ST_DSC | ST_ERR;
                    end
                    irq <= !nien;
                end
                8'h40, 8'h41,                           // READ VERIFY,
                8'h91, 8'h1?, 8'h7?,                    // parameters,
                8'he0, 8'he1, 8'he2, 8'he3, 8'he5, 8'he7: begin // seek, power
                    status <= ST_DRDY | ST_DSC;
                    irq <= !nien;
                end
                default: begin
                    error <= ER_ABRT;
                    status <= ST_DRDY | ST_DSC | ST_ERR;
                    irq <= !nien;
                end
                endcase
            end

        ID_FILL: if (m_idle) begin
            // Two buffer bytes per word, low byte first (the mailbox locked)
            m_we <= 1;
            m_addr <= {id_i[7:0], id_hi};
            m_wdata <= id_hi ? id_word[15:8] : id_word[7:0];
            id_hi <= !id_hi;
            if (id_hi) begin
                id_i <= id_i + 1'b1;
                if (id_i == 255) begin
                    chunk <= 1;
                    ptr <= 0;
                    st <= PF0;
                end
            end
        end

        RD_REQ:
            if (m_idle) begin
                m_req <= 1;
                m_write <= 0;
                m_lba <= 32'(lba);
                m_count <= left > 8 ? 4'd8 : left[3:0];
                chunk <= left > 8 ? 4'd8 : left[3:0];
                st <= RD_WAIT;
            end

        RD_WAIT:
            if (m_done) begin
                m_req <= 0;
                if (m_err) begin
                    error <= ER_IDNF;
                    status <= ST_DRDY | ST_DSC | ST_ERR;
                    irq <= !nien;
                    st <= IDLE;
                end else begin
                    ptr <= 0;
                    irq <= !nien;
                    st <= PF0;
                end
            end

        // data_word <= buffer[ptr + 1 : ptr] (m_addr is registered, the
        // buffer has one cycle of read latency)
        PF0: begin
            m_addr <= ptr;
            st <= PF1;
        end
        PF1: begin
            m_addr <= ptr + 1'b1;
            st <= PF2;
        end
        PF2: begin
            data_word[7:0] <= m_rdata;
            st <= PF3;
        end
        PF3: begin
            data_word[15:8] <= m_rdata;
            status <= ST_DRDY | ST_DSC | ST_DRQ;
            st <= XFER_IN;
        end

        XFER_IN:
            if (data_rd) begin
                logic [11:0] np;
                np = ptr + (xfer8 ? 12'd1 : 12'd2);
                ptr <= np;
                if (np[8:0] == 0) begin
                    sector_done();
                    if (left == 1) begin
                        status <= ST_DRDY | ST_DSC;
                        st <= IDLE;
                    end else if (np[11:9] == 3'(chunk)) begin
                        status <= ST_BSY;
                        st <= RD_REQ;
                    end else begin
                        irq <= !nien;
                        st <= PF0;
                    end
                end else begin
                    st <= PF0;
                end
            end

        WR_START:
            if (m_idle) begin
                status <= ST_DRDY | ST_DSC | ST_DRQ;
                st <= WR_DATA;
            end

        WR_DATA:
            if (data_wr) begin
                m_we <= 1;
                m_addr <= ptr;
                m_wdata <= wdata_d[7:0];
                st <= WR_HI;
            end

        WR_HI: begin
            // The high byte (16-bit transfers), then the sector accounting
            logic [11:0] np;
            np = ptr + (xfer8 ? 12'd1 : 12'd2);
            if (!xfer8) begin
                m_we <= 1;
                m_addr <= ptr + 1'b1;
                m_wdata <= wdata_d[15:8];
            end
            ptr <= np;
            st <= WR_DATA;
            if (np[8:0] == 0) begin
                sector_done();
                chunk <= chunk + 1'b1;
                if (left == 1 || chunk == 7) begin
                    status <= ST_BSY;
                    st <= WR_REQ;
                end
            end
        end

        WR_REQ:
            if (m_idle) begin
                m_req <= 1;
                m_write <= 1;
                m_lba <= 32'(lba - 28'(chunk));
                m_count <= chunk;
                st <= WR_WAIT;
            end

        WR_WAIT:
            if (m_done) begin
                m_req <= 0;
                irq <= !nien;
                if (m_err) begin
                    error <= ER_IDNF;
                    status <= ST_DRDY | ST_DSC | ST_ERR;
                    st <= IDLE;
                end else if (left == 0) begin
                    status <= ST_DRDY | ST_DSC;
                    st <= IDLE;
                end else begin
                    ptr <= 0;
                    chunk <= 0;
                    status <= ST_DRDY | ST_DSC | ST_DRQ;
                    st <= WR_DATA;
                end
            end

        default: st <= IDLE;
        endcase

        // A soft reset aborts whatever is going on
        if (wr_end && cs3_d && a_d == 3'd6 && wdata_d[2]) begin
            st <= IDLE;
            m_req <= 0;
            status <= ST_BSY;
        end

        if (rst) begin
            st <= IDLE;
            status <= ST_BSY;
            error <= 8'h01;
            features <= 0;
            count <= 1;
            sect <= 1;
            cyl_lo <= 0;
            cyl_hi <= 0;
            drvhead <= 8'ha0;
            nien <= 0;
            srst <= 0;
            xfer8 <= 0;
            mult <= 0;
            irq <= 0;
            m_req <= 0;
            m_write <= 0;
        end
    end
endmodule

`default_nettype wire
