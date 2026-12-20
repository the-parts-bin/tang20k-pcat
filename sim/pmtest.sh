#!/usr/bin/env bash
# Runs a protected mode test ROM (tools/cputest/NAME.asm) on QEMU and on the
# core (sim/obj/Vcpu386 -rom), and compares what they print. Where QEMU does
# not do what a 386 does (it skips the data segments' limit and access
# checks), tools/cputest/NAME.expect has the output checked by hand against
# the 386's rules, and the core is compared with that instead.
#
#   sim/pmtest.sh NAME [--qemu-only | --core-only]
set -euo pipefail
cd "$(dirname "$0")/.."
name=$1
out=sim/out/pm
mkdir -p $out
nasm -f bin -I tools/cputest/ -o $out/$name.bin tools/cputest/$name.asm
if [ "${2-}" != --core-only ]; then
    rm -f $out/$name.qemu
    timeout 20 qemu-system-i386 -cpu 486 -m 16 -bios $out/$name.bin -display none -no-reboot \
        -chardev file,id=dbg,path=$out/$name.qemu -device isa-debugcon,iobase=0xe9,chardev=dbg \
        -device isa-debug-exit,iobase=0xf4,iosize=1 || true
fi
if [ "${2-}" != --qemu-only ]; then
    sim/obj/Vcpu386 -rom $out/$name.bin > $out/$name.core || true
fi
ref=
[ "${2-}" = "" ] && ref=$out/$name.qemu
[ "${2-}" != --qemu-only ] && [ -e tools/cputest/$name.expect ] && ref=tools/cputest/$name.expect
if [ -n "$ref" ]; then
    if diff -u $ref $out/$name.core > $out/$name.diff; then
        echo "$name: same output ($(wc -l < $out/$name.core) lines)"
    else
        echo "$name: differs, see $out/$name.diff"
        head -40 $out/$name.diff
        exit 1
    fi
fi
