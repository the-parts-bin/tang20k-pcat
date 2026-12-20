# tang20k-pcat

A 386-based PC/AT for the Sipeed Tang Nano 20K (Gowin GW2AR-18), as
tang20k-pcxt is an XT. The CPU is an 80386 written from scratch, fully
microcoded, built for the least logic. Around it is an AT-class machine
(`rtl/pcat.sv`) built for speed and software compatibility, not for an
AT's timing: the bus is 32 bits wide everywhere it can be, as on a
local-bus PC.

## The machine (`rtl/pcat.sv`)

- 386 at 25.2 MHz (the VGA's dot clock, the whole design's one clock).
- 7.5 MB RAM in the SDRAM: 640K and 6912K extended. The CPU's memory goes
  through an 8 KB direct-mapped write-through cache with a 4-word write
  queue. A20 is gated by the 8042 and by port 92h.
- The Bochs legacy ROM BIOS (LGPL) and the Bochs VGA BIOS, loaded from the
  board's flash into SDRAM.
- Two 8259s (`rtl/chipset/at_pic.sv`), an 8042 with the keyboard behind it
  (`at_kbc.sv`: USB keyboards as set 1 scan codes), an MC146818 RTC/CMOS
  (`at_rtc.sv`, set up for the BIOS: no floppies, the hard disk first, no
  F12 menu), 8237 DMA (`at_dma.sv`: all its registers, transfers on the
  Sound Blaster's channel 1 alone), 8253 PIT (KFPC-XT), port 61h with the
  refresh toggle.
- VGA (from tang20k-pcxt) on HDMI, with HDMI sound.
- The SD card as an IDE disk at 1F0h (IRQ 14), with 32-bit PIO (`insd`
  moves a dword per access).
- Sound Blaster 2.0 with OPL2 (IRQ 7, DMA 1), AdLib, COM1 with a serial
  mouse, the PC's link to the computer over the board's USB serial port.
- Debug ports E9h and 402h/403h (the BIOS's messages) go out that link.

In simulation the BIOS does its POST, finds the disk, and boots FreeDOS to
the prompt. In the FPGA: about 16.5k of 20.7k logic cells, 45 of 46 block
RAMs, timing met at 25.2 MHz (27.1 MHz).

## The CPU (`rtl/cpu386/cpu386.sv`)

The whole 386 instruction set and its system architecture are in it:
- real mode, 16- and 32-bit operand and address sizes, all of the 386's
  instructions (no coprocessor);
- protected mode: descriptors and segment checks, LDT, privilege levels,
  call gates (with parameter copying), interrupt and trap gates;
- task switches through TSSs and task gates (386 TSSs);
- paging with a TLB;
- virtual 8086 mode, the I/O permission bitmap;
- hardware interrupts, NMI, single-step.

In the FPGA on its own (`syn/build.sh`: the core with a block RAM and LEDs
around it), placed and routed:

| | |
|---|---|
| Logic | 3658 (3307 LUT, 255 ALU, 16 LUT RAM), 18% of the GW2AR-18 |
| Registers | 618 |
| Block RAM | 18: microcode 12, opcode table 1, register file, TLB, queue 5 |
| DSP | 1 multiplier (36 × 36) |
| Clock | 35 MHz (24 logic levels) |

For comparison, the XT's 80186 (tang20k-pcxt) is 5.4k LUTs. The smallest
version of this core (a byte-wide bus, microcode loops for shifts,
multiplication and the segment checks) was 2104 LUTs; the speed-ups cost
about 1550:

| speed-up | about |
|---|---|
| barrel shifter (one rotator and masks) | 380 LUTs |
| 32-bit bus: the data rotator, byte enables, two-dword accesses | 200 LUTs |
| segment base and limit check in hardware | 150 LUTs |
| 8-byte prefetch queue, its translation and its dispatch | the rest |
| multiplier | a DSP block |

How it is small: almost everything is microcode (about 2100
microinstructions of 72 bits). The hardware is a register-transfer machine:
- **Register file in block RAM.** One 128 × 32 block RAM holds the general
  registers, the segment registers with their descriptor caches, GDTR,
  IDTR, CR2, CR3, the debug registers and microcode temporaries. Its output
  register is an operand register.
- **One 32-bit ALU** with a barrel shifter (a rotator) and a DSP multiplier.
  Division is a microcode loop, a bit a clock.
- **A 32-bit bus with byte enables.** An unaligned access is two dword
  cycles, through one byte rotator. Instructions come through an 8-byte
  prefetch queue that fetches in the bus's idle cycles.
- **Microcode does the protected mode.** Descriptor fetches, page walks and
  task switches are microcode; the hardware has only what must be fast: 4
  check bits per segment, a shadow of the segment bases and limits for the
  address and limit check, the TLB, the fetch limit.

`docs/cpu386.md` describes the design and the microcode in detail.

### How far it is tested

- **SingleStepTests' 80386 real-mode suite** (1,758,699 hardware-recorded
  tests, every opcode with every operand and address size): 1,758,683 pass.
  The 16 that do not:
  - 10 are AAM 0's flags after its divide error, which follow no rule I
    could find.
  - 6 read port 22h, a register of the 386EX the tests were recorded on.
  The core reproduces the 386's undocumented behaviour that the suite shows:
  the scaled base of a SIB byte without index, IDIV's quotient of -128 that
  it should not accept, SHLD/SHRD by more than 16, byte shifts by 16 and 24,
  POPAD's ESP, PUSHAD's order of writes.
- **Protected mode: test ROMs run on QEMU and on the core**, whose output is
  compared. They cover system instructions, segment loads and every check,
  limits including expand-down, LAR/LSL/VERR/VERW/ARPL, the IDT, 16-bit code,
  paging and page faults, level 3, call gates, task switches, V86 and the I/O
  bitmap, single-step. QEMU does not check data segment limits and access
  rights, so those results (in `pm1.expect`) were checked against the 386's
  rules instead. Hardware interrupts are tested on the core alone
  (`irq.expect`), and so is the speed (`bench`: `sim/pmtest.sh bench
  --core-only` prints clocks per instruction; `-lat N` on `sim/obj/Vcpu386`
  gives memory N wait clocks).

Speed, on `tools/cputest/bench.asm` (ordinary 16-bit real-mode and 32-bit
protected-mode loops), in clocks per instruction:

| memory latency (clocks) | 0 | 1 | 2 | 4 |
|---|---|---|---|---|
| this core | 8.5 | 9.5 | 10.7 | 12.9 |
| the byte-bus version | 12.9 | | 22.5 | |

A 386 averages about 5 clocks per instruction. At 25 MHz this core is
somewhere between a 286 and a 386SX at the same clock.

Not there yet: the 386's debug registers do nothing (they are stored). A
fault while a task switch loads segment registers is reported as #GP or #NP
where a 386 reports #TS. Double faults are not detected. 286 TSSs are not
supported (#GP).

## Building and testing

Verilator 5, Python 3, nasm, QEMU (`qemu-system-i386`) for the protected
mode comparisons, Gowin EDA for the FPGA (as tang20k-pcxt: `~/gowin/IDE` or
`$GOWIN_HOME`).

    make -C sim cpu              # the real-mode suite (fetched into cache/, ~600 MB; ~6 min)
    make -C sim cpu1 OP=0FA5     # one opcode file, every failure shown (T=n traces test n)
    sim/pmtest.sh pm1            # a protected mode test ROM (pm1 pm2 pm3; irq: core only)
    syn/build.sh                 # the core in the FPGA: size and speed

    make fetch roms              # the third-party pieces, then build/roms.bin
    make bitstream               # impl/pnr/pcat.fs
    make flash                   # the bitstream and the ROMs into the board's flash
    make -C sim boot             # the system: BIOS POST (frames in sim/out/boot)
    make -C sim dos DISK=... MS=5000   # boot a disk image from the SD card model

The suite: `sim/fetch.sh` downloads it (pinned) into `cache/singlestep/80386`;
`sim/moo.py` converts its MOO files for the testbench (`sim/tb386.cpp`).

The microcode is in `ucode/*.u`; `tools/uasm.py` assembles it into
`build/ucode` (the ROM images, the opcode table, and a header with the
microword's fields for the RTL).

## Sources and licence

GPL-3.0-or-later, as tang20k-pcxt. The test suite is SingleStepTests'
(`https://github.com/SingleStepTests/80386`, by Daniel Balsom), downloaded,
not included.
