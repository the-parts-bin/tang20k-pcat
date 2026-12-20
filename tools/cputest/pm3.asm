; Protected mode, part 3: virtual 8086 mode (IOPL-sensitive instructions,
; interrupts from it, the I/O permission bitmap), task switches (CALL to a
; TSS, IRET with NT, JMP through a task gate, INT through a task gate),
; single-step.

%define NSTUBS 0x44
%define CUSTOM_EXC
%include "pmlib.inc"

TSS_A   equ 0x3000
TSS_B   equ 0x3200
TSS_C   equ 0x3400
V86_CS  equ 0x0800                      ; virtual 8086 code at 8000 (DS 0)
V86_LEN equ 0x200

gdt:
        dq 0
        DESC 0, 0xFFFFF, 0x9A, 0xC              ; 08 code
        DESC 0, 0xFFFFF, 0x92, 0xC              ; 10 data
        DESC TSS_A, 0x68 + 32, 0x89, 0x0        ; 18 TSS A (with an I/O bitmap)
        DESC TSS_B, 0x67, 0x89, 0x0             ; 20 TSS B
        DESC TSS_C, 0x67, 0x89, 0x0             ; 28 TSS C
        GATE 0x20, 0, 0x85, 0                   ; 30 task gate to B
gdt_end:

        bits 16
rm_start:
        cli
        cld
        xor ax, ax
        mov ds, ax
        mov es, ax
        mov ss, ax
        mov sp, 0x7000
        mov ax, cs
        mov ds, ax
        mov si, gdt - ROM_BASE
        mov di, GDT_ADDR
        mov cx, gdt_end - gdt
        rep movsb
        mov si, v86_code - ROM_BASE
        mov di, V86_CS * 16
        mov cx, V86_LEN
        rep movsb
        xor ax, ax
        mov ds, ax
        mov di, IDT_ADDR
        mov eax, stubs
        mov cx, NSTUBS
.l:     mov [di], ax
        mov word [di + 2], 0x08
        mov word [di + 4], 0x8E00
        ror eax, 16
        mov [di + 6], ax
        ror eax, 16
        add eax, 16
        add di, 8
        loop .l
        mov word [IDT_ADDR + 0x41 * 8 + 4], 0xEF00
        mov word [IDT_ADDR + 0x42 * 8 + 4], 0xEF00
        ; 43h: a task gate to C
        mov dword [IDT_ADDR + 0x43 * 8], 0x00280000
        mov dword [IDT_ADDR + 0x43 * 8 + 4], 0x0000E500
        o32 lgdt [cs:gdtr - ROM_BASE]
        o32 lidt [cs:idtr - ROM_BASE]
        mov eax, cr0
        or al, 1
        mov cr0, eax
        jmp dword 0x08:pm_start
gdtr:   dw gdt_end - gdt - 1
        dd GDT_ADDR
idtr:   dw NSTUBS * 8 - 1
        dd IDT_ADDR

        bits 32
; A TSS: base in edi, EIP in eax, ESP in ebx
make_tss:
        push edi
        push eax
        push ecx
        push eax
        xor eax, eax
        mov ecx, 0x68 / 4
        rep stosd
        pop eax
        pop ecx
        pop eax
        pop edi
        mov [edi + 0x20], eax
        mov [edi + 0x38], ebx
        mov dword [edi + 0x24], 0x2
        mov dword [edi + 4], 0x8000             ; level 0 stack
        mov dword [edi + 8], 0x10
        mov dword [edi + 0x48], 0x10            ; ES
        mov dword [edi + 0x4C], 0x08            ; CS
        mov dword [edi + 0x50], 0x10            ; SS
        mov dword [edi + 0x54], 0x10            ; DS
        mov dword [edi + 0x58], 0x10
        mov dword [edi + 0x5C], 0x10
        mov word [edi + 0x66], 0x68             ; the I/O bitmap at 68h
        ret

pm_start:
        mov ax, 0x10
        mov ds, ax
        mov es, ax
        mov ss, ax
        mov esp, 0x7000
        PUTS `pm3\n`
        mov edi, TSS_A
        xor eax, eax
        xor ebx, ebx
        call make_tss
        ; the bitmap: ports 00-FF; E9 and F4 allowed, everything else not
        mov edi, TSS_A + 0x68
        mov al, 0xFF
        mov ecx, 32
        rep stosb
        and byte [TSS_A + 0x68 + 0xE9 / 8], ~(1 << (0xE9 & 7))
        and byte [TSS_A + 0x68 + 0xF4 / 8], ~(1 << (0xF4 & 7))
        mov edi, TSS_B
        mov eax, task_b
        mov ebx, 0x6800
        call make_tss
        mov edi, TSS_C
        mov eax, task_c
        mov ebx, 0x6400
        call make_tss
        mov ax, 0x18
        ltr ax

        ; --- task switches
        PROBE "call to TSS B"
        mov eax, 0xAAAA0001
        call 0x20:0
        PUTS `back in A: eax `
        call hex32
        PUTS ` busy B `
        movzx eax, byte [GDT_ADDR + 0x20 + 5]
        call hex8
        PUTS ` saved eax in A's TSS `
        mov eax, [TSS_A + 0x28]
        call hex32_nl
        PROBE "call to busy TSS A"
        call 0x18:0
        PROBE "int 43 (task gate to C)"
        int 0x43
        PUTS `back in A after int\n`
        PROBE "jmp through task gate to B"
        mov dword [TSS_B + 0x20], task_b2
        mov dword [TSS_B + 0x38], 0x6800
        jmp 0x30:0
back_jmp:
        PUTS `back in A by jmp: tr `
        str ax
        call hex16
        PUTS ` busy A `
        movzx eax, byte [GDT_ADDR + 0x18 + 5]
        call hex8
        PUTS ` B `
        movzx eax, byte [GDT_ADDR + 0x20 + 5]
        call hex8_nl

        ; --- single-step: three traps
        PROBE "single step"
        mov dword [0x700], 3
        pushfd
        or dword [esp], 0x100
        popfd
        nop
        mov eax, 1
        add eax, 2
        nop
        PUTS `stepped\n`

        ; --- to virtual 8086 mode, IOPL 3
        PROBE "iret to v86, iopl 3"
        push dword 0                            ; GS
        push dword 0                            ; FS
        push dword 0                            ; DS
        push dword 0x0700                       ; ES
        push dword 0x0700                       ; SS
        push dword 0x1000                       ; SP
        push dword 0x23002                      ; VM, IOPL 3
        push dword V86_CS
        push dword 0
        iretd

; Task B: prints what it gets, IRETs back (nested)
task_b: PUTS `in B: tr `
        str ax
        call hex16
        PUTS ` back link `
        movzx eax, word [TSS_B]
        call hex16
        PUTS ` nt `
        pushfd
        pop eax
        shr eax, 14
        and eax, 1
        call hex8
        PUTS ` cr0.ts `
        mov eax, cr0
        shr eax, 3
        and eax, 1
        call hex8
        PUTS ` esp `
        mov eax, esp
        call hex32_nl
        clts
        mov eax, 0xBBBB0002
        iretd
task_b2: PUTS `in B by jmp: nt `
        pushfd
        pop eax
        shr eax, 14
        and eax, 1
        call hex8_nl
        mov dword [TSS_A + 0x20], back_jmp
        jmp 0x18:0
task_c: PUTS `in C: back link `
        movzx eax, word [TSS_C]
        call hex16_nl
        iretd

; Exceptions and interrupts: print, then back to where the probe resumes
; (by IRET); single-step traps count down [700]
common_exc:
        push eax
        push ds
        mov ax, 0x10
        mov ds, ax
        mov eax, [esp + 8]
        cmp eax, 0x42
        je v86_next
        PUTS `  exc `
        call hex8
        PUTS ` err `
        mov eax, [esp + 12]
        call hex32
        PUTS ` at `
        mov eax, [esp + 20]
        call hex16
        PUTS `:`
        mov eax, [esp + 16]
        call hex32
        test dword [esp + 24], 0x20000
        jz .n86
        PUTS ` v86 ss:sp `
        mov eax, [esp + 32]
        call hex16
        PUTS `:`
        mov eax, [esp + 28]
        call hex16
        PUTS ` es ds fs gs `
        mov eax, [esp + 36]
        call hex16
        PUTS ` `
        mov eax, [esp + 40]
        call hex16
        PUTS ` `
        mov eax, [esp + 44]
        call hex16
        PUTS ` `
        mov eax, [esp + 48]
        call hex16
        PUTS ` cur ds `
        mov ax, ds
        call hex16
        mov ax, [esp]
        PUTS ` saved ds `
        call hex16
.n86:   call nl
        mov eax, [esp + 8]
        cmp eax, 1
        jne .n1
        dec dword [0x700]
        jnz .ret
        and dword [esp + 24], ~0x100
        jmp .ret
.n1:    cmp eax, 0x41
        je .ret
        mov eax, [RESUME]
        cmp eax, 0xFFFFFFFF
        je .fin
        mov [esp + 16], eax
.ret:   pop ds
        pop eax
        add esp, 8
        iretd
.fin:   DONE
; INT 42h from virtual 8086 mode: back to it with IOPL 0
v86_next:
        PUTS `v86 again with iopl 0\n`
        pop ds
        pop eax
        add esp, 8
        and dword [esp + 8], ~0x3000
        mov dword [esp], v86_iopl0 - v86_code
        iretd

; ---------------------------------------------------------------------------
; Virtual 8086 mode code (copied to 8000; CS 0800)
        bits 16
v86_code:
        mov al, 'v'
        out 0xE9, al
        mov al, 10
        out 0xE9, al
        mov dword [RESUME], .p1 - v86_code     ; DS 0600
        mov ebx, 0x12345678
        int 0x41
.p1:    mov dword [RESUME], .p2 - v86_code
        mov al, 0
        out 0x80, al                    ; not allowed by the bitmap
.p2:    mov dword [RESUME], .p3 - v86_code
        mov dx, 0x1E9
        mov al, 1
        out dx, al                      ; beyond the bitmap
.p3:    mov dword [RESUME], .p4 - v86_code
        pushf
        cli
        sti
        popf
        mov al, 'k'
        out 0xE9, al
        mov al, 10
        out 0xE9, al
.p4:    int 0x42
v86_iopl0:
        mov dword [RESUME], .q1 - v86_code
        cli
.q1:    mov dword [RESUME], .q2 - v86_code
        pushf
.q2:    mov dword [RESUME], .q3 - v86_code
        int 0x41
.q3:    mov dword [RESUME], .q4 - v86_code
        mov al, 'i'
        out 0xE9, al                    ; allowed by the bitmap
        mov al, 10
        out 0xE9, al
        in al, 0xE9
.q4:    mov dword [RESUME], 0xFFFFFFFF
        hlt
v86_end:
        bits 32

%include "pmlib_end.inc"
