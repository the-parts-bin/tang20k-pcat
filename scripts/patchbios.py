#!/usr/bin/env python3
"""Patches the Bochs legacy BIOS (the pinned build in scripts/fetch.manifest)
for a real drive.

    patchbios.py IN OUT

ata_cmd_data_io waits for BSY to clear after each sector only when reading
(`if (ioflag == 0) await_ide(NOT_BSY, ...)`), then checks the status at
once: on a write it wants DRDY (last sector) or DRDY|DRQ (more to come)
straight after the data. Bochs's disk is done the moment the data is in;
a real drive (ours: the SD card) is busy writing, so every write failed
("General failure writing drive C"). The patch makes the jump that skips
the wait for writes fall through, and keeps the image's byte sum at 0
(its last byte is the checksum).
"""

import sys

# mov ax,[bp+4] (ioflag); test ax,ax; jne +11h; push 32000 (IDE_TIMEOUT)
OFFSET = 0x2C72
BEFORE = bytes.fromhex("8b460485c07511b8007d50")
AFTER = bytes.fromhex("8b460485c07500b8007d50")


def main(argv):
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    d = bytearray(open(argv[0], "rb").read())
    if len(d) != 0x10000 or d[OFFSET:OFFSET + len(BEFORE)] != BEFORE or sum(d) & 0xFF:
        print(f"{argv[0]}: not the BIOS this patch is for", file=sys.stderr)
        return 1
    d[OFFSET:OFFSET + len(AFTER)] = AFTER
    d[0xFFFF] = (d[0xFFFF] - sum(d)) & 0xFF
    assert sum(d) & 0xFF == 0
    open(argv[1], "wb").write(d)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
