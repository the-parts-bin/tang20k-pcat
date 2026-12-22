# tang20k-pcat

A 386-based PC/AT for the Sipeed Tang Nano 20K (Gowin GW2AR-18), as
tang20k-pcxt is an XT. The CPU is an 80386 written from scratch, fully
microcoded. Around it is an AT-class machine (`rtl/pcat.sv`) built for
speed and software compatibility, not for an AT's timing: the bus is 32
bits wide everywhere it can be, as on a local-bus PC.

It runs MS-DOS 6.22, FreeDOS, DOS/4GW programs, Doom and Ultima VII. Doom's
`-timedemo demo1` runs at 8.9 fps with the CPU at 50.4 MHz.

## The machine (`rtl/pcat.sv`)

- The 386 at 50.4 MHz; the SDRAM at 100.8 MHz, twice that, with the
  machine on a synchronous bridge (`rtl/mem/sdram_bridge.sv`).
- 7.5 MB RAM in the SDRAM: 640K and 6912K extended. The CPU's memory goes
  through an 8 KB direct-mapped write-through cache; writes are posted into
  a 4-word queue. A20 is gated by the 8042 and by port 92h.
- The Bochs legacy ROM BIOS and the Bochs VGA BIOS, loaded from the board's
  flash into SDRAM.
- Two 8259s (`rtl/chipset/at_pic.sv`), an 8042 with the keyboard behind it
  (`at_kbc.sv`: USB keyboards as set 1 scan codes), an MC146818 RTC/CMOS
  (`at_rtc.sv`, set up for the BIOS: no floppies, the hard disk first, no
  F12 menu), 8237 DMA (`at_dma.sv`: all its registers, transfers on the
  Sound Blaster's channel 1 alone), an 8253 PIT (`at_pit.sv`), port 61h
  with the refresh toggle.
- VGA (`rtl/video/vga.sv`, adapted from kr260-pc) on HDMI, with HDMI sound.
  Its display pipeline runs on the machine's clock and fills a FIFO that
  the 25.2 MHz dot clock empties; the text and graphics modes come out
  640 dots wide.
- The SD card as an IDE disk at 1F0h (IRQ 14), with 32-bit PIO (`insd`
  moves a dword per access).
- Sound Blaster 2.0 with OPL2 (jtopl; IRQ 7, DMA 1), AdLib, COM1 with a
  serial mouse, USB keyboard and mouse on the board's two USB ports.
- A link to the computer over the board's USB serial port; the debug ports
  E9h and 402h/403h (the BIOS's messages) go out on it.

In the FPGA: about 18.8k of 20.7k logic cells, 34 of 46 block RAMs.

### Clock

The reference is 25.2 MHz from the board's MS5351 clock generator, its
output 1 (FPGA pin 11). It is off as shipped; set it once per board in the
BL616's console (on the serial port: Ctrl+X, Ctrl+C, Enter; `choose uart`
to leave):

    pll_clk O1=25200K -s

`-s` keeps it over power cycles. The 27 MHz oscillator is not used: no PLL
setting makes 100.8 MHz from it.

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

How it works: almost everything is microcode (about 2100 microinstructions
of 72 bits). The hardware is a register-transfer machine:
- **Register file in block RAM.** One 128 × 32 block RAM holds the general
  registers, the segment registers with their descriptor caches, GDTR,
  IDTR, CR2, CR3, the debug registers and microcode temporaries. Its output
  register is an operand register.
- **One 32-bit ALU** with a barrel shifter (a rotator) and a DSP multiplier.
  Division is a microcode loop, a bit a clock.
- **A 32-bit bus with byte enables.** An unaligned access is two dword
  cycles, through one byte rotator. Instructions come through an 8-byte
  prefetch queue that fetches in the bus's idle cycles.
- **A two-stage microsequencer.** One stage reads the microcode ROM and
  guesses the next microaddress; the other executes. An instruction's last
  microinstruction dispatches the next instruction itself when its opcode
  is in the queue.
- **Microcode does the protected mode.** Descriptor fetches, page walks and
  task switches are microcode; the hardware has only what must be fast: 4
  check bits per segment, a shadow of the segment bases and limits for the
  address and limit check, the TLB, the fetch limit.

`docs/cpu386.md` describes the design and the microcode in detail.

In the FPGA on its own (`syn/build.sh`: the core with 8 KB of block RAM
around it): 5806 logic cells (5214 LUTs, 448 ALU, 24 LUT RAMs), 1080
registers, 18 block RAMs (microcode 12, opcode table 1, register file, TLB
and queue), a DSP multiplier.

Speed, on `tools/cputest/bench.asm` (ordinary 16-bit real-mode and 32-bit
protected-mode loops), in clocks per instruction, by the memory's latency
in clocks:

| latency | 1 | 2 | 4 |
|---|---|---|---|
| clocks per instruction | 6.8 | 8.1 | 11.0 |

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
- **test386.asm** (barotto/test386.asm) runs to its end in the system's
  simulation.
- **Protected mode: test ROMs run on QEMU and on the core**, whose output is
  compared. They cover system instructions, segment loads and every check,
  limits including expand-down, LAR/LSL/VERR/VERW/ARPL, the IDT, 16-bit code,
  paging and page faults, level 3, call gates, task switches, V86 and the I/O
  bitmap, single-step. QEMU does not check data segment limits and access
  rights, so those results (in `pm1.expect`) were checked against the 386's
  rules instead. Hardware interrupts are tested on the core alone
  (`irq.expect`).

Not there yet: the 386's debug registers do nothing (they are stored). A
fault while a task switch loads segment registers is reported as #GP or #NP
where a 386 reports #TS. 286 TSSs are not supported (#GP).

## Building and testing

Verilator 5, Python 3, nasm, QEMU (`qemu-system-i386`) for the protected
mode comparisons, Gowin EDA for the FPGA (`~/gowin/IDE` or `$GOWIN_HOME`),
openFPGALoader.

    make fetch roms              # the third-party pieces (cache/), then build/roms.bin
    make bitstream               # impl/pnr/pcat.fs (checks the clocks it meets)
    make flash                   # the bitstream and the ROMs into the board's flash
    make sram                    # the bitstream into the FPGA only

    make test                    # the real-mode suite and the protected mode ROMs
    make -C sim cpu1 OP=0FA5     # one opcode file, every failure shown (T=n traces test n)
    sim/pmtest.sh pm1            # a protected mode test ROM (pm1 pm2 pm3; irq: core only)
    sim/pmtest.sh bench --core-only   # clocks per instruction (-lat N on sim/obj/Vcpu386)
    syn/build.sh                 # the core alone in the FPGA: size and speed

    make -C sim boot             # the system: BIOS POST (frames in sim/out/boot)
    make -C sim dos DISK=... MS=5000   # boot a disk image from the SD card model

The real-mode suite (`sim/fetch.sh`, ~600 MB, pinned) goes into
`cache/singlestep/80386`; `sim/moo.py` converts its MOO files for the
core's testbench (`sim/tb386.cpp`). The system's testbench (`sim/tb.cpp`)
models the SDRAM, the SD card, the HDMI output and the board's clocks.

The microcode is in `ucode/*.u`; `tools/uasm.py` assembles it into
`build/ucode` (the ROM images, the opcode table, and a header with the
microword's fields for the RTL).

Build options (`rtl/top.sv`, `pc_sys`'s parameters): `LA` an on-board
logic analyser (`rtl/la.sv`, `tools/la.py` reads it over the link), `PERF`
the CPU's performance counters (ports 2C0h-2C7h), `STATUS` a status line on
the serial port while the machine runs.

## Sources and licences

GPL-3.0-or-later, as tang20k-pcxt. In this repository from elsewhere:
- `rtl/hdmi`: Sameer Puri's hdl-util/hdmi (MIT or Apache-2.0), its TMDS
  encoder and packets.
- `rtl/usb`: nand2mario's usb_hid_host (Apache-2.0), changed for two ports.

Downloaded by `make fetch`, not included (`scripts/fetch.manifest`): jtopl
(GPL-3.0), the Bochs ROM BIOS and VGA BIOS (LGPL-2.1). The test suite is
SingleStepTests' (`https://github.com/SingleStepTests/80386`, by Daniel
Balsom).
