; Protected mode, part 1: system instructions, segment loads and their
; checks, segment limits and access rights, exceptions and interrupts through
; the IDT at one privilege level, 16-bit code segments, LDT.
;
; A 64 KB ROM image (nasm -f bin) for QEMU's -bios and for the core's
; testbench (sim/tb386.cpp -rom): results go to port E9 as text, a write to
; port F4 ends the run. The output of the two is compared by sim/pmtest.sh.
;
; Faults are expected: each probe that may fault sets the address to resume
; at; the handler prints the vector, the error code and where it happened.

%include "pmlib.inc"

; ---------------------------------------------------------------------------
; GDT (copied to RAM at GDT_ADDR)

gdt:
        dq 0                                    ; 00 null
        DESC 0, 0xFFFFF, 0x9A, 0xC              ; 08 code, flat, 32-bit
        DESC 0, 0xFFFFF, 0x92, 0xC              ; 10 data, flat
        DESC 0x12345, 0xFFF, 0x92, 0x0          ; 18 data, base 12345h, limit FFFh
        DESC 0x20000, 0xFFF, 0x90, 0x0          ; 20 data, read-only
        DESC 0x30000, 0xF00F, 0x96, 0x0         ; 28 data, expand-down, limit F00Fh (16-bit)
        DESC 0x30000, 0xFFF00, 0x96, 0xC        ; 30 data, expand-down, 4K granular, big
        DESC ROM_BASE, 0xFFFF, 0x9A, 0x0        ; 38 code, 16-bit, the ROM
        DESC 0x40000, 0xFFFF, 0x12, 0x0         ; 40 data, not present
        DESC 0, 0xFFFFF, 0x98, 0xC              ; 48 code, execute only
        DESC LDT_ADDR, 0x17, 0x82, 0x0          ; 50 LDT
        DESC 0, 0xFFFFF, 0xF2, 0xC              ; 58 data, DPL 3
        DESC 0, 0xFFFFF, 0x9E, 0xC              ; 60 code, conforming, readable
        DESC 0x50000, 0xFFFF, 0x92, 0x4         ; 68 data, big (B), byte limit FFFFh
        DESC TSS_ADDR, 0x67, 0x89, 0x0          ; 70 386 TSS
gdt_end:

ldt:
        dq 0
        DESC 0x60000, 0x1FF, 0x92, 0x0          ; 0C (TI) data, base 60000h
        DESC 0, 0xFFFFF, 0x9A, 0xC              ; 14 code
ldt_end:

; ---------------------------------------------------------------------------

        bits 16
rm_start:
        cli
        cld
        xor ax, ax
        mov ds, ax
        mov es, ax
        mov ss, ax
        mov sp, 0x7000
        mov si, msg_hello - ROM_BASE
        call rm_puts
        ; Tables into RAM
        mov ax, cs
        mov ds, ax
        mov si, gdt - ROM_BASE
        mov di, GDT_ADDR
        mov cx, gdt_end - gdt
        rep movsb
        mov si, ldt - ROM_BASE
        mov di, LDT_ADDR
        mov cx, ldt_end - ldt
        rep movsb
        xor ax, ax
        mov ds, ax
        call build_idt16
        ; SMSW, then into protected mode
        smsw ax
        call rm_hex16
        mov si, msg_nl - ROM_BASE
        call rm_puts
        o32 lgdt [cs:gdtr - ROM_BASE]
        o32 lidt [cs:idtr - ROM_BASE]
        mov eax, cr0
        or al, 1
        mov cr0, eax
        jmp dword 0x08:pm_start

; The IDT's gates: vector n at stub n (stubs are 16 bytes apart)
build_idt16:
        mov di, IDT_ADDR
        mov eax, stubs
        mov cx, 48
.l:     mov [di], ax
        mov word [di + 2], 0x08
        mov word [di + 4], 0x8E00               ; 386 interrupt gate, DPL 0
        ror eax, 16
        mov [di + 6], ax
        ror eax, 16
        add eax, 16
        add di, 8
        loop .l
        ; vector 0x41: a trap gate, DPL 3
        mov word [IDT_ADDR + 0x41 * 8 + 4], 0xEF00
        ret

gdtr:   dw gdt_end - gdt - 1
        dd GDT_ADDR
idtr:   dw 48 * 8 - 1
        dd IDT_ADDR

        bits 32
pm_start:
        mov ax, 0x10
        mov ds, ax
        mov es, ax
        mov fs, ax
        mov gs, ax
        mov ss, ax
        mov esp, 0x7000
        PUTS `pm\n`

        ; --- system registers
        PUTS `sgdt `
        sgdt [0x500]
        movzx eax, word [0x500]
        call hex16
        mov eax, [0x502]
        call hex32_nl
        PUTS `sidt `
        sidt [0x500]
        movzx eax, word [0x500]
        call hex16
        mov eax, [0x502]
        call hex32_nl
        PUTS `cr0 `
        mov eax, cr0
        and eax, 0x8000001F
        call hex32_nl
        PUTS `smsw `
        smsw ax
        call hex16_nl
        mov eax, 0x12345000
        mov cr3, eax
        mov ebx, cr3
        PUTS `cr3 `
        mov eax, ebx
        call hex32_nl
        xor eax, eax
        mov cr3, eax
        mov eax, 0xABCD1234
        mov cr2, eax
        mov eax, cr2
        PUTS `cr2 `
        call hex32_nl

        ; --- a segment with a base and a limit
        PUTS `seg 18: `
        mov ax, 0x18
        mov es, ax
        mov dword [es:0x10], 0xCAFEBABE
        mov eax, [0x12345 + 0x10]
        call hex32_nl
        PUTS `accessed: `
        movzx eax, byte [GDT_ADDR + 0x18 + 5]
        call hex8_nl
%macro SEGPROBE 3       ; name, selector, access
        PROBE %1
        mov ax, %2
        mov es, ax
        %3
%endmacro
        SEGPROBE "es:[ffe] dword", 0x18, {mov eax, [es:0xFFE]}
        SEGPROBE "es:[ffc] dword", 0x18, {mov eax, [es:0xFFC]}
        call hex32_nl
        SEGPROBE "es:[1000] byte", 0x18, {mov al, [es:0x1000]}
        SEGPROBE "read-only read", 0x20, {mov al, [es:0]}
        SEGPROBE "read-only write", 0x20, {mov byte [es:0], 1}
        SEGPROBE "read-only add", 0x20, {add dword [es:4], 1}
        SEGPROBE "expdown 16 [f00f]", 0x28, {mov al, [es:0xF00F]}
        SEGPROBE "expdown 16 [f010]", 0x28, {mov al, [es:0xF010]}
        SEGPROBE "expdown 16 [fffe] word", 0x28, {mov ax, [es:0xFFFE]}
        SEGPROBE "expdown 16 [ffff] word", 0x28, {mov ax, [es:0xFFFF]}
        SEGPROBE "expdown 16 [10000]", 0x28, {mov al, [es:0x10000]}
        SEGPROBE "expdown big [ffefffff]", 0x30, {mov al, [es:0xFFEFFFFF]}
        SEGPROBE "expdown big [fff00fff]", 0x30, {mov al, [es:0xFFF00FFF]}
        SEGPROBE "expdown big [fff01000]", 0x30, {mov al, [es:0xFFF01000]}
        SEGPROBE "expdown big [fffffffc] dword", 0x30, {mov eax, [es:0xFFFFFFFC]}
        SEGPROBE "expdown big [fffffffd] dword", 0x30, {mov eax, [es:0xFFFFFFFD]}

        ; --- segment loads that fault
        PROBE "null ds then read"
        xor eax, eax
        mov ds, ax
        mov eax, [ds:0]
        mov ax, 0x10
        mov ds, ax
        PROBE "null ss"
        xor eax, eax
        mov ss, ax
        PROBE "ss read-only"
        mov ax, 0x20
        mov ss, ax
        PROBE "ss rpl 1"
        mov ax, 0x11
        mov ss, ax
        PROBE "ds not present"
        mov ax, 0x40
        mov ds, ax
        PROBE "ss not present"
        mov ax, 0x40
        mov ss, ax
        PROBE "ds beyond gdt"
        mov ax, 0x78
        mov ds, ax
        PROBE "ds = code exec-only"
        mov ax, 0x48
        mov ds, ax
        PROBE "ds = ldt descriptor"
        mov ax, 0x50
        mov ds, ax
        SEGPROBE "es = readable code, read", 0x08, {mov eax, [es:0x500]}
        SEGPROBE "es = readable code, write", 0x08, {mov [es:0x500], eax}
        PROBE "cs: write"
        mov [cs:0x500], eax
        PROBE "ds dpl 3 from cpl 0"
        mov ax, 0x5B
        mov ds, ax
        mov eax, [0x500]
        mov ax, 0x10
        mov ds, ax
        PROBE "ds = conforming code"
        mov ax, 0x60
        mov ds, ax
        mov eax, [0x500]
        mov ax, 0x10
        mov ds, ax
        SEGPROBE "big data [fffc] dword", 0x68, {mov eax, [es:0xFFFC]}
        SEGPROBE "big data [fffd] dword", 0x68, {mov eax, [es:0xFFFD]}

        ; --- LDT
        PROBE "lldt"
        mov ax, 0x50
        lldt ax
        sldt bx
        movzx eax, bx
        call hex16_nl
        PROBE "ldt seg"
        mov ax, 0x0C
        mov es, ax
        mov dword [es:0x20], 0x11223344
        mov al, [es:0x1FF]
        mov eax, [0x60020]
        call hex32_nl
        PROBE "ldt [200]"
        mov al, [es:0x200]
        PROBE "lar"

        ; --- LAR, LSL, VERR, VERW
        mov esi, sels
.lar:   movzx ebx, word [esi]
        cmp bx, 0xFFFF
        je .lar_done
        PUTS `sel `
        mov eax, ebx
        call hex16
        PUTS ` lar `
        mov eax, 0x5A5A5A5A
        lar eax, bx
        call hex32_zf
        PUTS ` lsl `
        mov eax, 0x5A5A5A5A
        lsl eax, bx
        call hex32_zf
        PUTS ` verr `
        mov eax, 0
        verr bx
        call zf
        PUTS ` verw `
        verw bx
        call zf
        PUTS `\n`
        add esi, 2
        jmp .lar
.lar_done:

        ; --- ARPL
        PUTS `arpl `
        mov ax, 0x0010
        mov bx, 0x0003
        arpl ax, bx
        call hex16_zf
        PUTS ` `
        arpl ax, bx
        call hex16_zf
        PUTS `\n`

        ; --- exceptions and interrupts through the IDT
        PROBE "div 0"
        xor ecx, ecx
        div ecx
        PROBE "ud2"
        db 0x0F, 0x0B
        PROBE "int3"
        int3
        PROBE "int 41 (trap gate)"
        pushfd
        sti
        int 0x41
        popfd
        PROBE "into"
        mov al, 0x7F
        add al, 1
        into
        PROBE "bound"
        mov dword [0x500], 10
        mov dword [0x504], 20
        mov eax, 30
        bound eax, [0x500]
        PROBE "int 2f beyond idt"
        int 0x7F
        PROBE "iret pushed"
        push dword 0x2
        push dword 0x08
        push dword .ir1
        iretd
.ir1:   PUTS `back from iret\n`

        ; --- a 16-bit code segment
        PROBE "16-bit code"
        jmp 0x38:code16 - ROM_BASE
back32:
        PUTS `back in 32-bit code\n`
        PROBE "far call 16-bit, retf"
        call 0x38:code16b - ROM_BASE
        PUTS `returned\n`

        ; --- CS execute-only read, far jump to bad selectors
        PROBE "cs exec-only read"
        jmp 0x48:.xo
.xo:    mov eax, [cs:0x500]
        jmp 0x08:.xo2
.xo2:
        PROBE "jmp to data selector"
        jmp 0x10:0
        PROBE "jmp beyond cs limit"
        jmp 0x38:0x00100000
        PROBE "o32 near jmp beyond cs limit"
        jmp 0x38:nearlim - ROM_BASE
        PROBE "jmp to not present"
        jmp 0x40:0
        PROBE "jmp to conforming code"
        jmp 0x60:.cf
.cf:    mov ax, cs
        movzx eax, ax
        call hex16_nl
        jmp 0x08:.cf2
.cf2:
        PROBE "ltr"
        mov ax, 0x70
        ltr ax
        str bx
        movzx eax, bx
        call hex16
        PUTS ` busy: `
        movzx eax, byte [GDT_ADDR + 0x70 + 5]
        call hex8_nl
        PROBE "ltr again (busy)"
        mov ax, 0x70
        ltr ax
        PROBE "lock nop"
        db 0xF0, 0x90
        PROBE "mov to cr1"
        db 0x0F, 0x22, 0xC8

        DONE

        bits 16
code16:
        mov ax, 0x1234
        mov bx, ax
        add bx, 0x1111
        movzx eax, bx
        db 0x66
        call dword hex16_nl16
        jmp dword 0x08:back32
; (a 32-bit relative jump in 16-bit code past the limit: #GP at the jump)
nearlim: db 0x66, 0xE9
        dd 0x10000 - (nearlim - ROM_BASE + 6)
code16b:
        PUTS16 `in 16-bit code\n`
        db 0x66, 0xCB                   ; o32 retf
hex16_nl16:
        ; a call from 16-bit code into 32-bit code is not possible: the
        ; 16-bit segment covers the same memory, so print here
        push eax
        mov ecx, 4
.l:     rol bx, 4
        mov al, bl
        and al, 15
        add al, '0'
        cmp al, '9'
        jbe .p
        add al, 7
.p:     out 0xE9, al
        loop .l
        mov al, 10
        out 0xE9, al
        pop eax
        o32 ret

        bits 32
sels:   dw 0x00, 0x08, 0x10, 0x18, 0x20, 0x28, 0x38, 0x40, 0x48, 0x50, 0x5B, 0x60
        dw 0x70, 0x78, 0x0C, 0x0F, 0xFFFF

msg_hello: db "pm1", 10, 0
msg_nl: db 10, 0

%include "pmlib_end.inc"
