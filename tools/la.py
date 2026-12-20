#!/usr/bin/env python3
"""The computer's side of the logic analyser (rtl/la.sv), and a keyboard,
through the board's USB serial port (rtl/serial/serial_link.sv).

    la.py arm SET [--when F=V,...] [--only F=V,...] [--post N] [--now]
    la.py force | stop | status
    la.py dump FILE.la            the capture into FILE.la (then decode it)
    la.py decode FILE.la [--raw]  one event a line, time from the trigger
    la.py run SET [--when ...] [--only ...] [--post N] [--wait S] FILE.la
                                  arm, wait for the trigger, dump, decode
    la.py type TEXT               keys on the PC's keyboard ("\\n" Enter,
                                  "\\e" Esc, "|" half a second's pause)

SET: bus, pc, bv or io (their fields below, from pcat.sv). F=V: a field
equal to V (hex), e.g. --when cs=70,eip=1f96 or --only port=220/fff0 (a
value/mask pair: the mask's ones only). --port: the serial port (default
the board's; a simulation's --pty link works too).
"""

import argparse
import glob
import struct
import sys
import time

CLK_HZ = 32_000_000

# The probe sets' fields: name -> (high bit, low bit)
SETS = {
    "bus": {"we": (63, 63), "io": (62, 62), "code": (61, 61), "inta": (60, 60),
            "be": (59, 56), "addr": (55, 32), "data": (31, 0)},
    "pc": {"cs": (63, 48), "eip": (47, 16), "cpl": (15, 14), "pe": (13, 13),
           "vm": (12, 12), "if": (11, 11), "vec": (7, 0)},
    "bv": {"vec": (63, 56), "we": (55, 55), "io": (54, 54), "code": (53, 53), "pe": (52, 52),
           "be": (51, 48), "addr": (47, 24), "data": (23, 0)},
    "io": {"port": (63, 48), "byte": (47, 40), "wr": (39, 39), "rd": (38, 38),
           "irq": (37, 22), "intr": (21, 21), "inta": (20, 20), "dma_rd": (19, 19),
           "dma_wr": (18, 18), "dack1": (17, 17), "drq": (16, 16), "a20": (15, 15),
           "hlt": (14, 14), "req": (13, 13), "bst": (11, 8), "vec": (7, 0)},
}
SET_NUM = {n: i for i, n in enumerate(SETS)}
STATES = ["idle", "armed", "triggered", "done"]


def field(v, hi, lo):
    return (v >> lo) & ((1 << (hi - lo + 1)) - 1)


def conds(setname, spec):
    """'f=v,f=v/m' -> (mask, match) over the set's 64 bits"""
    mask = match = 0
    if not spec:
        return 0, 0
    for part in spec.split(","):
        name, _, val = part.partition("=")
        if name not in SETS[setname]:
            sys.exit(f"{setname} has no field {name} (it has {', '.join(SETS[setname])})")
        hi, lo = SETS[setname][name]
        width = hi - lo + 1
        v, _, m = val.partition("/")
        v = int(v, 16)
        m = int(m, 16) if m else (1 << width) - 1
        mask |= m << lo
        match |= (v & m) << lo
    return mask, match


class Link:
    def __init__(self, port):
        import serial
        if port is None:
            ports = glob.glob("/dev/serial/by-id/*20K_s_FRIEND*-if01*")
            if not ports:
                sys.exit("no board found (--port)")
            port = ports[0]
        self.s = serial.Serial(port, 115200, timeout=0.2)

    def cmd(self, op, setnum=0, flags=0, post=0, mask=0, match=0, qmask=0, qmatch=0):
        b = bytes([ord(op), setnum, flags]) + struct.pack("<H", post) + \
            struct.pack("<QQQQ", mask, match, qmask, qmatch)
        b += bytes(40 - len(b))
        self.s.write(b"\xf5L" + b)

    def reply(self, op, timeout=60.0):
        """the 11-byte header of a reply ('L' 'A' op ...), other bytes skipped"""
        buf = b""
        end = time.time() + timeout
        while time.time() < end:
            buf += self.s.read(64)
            i = buf.find(b"LA" + op.encode())
            if i >= 0 and len(buf) >= i + 11:
                h = buf[i:i + 11]
                self.rest = buf[i + 11:]
                _, _, st, setnum, trig, wp, held = struct.unpack("<2sBBBHHH", h)
                return {"state": st, "set": setnum, "trig": trig, "wp": wp, "held": held}
        sys.exit("no reply from the logic analyser")

    def read(self, n, quiet=30.0):
        """n bytes; gives up after `quiet` seconds without any (a
        simulation's link is slow)"""
        buf = self.rest
        last = time.time()
        while len(buf) < n and time.time() - last < quiet:
            b = self.s.read(n - len(buf))
            if b:
                buf += b
                last = time.time()
        if len(buf) < n:
            sys.exit(f"dump cut short: {len(buf)} of {n} bytes")
        return buf[:n]

    def key(self, mods, code):
        self.s.write(b"\xf5K" + bytes([mods, 0, code, 0, 0, 0]))


def status(link):
    link.cmd("S")
    r = link.reply("S")
    names = list(SETS)
    print(f"{STATES[r['state']]} set={names[r['set']]} entries={r['held']} trigger at {r['trig']}")
    return r


def dump(link, path):
    link.cmd("D")
    r = link.reply("D")
    data = link.read(9 * r["held"])
    # the trigger's place among the entries held (oldest first)
    first = (r["wp"] - r["held"]) % 1024
    trig = (r["trig"] - first) % 1024
    with open(path, "wb") as f:
        f.write(struct.pack("<4sBHH", b"LA01", r["set"], r["held"], trig) + data)
    print(f"{r['held']} entries ({list(SETS)[r['set']]}) to {path}")


def decode(path, raw=False):
    d = open(path, "rb").read()
    magic, setnum, held, trig = struct.unpack("<4sBHH", d[:9])
    setname = list(SETS)[setnum]
    fields = SETS[setname]
    ents = []
    t = 0
    after_gap = False
    for i in range(held):
        e = d[9 + 9 * i: 18 + 9 * i]
        v = int.from_bytes(e[:8], "little")
        delta = e[8]
        if delta == 0:
            t += v & 0xffffffff
            after_gap = True
            if raw:
                ents.append((t, None, i))
            continue
        if not after_gap:
            t += delta
        after_gap = False
        ents.append((t, v, i))
    t0 = next((t for t, v, i in ents if i == trig), 0)
    for t, v, i in ents:
        us = (t - t0) / CLK_HZ * 1e6
        mark = "T" if i == trig else " "
        if v is None:
            print(f"{us:12.2f} {mark} (gap)")
            continue
        parts = []
        for name, (hi, lo) in fields.items():
            w = (hi - lo + 4) // 4
            parts.append(f"{name}={field(v, hi, lo):0{w}x}")
        print(f"{us:12.2f} {mark} " + " ".join(parts))


# USB HID usages for typing
def hid(ch):
    shifted = '!@#$%^&*()_+{}|:"~<>?'
    plain = "1234567890-=[]\\;'`,./"
    if "a" <= ch <= "z":
        return 0, 4 + ord(ch) - ord("a")
    if "A" <= ch <= "Z":
        return 2, 4 + ord(ch) - ord("A")
    if "1" <= ch <= "9":
        return 0, 30 + ord(ch) - ord("1")
    if ch == "0":
        return 0, 39
    table = {"\n": 40, "\x1b": 41, "\b": 42, "\t": 43, " ": 44, "-": 45, "=": 46, "[": 47,
             "]": 48, "\\": 49, ";": 51, "'": 52, "`": 53, ",": 54, ".": 55, "/": 56}
    if ch in table:
        return 0, table[ch]
    if ch in shifted:
        return 2, hid(plain[shifted.index(ch)])[1]
    sys.exit(f"cannot type {ch!r}")


def type_text(link, text):
    text = text.replace("\\n", "\n").replace("\\e", "\x1b")
    for ch in text:
        if ch == "|":
            time.sleep(0.5)
            continue
        mods, code = hid(ch)
        link.key(mods, code)
        time.sleep(0.03)
        link.key(0, 0)
        time.sleep(0.03)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("op")
    ap.add_argument("args", nargs="*")
    ap.add_argument("--port")
    ap.add_argument("--when", default="")
    ap.add_argument("--only", default="")
    ap.add_argument("--post", type=int, default=500)
    ap.add_argument("--now", action="store_true")
    ap.add_argument("--wait", type=float, default=30.0)
    ap.add_argument("--raw", action="store_true")
    a = ap.parse_intermixed_args()

    if a.op == "decode":
        decode(a.args[0], a.raw)
        return
    link = Link(a.port)
    if a.op in ("arm", "run"):
        setname = a.args[0]
        if setname not in SETS:
            sys.exit(f"sets: {', '.join(SETS)}")
        mask, match = conds(setname, a.when)
        qmask, qmatch = conds(setname, a.only)
        link.cmd("A", SET_NUM[setname], 1 if (a.now or not a.when) else 0,
                 min(a.post, 1023), mask, match, qmask, qmatch)
        if a.op == "run":
            end = time.time() + a.wait
            while True:
                link.cmd("S")
                r = link.reply("S")
                if r["state"] == 3 or time.time() > end:
                    break
                time.sleep(0.2)
            dump(link, a.args[1])
            decode(a.args[1], a.raw)
    elif a.op == "force":
        link.cmd("F")
    elif a.op == "stop":
        link.cmd("X")
    elif a.op == "status":
        status(link)
    elif a.op == "dump":
        dump(link, a.args[0])
    elif a.op == "type":
        type_text(link, " ".join(a.args))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
