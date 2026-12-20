# tang20k-pcat: a 386 PC/AT with VGA on the Tang Nano 20K. README.md has the
# story.
#
#   make fetch       third-party sources and ROMs, pinned, into cache/
#   make fetch-sst   SingleStepTests' 80386 suite into cache/ (~600 MB)
#   make roms        build/roms.bin: the ROMs as the flash holds them
#   make bitstream   impl/pnr/pcat.fs (Gowin EDA)
#   make sim         the simulation (Verilator): the BIOS's start, frames in sim/out/boot
#   make test        the core: the real-mode suite, then the protected mode test ROMs
#   make syn         the core alone in the FPGA (Gowin EDA): its size and speed
#   make flash       write the bitstream and the ROMs to the board's flash
#   make sram        load the bitstream into the FPGA only (until power-off;
#                    the ROMs have to be in the flash already)
CACHE   ?= $(or $(PC_CACHE),cache)
VGABIOS := $(CACHE)/martypc/install/media/roms/VGA/BOCHS-VGABIOS.bin
BIOS    := $(CACHE)/bios/BIOS-bochs-legacy
LOADER  ?= openFPGALoader -b tangnano20k
ROM_OFFSET := 0x100000

.PHONY: fetch fetch-sst roms bitstream sim test syn flash flash-roms sram clean

fetch:
	scripts/fetch.sh

fetch-sst:
	sim/fetch.sh

$(VGABIOS) $(BIOS):
	scripts/fetch.sh pcxt jtopl martypc bios/BIOS-bochs-legacy

roms: build/roms.bin
# (the BIOS waits for a write to finish as it does for a read: patchbios.py)
build/bios.bin: $(BIOS) scripts/patchbios.py
	mkdir -p build
	python3 -I scripts/patchbios.py $(BIOS) $@

build/roms.bin: $(VGABIOS) build/bios.bin scripts/mkrom.py
	mkdir -p build
	python3 -I scripts/mkrom.py $@ $(VGABIOS)@c0000 build/bios.bin@f0000

bitstream:
	./build.sh

sim: build/roms.bin
	$(MAKE) -C sim boot

test:
	$(MAKE) -C sim cpu
	for t in pm1 pm2 pm3; do sim/pmtest.sh $$t || exit 1; done
	sim/pmtest.sh irq --core-only

syn:
	syn/build.sh

flash: build/roms.bin
	$(LOADER) -f --verify impl/pnr/pcat.fs
	$(LOADER) -f --verify -r --file-type bin -o $(ROM_OFFSET) build/roms.bin

flash-roms: build/roms.bin
	$(LOADER) -f --verify -r --file-type bin -o $(ROM_OFFSET) build/roms.bin

sram:
	$(LOADER) impl/pnr/pcat.fs

clean:
	rm -rf build impl
	$(MAKE) -C sim clean
