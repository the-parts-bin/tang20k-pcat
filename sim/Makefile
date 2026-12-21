# Simulation with Verilator: the system (rtl/pc_sys.sv; tb.cpp has the
# models and the options) and the cpu386 core alone.
#
#   make                build obj/sys/Vpc_sys
#   make boot [MS=3000] the BIOS's start with no card, frames in out/boot
#   make dos  [MS=...]  boots DISK (a disk image) from the SD card model
#   make ucode          assemble the microcode into ../build/ucode
#   make cpu [OPS="00 01 6601 ..."] [N=200]
#                       the core on SingleStepTests' 80386 real-mode suite
#                       ($(CACHE)/singlestep/80386/v1, every file by default)
#   make cpu1 OP=00 [T=n]  one file, every failure shown (T: trace test n)
ROOT   := ..
CACHE  ?= $(or $(PC_CACHE),$(ROOT)/cache)
SST    := $(CACHE)/singlestep/80386/v1
GEN    := $(ROOT)/build/ucode
UCODE  := $(sort $(wildcard $(ROOT)/ucode/*.u))
VERILATOR ?= verilator
VFLAGS := --cc --exe --build -j 0 -O3 --x-assign fast --x-initial fast --public-flat-rw \
          -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
          -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-CASEINCOMPLETE -Wno-BLKSEQ -Wno-UNOPTFLAT \
          -MAKEFLAGS "OPT_FAST=-O2 OPT_GLOBAL=-O2"
N      ?= 1000000
OPS    ?= $(patsubst %.MOO.gz,%,$(notdir $(wildcard $(SST)/*.MOO.gz)))

PCXT   := $(CACHE)/pcxt/rtl
KF     := $(PCXT)/KFPC-XT/HDL
SFLAGS := $(VFLAGS) -Wno-PINCONNECTEMPTY -Wno-PINMISSING -Wno-UNDRIVEN -Wno-TIMESCALEMOD \
          -Wno-EOFNEWLINE -Wno-GENUNNAMED -Wno-UNUSEDGENVAR -Wno-VARHIDDEN -Wno-SYNCASYNCNET \
          -Wno-IMPORTSTAR -Wno-INITIALDLY -Wno-ASCRANGE -Wno-LATCH -Wno-COMBDLY -Wno-WIDTH \
          -Wno-CASEOVERLAP
KFSRC  := $(foreach c,KF8253,$(filter-out %_inst.sv,$(wildcard $(KF)/$(c)/HDL/*.sv)))
RTL    := $(ROOT)/rtl/cpu386/cpu386.sv $(ROOT)/rtl/cpu386/optab_rom.sv $(wildcard $(ROOT)/rtl/chipset/*.sv) \
          $(ROOT)/rtl/serial/serial_link.sv $(KFSRC) $(wildcard $(CACHE)/jtopl/hdl/*.v) \
          $(ROOT)/rtl/video/vga.sv $(ROOT)/rtl/mem/sdram.sv $(ROOT)/rtl/mem/sdram_bridge.sv $(ROOT)/rtl/rom_loader.sv \
          $(ROOT)/rtl/storage/sd_card.sv $(ROOT)/rtl/storage/ata_disk.sv \
          $(ROOT)/rtl/serial/uart8250.sv $(ROOT)/rtl/serial/serial_mouse.sv \
          $(ROOT)/rtl/audio/pcm_sampler.sv $(ROOT)/rtl/audio/sb_dsp.sv \
          $(ROOT)/rtl/input/hid_input.sv $(filter-out %/serializer.sv,$(wildcard $(ROOT)/rtl/hdmi/*.sv)) \
          $(ROOT)/rtl/la.sv $(ROOT)/rtl/pcat.sv $(ROOT)/rtl/pc_sys.sv
INC    := $(foreach c,KF8253,-I$(KF)/$(c)/HDL) -I$(GEN)
ROMS   := $(ROOT)/build/roms.bin
MS     ?= 3000
DISK   ?= $(ROOT)/build/freedos.img
UCODEG := -GUCODE0='"$(abspath $(GEN))/ucode0.hex"' -GUCODE1='"$(abspath $(GEN))/ucode1.hex"' \
          -GOPTAB='"$(abspath $(GEN))/optab.hex"'

SYS    ?= obj/sys
DEFS   ?=

all: $(SYS)/Vpc_sys

$(SYS)/Vpc_sys: $(RTL) tb.cpp models.h $(GEN)/ucode.svh $(GEN)/ucode_labels.h
	mkdir -p $(SYS)
	$(VERILATOR) $(SFLAGS) $(DEFS) $(INC) $(UCODEG) --top-module pc_sys -Mdir $(SYS) $(RTL) tb.cpp \
	  -CFLAGS -I$(CURDIR) -CFLAGS -I$(abspath $(GEN)) -o Vpc_sys

$(ROMS):
	$(MAKE) -C $(ROOT) roms

boot: $(SYS)/Vpc_sys $(ROMS)
	mkdir -p out/boot
	$(SYS)/Vpc_sys --rom $(abspath $(ROMS)) --fast-rom --ms $(MS) --frames $(abspath out/boot) $(ARGS)

dos: $(SYS)/Vpc_sys $(ROMS)
	mkdir -p out/dos
	$(SYS)/Vpc_sys --rom $(abspath $(ROMS)) --fast-rom --sd $(abspath $(DISK)) --ms $(MS) --frames $(abspath out/dos) $(ARGS)

$(GEN)/ucode0.hex $(GEN)/ucode.svh $(GEN)/ucode_labels.h: $(UCODE) $(ROOT)/tools/uasm.py
	python3 -I $(ROOT)/tools/uasm.py $(GEN) $(UCODE)

ucode: $(GEN)/ucode0.hex
$(GEN)/ucode1.hex $(GEN)/optab.hex: $(GEN)/ucode0.hex

obj/Vcpu386: $(ROOT)/rtl/cpu386/cpu386.sv $(ROOT)/rtl/cpu386/optab_rom.sv tb386.cpp $(GEN)/ucode.svh $(GEN)/ucode_labels.h
	mkdir -p obj
	$(VERILATOR) $(VFLAGS) -I$(GEN) -CFLAGS -I$(abspath $(GEN)) \
	  -GUCODE0='"$(abspath $(GEN))/ucode0.hex"' -GUCODE1='"$(abspath $(GEN))/ucode1.hex"' \
	  -GOPTAB='"$(abspath $(GEN))/optab.hex"' \
	  --top-module cpu386 -Mdir obj $< $(ROOT)/rtl/cpu386/optab_rom.sv tb386.cpp -o Vcpu386

out/sst/%.t386: $(SST)/%.MOO.gz moo.py
	@mkdir -p out/sst
	@python3 -I moo.py convert $< $@ -n $(N)

cpu: obj/Vcpu386 $(addprefix out/sst/,$(addsuffix .t386,$(OPS)))
	obj/Vcpu386 -q $(addprefix out/sst/,$(addsuffix .t386,$(OPS))) $(CPUFLAGS)

cpu1: obj/Vcpu386 out/sst/$(OP).t386
	obj/Vcpu386 -v $(if $(T),-trace $(T)) out/sst/$(OP).t386 $(CPUFLAGS)

clean:
	rm -rf obj out

.PHONY: all ucode boot dos cpu cpu1 clean
