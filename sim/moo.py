#!/usr/bin/env python3
"""SingleStepTests 80386 (MOO format) for the CPU harness.

    moo.py show FILE [N]           print the first N tests of a .MOO.gz file
    moo.py convert FILE OUT [-n N] the first N tests in tb386.cpp's format

Binary format (little endian), "T386" then per test:
    u16 name length, name
    u32 initial regs[20]     (cr0 cr3 eax ebx ecx edx esi edi ebp esp
                              cs ds es fs gs ss eip eflags dr6 dr7)
    u32 n, n x (u32 address, u8 value)        initial memory
    u32 final mask, u32 final regs[20]        (unchanged ones copied in)
    u32 eflags mask (1 = compare)
    u32 n, n x (u32 address, u8 value)        final memory
    u8  exception number (0xff: none), u32 address of the pushed flags
"""

import gzip
import struct
import sys
import csv
from pathlib import Path

REGS = ["cr0", "cr3", "eax", "ebx", "ecx", "edx", "esi", "edi", "ebp", "esp",
        "cs", "ds", "es", "fs", "gs", "ss", "eip", "eflags", "dr6", "dr7"]
EFLAGS_IDX = REGS.index("eflags")

# Flags a 386 defines: CF PF AF ZF SF TF IF DF OF IOPL NT RF VM
EFLAGS_DEFINED = 0x00037FD5


def chunks(data, pos=0, end=None):
    end = len(data) if end is None else end
    while pos + 8 <= end:
        cid = data[pos:pos + 4].decode("ascii")
        ln = struct.unpack_from("<I", data, pos + 4)[0]
        yield cid, pos + 8, ln
        pos += 8 + ln


def parse_regs32(data, p):
    mask = struct.unpack_from("<I", data, p)[0]
    vals = {}
    q = p + 4
    for i in range(32):
        if mask & (1 << i):
            vals[REGS[i]] = struct.unpack_from("<I", data, q)[0]
            q += 4
    return vals


def parse_ram(data, p):
    n = struct.unpack_from("<I", data, p)[0]
    return [struct.unpack_from("<IB", data, p + 4 + 5 * i) for i in range(n)]


def parse_state(data, p, ln):
    st = {"regs": {}, "ram": [], "mask": {}}
    for cid, q, l in chunks(data, p, p + ln):
        if cid == "RG32":
            st["regs"] = parse_regs32(data, q)
        elif cid == "RM32":
            st["mask"] = parse_regs32(data, q)
        elif cid == "RAM ":
            st["ram"] = parse_ram(data, q)
    return st


def parse(path):
    data = gzip.open(path).read() if str(path).endswith(".gz") else open(path, "rb").read()
    tests = []
    top_mask = {}
    for cid, p, ln in chunks(data):
        if cid == "RM32":
            top_mask = parse_regs32(data, p)
        if cid != "TEST":
            continue
        t = {"idx": struct.unpack_from("<I", data, p)[0], "exc": None}
        for sid, q, l in chunks(data, p + 4, p + ln):
            if sid == "NAME":
                n = struct.unpack_from("<I", data, q)[0]
                t["name"] = data[q + 4:q + 4 + n].decode("ascii", "replace")
            elif sid == "BYTS":
                n = struct.unpack_from("<I", data, q)[0]
                t["bytes"] = data[q + 4:q + 4 + n]
            elif sid == "INIT":
                t["init"] = parse_state(data, q, l)
            elif sid == "FINA":
                t["final"] = parse_state(data, q, l)
            elif sid == "EXCP":
                t["exc"] = struct.unpack_from("<BI", data, q)
            elif sid == "HASH":
                t["hash"] = data[q:q + 20].hex()
        t["top_mask"] = top_mask
        tests.append(t)
    return tests


def flags_umask(path):
    """Undefined flags of an opcode from the suite's 80386.csv (f_umask)"""
    stem = Path(path).name.split(".MOO")[0]
    # Strip size prefixes: the CSV lists base opcodes
    op = stem
    while op[:2] in ("66", "67") and len(op) > 2:
        op = op[2:]
    csvp = Path(path).resolve().parents[1] / "80386.csv"
    try:
        with open(csvp) as f:
            for row in csv.DictReader(f):
                key = row["op"] + ("." + row["ex"] if row["ex"] else "")
                if key == op or row["op"] == op:
                    if row["f_umask"]:
                        return int(row["f_umask"], 16) | 0xFFFF0000
                    return 0xFFFFFFFF
    except FileNotFoundError:
        pass
    return 0xFFFFFFFF


def revoked(path):
    p = Path(path).resolve().parents[1] / "revocation_list.txt"
    try:
        return {l.strip().lower() for l in open(p) if l.strip()}
    except FileNotFoundError:
        return set()


def convert(path, out, n):
    tests = parse(path)
    rev = revoked(path)
    um = flags_umask(path)
    with open(out, "wb") as f:
        f.write(b"T386")
        cnt = 0
        for t in tests:
            if cnt >= n:
                break
            if t.get("hash", "") in rev:
                continue
            cnt += 1
            name = t["name"].encode()
            f.write(struct.pack("<H", len(name)) + name)
            ir = t["init"]["regs"]
            f.write(struct.pack("<20I", *[ir.get(r, 0) for r in REGS]))
            ram = t["init"]["ram"]
            f.write(struct.pack("<I", len(ram)))
            for a, v in ram:
                f.write(struct.pack("<IB", a, v))
            fr = t["final"]["regs"]
            fmask = 0
            vals = []
            for i, r in enumerate(REGS):
                if r in fr:
                    fmask |= 1 << i
                vals.append(fr.get(r, ir.get(r, 0)))
            f.write(struct.pack("<I", fmask) + struct.pack("<20I", *vals))
            m = EFLAGS_DEFINED & um
            for mk in (t["top_mask"], t["final"]["mask"]):
                if "eflags" in mk:
                    m &= mk["eflags"]
            f.write(struct.pack("<I", m))
            ram = t["final"]["ram"]
            f.write(struct.pack("<I", len(ram)))
            for a, v in ram:
                f.write(struct.pack("<IB", a, v))
            e = t["exc"]
            f.write(struct.pack("<BI", e[0], e[1]) if e else struct.pack("<BI", 0xFF, 0))


def show(path, n):
    for t in parse(path)[:n]:
        print(t["idx"], t["name"], t["bytes"].hex(), "exc", t["exc"])
        print("  init", {k: hex(v) for k, v in t["init"]["regs"].items()})
        print("  final", {k: hex(v) for k, v in t["final"]["regs"].items()},
              "mask", t["final"]["mask"], "top", t["top_mask"])
        print("  ram final", t["final"]["ram"][:8])


if __name__ == "__main__":
    if sys.argv[1] == "show":
        show(sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 3)
    elif sys.argv[1] == "convert":
        n = 1 << 30
        if "-n" in sys.argv:
            n = int(sys.argv[sys.argv.index("-n") + 1])
        convert(sys.argv[2], sys.argv[3], n)
