; Hardware interrupts (only for the core's testbench, whose port EA asks for
; INTR with a vector and port EB pulses NMI): real mode, out of HLT, during
; a repeated string instruction, in protected mode, NMI.

%include "pmlib.inc"

        bits 16
rm_start:
        cli
        cld
        xor ax, ax
        mov ds, ax
        mov es, ax
        mov ss, ax
        mov sp, 0x7000
        mov word [0x20 * 4], irq20 - ROM_BASE
        mov word [0x20 * 4 + 2], 0xF000
        mov word [2 * 4], nmi2 - ROM_BASE
        mov word [2 * 4 + 2], 0xF000
        mov si, m1 - ROM_BASE
        call rm_puts
        ; INTR with IF clear: nothing until STI
        mov al, 0x20
        out 0xEA, al
        mov cx, 200
.w1:    loop .w1
        mov si, m2 - ROM_BASE
        call rm_puts
        sti
        nop
        nop
        mov si, m3 - ROM_BASE
        call rm_puts
        ; out of HLT
        mov al, 0x20
        out 0xEA, al
        hlt
        mov si, m4 - ROM_BASE
        call rm_puts
        ; during REP MOVSB: it goes on after the interrupt
        mov al, 0x20
        out 0xEA, al
        mov si, 0x1000
        mov di, 0x2000
        mov cx, 300
        rep movsb
        mov ax, cx
        call rm_hex16
        mov si, m5 - ROM_BASE
        call rm_puts
        ; NMI, with IF clear
        cli
        out 0xEB, al
        mov cx, 200
.w2:    loop .w2
        mov si, m6 - ROM_BASE
        call rm_puts
        mov al, 0
        out 0xF4, al

irq20:  push si
        mov si, mi - ROM_BASE
        call rm_puts
        pop si
        iret
nmi2:   push si
        mov si, mn - ROM_BASE
        call rm_puts
        pop si
        iret

m1:     db "irq", 10, 0
m2:     db "sti", 10, 0
m3:     db "after sti", 10, 0
m4:     db "after hlt", 10, 0
m5:     db " cx after rep movsb", 10, 0
m6:     db "after nmi", 10, 0
mi:     db "  irq 20", 10, 0
mn:     db "  nmi", 10, 0

%include "pmlib_end.inc"
