#!/usr/bin/env python3
"""Microassembler for the cpu386 core (rtl/cpu386/cpu386.sv).

    uasm.py OUTDIR SOURCE...

Writes OUTDIR/ucode.hex (the microcode ROM), OUTDIR/optab.hex (the opcode
dispatch table), OUTDIR/ucode.svh (field extraction, enumerations and entry
addresses for the RTL) and OUTDIR/ucode.lst (a listing).

One line is one microinstruction: statements separated by ';'. '//' starts
a comment, a trailing '\\' continues a line. 'label:' names the address of the
next microinstruction. Statements:

    R = RF[sel]                 read the register file (R has it next cycle)
    dst[, dst] = OP.w(a[, b])   an ALU operation (dst: T MDR ADDR FP FLAGS
                                CR0 TM _ or RF[sel]); w: 8 16 32 OS Z AS SS W
    F / FNC / FC                update the flags (all / all but CF / CF only)
    RD.w WR.w FETCH.w FETCHS IN.w OUT.w RDL.w   memory (.8 .16 .32 fixed size)
    LDOP LDOP0F LDMODRM LDSIB   capture the byte being fetched
    MISCOP                      a special operation (see MISC)
    goto L | call L | ret | end | dispatch | switch SRC L | callea L | calleat L
    callsw EA L                 a call into the 64-entry table L at the
                                ModRM byte's addressing mode (as switch EA)
    if [!]COND goto L | if [!]COND call L | if [!]COND ret | if [!]COND end

Directives:
    @op 00,01,50-57 [lock] [zos]  the next label is the entry of these opcodes
                                (zos: Z is the operand size, whatever bit 0)
                                (0Fxx: two-byte opcodes)
    .align N                    pad to a multiple of N (for switch tables)
    .default L                  entry of every opcode without one
"""

import re
import sys
from pathlib import Path

# ---------------------------------------------------------------------------
# Microword layout: (name, width), from bit 0 up. K overlays cond and addr.

FIELDS = [("seq", 3), ("cond", 8), ("addr", 12), ("rsel", 8), ("wsel", 8),
          ("aop", 5), ("asrc", 3), ("bsrc", 3), ("width", 3), ("flg", 2),
          ("dest", 3), ("mem", 3), ("msz", 2), ("misc", 7), ("cap", 2)]
POS = {}
_p = 0
for _n, _w in FIELDS:
    POS[_n] = (_p, _w)
    _p += _w
UWIDTH = _p
KPOS = (POS["cond"][0], 17)
UDEPTH = 3072

SEQ = {"NEXT": 0, "JMP": 1, "CALL": 2, "RET": 3, "END": 4, "MW": 5, "DISP": 6, "TRET": 7}

# (the first eight are those D guesses, rtl/cpu386/cpu386.sv: a jump on
# CC as taken, the others by the decode state as it is in D)
COND = ["TRUE", "CC", "MOD3", "OS32", "MOD0B", "MOD3NL", "IRQ", "W8",
        "AZ", "AC", "AS",
        "REP", "CNTZ", "CNT1", "FCF", "FZF", "FAF", "FOF",
        "PE", "VM", "CPL0", "IOPLOK", "REPSTOP", "IDX4", "BASENONE",
        "TNIB9", "T99", "BASESS", "LOCK", "REG0",
        "SEGSS", "ALT", "SRBAD", "SRLDBAD", "REGCS", "REGSS",
        "REGCMP", "SHFQUIRK", "LKCMP", "SPSV", "LZ", "T1", "T2", "T3", "T4", "T7", "DPLLTCPL", "DPLLTRPL", "DPLNECPL",
        "RPLNECPL", "RPLGTCPL", "DPLGTCPL", "REGB0", "T0B", "RPLLTCPL", "DPLGTRPL", "OP0", "TU", "TW", "ADDR20", "W32", "TFT", "NMIP", "FNT", "PG", "REGRC", "LKBAD1", "EMTS", "TSMP", "DFLT", "SHUT", "SWEA", "MOD0", "EAM", "EAMT"]
CONDS = {c: i for i, c in enumerate(COND)}
assert len(COND) <= 128, "too many conditions for the cond field"
assert len(CONDS) == len(COND), "a condition named twice"

MWSRC = {"REG": 0, "EA": 1, "SS": 2, "REG4": 3, "WSZ": 4, "MOD": 5, "RM": 6, "SIBM": 7}

# Register file: static names
RF = {}
for i, n in enumerate(["EAX", "ECX", "EDX", "EBX", "ESP", "EBP", "ESI", "EDI"]):
    RF[n] = i
SEGS = ["ES", "CS", "SS", "DS", "FS", "GS", "LDT", "TR"]
GROUPS = {"SEL": 1, "BASE": 2, "LIM": 3, "ATTR": 4}
for g, gi in GROUPS.items():
    for i, s in enumerate(SEGS):
        RF[f"{g}_{s}"] = gi * 8 + i
for i, n in enumerate(["GDT_BASE", "GDT_LIM", "IDT_BASE", "IDT_LIM", "CR2", "CR3",
                       "EIP0", "ESP0"]):
    RF[n] = 40 + i
for i in range(8):
    RF[f"DR{i}"] = 48 + i
for i in range(16):
    RF[f"TMP{i}"] = 64 + i
RF["VEC"] = 79
RF["ERRC"] = 56
RF["NCS"] = 57          # the selector of the CS a control transfer goes to
RF["OSS_BASE"] = 58     # the old stack's base (privilege changes)
RF["NESP"] = 59         # the new ESP
RF["OCS"] = 60          # the old CS
RF["OSS"] = 61          # the old SS
RF["TR6"] = 62
RF["TR7"] = 63
RF["TS_WHY"] = 80
for i, n in enumerate(["W_R", "W_T", "W_MDR", "W_ADDR", "W_PDE", "W_PTE"]):
    RF[n] = 96 + i
for i in range(16, 32):
    RF[f"TMP{i}"] = 64 + i
# AH CH DH BH: the high bytes of EAX..EBX (only with an 8-bit width)
for i, n in enumerate(["AH", "CH", "DH", "BH"]):
    RF[n] = 120 + i
DYN = {"REG": 1, "RM": 2, "OPR": 3, "SBASE": 4, "SINDEX": 5}
# SEL:SIDX etc: mode 6 (by sidx) / 7 (by seg), group in the low bits

ALU = {"ADD": 0, "OR": 1, "ADC": 2, "SBB": 3, "AND": 4, "SUB": 5, "XOR": 6, "CMP": 7,
       "PASSA": 8, "PASSB": 9, "ANDN": 10, "SXB": 11, "SXW": 19, "OPALU": 12, "OPGRP": 13,
       "OPSH": 14, "PLO": 15, "DIVSTEP": 16, "BSHLD": 17, "BSHRD": 18,
       "PWA": 20, "BSH": 21, "PHI": 22, "ADDSC": 23,
       "ROL": 24, "ROR": 25, "RCL": 26, "RCR": 27, "SHL": 28, "SHR": 29, "SAL": 30, "SAR": 31}
ASRC = {"R": 0, "T": 1, "MDR": 2, "ZERO": 3, "FP": 4, "FLAGS": 5, "ADDR": 6, "CR0": 7}
BSRC = {"R": 0, "T": 1, "MDR": 2, "K": 3, "SZO": 4, "SZW": 5, "DSZ": 6, "ONE": 7}
WIDTH = {"8": 0, "16": 1, "32": 2, "OS": 3, "Z": 4, "AS": 5, "SS": 6, "W": 7}
FLG = {"F": 1, "FNC": 2, "FC": 3}
DEST = {"_": 0, "T": 1, "MDR": 2, "ADDR": 3, "FP": 4, "FLAGS": 5, "CR0": 6, "TM": 7}
MEM = {"RD": 1, "WR": 2, "FETCH": 3, "FETCHS": 4, "IN": 5, "OUT": 6, "RDL": 7}
CAP = {"LDOP": 1, "LDMODRM": 2, "LDSIB": 3}

MISC = ["NONE", "NEWINST", "SEGDS", "SEGSS", "SEGES_F", "SEGSS_F", "PFX_SEG", "PFX_OS",
        "PFX_AS", "PFX_REP", "PFX_LOCK", "SIDX_REG", "SIDX_OP43", "SIDX_OP53", "SIDX_CS",
        "CLC", "STC", "CMC", "CLD", "STD", "CLI", "STI", "CNT_Y",
        "CNT_DEC", "CNT_W", "CHKR", "CHKW", "HALT", "WF_SAHF", "IRQINH", "COF_NZ",
        "SETZ_8", "SETZ_16", "SETZ_OS", "SETZ_32", "LANE1", "LANE2", "LANE3", "INTFL",
        "WF_IRET", "SETAF", "CLRAF", "SETAFCF", "CLRAFCF",
        "SIDX_SS", "SIDX_OPLO", "SIDX_LXS", "CF_NZ", "INTA", "CLTS", "SIDX_DS", "SIDX_ES",
        "LDFLIM", "SAVESP", "SATTR", "SETCPL", "SATTR0", "CHKWA", "INTFL_P", "TLBFLUSH",
        "SIDX_FS", "SIDX_GS", "ZF0", "ZF1", "TLBWR", "TLBINV", "PHYSOFF", "SYSACC",
        "EXT0F", "TFTCLR", "NMITAKE", "NMIUNM", "MULU", "MULS", "CHKJ", "FAULTSET", "SHUTDOWN", "CNT_Y5", "SEGSIB", "JLCHK", "LDTBASE", "CHKFP", "PUSHPREP", "LDTSP"]
MISCS = {m: i for i, m in enumerate(MISC)}
assert len(MISC) <= 128, "too many special operations for the misc field"

# Labels the RTL needs the address of
RTL_LABELS = ["reset", "fetch", "irq", "limfault", "ud", "gpfault", "tlbmiss"]


class AsmError(Exception):
    pass


def parse_num(s):
    s = s.strip()
    neg = s.startswith("-")
    if neg:
        s = s[1:]
    if s.lower().startswith("0x"):
        v = int(s, 16)
    elif s.lower().endswith("h"):
        v = int(s[:-1], 16)
    else:
        v = int(s)
    return -v if neg else v


def is_num(s):
    try:
        parse_num(s)
        return True
    except ValueError:
        return False


class UInstr:
    def __init__(self, src, lineno):
        self.f = {}
        self.k = None
        self.target = None
        self.src = src
        self.lineno = lineno

    def set(self, field, val):
        if field in self.f and self.f[field] != val:
            raise AsmError(f"field {field} set twice ({self.f[field]} / {val})")
        self.f[field] = val

    def set_width(self, w):
        if w not in WIDTH:
            raise AsmError(f"bad width {w}")
        self.set("width", WIDTH[w])

    def set_k(self, v):
        v = int(v)
        if -32768 <= v <= 32767:
            enc = v & 0xFFFF
        elif 0 <= v <= 0xFFFFFFFF and (v & 0xFFFF) == 0xFFFF:
            enc = 0x10000 | (v >> 16)
        elif -0x80000000 <= v < 0 and ((v & 0xFFFFFFFF) & 0xFFFF) == 0xFFFF:
            enc = 0x10000 | ((v & 0xFFFFFFFF) >> 16)
        else:
            raise AsmError(f"constant {v:#x} has no encoding")
        if self.k is not None and self.k != enc:
            raise AsmError("two constants")
        self.k = enc


def rf_sel(text, ui, allow_width=True):
    """'RF[x]' or 'RF[x].w' -> 8-bit selector; sets the width field if given"""
    m = re.fullmatch(r"RF\[([A-Za-z0-9_:]+)\](?:\.(\w+))?", text.strip())
    if not m:
        raise AsmError(f"bad register reference {text}")
    name, w = m.group(1), m.group(2)
    if w:
        ui.set_width(w)
    if name in RF:
        return 0x80 | RF[name]
    if name in DYN:
        if not w:
            raise AsmError(f"{name} needs a width (RF[{name}].w)")
        return DYN[name] << 4
    if ":" in name:
        g, by = name.split(":")
        if g not in GROUPS or by not in ("SIDX", "SEG"):
            raise AsmError(f"bad register reference {text}")
        return ((6 if by == "SIDX" else 7) << 4) | GROUPS[g]
    raise AsmError(f"unknown register {name}")


def parse_operand(s):
    s = s.strip()
    if is_num(s):
        return ("K", parse_num(s))
    if s in ASRC or s in BSRC:
        return (s, None)
    raise AsmError(f"bad operand {s}")


def asm_alu(ui, lhs, rhs):
    m = re.fullmatch(r"(\w+)(?:\.(\w+))?\((.*)\)", rhs.strip())
    if not m:
        raise AsmError(f"bad ALU expression {rhs}")
    op, w, args = m.group(1), m.group(2), m.group(3)
    args = [parse_operand(a) for a in args.split(",")] if args.strip() else []
    if w:
        ui.set_width(w)

    def put_a(a):
        if a[0] not in ASRC:
            raise AsmError(f"{a[0]} cannot be the A operand")
        ui.set("asrc", ASRC[a[0]])

    def put_b(b):
        if b[0] not in BSRC:
            raise AsmError(f"{b[0]} cannot be the B operand")
        ui.set("bsrc", BSRC[b[0]])
        if b[0] == "K":
            ui.set_k(b[1])

    if op == "PASSA":
        # PASS by the A operand (MDR in a fetch: the bytes fetched)
        if len(args) != 1:
            raise AsmError("PASSA takes one operand")
        ui.set("aop", ALU["PASSA"])
        put_a(args[0])
    elif op == "PASS":
        if len(args) != 1:
            raise AsmError("PASS takes one operand")
        a = args[0]
        if a[0] in BSRC:
            ui.set("aop", ALU["PASSB"])
            put_b(a)
        else:
            ui.set("aop", ALU["PASSA"])
            put_a(a)
    elif op in ("SXB", "SXW"):
        ui.set("aop", ALU[op])
        put_b(args[0])
    elif op in ("ROL", "ROR", "RCL", "RCR", "SHL", "SHR", "SAL", "SAR", "OPSH"):
        ui.set("aop", ALU[op])
        put_a(args[0])
    elif op in ("PWA0", "PWA1", "TLA"):
        # One operation: the B operand's code chooses the form
        ui.set("aop", ALU["PWA"])
        ui.set("bsrc", {"PWA0": 0, "PWA1": 1, "TLA": 2}[op])
        if args:
            put_a(args[0])
    elif op in ("PLO", "PHI"):
        ui.set("aop", ALU[op])
    elif op in ("BSH", "BSHLD", "BSHRD", "DIVSTEP"):
        ui.set("aop", ALU[op])
        put_a(args[0])
        if len(args) > 1:
            put_b(args[1])
    elif op in ALU:
        if len(args) != 2:
            raise AsmError(f"{op} takes two operands")
        a, b = args
        commut = op in ("ADD", "OR", "AND", "XOR", "ADC")
        if (a[0] not in ASRC or b[0] not in BSRC) and commut and b[0] in ASRC and a[0] in BSRC:
            a, b = b, a
        ui.set("aop", ALU[op])
        put_a(a)
        put_b(b)
    else:
        raise AsmError(f"unknown ALU operation {op}")

    dests = [d.strip() for d in lhs.split(",")]
    dfield = []
    for d in dests:
        if d.startswith("RF["):
            ui.set("wsel", rf_sel(d, ui))
        elif d in DEST:
            dfield.append(d)
        else:
            raise AsmError(f"bad destination {d}")
    if len(dfield) > 1:
        if set(dfield) == {"T", "MDR"}:
            dfield = ["TM"]
        else:
            raise AsmError(f"destinations {dfield} cannot be combined")
    if dfield:
        ui.set("dest", DEST[dfield[0]])


def asm_stmt(ui, s, labels_used):
    s = s.strip()
    if not s:
        return
    toks = s.split()
    # sequencing
    if toks[0] == "if":
        m = re.fullmatch(r"if\s+(!?)(\w+)\s+(goto|call|ret|end)(?:\s+(\w+))?", s)
        if not m:
            raise AsmError(f"bad condition {s}")
        inv, c, act, tgt = m.groups()
        if c not in CONDS:
            raise AsmError(f"unknown condition {c}")
        ui.set("cond", (128 if inv else 0) | CONDS[c])
        ui.set("seq", SEQ[{"goto": "JMP", "call": "CALL", "ret": "RET", "end": "END"}[act]])
        if act in ("goto", "call"):
            if not tgt:
                raise AsmError("missing target")
            ui.target = tgt
            labels_used.add(tgt)
        return
    if toks[0] in ("goto", "call"):
        ui.set("seq", SEQ["JMP" if toks[0] == "goto" else "CALL"])
        ui.target = toks[1]
        labels_used.add(toks[1])
        return
    if s in ("ret", "end"):
        ui.set("seq", SEQ[s.upper()])
        return
    if s == "nop":
        return
    if s == "tret":
        ui.set("seq", SEQ["TRET"])
        return
    if s == "dispatch":
        ui.set("seq", SEQ["DISP"])
        return
    if toks[0] == "calleat":
        # callea, and T = the register at ModRM's reg field (Z wide)
        ui.set("seq", SEQ["CALL"])
        ui.set("cond", CONDS["EAMT"])
        ui.target = toks[1]
        labels_used.add(toks[1])
        return
    if toks[0] == "callea":
        # A memory operand: call the EA table (64-aligned) at the ModRM
        # byte's mode, back to the second microinstruction after this one;
        # a register: on to the next (RM read whole for an address)
        ui.set("seq", SEQ["CALL"])
        ui.set("cond", CONDS["EAM"])
        ui.target = toks[1]
        labels_used.add(toks[1])
        return
    if toks[0] == "callsw":
        if toks[1] != "EA":
            raise AsmError("callsw takes EA only")
        ui.set("seq", SEQ["CALL"])
        ui.set("cond", CONDS["SWEA"])
        ui.target = toks[2]
        labels_used.add(toks[2])
        return
    if toks[0] == "switch":
        if toks[1] not in MWSRC:
            raise AsmError(f"unknown switch source {toks[1]}")
        ui.set("seq", SEQ["MW"])
        ui.set("cond", MWSRC[toks[1]])
        ui.target = toks[2]
        labels_used.add(toks[2])
        return
    # register file read
    m = re.fullmatch(r"R\s*=\s*(RF\[.*)", s)
    if m:
        ui.set("rsel", rf_sel(m.group(1), ui))
        return
    # ALU
    if "=" in s:
        lhs, rhs = s.split("=", 1)
        asm_alu(ui, lhs, rhs)
        return
    if s in FLG:
        ui.set("flg", FLG[s])
        return
    if s in CAP:
        ui.set("cap", CAP[s])
        return
    if s in MISCS:
        ui.set("misc", MISCS[s])
        return
    m = re.fullmatch(r"(RD|WR|FETCH|FETCHS|IN|OUT|RDL)(?:\.(\w+))?", s)
    if m:
        op, w = m.groups()
        ui.set("mem", MEM[op])
        if op == "FETCHS":
            if w not in (None, "8"):
                raise AsmError("FETCHS is 8-bit")
            ui.set("msz", 1)
        elif w in ("8", "16", "32"):
            ui.set("msz", {"8": 1, "16": 2, "32": 3}[w])
        elif w and op != "FETCH":
            # Size 0: Z for data accesses (the width field stays the ALU's)
            if w != "Z":
                raise AsmError(f"{op} is Z, 8, 16 or 32 bits wide")
            ui.set("msz", 0)
        elif w:
            ui.set("msz", 0)
            ui.set_width(w)
        else:
            raise AsmError(f"{op} needs a size")
        return
    raise AsmError(f"unknown statement '{s}'")


def assemble(sources):
    code = []           # list of UInstr or None (padding)
    labels = {}
    entries = {}        # opcode index -> (label, lock)
    pending_ops = []
    default = None
    used = set()
    errors = []

    for path in sources:
        text = Path(path).read_text()
        lines = text.split("\n")
        i = 0
        buf = ""
        start = 0
        for lineno, raw in enumerate(lines, 1):
            line = raw.split("//")[0].rstrip()
            if line.endswith("\\"):
                if not buf:
                    start = lineno
                buf += line[:-1] + " "
                continue
            if buf:
                line = buf + line
                lineno = start
                buf = ""
            line = line.strip()
            if not line:
                continue
            where = f"{path}:{lineno}"
            try:
                if line.startswith("@op"):
                    parts = line[3:].replace(",", " ").split()
                    lock = ("lock" in parts, "zos" in parts)
                    for p in parts:
                        if p in ("lock", "zos"):
                            continue
                        if "-" in p:
                            a, b = p.split("-")
                            rng = range(int(a, 16), int(b, 16) + 1)
                        else:
                            rng = [int(p, 16)]
                        for o in rng:
                            idx = (0x100 | (o & 0xFF)) if o > 0xFF else o
                            pending_ops.append((idx, lock))
                    continue
                if line.startswith(".align"):
                    n = int(line.split()[1])
                    while len(code) % n:
                        code.append(None)
                    continue
                if line.startswith(".default"):
                    default = line.split()[1]
                    used.add(default)
                    continue
                m = re.match(r"(\w+):\s*(.*)", line)
                if m and "=" not in m.group(1):
                    lab = m.group(1)
                    if lab in labels:
                        raise AsmError(f"label {lab} defined twice")
                    labels[lab] = len(code)
                    for idx, lock in pending_ops:
                        if idx in entries:
                            raise AsmError(f"opcode {idx:#x} has two entries")
                        entries[idx] = (lab, lock)
                    pending_ops = []
                    line = m.group(2).strip()
                    if not line:
                        continue
                ui = UInstr(line, where)
                for st in line.split(";"):
                    asm_stmt(ui, st, used)
                code.append(ui)
            except AsmError as e:
                errors.append(f"{where}: {e}")
    if pending_ops:
        errors.append("@op without a label after it")
    for lab in used:
        if lab not in labels:
            errors.append(f"undefined label {lab}")
    for lab in RTL_LABELS:
        if lab not in labels:
            errors.append(f"missing label {lab} (the RTL needs it)")
    if len(code) > UDEPTH:
        errors.append(f"microcode too long: {len(code)} > {UDEPTH}")
    if errors:
        raise SystemExit("\n".join(errors))

    words = []
    for addr, ui in enumerate(code):
        if ui is None:
            words.append(0)
            continue
        w = 0
        try:
            if ui.target is not None and ui.k is not None:
                raise AsmError("a constant and a jump in one microinstruction")
            if ui.target is not None:
                ui.f["addr"] = labels[ui.target]
                if ui.f.get("seq") == SEQ["CALL"] and ui.f.get("cond") in (CONDS["SWEA"], CONDS["EAM"], CONDS["EAMT"]) \
                        and labels[ui.target] % 64:
                    raise AsmError(f"callsw table {ui.target} not aligned to 64")
                if ui.f.get("seq") == SEQ["MW"]:
                    span = {"REG": 8, "EA": 64, "SS": 4, "REG4": 32, "WSZ": 4, "MOD": 4, "RM": 8, "SIBM": 8}
                    src = [k for k, v in MWSRC.items() if v == ui.f["cond"]][0]
                    if labels[ui.target] % span[src]:
                        raise AsmError(f"switch table {ui.target} not aligned to {span[src]}")
            if ui.k is not None:
                if "cond" in ui.f:
                    raise AsmError("a constant and a condition in one microinstruction")
                w |= ui.k << KPOS[0]
            # The conditions on the ALU's result come from a short path of
            # their own (rtl/cpu386/cpu386.sv), for these operations only
            if "cond" in ui.f and ui.k is None and ui.f.get("seq") not in (SEQ["MW"],):
                alu_ok = {"AZ": ("SUB", "PASSA", "PASSB", "AND", "SHL"),
                          "AC": ("SUB", "SHL", "SHR"),
                          "AS": ("SUB", "PASSA", "PASSB", "AND"),
                          "ALT": ("SUB",)}
                for cn, ops in alu_ok.items():
                    if ui.f["cond"] & 127 == CONDS[cn] and \
                            ui.f.get("aop", 0) not in [ALU[o] for o in ops]:
                        raise AsmError(f"condition {cn} only with {', '.join(ops)}")
            # Memory operations and MDR as a destination conflict
            if ui.f.get("mem", 0) in (MEM["RD"], MEM["FETCH"], MEM["FETCHS"], MEM["IN"], MEM["RDL"]) \
                    and ui.f.get("dest", 0) in (DEST["MDR"], DEST["TM"]):
                raise AsmError("MDR written by both a read and the ALU")
            # A read of more than a byte fills MDR while the microinstruction
            # waits: the ALU would not see MDR as it was (a fetch writes MDR
            # only as it advances, its A operand MDR is the bytes fetched; a
            # read's (RD.Z, .16, .32) operand MDR is the data read: the load
            # and its use in one microinstruction)
            if ui.f.get("mem", 0) == MEM["RD"] and ui.f.get("msz", 0) != 1 \
                    and ui.f.get("bsrc") == BSRC["MDR"] and "aop" in ui.f \
                    and (ui.f["aop"] not in (ALU["PASSB"], ALU["SXB"], ALU["SXW"])
                         or "wsel" not in ui.f or ui.f.get("dest", 0) != 0 or "flg" in ui.f):
                raise AsmError("a read's data goes only to a register, by PASS, SXB or SXW")
            if ui.f.get("mem", 0) in (MEM["RD"], MEM["IN"]) and ui.f.get("msz", 0) != 1 \
                    and not (ui.f.get("mem") == MEM["RD"] and ui.f.get("bsrc") == BSRC["MDR"]) \
                    and "aop" in ui.f and (ui.f.get("asrc") == ASRC["MDR"] and ui.f["aop"] != ALU["PASSB"]
                                           or ui.f.get("bsrc") == BSRC["MDR"] and ui.f["aop"] != ALU["PASSA"]):
                raise AsmError("MDR used by the ALU during a read of more than a byte")
            if ui.f.get("mem", 0) in (MEM["FETCH"], MEM["FETCHS"]) and ui.f.get("dest", 0) == DEST["FP"]:
                raise AsmError("FP written by both a fetch and the ALU")
            if ui.f.get("misc") in (MISCS["CHKR"], MISCS["CHKW"]) and ui.f.get("dest", 0) == DEST["ADDR"]:
                raise AsmError("ADDR written by both a segment access and the ALU")
            if "rsel" in ui.f and "wsel" in ui.f and ui.f["rsel"] == ui.f["wsel"] and ui.f["rsel"] & 0x80:
                raise AsmError("reads and writes the same register")
            for name, val in ui.f.items():
                lo, wd = POS[name]
                if val >= (1 << wd):
                    raise AsmError(f"field {name} value {val} too wide")
                w |= val << lo
        except AsmError as e:
            errors.append(f"{ui.lineno}: {e}")
        words.append(w)
    if errors:
        raise SystemExit("\n".join(errors))
    return code, words, labels, entries, default


def main():
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    code, words, labels, entries, default = assemble(sys.argv[2:])
    hexw = (UWIDTH + 3) // 4
    # Two banks, as the RTL has them: 2048 and 1024 words
    for name, lo, hi in (("ucode0.hex", 0, 2048), ("ucode1.hex", 2048, UDEPTH)):
        with open(out / name, "w") as f:
            for i in range(lo, hi):
                f.write(f"{words[i] if i < len(words) else 0:0{hexw}x}\n")
    optab = []
    for idx in range(512):
        lab, lock = entries.get(idx, (default, (False, False)))
        # (bit 14: the 0Fh escape's entry, for D's read-ahead of the table)
        optab.append(labels[lab] | (0x1000 if lock[0] else 0) | (0x2000 if lock[1] else 0) |
                     (0x4000 if lab == "esc0f" else 0))
    with open(out / "optab.hex", "w") as f:
        for v in optab:
            f.write(f"{v:04x}\n")
    # (the same as a Gowin DPB's initial contents, 16 words a parameter,
    # the first lowest: rtl/cpu386/optab_rom.sv)
    with open(out / "optab_init.svh", "w") as f:
        f.write("// Generated by tools/uasm.py: do not edit\n")
        for p in range(32):
            row = optab[16 * p:16 * p + 16]
            f.write(f".INIT_RAM_{p:02X}(256'h{''.join(f'{w:04x}' for w in reversed(row))}),\n")
    inv = {}
    for k, v in labels.items():
        inv.setdefault(v, []).append(k)
    with open(out / "ucode.lst", "w") as f:
        for i, ui in enumerate(code):
            for lab in inv.get(i, []):
                f.write(f"{lab}:\n")
            if ui is None:
                continue
            f.write(f"{i:4d} {words[i]:0{hexw}x}  {ui.src}\n")
    with open(out / "ucode.svh", "w") as f:
        f.write("// Generated by tools/uasm.py: do not edit\n")
        f.write(f"localparam int UWIDTH = {UWIDTH};\nlocalparam int UDEPTH = {UDEPTH};\n")
        for name, (lo, wd) in POS.items():
            f.write(f"wire [{wd - 1}:0] u_{name} = uw[{lo + wd - 1}:{lo}];\n")
        f.write(f"wire [16:0] u_k = uw[{KPOS[0] + 16}:{KPOS[0]}];\n")
        # (the same fields of the microinstruction in the pipeline's first
        # stage, uwd: rtl/cpu386/cpu386.sv)
        for name, (lo, wd) in POS.items():
            f.write(f"wire [{wd - 1}:0] d_{name} = uwd[{lo + wd - 1}:{lo}];\n")
        f.write(f"wire [16:0] d_k = uwd[{KPOS[0] + 16}:{KPOS[0]}];\n")
        for prefix, table in (("SEQ", SEQ), ("MW", MWSRC), ("ALU", ALU), ("AS", ASRC),
                              ("BS", BSRC), ("WD", WIDTH), ("DST", DEST), ("MEM", MEM),
                              ("CAP", CAP)):
            for k, v in table.items():
                kk = {"8": "B", "16": "H", "32": "D"}.get(k, k)
                if kk == "_":
                    kk = "NONE"
                f.write(f"localparam {prefix}_{kk} = {v};\n")
        for i, c in enumerate(COND):
            f.write(f"localparam C_{c} = {i};\n")
        for i, m in enumerate(MISC):
            f.write(f"localparam M_{m} = {i};\n")
        for lab in RTL_LABELS:
            f.write(f"localparam [11:0] U_{lab.upper()} = 12'd{labels[lab]};\n")
    with open(out / "ucode_labels.h", "w") as f:
        f.write("// Generated by tools/uasm.py: do not edit\n")
        for lab, a in sorted(labels.items(), key=lambda x: x[1]):
            f.write(f"#define U_{lab.upper()} {a}\n")
        f.write("static const struct { const char *name; int addr; } ulabels[] = {\n")
        for lab, a in sorted(labels.items(), key=lambda x: x[1]):
            f.write(f'    {{"{lab}", {a}}},\n')
        f.write("    {0, -1}};\n")
    used = sum(1 for c in code if c is not None)
    print(f"uasm: {used} microinstructions ({len(code)} with padding) of {UDEPTH}, "
          f"{UWIDTH} bits, {len(entries)} opcode entries")


if __name__ == "__main__":
    main()
