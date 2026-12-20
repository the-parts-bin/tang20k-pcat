#!/usr/bin/env python3
"""Puts the PC's ROMs together as the image the board's flash holds at
1 MB (rtl/rom_loader.sv): the eight bytes "PCATROM1", then 256K for
C0000-FFFFF, FFh where no ROM is.

    mkrom.py OUT ROM@ADDRESS...

ADDRESS is hex, C0000 to FFFFF; a ROM may not reach past its 64K (the
system BIOS goes at 100000 minus its size).
"""

import sys

BASE, SIZE = 0xC0000, 0x40000


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    image = bytearray(b"\xff" * SIZE)
    used = []
    for spec in argv[1:]:
        path, _, at = spec.rpartition("@")
        addr = int(at, 16)
        data = open(path, "rb").read()
        if addr < BASE or addr + len(data) > BASE + SIZE:
            print(f"{path}: {len(data)} bytes at {addr:05X} do not fit in C0000-FFFFF", file=sys.stderr)
            return 1
        for a, n, p in used:
            if addr < a + n and a < addr + len(data):
                print(f"{path} at {addr:05X} overlaps {p} at {a:05X}", file=sys.stderr)
                return 1
        used.append((addr, len(data), path))
        image[addr - BASE:addr - BASE + len(data)] = data
    open(argv[0], "wb").write(b"PCATROM1" + image)
    for a, n, p in sorted(used):
        print(f"{a:05X}-{a + n - 1:05X}  {p}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
