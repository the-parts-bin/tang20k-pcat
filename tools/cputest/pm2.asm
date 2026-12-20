; Protected mode, part 2: paging (A and D bits, page faults, CR2), level 3:
; IRET to it, faults and interrupts from it (stack switch through the TSS),
; a call gate with parameters, privileged instructions.

%define NSTUBS 0x43
%define CUSTOM_EXC
%include "pmlib.inc"

PD      equ 0x10000
PT0     equ 0x11000
PT1     equ 0x12000

gdt:
        dq 0
        DESC 0, 0xFFFFF, 0x9A, 0xC              ; 08 code, level 0
        DESC 0, 0xFFFFF, 0x92, 0xC              ; 10 data, level 0
        DESC 0, 0xFFFFF, 0xFA, 0xC              ; 18 code, level 3
        DESC 0, 0xFFFFF, 0xF2, 0xC              ; 20 data, level 3
        DESC TSS_ADDR, 0x67, 0x89, 0x0          ; 28 386 TSS
        GATE 0x08, gate_target - $$ + ROM_BASE, 0xEC, 2         ; 30 386 call gate, DPL 3, 2 parameters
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
        xor ax, ax
        mov ds, ax
        ; IDT: interrupt gates, 41h and 42h trap gates with DPL 3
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
pm_start:
        mov ax, 0x10
        mov ds, ax
        mov es, ax
        mov ss, ax
        mov esp, 0x7000
        PUTS `pm2\n`
        ; TSS: level 0's stack
        mov edi, TSS_ADDR
        xor eax, eax
        mov ecx, 0x68 / 4
        rep stosd
        mov dword [TSS_ADDR + 4], 0x8000
        mov dword [TSS_ADDR + 8], 0x10
        mov ax, 0x28
        ltr ax
        ; page tables: the first 4 MB as they are, except 20000 (level 0
        ; only), 21000 (read only), 22000 (not present); 400000 -> 30000
        mov edi, PT0
        mov eax, 0x07
        mov ecx, 1024
.pt:    stosd
        add eax, 0x1000
        loop .pt
        mov dword [PT0 + 0x20 * 4], 0x20003
        mov dword [PT0 + 0x21 * 4], 0x21005
        mov dword [PT0 + 0x22 * 4], 0x22006
        mov edi, PD
        xor eax, eax
        mov ecx, 1024
        rep stosd
        mov dword [PD], PT0 + 7
        mov dword [PD + 4], PT1 + 7
        mov edi, PT1
        mov ecx, 1024
        rep stosd
        mov dword [PT1], 0x30007
        mov dword [0x30000], 0x600DF00D
        mov eax, PD
        mov cr3, eax
        mov eax, cr0
        or eax, 0x80000000
        mov cr0, eax
        PUTS `paging on\n`

        PUTS `alias: `
        mov eax, [0x400000]
        call hex32_nl
        PUTS `pte after read: `
        mov eax, [PT1]
        call hex32_nl
        mov dword [0x400004], 1
        PUTS `pte after write: `
        mov eax, [PT1]
        call hex32_nl
        PUTS `pde: `
        mov eax, [PD + 4]
        call hex32_nl
        PROBE "level 0 not present"
        mov eax, [0x22000]
        PROBE "level 0 write read-only"
        mov dword [0x21000], 0x12345678
        mov eax, [0x21000]
        call hex32_nl
        PROBE "level 0 supervisor page"
        mov eax, [0x20000]
        PROBE "remap, stale TLB, reload cr3"
        mov dword [PT1], 0x31007
        mov dword [0x31000], 0x0DDBA11
        mov eax, cr3
        mov cr3, eax
        mov eax, [0x400000]
        call hex32_nl
        PROBE "dword across pages"
        mov dword [0x23FFE], 0xAABBCCDD
        mov eax, [0x23FFE]
        call hex32_nl
        PROBE "dword into a not present page"
        mov eax, [0x21FFE]

        ; --- to level 3 (IOPL 3, so that it can print)
        PROBE "iret to level 3"
        push dword 0x23
        push dword 0x6000
        push dword 0x3002
        push dword 0x1B
        push dword level3
        iretd
level3: mov ax, 0x23
        mov ds, ax
        mov es, ax
        PUTS `at level 3: cs `
        mov ax, cs
        call hex16
        PUTS ` ss `
        mov ax, ss
        call hex16_nl
        PROBE "user read supervisor page"
        mov eax, [0x20000]
        PROBE "user write read-only page"
        mov dword [0x21000], 1
        PROBE "user read read-only page"
        mov eax, [0x21000]
        call hex32_nl
        PROBE "user read not present"
        mov eax, [0x22000]
        PROBE "int 41 from level 3"
        mov ebx, 0x41414141
        int 0x41
        PUTS `back, esp `
        mov eax, esp
        call hex32_nl
        PROBE "call gate with 2 parameters"
        push dword 0x1111
        push dword 0x2222
        call 0x33:0
        PUTS `back, esp `
        mov eax, esp
        call hex32_nl
        PROBE "hlt at level 3"
        hlt
        PROBE "mov cr0 at level 3"
        mov eax, cr0
        PROBE "lgdt at level 3"
        lgdt [0x500]
        PROBE "load ds with a level 0 segment"
        mov ax, 0x10
        mov ds, ax
        PROBE "int 40 (gate dpl 0) from level 3"
        int 0x40
        PROBE "far jmp to level 0 code"
        jmp 0x08:0
        PROBE "cli with iopl 3"
        cli
        sti
        PUTS `ok\n`
        PROBE "popf cannot change iopl"
        pushfd
        and dword [esp], ~0x3000
        popfd
        pushfd
        pop eax
        and eax, 0x3000
        call hex32_nl
        PROBE "finish"
        int 0x42

; Reached through the call gate at level 0: the parameters and the old
; stack on its stack
gate_target:
        PUTS `in gate: cs `
        mov ax, cs
        call hex16
        PUTS ` params `
        mov eax, [esp + 8]
        call hex32
        PUTS ` `
        mov eax, [esp + 12]
        call hex32
        PUTS ` old esp `
        mov eax, [esp + 16]
        call hex32
        PUTS ` old ss `
        mov eax, [esp + 20]
        call hex16_nl
        retf 8


; Exceptions and interrupts: print, and go back to where the probe resumes
; (to the same level, by IRET)
common_exc:
        push eax
        push ds
        mov ax, 0x10
        mov ds, ax
        mov eax, [esp + 8]
        cmp eax, 0x42
        je .done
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
        cmp dword [esp + 8], 14
        jne .n
        PUTS ` cr2 `
        mov eax, cr2
        call hex32
.n:     test byte [esp + 20], 3
        jz .same
        PUTS ` from ss:esp `
        mov eax, [esp + 32]
        call hex16
        PUTS `:`
        mov eax, [esp + 28]
        call hex32
.same:  call nl
        cmp dword [esp + 8], 0x41
        je .ret
        mov eax, [RESUME]
        mov [esp + 16], eax
.ret:   pop ds
        pop eax
        add esp, 8
        iretd
.done:  DONE

%include "pmlib_end.inc"
