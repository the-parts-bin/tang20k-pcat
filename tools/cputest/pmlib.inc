; Shared by the protected mode test ROMs (pm*.asm): constants, macros.
; The ROM is 64 KB at F0000 (and at FFFF0000, where the CPU starts).

ROM_BASE        equ 0xF0000
GDT_ADDR        equ 0x1000
LDT_ADDR        equ 0x1800
IDT_ADDR        equ 0x2000
TSS_ADDR        equ 0x3000
RESUME          equ 0x0600          ; where a fault resumes
RESUME_ESP      equ 0x0604
EXC_LAST        equ 0x0608          ; the last exception's vector

        org ROM_BASE

; A segment descriptor: base, limit (20 bits), access byte, flags nibble (G D 0 AVL)
%macro DESC 4
        dw (%2) & 0xFFFF
        dw (%1) & 0xFFFF
        db ((%1) >> 16) & 0xFF
        db %3
        db (((%2) >> 16) & 0x0F) | ((%4) << 4)
        db ((%1) >> 24) & 0xFF
%endmacro
; A gate: selector, offset, access byte (P DPL 0 type), parameter count
%macro GATE 4
        dw (%2) & 0xFFFF
        dw %1
        db %4
        db %3
        dw ((%2) >> 16) & 0xFFFF
%endmacro

; Print a string (32-bit code)
%macro PUTS 1
        call puts_inline
        db %1, 0
%endmacro
%macro PUTS16 1
        call puts_inline16
        db %1, 0
%endmacro

; A probe: prints its name; a fault in what follows resumes at the next probe
%assign probe_n 0
%macro PROBE 1
probe_ %+ probe_n:
%assign probe_n probe_n + 1
        mov dword [RESUME], probe_ %+ probe_n
        mov [RESUME_ESP], esp
        call puts_inline
        db "-- ", %1, 10, 0
%endmacro
%macro DONE 0
probe_ %+ probe_n:
        mov ax, 0x10
        mov ds, ax
        PUTS `done\n`
        mov al, 0
        out 0xF4, al
        cli
        hlt
%endmacro
