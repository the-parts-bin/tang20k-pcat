// A microcoded 80386, written from scratch (docs/cpu386.md).
//
// Everything the instruction set does is microcode (ucode/*.u, assembled by
// tools/uasm.py into the ROM images and the opcode table, optab.hex): the
// hardware is a register transfer machine that completes up to one
// microinstruction a clock.
//
// Datapath:
//  - The register file is one block RAM of 128 x 32 bits: the eight general
//    registers, the segment registers with their descriptor caches (selector,
//    base, limit, attributes), GDTR, IDTR, CR2, CR3, the debug registers and
//    microcode temporaries. Its registered output is the operand register R:
//    "R = RF[x]" in one microinstruction gives R in the next. Byte writes
//    use its byte enables, so AL..BH need no read-modify-write. A copy of
//    the general registers in LUT RAM is a second read port (T at once for
//    register-register operations, the stack pointer).
//  - One 32-bit ALU: add/subtract, logic, a shift by one bit, sign
//    extension, a division step; a barrel shifter (one rotator and masks)
//    and a DSP multiplier. Flags for an 8, 16 or 32-bit result.
//  - T (a temporary), MDR (memory data), ADDR (a linear address), FP (the
//    linear address of the next instruction byte: CS base + EIP) and CNT
//    (a loop counter) are the other registers. The segment bases and limits
//    are shadowed in LUT RAM for the linear address and the limit check.
//  - Instructions come from an 8-byte prefetch queue (aligned dwords in the
//    bus's idle clocks), paging through a 256-entry TLB in a block RAM.
//
// Microsequencer: two stages, D (the microinstruction the ROM has read,
// the next microaddress guessed) and E (the microinstruction done); see
// below. A jump, call (three return addresses), return, conditional end of
// instruction, a jump into a table by a field of the instruction, and the
// dispatch of the opcode through a 512-entry table (read ahead, with the
// byte at FP). An instruction's last microinstruction may dispatch the
// next one itself (a fused fetch). A microinstruction with a memory access
// waits for it; all of its other register writes happen when it completes.
//
// Bus: 32 bits, a dword's address and byte enables. m_req with m_we, m_io,
// m_code, m_addr, m_be, m_wdata held until m_ack (a clock), which brings a
// read's dword on m_rdata. The request may change in the clock after m_ack.
// m_ack comes in a request's second clock or later (an interrupt
// acknowledge's may come in its first); m_wdata is there from the request's
// second clock (a register: the bus takes it no sooner). m_abort, in a data
// request's second clock, withdraws it: the bus does nothing with it (the
// CPU has gone on: a segment limit fault). m_ackg and m_ackw are guesses
// from the bus's registers (an acknowledge likely now; a write's, posted),
// for D's guesses: wrong ones cost a clock, not correctness.
`default_nettype none

module cpu386 #(
    parameter string UCODE0 = "ucode0.hex",
    parameter string UCODE1 = "ucode1.hex",
    parameter string OPTAB = "optab.hex"
) (
    input  wire         clk,
    input  wire         rst,

    output wire         m_req,
    output wire         m_we,
    output wire         m_io,
    output wire         m_code,
    output wire         m_inta,         // an interrupt acknowledge (with m_io)
    output wire  [31:0] m_addr,         // a dword's address (bits 1-0 zero)
    output wire   [3:0] m_be,           // its bytes
    output wire  [31:0] m_wdata,
    output logic        m_abort,        // the data request of the clock before is withdrawn
    input  wire         m_ack,
    input  wire         m_ackg,         // (a guess, from registers: m_ack likely now)
    input  wire         m_ackw,         // (and a memory write's: posted, likely now)
    input  wire  [31:0] m_rdata,

    input  wire         intr,
    input  wire         nmi,            // edge-triggered
    output logic        halted,
    output wire         inst,           // an instruction begins (a clock)
    output wire  [31:0] fetch_at,       // the next code byte's linear address
    // For the logic analyser (rtl/la.sv): as an instruction begins, its EIP;
    // the ES, CS, SS, DS selectors (bits 15-0 ES ... 63-48 DS); CPL, PE,
    // VM, IF; the vector of the last exception or interrupt
    output wire  [31:0] dbg_eip,
    output wire  [63:0] dbg_sel,
    output wire   [4:0] dbg_mode,       // {cpl, pe, vm, if}
    output logic  [7:0] dbg_vec,
    output wire         shutdown,       // (a clock: a fault while delivering a double fault)
    // For the performance counters (rtl/pcat.sv): E empty (a dropped
    // microinstruction's clock), E waiting for a fetch's bytes, for data;
    // of those data waits, behind a prefetch and for a write; a data
    // access's acknowledge, a write's, a prefetch's; a slow condition's
    // extra clock; a redirect
    output wire  [9:0]  perf
);
    // ---------------------------------------------------------------------
    // Microcode ROM and microsequencer

    // Two stages. The first (D) holds the microinstruction the microcode
    // ROM has just read (uwd, at upcd) and guesses the next microaddress
    // (npd: the next one, an unconditional jump's or return's target, an
    // instruction's end or dispatch by the opcode table, a call by the
    // addressing mode), which the ROM reads as the microinstruction moves
    // on. The second (E, uw at upc, a register) does what one
    // microinstruction a clock did before the stages: operands, the ALU, the
    // writes, memory, the conditions and the next microaddress. When that
    // is not the microinstruction in D (a taken conditional jump, a wrong
    // guess, a fault, a trap), D's is dropped and the ROM reads E's: a
    // clock lost.
    logic [11:0] upc, upcd;
    wire  [71:0] uw;            // the microinstruction in E (UWIDTH bits)
    logic [71:0] uwd;           // in D
    `include "ucode.svh"

    // Two banks (2048 and 1024 words), so that each maps onto whole block
    // RAMs
    logic [UWIDTH-1:0] urom0 [0:2047] /* synthesis syn_romstyle = "block_rom" */;
    logic [UWIDTH-1:0] urom1 [0:UDEPTH-2049] /* synthesis syn_romstyle = "block_rom" */;
    initial $readmemh(UCODE0, urom0);
    initial $readmemh(UCODE1, urom1);
    logic [UWIDTH-1:0] uw0, uw1, uwe;
    logic        ubank, ve;
    assign uwd = ubank ? uw1 : uw0;
    assign uw = uwe;

    logic [11:0] npd;
    wire         adv;           // E's microinstruction completes this clock
    wire         adv_w;         // and its register writes happen (no failed check)
    // E goes elsewhere than D's microinstruction (or traps): D's is dropped
    // (E takes it, but as nothing: ve clear)
    wire         redirect;
    // E takes D's microinstruction
    wire         e_take = !ve || adv || utrap;
    logic [31:0] ke;                    // E's constant K, extended in D
    wire         fuse_d;                // (that guess, below)
    wire         d_fuseg;               // (and D's end guessed to fuse)
    // A fetch's bytes for the ALU (A = MDR in a fetch): selected in D, at
    // FP as D expects it (fpe), if they are in the queue then (fve); else
    // E selects them, a clock later (fval_r)
    logic [31:0] fval_e, fval_r;
    logic        fve, f_late;
    wire  [31:0] fval_d;
    wire         fv_d;
    // E's operands' selects, one-hot, decoded in D: A from R, T, MDR, a
    // fetch's bytes, FP, FLAGS, ADDR, CR0 (none: 0); B from R, T, MDR, K,
    // the operand's size by OS, by Z, by Z and DF, 1
    logic  [7:0] as_e, bs_e;
    wire         d_isfetch = d_mem == MEM_FETCH || d_mem == MEM_FETCHS;
    wire  [7:0] as_d = d_asrc == AS_R ? 8'd1 : d_asrc == AS_T ? 8'd2 :
                       d_asrc == AS_MDR ? (d_isfetch ? 8'd8 : 8'd4) : d_asrc == AS_FP ? 8'd16 :
                       d_asrc == AS_FLAGS ? 8'd32 : d_asrc == AS_ADDR ? 8'd64 :
                       d_asrc == AS_CR0 ? 8'd128 : 8'd0;
    wire  [7:0] bs_d = 8'd1 << d_bsrc;
    wire  [31:0] kd = d_k[16] ? {d_k[15:0], 16'hffff} : {{16{d_k[15]}}, d_k[15:0]};

    wire [11:0] ua;                     // (below, with the sequencing)
    logic        flt_r;                 // (a fault's clock was the last: below)
    wire         flt_now;
    always_ff @(posedge clk) begin
        if (rst || e_take) begin
            uw0 <= urom0[ua[10:0]];
            uw1 <= urom1[ua[9:0]];
            ubank <= ua[11];
            upcd <= ua;
        end
        if (e_take) begin
            uwe <= uwd;
            upc <= upcd;
            ke <= kd;
            nf_step_r <= d_fetch ? {1'b0, d_mlast} + 3'd1 : {2'b00, d_fuseg};
            fval_e <= fval_d;
            // (and FP is where D expected: E's step, as it moves on, the
            // one guessed; not a jump's)
            fve <= fv_d && (adv && is_fetch && !code_fault ? {1'b0, mlast} + 3'd1 == nf_step :
                            adv_w && u_dest == DST_FP ? 1'b0 :
                            fuse ? nf_step == 3'd1 : nf_step == 3'd0);
            as_e <= as_d;
            bs_e <= bs_d;
        end
        if (rst)
            ve <= 1'b0;
        else if (e_take)
            ve <= !redirect && !flt_now && !flt_r;
    end

    // Opcode dispatch table: {lockable, entry} (rtl/cpu386/optab_rom.sv: its
    // first port E's lookup, opt_q; its second the read-ahead, opt_pq)
    wire  [15:0] opt_q;
    // (and its second port, read ahead for D's guesses: the entry of the
    // byte D's microinstruction will see, at FP as it will be then, fp_pr)
    wire  [15:0] opt_pq;
    logic  [3:0] fp_pr;

    // ---------------------------------------------------------------------
    // Architectural and decode state

    logic [31:0] fp, addr, mdr, t;
    logic [31:0] fp_n, addr_n, mdr_n, t_n;  // their values after this clock
    logic [31:0] flim;                      // linear address of CS's last byte
    // The instruction's first byte (EIP0 of the microcode: register 46 reads
    // this), set as each instruction begins
    logic [31:0] eip0;
    logic        jl_pend;               // (the microinstruction after JLCHK)
    // FP at least 16 bytes below the limit (a clock late, cleared by a jump):
    // a fused fetch's opcode byte needs no limit check
    logic        fp_safe;
    // Paging: the translation in use, the TLB miss trap
    logic        cur_v, cur_u, cur_w, cur_d;    // data accesses
    logic [19:0] cur_vpn, cur_pfn;
    logic        curc_v, curc_u;                // instruction fetches
    logic [19:0] curc_vpn, curc_pfn;
    logic        lk, lkc;                   // a TLB lookup for data, for code
    logic [35:0] tlb_q;
    // The prefetch queue: 8 bytes, a byte at the index of its linear address
    // (eight byte registers in one vector, each written with its own enable:
    // an array written four bytes at a time is built wrong on the board)
    logic [63:0] pqv;
    function automatic logic [7:0] pq(input logic [2:0] i);
        return pqv[8*i +: 8];
    endfunction
    logic [31:0] pf_pp;                     // the linear address of the next dword to fetch
    logic [29:0] pf_pa;                     // the physical dword being fetched
    logic        pf_inflight, pf_kill, pf_miss;
    wire   [7:0] fbyte = pq(fp[2:0]);       // the next instruction byte
    logic [11:0] tret;                      // where the miss handler returns
    logic [31:0] tla;                       // the linear address that missed
    logic        tw, tu, phys;              // it was a write, at user level; walking
    wire         utrap;
    logic  [5:0] cnt;
    logic        cf, pf, af, zf, sf, tf, ifl, df, of, nt, rf_fl, vm;
    logic  [1:0] iopl;
    logic        pe, mp, em, ts, et, pg;    // CR0
    logic  [1:0] cpl;
    logic        csd, ssb;                  // CS default size, SS stack size

    logic  [7:0] opcode, modrm, sib;
    logic        ext;                       // 0F opcode
    logic        os32, as32, ovr, lock;
    logic  [2:0] seg, oseg, sidx;
    logic  [1:0] rep;                       // 2: REPNE, 3: REP/REPE
    logic  [1:0] zw;                        // operand width Z: 0 8, 1 16, 2 32
    logic        inh;                       // no interrupt after this instruction
    logic        spsv;                      // ESP0 has ESP for a fault to put back
    logic        lz;                        // the ALU's zero a clock ago
    // The access checks of ES CS SS DS FS GS (LDTR and TR need none):
    // {big, expand-down, writable, readable}
    logic  [3:0] satt [6];

    wire  [31:0] flags_w = {14'd0, vm, rf_fl, 1'b0, nt, iopl, of, df, ifl, tf,
                            sf, zf, 1'b0, af, 1'b0, pf, 1'b1, cf};
    wire  [31:0] cr0_w = {pg, 26'd0, et, ts, em, mp, pe};

    // Widths: 0 8, 1 16, 2 32
    function automatic logic [1:0] wcode(input logic [2:0] c);
        case (c)
            WD_B:  return 2'd0;
            WD_H:  return 2'd1;
            WD_D:  return 2'd2;
            WD_OS: return os32 ? 2'd2 : 2'd1;
            WD_Z:  return zw;
            WD_AS: return as32 ? 2'd2 : 2'd1;
            WD_SS: return ssb ? 2'd2 : 2'd1;
            default: return opcode[0] ? (os32 ? 2'd2 : 2'd1) : 2'd0;
        endcase
    endfunction

    wire  [1:0] wc = wcode(u_width);
    wire        w8 = wc == 2'd0, w16 = wc == 2'd1, w32 = wc == 2'd2;
    wire [31:0] wmask = w8 ? 32'h000000ff : w16 ? 32'h0000ffff : 32'hffffffff;
    wire is_fetch = u_mem == MEM_FETCH || u_mem == MEM_FETCHS;
    // An access's size: fixed, or Z (data) or the width field (fetches)
    wire  [1:0] msz = u_msz == 2'd0 ? (is_fetch ? wc : zw) : u_msz - 2'd1;
    wire  [1:0] mlast = msz == 2'd0 ? 2'd0 : msz == 2'd1 ? 2'd1 : 2'd3;     // bytes - 1

    // The byte being fetched, for conditions in the microinstruction that
    // fetches ModRM
    wire  [7:0] modrm_e = u_cap == CAP_LDMODRM ? fbyte : modrm;
    // (and the SIB byte, for a register read in the microinstruction that
    // fetches it)
    wire  [7:0] sib_e = u_cap == CAP_LDSIB ? fbyte : sib;
    wire        sib_q = sib[5:3] == 3'd4 && sib[7:6] != 2'd0;    // (no index, scaled: the quirk)

    // A read's data, MDR as the read leaves it: a register written with
    // PASS, SXB or SXW of MDR in the microinstruction that reads (16, 32
    // bits or Z) gets it, past the ALU: the load and the write in one
    logic [31:0] mdr_rd;
    wire         rd_fwd = u_mem == MEM_RD && u_msz != 2'd1 && u_bsrc == BS_MDR;

    // ---------------------------------------------------------------------
    // Register file

    (* ram_style = "block" *) logic [31:0] rf [0:127];
    logic [31:0] rq;
    logic        rd_eip0;               // (the read was of EIP0: the register's value)
    logic        rhi_q;

    // A register selector: {enable, high byte, address}
    function automatic logic [8:0] seldec(input logic [7:0] s);
        logic [2:0] g;
        if (s[7]) begin
            if (s[6:2] == 5'b11110)
                return {2'b11, 5'd0, s[1:0]};
            return {2'b10, s[6:0]};
        end
        case (s[6:4])
            3'd1: g = modrm_e[5:3];
            3'd2: g = modrm_e[2:0];
            3'd3: g = opcode[2:0];
            3'd4: g = sib_e[2:0];
            3'd5: g = sib_e[5:3];
            3'd6: return {2'b10, s[3:0], sidx};
            3'd7: return {2'b10, s[3:0], seg};
            default: return 9'd0;
        endcase
        if (w8 && s[6:4] <= 3'd3)
            return {1'b1, g[2], 5'd0, g[1:0]};
        return {2'b10, 4'd0, g};
    endfunction

    // (callea with a memory operand reads RM, the whole register, the
    // base of the address, whatever its own read: that is for a register
    // operand)
    wire ea_call = u_cond[6:0] == C_EAM || u_cond[6:0] == C_EAMT;
    wire ea_full = u_seq == SEQ_CALL && ea_call && modrm_e[7:6] != 2'd3;
    // ([reg], 32-bit, mode 0: no table, T = the register from the second
    // port, DS, on to the memory path at once)
    wire ea_fast = ea_full && as32 && modrm_e[7:6] == 2'd0 && modrm_e[2:1] != 2'b10;
    wire [8:0] rs = ea_full ? {6'b100000, modrm_e[2:0]} : seldec(u_rsel);
    wire [8:0] ws = seldec(u_wsel);
    wire [31:0] y;                          // ALU result
    // (a read forwarded past the ALU is one of the result's terms, y)
    wire [31:0] yw = y;
    wire [31:0] rf_wd = {yw[31:16], ws[7] ? yw[7:0] : yw[15:8], yw[7:0]};
    wire  [3:0] rf_be = w8 ? (ws[7] ? 4'b0010 : 4'b0001) : w16 ? 4'b0011 : 4'b1111;

    always_ff @(posedge clk) begin
        if (adv && rs[8]) begin
            rq <= rf[rs[6:0]];
            rhi_q <= rs[7];
            rd_eip0 <= rs[6:0] == 7'd46;
        end
        if (adv_w && ws[8] && !cmp_nowb) begin
            for (int i = 0; i < 4; i++)
                if (rf_be[i])
                    rf[ws[6:0]][8*i +: 8] <= rf_wd[8*i +: 8];
        end
    end

    // A second read port for the general registers: a copy in LUT RAM,
    // read at ModRM's reg field (Z wide) by calleat into T, the other
    // operand of a register-register operation at once
    (* ram_style = "distributed" *) logic [7:0] gpr0 [8], gpr1 [8], gpr2 [8], gpr3 [8];
    always_ff @(posedge clk) begin
        if (adv_w && ws[8] && !cmp_nowb && ws[6:3] == 4'd0) begin
            if (rf_be[0]) gpr0[ws[2:0]] <= rf_wd[7:0];
            if (rf_be[1]) gpr1[ws[2:0]] <= rf_wd[15:8];
            if (rf_be[2]) gpr2[ws[2:0]] <= rf_wd[23:16];
            if (rf_be[3]) gpr3[ws[2:0]] <= rf_wd[31:24];
        end
    end
    // (and LDTBASE: T = the SIB byte's base, as the byte is fetched)
    wire        g_full = ea_fast || u_misc == M_LDTBASE;
    wire  [2:0] greg = ea_fast ? modrm_e[2:0] : u_misc == M_LDTBASE ? sib_e[2:0] :
                       w8 ? {1'b0, modrm_e[4:3]} : modrm_e[5:3];
    wire [31:0] gval = {gpr3[greg], gpr2[greg], gpr1[greg], gpr0[greg]};
    wire [31:0] gq = g_full || !w8 ? gval : {24'd0, modrm_e[5] ? gval[15:8] : gval[7:0]};
`ifdef RF_CHECK
    // (simulation: the register file read and written at one address in
    // one clock, which a block RAM may answer differently)
    int rf_coll = 0;
    always @(posedge clk)
        if (adv && rs[8] && adv_w && ws[8] && !cmp_nowb && rs[6:0] == ws[6:0]) begin
            if (rf_coll < 20)
                $display("rf: read and write of %0d at once (uaddr %h)", ws[6:0], upc);
            rf_coll++;
        end
`endif

    // ---------------------------------------------------------------------
    // ALU

    // The operation, with those taken from the instruction resolved:
    // registered as E takes its microinstruction, from D's and the opcode
    // and ModRM bytes as they will be then (they change only as E advances)
    function automatic logic [4:0] opres(input logic [4:0] aop, input logic [7:0] opc,
                                         input logic [7:0] mrm);
        case (aop)
            ALU_OPALU: return {2'b00, opc[5:3]};
            ALU_OPGRP: return {2'b00, mrm[5:3]};
            ALU_OPSH:  return {2'b11, mrm[5:3]};
            default:   return aop;
        endcase
    endfunction
    logic [4:0] op;
    wire        fuse;                   // (below)
    wire  [7:0] opcode_n = adv && (u_cap == CAP_LDOP || fuse) ? fbyte : opcode;
    wire  [7:0] modrm_n = adv && u_cap == CAP_LDMODRM ? fbyte : modrm;
    always_ff @(posedge clk)
        if (e_take)
            op <= opres(d_aop, opcode_n, modrm_n);
`ifdef VERILATOR
    always @(posedge clk)
        if (ve && op != opres(u_aop, opcode, modrm))
            $display("check: op registered %0d, decoded %0d (uaddr %h)", op, opres(u_aop, opcode, modrm), upc);
`endif

    // An operation from the instruction that is CMP writes no register
    wire cmp_nowb = (u_aop == ALU_OPALU || u_aop == ALU_OPGRP) && op == ALU_CMP;

    wire [2:0] zbytes = zw == 2'd0 ? 3'd1 : zw == 2'd1 ? 3'd2 : 3'd4;
    // (PUSHPREP, LDTSP: T = the stack pointer as SS's B bit has it, less
    // the operand's bytes for a push; SS for the access)
    wire [31:0] sp_full = {gpr3[3'd4], gpr2[3'd4], gpr1[3'd4], gpr0[3'd4]};
    wire [31:0] sp_dec = sp_full - (u_misc == M_PUSHPREP ? {29'd0, zbytes} : 32'd0);
    wire [31:0] sp_t = ssb ? sp_dec : {16'd0, sp_dec[15:0]};

    // The bytes a fetch takes, zero- or sign-extended: into MDR, and the
    // ALU's A operand MDR in the fetching microinstruction itself (a
    // displacement added in the clock that fetches it; B's MDR stays the
    // old value)
    logic [31:0] fval;
    always_comb
        for (int i = 0; i < 4; i++)
            fval[8*i +: 8] = 2'(i) <= mlast ? pq(3'(fp[2:0] + 3'(i))) :
                             u_mem == MEM_FETCHS ? {8{fbyte[7]}} : 8'h00;

    // The operands (the constant K taken from D's microinstruction: kd, a
    // register in E)
    // (selected by one-hot selects decoded in D: an AND-OR)
    wire        f_ok = fve;
    wire [31:0] fv = f_ok ? fval_e : fval_r;
    always_ff @(posedge clk) begin
        fval_r <= fval;
        f_late <= ve && is_fetch && avail > {2'b00, mlast} && !e_take;
    end
    // R is kept apart: it comes from the register file's block RAM, late
    // (its clock to out some 2.3 ns), the other terms and every select from
    // registers. R joins each operand in its last LUT (rterm: the word read,
    // or AH-BH in the low byte); EIP0 (rd_eip0) is an early term of its own.
    // (those selects registered whole: {EIP0, R's high byte, R}, from
    // what as_e, bs_e, rd_eip0 and rhi_q will be)
    logic [2:0] sel_ra, sel_rb;
    wire        as0_n = e_take ? as_d[0] : as_e[0];
    wire        bs0_n = e_take ? bs_d[0] : bs_e[0];
    wire        re_n = adv && rs[8] ? rs[6:0] == 7'd46 : rd_eip0;
    wire        rh_n = adv && rs[8] ? rs[7] : rhi_q;
    // (and B's own, for the adder: R scaled (ADDSC; one of four, none for
    // no index), its high byte, inverted (a subtraction))
    logic [3:0] rsc_q;
    logic       rhib_q, isub_q;
    wire  [4:0] op_nx = e_take ? opres(d_aop, opcode_n, modrm_n) : op;
    wire  [7:0] sib_nx = adv && u_cap == CAP_LDSIB ? fbyte : sib;
    wire        addsc_nx = op_nx == ALU_ADDSC;
    wire        rb_nx = bs0_n && !re_n;
    always_ff @(posedge clk) begin
        sel_ra <= {as0_n && re_n, as0_n && !re_n && rh_n, as0_n && !re_n};
        sel_rb <= {bs0_n && re_n, bs0_n && !re_n && rh_n, bs0_n && !re_n};
        rsc_q <= {4{rb_nx && !(addsc_nx && sib_nx[5:3] == 3'd4)}} &
                 (addsc_nx ? 4'b0001 << sib_nx[7:6] : 4'b0001);
        rhib_q <= rb_nx && rh_n && !addsc_nx;
        isub_q <= op_nx == ALU_SUB || op_nx == ALU_SBB || op_nx == ALU_CMP || op_nx == ALU_DIVSTEP;
    end
`ifdef VERILATOR
    always @(posedge clk)
        if (ve && (sel_ra != {as_e[0] && rd_eip0, as_e[0] && !rd_eip0 && rhi_q, as_e[0] && !rd_eip0} ||
                   sel_rb != {bs_e[0] && rd_eip0, bs_e[0] && !rd_eip0 && rhi_q, bs_e[0] && !rd_eip0}))
            $display("check: R's registered selects wrong (uaddr %h)", upc);
`endif
    wire        r_a = sel_ra[0], r_b = sel_rb[0];
    // (sel: R; hi: its high byte in the low byte)
    function automatic logic [31:0] rterm(input logic [31:0] q, input logic sel, input logic hi);
        return {q[31:8] & {24{sel}}, (q[7:0] & {8{sel && !hi}}) | (q[15:8] & {8{hi}})};
    endfunction
    wire [31:0] a_k /* synthesis syn_keep=1 */ =
                    ({32{sel_ra[2]}} & eip0) | ({32{as_e[1]}} & t) | ({32{as_e[2]}} & mdr) |
                    ({32{as_e[3]}} & fv) | ({32{as_e[4]}} & fp) | ({32{as_e[5]}} & flags_w) |
                    ({32{as_e[6]}} & addr) | ({32{as_e[7]}} & cr0_w);
    wire [31:0] b_k /* synthesis syn_keep=1 */ =
                    ({32{sel_rb[2]}} & eip0) | ({32{bs_e[1]}} & t) | ({32{bs_e[2]}} & mdr) |
                    ({32{bs_e[3]}} & ke) | ({32{bs_e[4]}} & (os32 ? 32'd4 : 32'd2)) |
                    ({32{bs_e[5]}} & {29'd0, zbytes}) |
                    ({32{bs_e[6]}} & (df ? -{29'd0, zbytes} : {29'd0, zbytes})) |
                    {31'd0, bs_e[7]};
    wire [31:0] a = a_k | rterm(rq, r_a, sel_ra[1]);
    wire [31:0] b = b_k | rterm(rq, r_b, sel_rb[1]);

    // The most significant bit of a value at the width
    function automatic logic msb(input logic [31:0] v);
        return w8 ? v[7] : w16 ? v[15] : v[31];
    endfunction

    wire is_sub  = op == ALU_SUB || op == ALU_SBB || op == ALU_CMP || op == ALU_DIVSTEP;
    wire mdr_msb = msb(mdr);
    // (DIVSTEP: A shifted in from MDR; its A is T, never R: R's term off)
    wire        divst = op == ALU_DIVSTEP;
    wire [31:0] a_k2 /* synthesis syn_keep=1 */ = divst ? {a_k[30:0], mdr_msb} : a_k;
    wire [31:0] a2 = a_k2 | rterm(rq, r_a && !divst, sel_ra[1] && !divst);
    // (ADDSC: B scaled by the SIB byte's factor, for an address's index)
    // (no index, 4: nothing; the 386's scaled base, the quirk, is the
    // microcode's); subtraction: B inverted. R's terms, one a scale, with
    // their selects early; the inversion in the same last LUT.
    wire        addsc = op == ALU_ADDSC;
    wire        noidx = addsc && sib[5:3] == 3'd4;
    // (ADDSC's B is R, the microcode's only use: its other terms are 0)
    wire [31:0] b_k2 = b_k;
`ifdef VERILATOR
    always @(posedge clk)
        if (ve && addsc && b_k != 32'd0)
            $display("check: ADDSC with B not R (uaddr %h)", upc);
`endif
    wire  [3:0] r_sc = rsc_q;
`ifdef VERILATOR
    always @(posedge clk)
        if (ve && (rsc_q != ({4{r_b && !noidx}} & (addsc ? 4'b0001 << sib[7:6] : 4'b0001)) ||
                   rhib_q != (sel_rb[1] && !addsc) || isub_q != is_sub))
            $display("check: B's registered selects wrong (uaddr %h)", upc);
`endif
    wire [31:0] b2 = (b_k2 | rterm(rq, r_sc[0], rhib_q) | ({32{r_sc[1]}} & {rq[30:0], 1'b0}) |
                      ({32{r_sc[2]}} & {rq[29:0], 2'b00}) | ({32{r_sc[3]}} & {rq[28:0], 3'b000})) ^
                     {32{isub_q}};
    wire        cin = op == ALU_ADC ? cf : op == ALU_SBB ? ~cf :
                      (op == ALU_SUB || op == ALU_CMP || op == ALU_DIVSTEP);
    wire [32:0] sum = {1'b0, a2} + {1'b0, b2} + {32'd0, cin};
    wire        c8 = sum[8] ^ a2[8] ^ b2[8];
    wire        c16 = sum[16] ^ a2[16] ^ b2[16];
    wire        cw = w8 ? c8 : w16 ? c16 : sum[32];
    wire        add_of = (msb(a2) == msb(b2)) && (msb(sum[31:0]) != msb(a2));
    wire        add_af = a2[4] ^ b[4] ^ sum[4];

    // A shift by one bit (RCL, RCR loops; the microcode's own shifts;
    // division steps)
    logic ins_l, ins_r;
    always_comb begin
        case (op)
            ALU_ROL: ins_l = msb(a);
            ALU_RCL: ins_l = cf;
            ALU_DIVSTEP: ins_l = mdr_msb;
            default: ins_l = 1'b0;
        endcase
        case (op)
            ALU_ROR: ins_r = a[0];
            ALU_RCR: ins_r = cf;
            ALU_SAR: ins_r = msb(a);
            default: ins_r = 1'b0;
        endcase
    end
    wire [31:0] shl = {a[30:0], ins_l};
    wire [31:0] shr = {w32 ? ins_r : 1'b0, a[31:17], w16 ? ins_r : a[16], a[15:9],
                       w8 ? ins_r : a[8], a[7:1]};
    wire is_left = op == ALU_ROL || op == ALU_RCL || op == ALU_SHL || op == ALU_SAL;
    wire sh_out = is_left ? msb(a) : a[0];
    wire div_q  = msb(a) | cw;              // the quotient bit of a division step

    // The barrel shifter: ROL ROR SHL SHR SAR (BSH, the operation from
    // ModRM's reg) by CNT (1-31), with one 32-bit rotator: right by CNT
    // (left: by 32-CNT), the operand replicated to 32 bits for rotates (so
    // that 8 and 16-bit rotates come out right), zero- or sign-extended for
    // shifts, whose wrapped bits a mask then clears or fills. SHLD and SHRD
    // are two steps: BSHLD/BSHRD without a B operand shift the destination
    // (SHL, SHR); with B (= that result) they merge the source, rotated, into
    // it (a 16-bit one by more than 16 then gives what a 386 does).
    wire bsh_dbl = op == ALU_BSHLD || op == ALU_BSHRD;
    wire bmrg = bsh_dbl && u_bsrc == BS_T;
    wire [2:0] bop = op == ALU_BSHLD ? 3'd4 : op == ALU_BSHRD ? 3'd5 : modrm[5:3];
    wire bsh_l = bop == 3'd0 || bop == 3'd4 || bop == 3'd6;
    wire brot = bop[2:1] == 2'b00 || bmrg;
    wire [31:0] bxz = a & wmask;
    wire [31:0] bxs = w8 ? {{24{a[7]}}, a[7:0]} : w16 ? {{16{a[15]}}, a[15:0]} : a;
    wire [31:0] brep = w8 ? {4{a[7:0]}} : w16 ? {2{a[15:0]}} : a;
    wire [31:0] bx = brot ? brep : bop == 3'd7 ? bxs : bxz;
    // (a byte SHL or SHR by 16 or 24 is by 8 on the 386: the same result, CF
    // as by 8; the microcode no longer sets the count for it)
    wire        bquirk = op == ALU_BSH && zw == 2'd0 && (cnt == 6'd16 || cnt == 6'd24) &&
                         (modrm[5:4] == 2'b10 || modrm[5:3] == 3'd6);
    wire  [5:0] ecnt = bquirk ? 6'd8 : cnt;
    wire  [4:0] bamt = bsh_l ? 5'd0 - ecnt[4:0] : ecnt[4:0];
    wire [31:0] brot_v = (bx >> bamt) | (bx << (6'd32 - {1'b0, bamt}));
    // th[i] = i >= CNT; its reverse = bits 31-CNT..0
    logic [31:0] th, thr;
    always_comb
        for (int i = 0; i < 32; i++) begin
            th[i] = 5'(i) >= ecnt[4:0];
            thr[31 - i] = th[i];
        end
    // SHRD's bits from the destination: the low (width - CNT)
    wire [31:0] mrd = w8 ? 32'(thr >> 24) : w16 ? 32'(thr >> 16) : thr;
    logic [31:0] bres;
    always_comb begin
        if (bmrg)
            bres = op == ALU_BSHLD ? (brot_v & ~th) | (b & th) : (brot_v & ~mrd) | (b & mrd);
        else case (bop)
            3'd0, 3'd1: bres = brot_v;
            3'd5:       bres = brot_v & thr;
            3'd7:       bres = (brot_v & thr) | ({32{msb(a)}} & ~thr);
            default:    bres = brot_v & th;
        endcase
    end
    wire bres_msb = msb(bres);
    // CF: the last bit out; for a merge, only a 16-bit one by more than 16
    // (when the source's bits are the last out)
    wire bcf = bsh_l ? (w8 ? brot_v[8] : w16 ? brot_v[16] : brot_v[0]) : brot_v[31];
    wire bmrg_cf = w16 && cnt[4] && cnt[3:0] != 4'd0;
    logic bof;
    always_comb begin
        case (bop)
            3'd1:    bof = bres_msb ^ (w8 ? bres[6] : w16 ? bres[14] : bres[30]);
            3'd5:    bof = cnt[4:0] == 5'd1 && msb(a);
            3'd7:    bof = 1'b0;
            default: bof = bres_msb ^ bcf;
        endcase
    end
    wire is_bsh = op == ALU_BSH || bsh_dbl;

    // The multiplier (a DSP block): MULU/MULS take the operands at the
    // width, the product is there two clocks later (PLO, PHI)
    logic signed [32:0] ma, mb;
    logic [63:0] prod;
    wire msgn = u_misc == M_MULS;
    wire [32:0] mxa = w8 ? {{25{msgn & a[7]}}, a[7:0]} : w16 ? {{17{msgn & a[15]}}, a[15:0]}
                         : {msgn & a[31], a};
    wire [32:0] mxb = w8 ? {{25{msgn & b[7]}}, b[7:0]} : w16 ? {{17{msgn & b[15]}}, b[15:0]}
                         : {msgn & b[31], b};
    always_ff @(posedge clk) begin
        if (adv && (u_misc == M_MULU || u_misc == M_MULS)) begin
            ma <= mxa;
            mb <= mxb;
        end
        prod <= 64'(ma * mb);
    end

    // (the result by the operation's class, each a term of an AND-OR: the
    // classes come from the operation early, the sum last)
    wire c_sum = op == ALU_ADD || op == ALU_ADC || op == ALU_SUB || op == ALU_SBB ||
                 op == ALU_CMP || op == ALU_ADDSC || (op == ALU_DIVSTEP && div_q);
    wire c_bsh = op == ALU_BSH || op == ALU_BSHLD || op == ALU_BSHRD;
    wire c_sh  = op[4:3] == 2'b11 || (op == ALU_DIVSTEP && !div_q);
    logic [31:0] yo;                    // the other results
    always_comb begin
        case (op)
            ALU_OR:    yo = a | b;
            ALU_AND:   yo = a & b;
            ALU_XOR:   yo = a ^ b;
            ALU_ANDN:  yo = a & ~b;
            ALU_PASSA: yo = a;
            ALU_PASSB: yo = b;
            ALU_SXB:   yo = {{24{b[7]}}, b[7:0]};
            ALU_SXW:   yo = {{16{b[15]}}, b[15:0]};
            ALU_PWA:   yo = u_bsrc == 3'd2 ? tla :
                            {a[31:12], u_bsrc[0] ? tla[21:12] : tla[31:22], 2'b00};
            ALU_PLO:   yo = prod[31:0];
            ALU_PHI:   yo = w8 ? {24'd0, prod[15:8]} : w16 ? {16'd0, prod[31:16]} : prod[63:32];
            default:   yo = 32'd0;
        endcase
    end
    // (a read forwarded to its register, rd_fwd: its data instead, the
    // operation's result being unused)
    wire [31:0] rdv = u_aop == ALU_SXB ? {{24{mdr_rd[7]}}, mdr_rd[7:0]} :
                      u_aop == ALU_SXW ? {{16{mdr_rd[15]}}, mdr_rd[15:0]} : mdr_rd;
    // (the sum and the barrel shift, the latest, join the rest in the last
    // LUT, with their selects, by the width's bytes, early)
    // (DIVSTEP: the sum or A shifted, by the quotient bit, from the
    // carry: a term of its own, that choice in the last LUT)
    wire [31:0] y_rest /* synthesis syn_keep=1 */ =
                    (({32{op[4:3] == 2'b11 && !rd_fwd}} & (is_left ? shl : shr)) |
                     ({32{!rd_fwd}} & yo) | ({32{rd_fwd}} & rdv)) & wmask;
    wire        c_sumd = c_sum && op != ALU_DIVSTEP;
    wire [31:0] s_sum = {32{c_sumd && !rd_fwd}} & wmask;
    wire [31:0] s_bsh = {32{c_bsh && !rd_fwd}} & wmask;
    wire [31:0] s_div = {32{op == ALU_DIVSTEP && !rd_fwd}} & wmask;
    assign y = y_rest | (s_sum & sum[31:0]) | (s_bsh & bres) |
               (s_div & (div_q ? sum[31:0] : shl));

    // Flags of the result
    wire is_arith = op == ALU_ADD || op == ALU_ADC || op == ALU_SUB || op == ALU_SBB ||
                    op == ALU_CMP;
    wire is_logic = op == ALU_OR || op == ALU_AND || op == ALU_XOR || op == ALU_ANDN;
    wire is_rot   = op == ALU_ROL || op == ALU_ROR || op == ALU_RCL || op == ALU_RCR ||
                    (op == ALU_BSH && bop[2:1] == 2'b00);
    wire is_shift = op[4:3] == 2'b11 || is_bsh;
    wire y_msb = msb(y);
    // (a shift's result as y has it, for OF without the result's
    // multiplexer: the shifter's, or a forwarded read's)
    wire [31:0] ysf = rd_fwd ? rdv : (is_left || op == ALU_DIVSTEP ? shl : shr);
    // (zero per byte of the unmasked result, then by the width; a sum's
    // from its operands, without the carry chain: a2 + b2 + cin is 0 where
    // each bit's a2 ^ b2 is the carry in, the bit below's a2 | b2)
    wire [31:0] ze = ~((a2 ^ b2) ^ {a2[30:0] | b2[30:0], cin});
    wire [31:0] yns = ({32{c_bsh}} & bres) | ({32{c_sh}} & (is_left || op == ALU_DIVSTEP ? shl : shr)) | yo;
    wire z0 = c_sum ? &ze[7:0] : yns[7:0] == 8'd0;
    wire z1 = c_sum ? &ze[15:8] : yns[15:8] == 8'd0;
    wire z23 = c_sum ? &ze[31:16] : yns[31:16] == 16'd0;
    wire y_zf = w8 ? z0 : w16 ? z0 && z1 : z0 && z1 && z23;
    wire y_pf = ~^y[7:0];
    logic y_cf, y_of;
    always_comb begin
        y_cf = 1'b0;
        y_of = 1'b0;
        if (is_arith) begin
            y_cf = is_sub ? ~cw : cw;
            y_of = add_of;
        end else if (is_bsh) begin
            y_cf = bcf;
            y_of = bof;
        end else if (is_shift) begin
            y_cf = sh_out;
            case (op)
                ALU_ROL, ALU_RCL, ALU_SHL, ALU_SAL: y_of = msb(ysf) ^ sh_out;
                ALU_ROR, ALU_RCR: y_of = msb(ysf) ^ (w8 ? ysf[6] : w16 ? ysf[14] : ysf[30]);
                ALU_SHR: y_of = msb(a);
                default: y_of = 1'b0;
            endcase
        end
    end
    // (a barrel shift by a count of 0 leaves the flags)
    wire bsh0   = is_bsh && ecnt[4:0] == 5'd0;
    wire we_szp = u_flg == 2'd1 || u_flg == 2'd2 ? (!is_rot && !bsh0) : 1'b0;
    wire we_cf  = (u_flg == 2'd1 || u_flg == 2'd3) && (is_arith || is_logic || is_shift) &&
                  (!bmrg || bmrg_cf) && !bsh0;
    wire we_of  = (u_flg == 2'd1 || u_flg == 2'd2) && (is_arith || is_logic || is_shift) && !bsh0;
    wire we_af  = (u_flg == 2'd1 || u_flg == 2'd2) && (is_arith || is_logic);

    // Segment accesses (CHKR, CHKW: at SEG:T): the segment bases and limits
    // are shadowed from the register file in LUT RAM (written with it), so
    // the linear address and the limit check need no microinstructions
    logic [31:0] sbase [8], slim [8];
    always_ff @(posedge clk) begin
        if (adv_w && ws[8] && ws[6:3] == 4'd2)
            sbase[ws[2:0]] <= rf_wd;
        if (adv_w && ws[8] && ws[6:3] == 4'd3)
            slim[ws[2:0]] <= rf_wd;
    end
    wire [31:0] seg_la = sbase[seg] + t;
    // (the selectors and the vector, shadowed the same way for dbg_*)
    logic [15:0] ssel [4];
    always_ff @(posedge clk) begin
        if (adv_w && ws[8] && ws[6:2] == 5'b00010 && rf_be[0])
            ssel[ws[1:0]] <= rf_wd[15:0];
        if (adv_w && ws[8] && ws[6:0] == 7'd79)
            dbg_vec <= rf_wd[7:0];
    end
    assign dbg_sel = {ssel[3], ssel[2], ssel[1], ssel[0]};

    // The exception being delivered (FAULTSET, at the fault: VEC is the new
    // one), until the next instruction begins: 0 none, 1 benign, 2
    // contributory, 3 a page fault; df_dlv: a double fault
    function automatic logic [1:0] fclass(input logic [7:0] v);
        if (v == 8'd0 || (v >= 8'd10 && v <= 8'd13))
            return 2'd2;
        if (v == 8'd14)
            return 2'd3;
        return 2'd1;
    endfunction
    logic [1:0] fcls;
    logic       df_dlv;
    wire  [1:0] ncls = fclass(dbg_vec);
    always_ff @(posedge clk) begin
        if (adv && u_misc == M_FAULTSET) begin
            fcls <= ncls;
            df_dlv <= dbg_vec == 8'd8;
        end else if (newinst) begin
            fcls <= 2'd0;
            df_dlv <= 1'b0;
        end
        if (rst) begin
            fcls <= 2'd0;
            df_dlv <= 1'b0;
        end
    end
    assign shutdown = adv && u_misc == M_SHUTDOWN;
    // CHKJ: T, a new EIP, within CS's limit (#GP)
    wire        chk_j = u_misc == M_CHKJ;
    // (above the limit, or below the base: base + EIP wrapped past 4G)
    wire [32:0] fp_ld = {1'b0, flim} - {1'b0, fp};
    wire [32:0] fp_bd = {1'b0, fp} - {1'b0, sbase[1]};
    wire        fp_over = fp_ld[32] || fp_bd[32];
    wire  [1:0] mlast_c = chk_j ? 2'd0 : mlast;
    // (the limit read at seg, and at CS apart: the read waits for no decode)
    wire [31:0] slim_s = slim[seg], slim_cs = slim[1];
    wire [32:0] lim_d = {1'b0, chk_j ? slim_cs : slim_s} - {1'b0, t};
    // The access of msz+1 bytes faults if the offset is above the limit or
    // within msz below it
    wire lim_fault = lim_d[32] ||
                     (lim_d[31:2] == 30'd0 && ((mlast_c == 2'd1 && lim_d[1:0] == 2'd0) ||
                                               (mlast_c == 2'd3 && lim_d[1:0] != 2'd3)));
    // An expand-down segment: the offset must be above the limit, the
    // access not beyond FFFF (FFFFFFFF if big)
    wire [3:0] sa = seg[2:1] == 2'b11 ? 4'b0011 : satt[seg];
    wire       ed_over = t[15:2] == 14'h3fff && ({1'b0, t[1:0]} + {1'b0, mlast}) > 3'd3;
    wire       ed_fault = !lim_d[32] || (sa[3] ? (t[31:16] == 16'hffff && ed_over)
                                               : (t[31:16] != 16'd0 || ed_over));
    wire chk_lim   = u_misc == M_CHKR || u_misc == M_CHKW;
    wire chk_fault = (chk_lim && (sa[2] ? ed_fault : lim_fault)) ||
                     // (the type only in protected mode: in real mode a
                     // segment's cached attributes, e.g. CS's from a code
                     // descriptor before a return to real mode, do not stop
                     // a write, as on the 386)
                     (pe && u_misc == M_CHKR && !sa[0]) ||
                     (pe && (u_misc == M_CHKW || u_misc == M_CHKWA) && !sa[1]) ||
                     (chk_j && lim_fault) ||
                     // CHKFP: FP (a transfer's target, written already) within
                     // CS's limit, as a linear address: #GP
                     (u_misc == M_CHKFP && fp_over);

    // ---------------------------------------------------------------------
    // Conditions

    logic cc;
    always_comb begin
        case (opcode[3:1])
            3'd0: cc = of;
            3'd1: cc = cf;
            3'd2: cc = zf;
            3'd3: cc = cf | zf;
            3'd4: cc = sf;
            3'd5: cc = pf;
            3'd6: cc = sf ^ of;
            default: cc = zf | (sf ^ of);
        endcase
        cc = cc ^ opcode[0];
    end

    // Interrupts at an instruction's end: the single-step trap (TF when it
    // began), NMI (masked until an IRET once taken), INTR
    logic tft, nmi_q, nmi_pend, nmi_mask;
    wire nmi_p    = nmi_pend && !nmi_mask;
    wire irq_pend = (intr && ifl && !inh) || nmi_p || tft;

    // The conditions on the ALU's result, on a short path of their own (not
    // through the result's multiplexer, nor the barrel shifter), for the
    // operations the microcode uses with them (tools/uasm.py checks): AZ
    // with SUB (an equality: no carry chain), PASS, AND, SHL; AC with SUB,
    // SHL, SHR; AS with SUB, PASS, AND; ALT with SUB
    wire        f_sub = u_aop == ALU_SUB;
    wire [31:0] f_zv  = f_sub ? a ^ b : u_aop == ALU_AND ? a & b :
                        u_aop == ALU_PASSB ? b : u_aop == ALU_SHL ? {a[30:0], 1'b0} : a;
    wire        f_az  = (f_zv & wmask) == 32'd0;
    wire        f_as  = f_sub ? msb(sum[31:0]) : msb(f_zv);
    wire        f_ac  = f_sub ? ~cw : u_aop == ALU_SHL ? msb(a) : a[0];
    wire        f_alt = msb(sum[31:0]) ^ add_of;
    wire        c_alu = u_cond[6:0] == C_AZ || u_cond[6:0] == C_AC || u_cond[6:0] == C_AS ||
                        u_cond[6:0] == C_ALT;
    wire        cv_alu = u_cond[6:0] == C_AZ ? f_az : u_cond[6:0] == C_AC ? f_ac :
                         u_cond[6:0] == C_AS ? f_as : f_alt;

    logic cv;
    always_comb begin
        case (u_cond[6:0])
            C_TRUE:     cv = 1'b1;
            C_CC:       cv = cc;
            C_MOD3:     cv = modrm_e[7:6] == 2'd3;
            C_OS32:     cv = os32;
            C_REP:      cv = rep[1];
            C_CNTZ:     cv = cnt == 6'd0;
            C_CNT1:     cv = cnt == 6'd1;
            C_FCF:      cv = cf;
            C_FZF:      cv = zf;
            C_FAF:      cv = af;
            C_FOF:      cv = of;
            C_PE:       cv = pe;
            C_VM:       cv = vm;
            C_CPL0:     cv = cpl == 2'd0;
            C_IOPLOK:   cv = cpl <= iopl;
            C_REPSTOP:  cv = rep[1] && (rep[0] ^ zf);
            C_IDX4:     cv = sib[5:3] == 3'd4;
            C_BASENONE: cv = sib[2:0] == 3'd5 && modrm[7:6] == 2'd0;
            C_IRQ:      cv = irq_pend;
            C_TNIB9:    cv = t[3:0] > 4'd9;
            C_T99:      cv = t[7:0] > 8'h99;
            C_W8:       cv = zw == 2'd0;
            C_BASESS:   cv = sib[2:0] == 3'd4 || (sib[2:0] == 3'd5 && modrm[7:6] != 2'd0);
            C_LOCK:     cv = lock;
            C_REG0:     cv = modrm[5:3] == 3'd0;
            C_SEGSS:    cv = seg == 3'd2;
            C_SRBAD:    cv = modrm[5:3] > 3'd5;
            C_SRLDBAD:  cv = modrm[5:3] > 3'd5 || modrm[5:3] == 3'd1;
            C_REGCS:    cv = sidx == 3'd1;
            C_REGSS:    cv = sidx == 3'd2;
            C_REGCMP:   cv = modrm[5:3] == 3'd7;
            C_LKCMP:    cv = lock && modrm_e[5:3] == 3'd7;
            C_SPSV:     cv = spsv;
            C_LZ:       cv = lz;
            // Descriptors: the access byte in T, a selector in MDR
            C_T1:       cv = t[1];
            C_T2:       cv = t[2];
            C_T3:       cv = t[3];
            C_T4:       cv = t[4];
            C_T7:       cv = t[7];
            C_T0B:      cv = t[0];
            C_DPLLTCPL: cv = t[6:5] < cpl;
            C_DPLLTRPL: cv = t[6:5] < mdr[1:0];
            C_DPLNECPL: cv = t[6:5] != cpl;
            C_DPLGTCPL: cv = t[6:5] > cpl;
            C_RPLNECPL: cv = mdr[1:0] != cpl;
            C_RPLGTCPL: cv = mdr[1:0] > cpl;
            C_REGB0:    cv = modrm[3];
            C_RPLLTCPL: cv = mdr[1:0] < cpl;
            C_DPLGTRPL: cv = t[6:5] > mdr[1:0];
            C_OP0:      cv = opcode[0];
            C_TU:       cv = tu;
            C_TW:       cv = tw;
            C_ADDR20:   cv = addr[20];
            C_W32:      cv = zw == 2'd2;
            C_TFT:      cv = tft;
            C_NMIP:     cv = nmi_p;
            C_FNT:      cv = nt;
            C_PG:       cv = pg;
            C_REGRC:    cv = modrm[5:4] == 2'b01;
            C_MOD3NL:   cv = modrm_e[7:6] == 2'd3 && !lock;
            C_LKBAD1:   cv = lock && (modrm_e[7:6] == 2'd3 || modrm_e[5:3] == 3'd7);
            // (no coprocessor: ESC faults #NM with EM or TS set, WAIT with TS and MP)
            C_EMTS:     cv = em || ts;
            C_TSMP:     cv = ts && mp;
            // Double faults: a contributory fault (0, 10-13) while delivering
            // one, or a contributory fault or page fault while delivering a
            // page fault, becomes #DF; any fault while delivering #DF is a
            // shutdown
            C_DFLT:     cv = (fcls == 2'd2 && ncls == 2'd2) ||
                             (fcls == 2'd3 && ncls != 2'd1);
            C_SHUT:     cv = df_dlv;
            C_SWEA:     cv = 1'b1;
            C_EAM, C_EAMT: cv = modrm_e[7:6] != 2'd3 || lock;  // (LOCK on a register: the table's #UD)
            C_MOD0:     cv = modrm[7:6] == 2'd0;
            C_MOD0B:    cv = modrm[7:6] == 2'd0 && sib[2:0] != 3'd5 && !sib_q;
            // A byte SHL/SHR by 16 or 24 sets CF as by 8 (a 386 quirk)
            C_SHFQUIRK: cv = zw == 2'd0 && (cnt == 6'd16 || cnt == 6'd24) &&
                             (modrm[5:4] == 2'b10 || modrm[5:3] == 3'd6);
            default:    cv = 1'b0;
        endcase
    end
    // A constant (B = K) overlays the condition: then always true
    wire u_ku = u_bsrc == BS_K;
    // (a subtraction's carry, sign or less-than (AC, AS, ALT after SUB)
    // comes through the adder's carry chain: such a microinstruction takes a
    // second clock, its condition from a register (ct_slow), so that the
    // adder is not on the way to the next microaddress)
    wire slow = c_alu && u_cond[6:0] != C_AZ && u_aop == ALU_SUB;
    logic slow_done, ct_slow;
    always_ff @(posedge clk) begin
        ct_slow <= cv_alu;
        slow_done <= ve && slow && !adv && !rst;
    end
    // (the fast ones without the sum at all: a zero test, or a shift's,
    // PASS's or AND's carry or sign)
    wire cv_fast = u_cond[6:0] == C_AZ ? f_az :
                   u_cond[6:0] == C_AC ? (u_aop == ALU_SHL ? msb(a) : a[0]) : msb(f_zv);
    wire ct = u_ku || ((c_alu ? (slow ? ct_slow : cv_fast) : cv) ^ u_cond[7]);

    // ---------------------------------------------------------------------
    // Next microaddress

    // LOCK as the dispatching microinstruction leaves it (it may be the
    // fetch, which clears it, or the LOCK prefix)
    wire lock_n = u_misc == M_PFX_LOCK || (lock && u_misc != M_NEWINST);
    logic [11:0] ustk [3];
    wire  [11:0] upc1 = upc + 12'd1;
    logic  [5:0] mwbits;
    always_comb begin
        case (u_cond[2:0])
            MW_REG:  mwbits = {3'd0, modrm_e[5:3]};
            MW_EA:   mwbits = {as32, modrm_e[7:6], modrm_e[2:0]};
            MW_SS:   mwbits = {4'd0, sib[7:6]};
            MW_REG4: mwbits = {1'b0, modrm_e[5:3], 2'b00};    // (4 microinstructions each)
            MW_WSZ:  mwbits = {4'd0, zw};
            MW_MOD:  mwbits = {4'd0, modrm_e[7:6]};
            MW_RM:   mwbits = {3'd0, modrm_e[2:0]};
            // (SIB: the mode, 3 for no base; 4-7 no index with a scale)
            default: mwbits = {3'd0, sib_q, sib[2:0] == 3'd5 && modrm[7:6] == 2'd0 ? 2'd3 : modrm[7:6]};
        endcase
    end

    // The target (tgt) if the sequencing goes elsewhere (takes): with the
    // fall-through, compared with D's microinstruction before the condition
    // (ct, from the ALU) chooses, so that the choice is all that is left
    logic [11:0] tgt;
    logic        takes;
    always_comb begin
        tgt = upc1;
        takes = ct;
        case (u_seq)
            SEQ_JMP:  tgt = u_addr;
            // (callsw EA: into the 64-entry table at the addressing mode)
            SEQ_CALL: tgt = ea_fast ? upc + 12'd2 : u_cond[6:0] == C_SWEA || ea_call ?
                            u_addr | {6'd0, as32, modrm_e[7:6], modrm_e[2:0]} : u_addr;
            SEQ_RET:  tgt = ustk[0];
            SEQ_END:  tgt = irq_pend ? U_IRQ : !fuse_ok ? U_FETCH : opt_q[11:0];
            SEQ_MW:   begin tgt = u_addr | {6'd0, mwbits}; takes = 1'b1; end
            SEQ_DISP: begin tgt = (lock_n && !opt_q[12]) ? U_UD : opt_q[11:0]; takes = 1'b1; end
            SEQ_TRET: begin tgt = tret; takes = 1'b1; end
            default:  takes = 1'b0;
        endcase
    end
    wire [11:0] fvec = utrap ? U_TLBMISS : code_fault ? U_GPFAULT :
                       chk_j || u_misc == M_CHKFP ? U_GPFAULT : U_LIMFAULT;
    wire        flt  = chk_fault || code_fault || utrap;
    // A fault or trap goes to its handler two clocks later, from registers
    // (flt_r, fvec_r), off the ROM's address: E takes D's microinstruction
    // as nothing in its clock, and the one D reads then
    logic [11:0] fvec_r;
    assign flt_now = ve && flt;
    always_ff @(posedge clk) begin
        flt_r <= !rst && flt_now;
        if (flt_now)
            fvec_r <= fvec;
    end
    wire        mis_t = tgt != upcd, mis_n = upc1 != upcd;
    // The ROM's address, which matters only when E takes D's: E's
    // condition, from the ALU, chooses last, and whether E advances, from
    // the bus, not at all
    // (built so: the address if the sequencing goes elsewhere, ua_t, and
    // if it falls through or always goes, ua_1; then the condition's
    // choice, and that from the ALU's fast conditions (cv_fast, late) in
    // the last LUT: an address for each of its values, kept apart)
    wire        seq_c = u_seq == SEQ_JMP || u_seq == SEQ_CALL || u_seq == SEQ_RET ||
                        u_seq == SEQ_END;
    wire        seq_1 = u_seq == SEQ_MW || u_seq == SEQ_DISP || u_seq == SEQ_TRET;
    wire [11:0] ua_t = rst ? U_RESET : flt_r ? fvec_r : !ve ? npd : mis_t ? tgt : npd;
    wire [11:0] ua_f = rst ? U_RESET : flt_r ? fvec_r : !ve ? npd : mis_n ? upc1 : npd;
    wire [11:0] ua_1 = seq_1 ? ua_t : ua_f;
    // (ct = fast ? cv_fast ^ inverted : ct_e)
    wire        ct_fast = !u_ku && c_alu && !slow;
    wire        ct_e = u_ku || ((c_alu ? ct_slow : cv) ^ u_cond[7]);
    wire [11:0] ua_c1 /* synthesis syn_keep=1 */ =
                    seq_c && (ct_fast ? !u_cond[7] : ct_e) ? ua_t : ua_1;
    wire [11:0] ua_c0 /* synthesis syn_keep=1 */ =
                    seq_c && (ct_fast ? u_cond[7] : ct_e) ? ua_t : ua_1;
    assign ua = cv_fast ? ua_c1 : ua_c0;
`ifdef VERILATOR
    // (simulation: the same, written plainly)
    wire [11:0] ua_chk = rst ? U_RESET : flt_r ? fvec_r : !ve ? npd :
                         takes ? (mis_t ? tgt : npd) : (mis_n ? upc1 : npd);
    always @(posedge clk)
        if (ua != ua_chk)
            $display("check: ua %h, %h written plainly (uaddr %h)", ua, ua_chk, upc);
`endif
    assign redirect = ve && adv && (takes ? mis_t : mis_n);

    always_ff @(posedge clk) begin
        if (adv) begin
            if (u_seq == SEQ_CALL && ct && !chk_fault && !ea_fast) begin
                // (callea: back after the next microinstruction, which
                // handles a register operand)
                ustk[0] <= ea_call ? upc + 12'd2 : upc1;
                ustk[1] <= ustk[0];
                ustk[2] <= ustk[1];
            end else if (u_seq == SEQ_RET && ct) begin
                ustk[0] <= ustk[1];
                ustk[1] <= ustk[2];
            end
        end
    end

    // D's guess: the next microinstruction, or a jump's or call's target
    // when it is unconditional, a return's (the return stack as it is), the
    // trap handler's return. E's next microaddress corrects it.
    // An instruction's end: the next one's entry (a fused fetch: its byte
    // in the queue and table entry there now) or the fetch; a dispatch: the
    // table's entry; a call by the addressing mode (callea): ModRM's (its
    // byte where FP will be, when D's microinstruction fetches it)
    wire [11:0] upcd1 = upcd + 12'd1;
    wire        d_always = d_cond == 8'(C_TRUE);
    // (FP as a fetch in E leaves it, if it completes: the guess is used
    // only when it does; not a jump's, from the ALU; a fused fetch's at an
    // unconditional end)
    // (the step from a register: decoded in D as E's microinstruction was
    // there, with the operand size as it was then; a guess: fve checks it)
    logic [2:0] nf_step_r;
    wire  [2:0] nf_step = ve ? nf_step_r : 3'd0;
    wire  [3:0] fp_nf = fp[3:0] + {1'b0, nf_step};
    // The queue's bytes from fp_nf on, nfb(j): the queue turned by FP (from
    // registers), then the step E's fetch takes (0, 1, 2 or 4: late, from
    // its width) chooses, last
    wire [127:0] pq_two = {pqv, pqv};
    wire  [63:0] pq_rot = pq_two[8 * fp[2:0] +: 64];
    function automatic logic [7:0] nfb(input int j);
        case (nf_step)
            3'd0:    return pq_rot[8 * (j % 8) +: 8];
            3'd1:    return pq_rot[8 * ((j + 1) % 8) +: 8];
            3'd2:    return pq_rot[8 * ((j + 2) % 8) +: 8];
            default: return pq_rot[8 * ((j + 4) % 8) +: 8];
        endcase
    endfunction
    wire  [7:0] modrm_d = d_cap == CAP_LDMODRM ? nfb(0) : modrm_e;
    wire  [7:0] sib_d   = d_cap == CAP_LDSIB ? nfb(0) : sib_e;
    // A conditional jump, call, return or end: guessed by its condition
    // where D can tell (the decode state as it is now, the first eight
    // conditions: tools/uasm.py), a jump on CC as taken; others not taken
    // (a constant overlays the condition: always)
    logic       d_cg;
    always_comb
        case (d_cond[2:0])
            3'd0: d_cg = 1'b1;                                  // TRUE
            3'd1: d_cg = 1'b1;                                  // CC
            3'd2: d_cg = modrm_d[7:6] == 2'd3;                  // MOD3
            3'd3: d_cg = os32;                                  // OS32
            3'd4: d_cg = modrm_d[7:6] == 2'd0 && sib_d[2:0] != 3'd5 &&      // MOD0B
                         !(sib_d[5:3] == 3'd4 && sib_d[7:6] != 2'd0);
            3'd5: d_cg = modrm_d[7:6] == 2'd3 && !lock;         // MOD3NL
            3'd6: d_cg = irq_pend;                              // IRQ
            default: d_cg = zw == 2'd0;                         // W8
        endcase
    // (a switch's bits, as E's mwbits, from the decode state in D)
    logic [5:0] d_mwbits;
    always_comb
        case (d_cond[2:0])
            MW_REG:  d_mwbits = {3'd0, modrm_d[5:3]};
            MW_EA:   d_mwbits = {as32, modrm_d[7:6], modrm_d[2:0]};
            MW_SS:   d_mwbits = {4'd0, sib_d[7:6]};
            MW_REG4: d_mwbits = {1'b0, modrm_d[5:3], 2'b00};
            MW_WSZ:  d_mwbits = {4'd0, zw};
            MW_MOD:  d_mwbits = {4'd0, modrm_d[7:6]};
            MW_RM:   d_mwbits = {3'd0, modrm_d[2:0]};
            default: d_mwbits = {3'd0, sib_d[5:3] == 3'd4 && sib_d[7:6] != 2'd0,
                                 sib_d[2:0] == 3'd5 && modrm_d[7:6] == 2'd0 ? 2'd3 : modrm_d[7:6]};
        endcase
    wire        d_take = d_bsrc == BS_K || (d_cond[6:3] == 4'd0 && (d_cg ^ d_cond[7]));
    // (the read-ahead: FP for the microinstruction after D's, if D's moves
    // on now, after its own fetch; wrong when D's is dropped, after a
    // redirect: that would put the ALU on this path)
    wire        d_fetch = d_mem == MEM_FETCH || d_mem == MEM_FETCHS;
    wire  [1:0] d_sz = d_msz == 2'd0 ? (d_fetch ? wcode(d_width) : zw) : d_msz - 2'd1;
    wire  [1:0] d_mlast = d_sz == 2'd0 ? 2'd0 : d_sz == 2'd1 ? 2'd1 : 2'd3;
    // (whether D's moves on, guessed without the bus: not while E waits for
    // memory, a fetch's bytes or a slow condition's second clock)
    // (a data access: when the bus says its acknowledge is likely now, the
    // last dword's; a slow condition: its second clock)
    wire        take_g = !ve || !((mem_rq && !((m_ackg || (u_mem == MEM_WR && m_ackw)) &&
                                                   !pf_inflight && dlast)) ||
                                  (slow && !slow_done) || (is_fetch && !fetch_ok));
    // (and the opcode byte a fused end guessed in D takes)
    // (unconditional ends only: the condition guess is not on this path,
    // and a conditional end mostly jumps, which does not fuse)
    assign      d_fuseg = d_seq == SEQ_END && d_always && fuse_d && !irq_pend;
    wire  [3:0] fp_p = fp_nf + (!take_g ? 4'd0 : d_fetch ? {2'b0, d_mlast} + 4'd1 :
                                d_fuseg ? 4'd1 : 4'd0);
    // (D's fetch's bytes, at fp_nf)
    wire  [3:0] avail_d = pf_pp[3:0] - fp_nf;
    assign fv_d = avail_d <= 4'd8 && avail_d > {2'b0, d_mlast};
    wire  [7:0] fb_d = nfb(0);
    genvar gi;
    for (gi = 0; gi < 4; gi++) begin : g_fval_d
        assign fval_d[8*gi +: 8] = 2'(gi) <= d_mlast ? nfb(gi) :
                                   d_mem == MEM_FETCHS ? {8{fb_d[7]}} : 8'h00;
    end
    wire  [3:0] avail_p = pf_pp[3:0] - fp_pr;
    wire        d_eacall = d_cond[6:0] == C_EAM || d_cond[6:0] == C_EAMT;
    wire        d_eafast = d_eacall && modrm_d[7:6] == 2'd0 && as32 && modrm_d[2:1] != 2'b10;
    assign      fuse_d = !(d_mem == MEM_FETCH || d_mem == MEM_FETCHS) && d_dest != DST_FP &&
                         d_dest != DST_FLAGS && d_misc != M_HALT && d_misc != M_LDFLIM &&
                         d_misc != M_INTFL && d_misc != M_INTFL_P && d_misc != M_TFTCLR &&
                         fp_safe && avail_p != 4'd0 && avail_p <= 4'd8;
    always_comb begin
        npd = upcd1;
        case (d_seq)
            SEQ_JMP:  if (d_take) npd = d_addr;
            SEQ_CALL:
                if (d_take)
                    npd = d_addr;
                else if (d_cond[6:0] == C_SWEA || (d_eacall && modrm_d[7:6] != 2'd3))
                    npd = d_eafast ? upcd + 12'd2 :
                          d_addr | {6'd0, as32, modrm_d[7:6], modrm_d[2:0]};
            // (the return stack as E's call or return leaves it)
            SEQ_RET:  if (d_take)
                          npd = !ve ? ustk[0] :
                                u_seq == SEQ_CALL ? (ea_call ? upc + 12'd2 : upc1) :
                                u_seq == SEQ_RET ? ustk[1] : ustk[0];
            SEQ_MW:   npd = d_addr | {6'd0, d_mwbits};
            SEQ_END:  if (d_take) npd = irq_pend ? U_IRQ : fuse_d ? opt_pq[11:0] : U_FETCH;
            SEQ_DISP: npd = opt_pq[11:0];
            SEQ_TRET: npd = tret;
            default: ;
        endcase
    end

    // ---------------------------------------------------------------------
    // Bus interface

    wire is_wr    = u_mem == MEM_WR || u_mem == MEM_OUT;
    wire is_io    = u_mem == MEM_IN || u_mem == MEM_OUT;

    // Instruction bytes come from the prefetch queue: a fetch of msz+1
    // bytes waits until the queue has them. The bytes before FP's dword are
    // not counted: avail = the queue's bytes from FP on (0-8).
    wire  [3:0] pq_d   = pf_pp[3:0] - fp[3:0];
    wire  [3:0] avail  = pq_d > 4'd8 ? 4'd0 : pq_d;
    wire        pq_room = pq_d > 4'd8 || pq_d <= 4'd4;
    // An instruction byte beyond CS's limit: #GP
    wire [31:0] fp_last = fp + {30'd0, mlast};
    // (beyond the limit: flim < FP + mlast, as 32 bits; from flim - FP,
    // registers only, and mlast, late, in a small compare after)
    wire [32:0] flim_d = {1'b0, flim} - {1'b0, fp};
    wire        fp_wrap = &fp[31:2] && {1'b0, fp[1:0]} + {1'b0, mlast} > 3'd3;
    wire code_fault = is_fetch && (fp_wrap ? flim[31:2] == 30'd0 && flim[1:0] < fp_last[1:0] :
                                   flim_d[32] || (flim_d[31:2] == 30'd0 && flim_d[1:0] < mlast));
`ifdef VERILATOR
    // (simulation: the same, written plainly)
    wire [32:0] flim_chk = {1'b0, flim} - {1'b0, fp_last};
    always @(posedge clk)
        if (ve && code_fault != (is_fetch && flim_chk[32]))
            $display("check: code_fault differs from flim < FP + mlast (uaddr %h)", upc);
`endif
    wire mem_act  = ve && u_mem != 3'd0 && !chk_fault && !code_fault;
    // (no fetch-limit check on the data path: a fetch is no bus access)
    wire mem_data = ve && u_mem != 3'd0 && !is_fetch && !chk_fault;
    // A fetch that dispatches waits for the opcode table's word of its byte
    logic [8:0] opt_a;
    logic       opt_v;
    wire opt_hit  = opt_v && opt_a == {u_misc == M_EXT0F, fbyte};
    wire fetch_ok = avail > {2'b00, mlast} && (u_seq != SEQ_DISP || opt_hit);
    // Fused fetch: an instruction's last microinstruction dispatches the
    // next instruction itself (what the fetch microinstruction does, done
    // here: NEWINST, EIP0, the opcode byte, FP + 1) when that byte is in the
    // queue, its table entry read already, and nothing moves FP now
    // (not when TF may change now: the next instruction's NEWINST takes TF
    // for the single-step trap after it, the new value)
    // (nor on a condition from the ALU's result: the fusion's registers
    // would wait for it; those ends are a loop's or a string's last)
    wire fuse_ok = !is_fetch && u_dest != DST_FP && u_dest != DST_FLAGS && !c_alu &&
                   u_misc != M_HALT && u_misc != M_LDFLIM && u_misc != M_INTFL &&
                   u_misc != M_INTFL_P && u_misc != M_TFTCLR && fp_safe && avail != 4'd0 &&
                   opt_v && opt_a == {1'b0, fbyte};
    assign fuse  = adv && u_seq == SEQ_END && ct && !irq_pend && fuse_ok && !chk_fault;
    wire newinst = (adv && u_misc == M_NEWINST) || fuse;

    // Data accesses: one or two dword cycles (dk), byte enables, data
    // rotated by the address's low bits
    logic dk;
    wire [31:0] la0  = chk_lim ? seg_la : addr;
    wire  [1:0] off  = la0[1:0];
    wire  [3:0] smask = mlast == 2'd0 ? 4'b0001 : mlast == 2'd1 ? 4'b0011 : 4'b1111;
    wire  [7:0] bem  = {4'd0, smask} << off;
    wire        dspan = bem[7:4] != 4'd0;
    wire        dlast = !dspan || dk;
    // (the second dword's address from a register, set in the first
    // dword's clocks: no incrementer on the request's path)
    logic [29:0] la_hi;
    always_ff @(posedge clk)
        if (!dk)
            la_hi <= la0[31:2] + 30'd1;
    wire [31:0] la   = {dk ? la_hi : la0[31:2], 2'b00};

    // Paging: user-level accesses (not the descriptor and TSS accesses of
    // the microcode) need U pages, their writes W pages; a write to a page
    // not yet dirty goes to the miss handler, which sets D
    wire pg_on = pg && !phys && !is_io;
    wire user  = cpl == 2'd3 && u_mem != MEM_RDL && u_misc != M_SYSACC;
    function automatic logic perm(input logic u, input logic w, input logic d);
        return !(user && !u) && !(is_wr && user && !w) && !(is_wr && !d);
    endfunction
    // Whether a + b is in page k, without the sum's carry chain: with the
    // sum's bits k's, bit i's carry in is a ^ b ^ k and its carry out
    // a & b | (a | b) & ~k; those must agree, from the low 12 bits' carry
    function automatic logic sum_in_page(input logic [31:0] a, input logic [31:0] b,
                                         input logic [19:0] k);
        logic [12:0] lo;
        logic [19:0] x, y;
        lo = {1'b0, a[11:0]} + {1'b0, b[11:0]};
        x = a[31:12] ^ b[31:12] ^ k;
        y = (a[31:12] & b[31:12]) | ((a[31:12] | b[31:12]) & ~k);
        return x == {y[18:0], lo[12]};
    endfunction
    wire cur_page = dk ? cur_vpn == la_hi[29:10] :
                    chk_lim ? sum_in_page(sbase[seg], t, cur_vpn) : cur_vpn == addr[31:12];
    wire cur_hit = cur_v && cur_page && perm(cur_u, cur_w, cur_d);
    // (the TLB's word is compared in the lookup's second clock, lk, with
    // the address registered: E's microinstruction waits, the same)
    logic [31:0] la_q;
    always_ff @(posedge clk)
        la_q <= la;
    wire tq_hit  = tlb_q[35] && tlb_q[34:23] == la_q[31:20] && perm(tlb_q[2], tlb_q[1], tlb_q[0]);
    wire d_need  = mem_data && pg_on && !cur_hit;
    // (the request goes out before the segment's limit check is known: a
    // failed check withdraws it the clock after, m_abort, and the bus does
    // nothing with it; so the check is not on the way to the bus)
    wire mem_rq  = ve && u_mem != 3'd0 && !is_fetch;
    wire d_req   = mem_rq && (!pg_on || cur_hit);
    // A fetch that waits on a prefetch the TLB could not translate: the
    // miss handler, for the dword at pf_pp
    wire f_trap  = mem_act && is_fetch && avail <= {2'b00, mlast} && pf_miss;
    assign utrap = ve && ((d_need && lk && !tq_hit) || f_trap);

    // The prefetcher: a dword when the queue has room and the bus is free,
    // through its own translation (a TLB miss stops it until a fetch needs
    // the bytes)
    wire pfg_on  = pg && !phys;
    wire ucode_l = cpl == 2'd3;
    wire curc_hit = curc_v && curc_vpn == pf_pp[31:12] && (!ucode_l || curc_u);
    wire tqc_hit = tlb_q[35] && tlb_q[34:23] == pf_pp[31:20] && (!ucode_l || tlb_q[2]);
    wire c_need  = pfg_on && !curc_hit && !pf_miss;
    wire pf_want = pq_room && !phys && !pf_miss && (!pfg_on || curc_hit);
    wire pf_flush = adv_w && u_dest == DST_FP;
    wire [29:0] pf_new = pfg_on ? {curc_pfn, pf_pp[11:2]} : pf_pp[31:2];
    wire pf_present = pf_inflight || (!d_req && pf_want);
    wire own_pf = pf_present;

    // The TLB: 256 entries {valid, tag, frame, U, W, D}, direct-mapped
    (* ram_style = "block" *) logic [35:0] tlb [0:255];
    wire tlb_wr = adv && (u_misc == M_TLBWR || u_misc == M_TLBINV);
    wire tlb_flush = adv && (u_misc == M_TLBFLUSH || u_misc == M_TLBWR || u_misc == M_TLBINV);
    wire lkc_go = c_need && !d_need && !lk && !lkc;
    always_ff @(posedge clk) begin
        if (d_need && !lk)
            tlb_q <= tlb[la[19:12]];
        else if (lkc_go)
            tlb_q <= tlb[pf_pp[19:12]];
        if (tlb_wr)
            tlb[u_misc == M_TLBWR ? tla[19:12] : addr[19:12]] <=
                u_misc == M_TLBWR ? {1'b1, tla[31:20], y[31:12], y[2], y[1], y[6]} : 36'd0;
        if (rst || adv || utrap)
            lk <= 1'b0;
        else if (d_need)
            lk <= !lk;
        lkc <= !rst && lkc_go && !(d_need && !lk);
        if (d_need && lk && tq_hit) begin
            cur_v <= 1'b1;
            cur_vpn <= la_q[31:12];
            {cur_pfn, cur_u, cur_w, cur_d} <= tlb_q[22:0];
        end
        if (lkc && tqc_hit) begin
            curc_v <= 1'b1;
            curc_vpn <= pf_pp[31:12];
            curc_u <= tlb_q[2];
            curc_pfn <= tlb_q[22:3];
        end
        if (rst || tlb_flush) begin
            cur_v <= 1'b0;
            curc_v <= 1'b0;
        end
        if (rst || tlb_flush || pf_flush || (adv && u_seq == 3'd7))
            pf_miss <= 1'b0;
        else if (lkc && !tqc_hit)
            pf_miss <= 1'b1;
        if (utrap) begin
            tret <= upc;
            tla <= f_trap ? pf_pp : la_q;
            tw <= !f_trap && is_wr;
            tu <= f_trap ? ucode_l : user;
            phys <= 1'b1;
        end else if (rst || (adv && (u_seq == 3'd7 || u_misc == M_PHYSOFF)))
            phys <= 1'b0;
    end

    // The bus: a prefetch already started keeps it, then data, then
    // prefetches
    assign m_req   = pf_present || d_req;
    assign m_we    = !own_pf && is_wr;
    assign m_io    = !own_pf && is_io;
    assign m_code  = own_pf;
    assign m_inta  = !own_pf && u_mem == MEM_IN && u_misc == M_INTA;
    assign m_addr  = own_pf ? {pf_inflight ? pf_pa : pf_new, 2'b00}
                            : pg_on ? {cur_pfn, la[11:0]} : la;
    assign m_be    = own_pf ? 4'b1111 : dk ? bem[7:4] : bem[3:0];
    // Byte rotators: a write's data up by the address's low bits, a read's
    // down (two: a read's data goes on to the ALU, a write's comes from it)
    // (a write whose microinstruction also sets MDR writes that value: an
    // operation and its store in one clock)
    wire  [4:0] offw = {2'd0 - off, 3'b000};
    wire  [4:0] offr = {off, 3'b000};
    // (registered: the bus takes a write's data from the request's second
    // clock on, and the microinstruction holds still until m_ack, so a
    // clock behind it is there by then)
    // (and rotated after it, by the address's low bits, there by then too)
    wire [31:0] wr_in = (u_dest == DST_MDR || u_dest == DST_TM) ? y : mdr;
    logic [31:0] wd_r;
    logic  [4:0] offw_r;
    always_ff @(posedge clk) begin
        wd_r <= wr_in;
        offw_r <= offw;
    end
    assign m_wdata = (wd_r >> offw_r) | (wd_r << (6'd32 - {1'b0, offw_r}));
    // (an acknowledge comes in a request's second clock or later, but for
    // an interrupt acknowledge's, a data access's: by then pf_inflight says
    // whose request it is)
    wire   d_ack   = m_ack && !pf_inflight;
    wire   pf_ack  = m_ack && pf_inflight;
    assign adv     = ve && (!slow || slow_done) &&
                     (is_fetch ? (code_fault || (fetch_ok && (!as_e[3] || f_ok || f_late))) :
                                 (!mem_data || (d_ack && dlast)));
    assign adv_w   = adv && !chk_fault;
    assign inst    = newinst;
    assign fetch_at = fp;
    assign dbg_eip = fp - sbase[1];
    assign dbg_mode = {cpl, pe, vm, ifl};
    // A read's bytes, rotated down by the address's low bits
    wire [31:0] rrot = (m_rdata >> offr) | (m_rdata << (6'd32 - {1'b0, offr}));

    always_ff @(posedge clk) begin
        if (rst || adv || utrap)
            dk <= 1'b0;
        else if (d_ack)
            dk <= 1'b1;
        // The queue

        if (rst || pf_flush)
            pf_pp <= {(pf_flush ? y[31:2] : 30'd0), 2'b00};
        else if (pf_ack && !pf_kill)
            pf_pp <= pf_pp + 32'd4;
        if (!pf_inflight)
            pf_pa <= pf_new;
        pf_inflight <= !rst && pf_present && !m_ack;
        // (a data request that went out this clock and failed its check:
        // withdrawn the next)
        m_abort <= !rst && d_req && !pf_inflight && chk_fault;
        if (rst || pf_ack)
            pf_kill <= 1'b0;
        else if (pf_flush && pf_present && !m_ack)
            pf_kill <= 1'b1;
    end
    // The queue's bytes: the dword at pf_pp into its half
    for (genvar e = 0; e < 8; e++) begin : g_pq
        always_ff @(posedge clk)
            if (pf_ack && !pf_kill && pf_pp[2] == 1'(e / 4))
                pqv[8*e +: 8] <= m_rdata[8*(e % 4) +: 8];
    end

    // The opcode table, read each clock with the byte at FP
    // (while a fetch that does not dispatch takes bytes: the byte after
    // them, where FP will be; the entry is checked against the byte)
    // (and while an opcode or prefix byte is taken, by a dispatch that
    // goes ahead or a fused fetch with no memory access to wait for: the
    // byte after it, the escape's table for a 0Fh)
    // (and with the queue empty at FP, after a jump: the byte as the
    // prefetch brings its dword)
    // (the read-ahead in the escape's table when the microinstruction D
    // takes next is likely the 0Fh escape's: a dispatch to it, by the
    // entry's flag, in E or guessed in D)
    // (while D's does not move on: the read for D's again, as it was; on a
    // redirect, for the microinstruction E goes to instead, at FP as E
    // leaves it)
    // (esc_d: the flag D's microinstruction was read for)
    logic esc_d;
    wire esc_n = redirect ? (u_seq == SEQ_DISP || u_seq == SEQ_END) && opt_q[14] :
                 (d_seq == SEQ_DISP || d_fuseg) && opt_pq[14];
    wire esc_g = !redirect && !take_g ? esc_d : esc_n;
    always_ff @(posedge clk)
        if (rst || e_take)
            esc_d <= !rst && esc_n;
    wire opt_ahead = is_fetch && u_seq != SEQ_DISP;
    wire opt_next = (is_fetch && u_seq == SEQ_DISP && opt_hit && avail > {2'b00, mlast}) ||
                    (u_seq == SEQ_END && u_mem == 3'd0 && fuse_ok && !irq_pend);
    wire opt_fill = !opt_ahead && !opt_next && avail == 4'd0 && pf_ack && !pf_kill &&
                    pf_pp[31:2] == fp[31:2];
    wire [7:0] opt_lb = opt_ahead ? pq(3'(fp[2:0] + {1'b0, mlast} + 3'd1)) :
                        opt_next ? pq(3'(fp[2:0] + 3'd1)) :
                        opt_fill ? m_rdata[8*fp[1:0] +: 8] : fbyte;
    wire       opt_lx = opt_next ? fbyte == 8'h0F && !(u_misc == M_EXT0F) : u_misc == M_EXT0F;
    optab_rom #(.OPTAB(OPTAB)) opt_rom (
        .clk(clk), .a_a({opt_lx, opt_lb}), .b_a({esc_g, redirect ? nfb(0) : pq(fp_p[2:0])}),
        .a_q(opt_q), .b_q(opt_pq)
    );

    // ---------------------------------------------------------------------
    // Registers

    wire  [1:0] rdl_lane = u_misc == M_LANE1 ? 2'd1 : u_misc == M_LANE2 ? 2'd2 :
                           u_misc == M_LANE3 ? 2'd3 : 2'd0;
    // A read: lane i is the byte at the address + i; lanes above the size
    // become 0 (RDL: one byte into one lane)
    always_comb begin
        mdr_rd = mdr;
        for (int i = 0; i < 4; i++) begin
            if (u_mem == MEM_RDL) begin
                if (rdl_lane == 2'(i))
                    mdr_rd[8*i +: 8] = rrot[7:0];
            end else if (2'(i) > mlast) begin
                if (!dk)
                    mdr_rd[8*i +: 8] = 8'h00;
            end else if (((3'(i) + {1'b0, off}) > 3'd3) == dk)
                mdr_rd[8*i +: 8] = rrot[8*i +: 8];
        end
    end
    wire wr_dest_t   = u_dest == DST_T || u_dest == DST_TM;
    wire wr_dest_mdr = u_dest == DST_MDR || u_dest == DST_TM;
    wire wf_mode     = u_misc == M_WF_SAHF;
    // The operand size as this microinstruction leaves it (a 66 prefix and
    // the next opcode byte are taken in the same clock)
    wire os32_n = u_misc == M_PFX_OS ? !csd :
                  u_misc == M_NEWINST || fuse ? csd : os32;

    // T, MDR, FP and ADDR as this clock leaves them (D's operands take them)
    always_comb begin
        // Memory data: bytes from the bus by lane, or the ALU
        mdr_n = mdr;
        if (d_ack && !is_wr)
            mdr_n = mdr_rd;
        else if (adv && is_fetch && !code_fault)
            mdr_n = fval;           // (instruction bytes, zero- or sign-extended)
        else if (adv) begin
            if (wr_dest_mdr)
                mdr_n = y;
            else if (op == ALU_DIVSTEP)
                mdr_n = {mdr[30:0], div_q};
        end
        fp_n = fp;
        if (adv && is_fetch && !code_fault)
            fp_n = fp_last + 32'd1;
        else if (adv_w && u_dest == DST_FP)
            fp_n = y;
        else if (fuse)
            fp_n = fp + 32'd1;
        t_n = t;
        addr_n = addr;
        if (adv) begin
            if (wr_dest_t && adv_w)
                t_n = y;
            else if ((u_seq == SEQ_CALL && (u_cond[6:0] == C_EAMT || ea_fast)) ||
                     u_misc == M_LDTBASE)
                t_n = gq;
            else if (u_misc == M_PUSHPREP || u_misc == M_LDTSP)
                t_n = sp_t;
            if (u_dest == DST_ADDR)
                addr_n = y;
            else if (chk_lim)
                addr_n = seg_la;
        end
    end

    always_ff @(posedge clk) begin
        mdr <= mdr_n;
        fp <= fp_n;
        t <= t_n;
        addr <= addr_n;
        // (a 32-bit relative jump's target is checked by its first fetch,
        // right after JLCHK: its #GP is the jump's, EIP0 kept)
        if (newinst && !(jl_pend && code_fault))
            eip0 <= fp;
        if (rst)
            jl_pend <= 1'b0;
        else if (adv)
            jl_pend <= u_misc == M_JLCHK && !chk_fault;
        begin
            logic [32:0] d;
            d = {1'b0, flim} - {1'b0, fp};
            fp_safe <= !d[32] && d[31:4] != 28'd0 && !(adv_w && u_dest == DST_FP) &&
                       !(adv && u_misc == M_LDFLIM) && !rst;
        end

        if (adv) begin
            lz <= y_zf;

            // Flags from the ALU (not when the access faults: a
            // read-modify-write's operation and write are one
            // microinstruction)
            if (we_cf && !chk_fault) cf <= y_cf;
            if (we_of && !chk_fault) of <= y_of;
            if (we_af && !chk_fault) af <= is_logic ? 1'b0 : add_af;
            if (we_szp && !chk_fault) begin
                zf <= y_zf;
                sf <= y_msb;
                pf <= y_pf;
            end
            // Flags written whole (POPF, SAHF, IRET)
            if (u_dest == DST_FLAGS) begin
                cf <= y[0];
                pf <= y[2];
                af <= y[4];
                zf <= y[6];
                sf <= y[7];
                if (!wf_mode) begin
                    tf <= y[8];
                    df <= y[10];
                    of <= y[11];
                    if (!w8) begin
                        if (!pe || cpl <= iopl)
                            ifl <= y[9];
                        if (!pe || cpl == 2'd0)
                            iopl <= y[13:12];
                        nt <= y[14];
                    end
                    if (w32 && u_misc == M_WF_IRET && pe && cpl == 2'd0) begin
                        rf_fl <= y[16];
                        vm <= y[17];
                    end
                end
            end
            if (u_dest == DST_CR0) begin
                pe <= y[0];
                mp <= y[1];
                em <= y[2];
                ts <= y[3];
                et <= y[4];
                pg <= y[31];
            end

            case (u_misc)
                M_NEWINST: begin
                    os32 <= csd;
                    as32 <= csd;
                    seg <= 3'd3;
                    ovr <= 1'b0;
                    rep <= 2'd0;
                    lock <= 1'b0;
                    ext <= 1'b0;
                    spsv <= 1'b0;
                end
                M_SEGDS:   seg <= ovr ? oseg : 3'd3;
                M_SEGSS:   seg <= ovr ? oseg : 3'd2;
                // (SIB: SS for an ESP or EBP base, else DS)
                M_SEGSIB:  seg <= ovr ? oseg : sib[2:0] == 3'd4 || (sib[2:0] == 3'd5 && modrm[7:6] != 2'd0) ? 3'd2 : 3'd3;
                M_SEGES_F: seg <= 3'd0;
                M_SEGSS_F: seg <= 3'd2;
                M_PFX_SEG: begin
                    oseg <= opcode[6] ? {2'b10, opcode[0]} : {1'b0, opcode[4:3]};
                    ovr <= 1'b1;
                end
                M_PFX_OS:   os32 <= !csd;
                M_PFX_AS:   as32 <= !csd;
                M_PFX_REP:  rep <= {1'b1, opcode[0]};
                M_PFX_LOCK: lock <= 1'b1;
                M_SIDX_REG:  sidx <= modrm[5:3];
                M_SIDX_OP43: sidx <= {1'b0, opcode[4:3]};
                M_SIDX_OP53: sidx <= opcode[5:3];
                M_SIDX_CS:   sidx <= 3'd1;
                M_SIDX_SS:   sidx <= 3'd2;
                M_SIDX_DS:   sidx <= 3'd3;
                M_SIDX_ES:   sidx <= 3'd0;
                M_SIDX_FS:   sidx <= 3'd4;
                M_ZF0:       zf <= 1'b0;
                M_ZF1:       zf <= 1'b1;
                M_SIDX_GS:   sidx <= 3'd5;
                M_SIDX_OPLO: sidx <= opcode[2:0];
                M_SIDX_LXS:  sidx <= opcode[0] ? 3'd3 : 3'd0;
                M_SETAF:   af <= 1'b1;
                M_CLRAF:   af <= 1'b0;
                M_SETAFCF: {af, cf} <= 2'b11;
                M_CLRAFCF: {af, cf} <= 2'b00;
                M_CF_NZ:   cf <= !y_zf;
                M_CLTS:    ts <= 1'b0;
                M_LDFLIM:  flim <= y;
                M_SAVESP:  spsv <= 1'b1;
                M_SETCPL:  cpl <= y[1:0];
                M_SATTR: if (sidx[2:1] != 2'b11) begin
                    satt[sidx] <= {y[14], !y[3] & y[2], !y[3] & y[1], !y[3] | y[1]};
                    if (sidx == 3'd1)
                        csd <= y[14];
                    if (sidx == 3'd2)
                        ssb <= y[14];
                end
                M_SATTR0: if (sidx[2:1] != 2'b11)
                    satt[sidx] <= 4'b0000;
                M_INTFL_P: begin
                    tf <= 1'b0;
                    nt <= 1'b0;
                    rf_fl <= 1'b0;
                    vm <= 1'b0;
                end
                M_CLC: cf <= 1'b0;
                M_STC: cf <= 1'b1;
                M_CMC: cf <= !cf;
                M_CLD: df <= 1'b0;
                M_STD: df <= 1'b1;
                M_CLI: ifl <= 1'b0;
                M_STI: ifl <= 1'b1;
                M_CNT_Y:   cnt <= y[5:0];
                M_CNT_Y5:  cnt <= {1'b0, y[4:0]};     // (a shift's count, masked)
                M_CNT_DEC: cnt <= cnt - 6'd1;
                M_CNT_W:   cnt <= zw == 2'd0 ? 6'd8 : zw == 2'd1 ? 6'd16 : 6'd32;
                M_COF_NZ: begin
                    cf <= !y_zf;
                    of <= !y_zf;
                end
                M_SETZ_8:  zw <= 2'd0;
                M_SETZ_16: zw <= 2'd1;
                M_SETZ_OS: zw <= os32 ? 2'd2 : 2'd1;
                M_SETZ_32: zw <= 2'd2;
                M_INTFL: begin
                    ifl <= 1'b0;
                    tf <= 1'b0;
                end
                default: ;
            endcase
            if (ea_fast)
                seg <= ovr ? oseg : 3'd3;
            if (u_misc == M_PUSHPREP || u_misc == M_LDTSP)
                seg <= 3'd2;

            if (u_cap == CAP_LDOP || fuse) begin
                opcode <= fbyte;
                zw <= fbyte[0] || opt_q[13] ? (os32_n ? 2'd2 : 2'd1) : 2'd0;
                if (u_misc == M_EXT0F)
                    ext <= 1'b1;
            end
            if (fuse) begin
                os32 <= csd;
                as32 <= csd;
                seg <= 3'd3;
                ovr <= 1'b0;
                rep <= 2'd0;
                lock <= 1'b0;
                ext <= 1'b0;
                spsv <= 1'b0;
            end
            if (u_cap == CAP_LDMODRM)
                modrm <= fbyte;
            if (u_cap == CAP_LDSIB)
                sib <= fbyte;
        end

        // The opcode table's lookups (optab_rom, below): what they were for
        opt_a <= {opt_lx, opt_lb};
        opt_v <= opt_ahead ? avail > {2'b00, mlast} + 4'd1 :
                 opt_next ? avail > 4'd1 : opt_fill || avail != 4'd0;
        fp_pr <= fp_p;

        // Interrupts: STI and MOV SS hold them off for one instruction
        if (adv && u_misc == M_IRQINH)
            inh <= 1'b1;
        else if (adv && u_seq == SEQ_END && ct)
            inh <= 1'b0;

        nmi_q <= nmi;
        if (rst || (adv && u_misc == M_NMITAKE))
            nmi_pend <= 1'b0;
        else if (nmi && !nmi_q)
            nmi_pend <= 1'b1;
        if (rst || (adv && u_misc == M_NMIUNM))
            nmi_mask <= 1'b0;
        else if (adv && u_misc == M_NMITAKE)
            nmi_mask <= 1'b1;
        if (rst || (adv && u_misc == M_TFTCLR))
            tft <= 1'b0;
        else if (newinst)
            tft <= tf;

        if (adv && u_misc == M_HALT)
            halted <= 1'b1;
        else if (adv && (u_misc == M_NEWINST || u_seq == SEQ_END))
            halted <= 1'b0;

        if (rst) begin
            halted <= 1'b0;
            inh <= 1'b0;
            {pe, mp, em, ts, et, pg} <= 6'b000010;
            cpl <= 2'd0;
            csd <= 1'b0;
            ssb <= 1'b0;
            {cf, pf, af, zf, sf, tf, ifl, df, of, nt, rf_fl, vm} <= 12'd0;
            for (int i = 0; i < 6; i++)
                satt[i] <= 4'b0011;
            iopl <= 2'd0;
            os32 <= 1'b0;
            as32 <= 1'b0;
        end
    end

`ifdef PIPE_STATS
    // (simulation: E's microinstructions and the redirects, by sequencing)
    longint st_adv [8], st_red [8], st_redc [8];
    always @(posedge clk)
        if (!rst && !halted) begin
            if (adv) st_adv[u_seq]++;
            if (redirect) begin
                st_red[u_seq]++;
                if (u_cond != 8'(C_TRUE)) st_redc[u_seq]++;
            end
        end
    // (ends: fused or to the fetch, by what D guessed; dispatches: opt_q
    // changed since D's guess, or the guess was something else)
    longint st_end [4], st_disp [2];
    logic [11:0] guess;
    always @(posedge clk)
        if (!rst && !halted) begin
            if (e_take) guess <= npd;
            if (redirect && u_seq == SEQ_END && u_cond == 8'(C_TRUE))
                st_end[{fuse_ok, guess == U_FETCH}]++;
            if (redirect && u_seq == SEQ_DISP)
                st_disp[guess == opt_q[11:0]]++;
        end
`ifdef PIPE_TRACE
    int tr_n = 0, tr_k = 0;
    string tr_ring [8];
    int tr_w = 0;
    always @(posedge clk)
        if (!rst && !halted) begin
            tr_ring[tr_w % 8] = $sformatf("upc %0d ve %0d upcd %0d npd %0d red %0d adv %0d fp %x fpnf %x fpp %x tg %0d dfe %0d dfu %0d esc %0d pq %03x q %03x pp %x fbyte %02x",
                         upc, ve, upcd, npd, redirect, adv, fp[3:0], fp_nf, fp_p, take_g, d_fetch, d_fuseg, esc_g,
                         opt_pq[11:0], opt_q[11:0], pf_pp[3:0], fbyte);
            tr_w++;
            if (redirect && upc == `PIPE_TRACE) begin
                tr_n++;
                if (tr_n == 300 || tr_n == 301)
                    for (int i = 7; i >= 0; i--)
                        $display("tr %s", tr_ring[(tr_w - 1 - i) % 8]);
            end
        end
`endif
    // (by the redirecting microinstruction's address)
    int st_at [4096];
    always @(posedge clk)
        if (!rst && !halted && redirect) st_at[upc]++;
    final begin
        for (int i = 0; i < 4096; i++)
            if (st_at[i] != 0) $display("pipeat: %0d %0d", i, st_at[i]);
        $display("pipe: seq advanced redirected (conditional)");
        $display("pipe: end fused-guessed-fetch %0d fused-guessed-other %0d fetch-guessed-fetch %0d fetch-guessed-other %0d",
                 st_end[2'b11], st_end[2'b10], st_end[2'b01], st_end[2'b00]);
        $display("pipe: disp guess==opt_q now %0d, not %0d", st_disp[1], st_disp[0]);
        for (int i = 0; i < 8; i++)
            $display("pipe: %0d %0d %0d %0d", i, st_adv[i], st_red[i], st_redc[i]);
    end
`endif
    assign perf = {redirect, slow && ve && !slow_done, pf_ack, d_ack && is_wr, d_ack,
                   ve && mem_data && is_wr && !adv, ve && mem_data && !adv && pf_inflight,
                   !ve, ve && is_fetch && !adv, ve && mem_data && !adv};
    wire unused = &{1'b0, ext, ws[8]};
endmodule

`default_nettype wire
