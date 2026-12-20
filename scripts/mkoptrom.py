#!/usr/bin/env python3
"""Pads an option ROM image to the size in its header (byte 2, in 512-byte
blocks) and sets its last byte so that all bytes add up to 0 modulo 256, as
the BIOS checks when it scans for option ROMs. Bytes can be changed first
(e.g. a ROM's built-in settings), each with --set OFFSET=VALUE (hex).

    mkoptrom.py [--set OFFSET=VALUE]... IN OUT
"""

import sys


def main(argv):
    sets = []
    while len(argv) >= 2 and argv[0] == "--set":
        off, _, val = argv[1].partition("=")
        sets.append((int(off, 16), int(val, 16)))
        argv = argv[2:]
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    data = bytearray(open(argv[0], "rb").read())
    if data[:2] != b"\x55\xaa":
        print(f"{argv[0]}: no option ROM signature", file=sys.stderr)
        return 1
    size = data[2] * 512
    if len(data) > size:
        print(f"{argv[0]}: {len(data)} bytes, more than the {size} in its header", file=sys.stderr)
        return 1
    for off, val in sets:
        data[off] = val
    data += b"\xff" * (size - len(data))
    data[-1] = 0
    data[-1] = -sum(data) & 0xFF
    open(argv[1], "wb").write(data)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
