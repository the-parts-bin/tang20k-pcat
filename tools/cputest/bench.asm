; A speed measure (the core's testbench prints clocks per instruction):
; a loop of ordinary 16-bit real-mode code, then the same kind of code in
; 32-bit protected mode.

%include "pmlib.inc"

gdt:    dq 0
        DESC 0, 0xFFFFF, 0x9A, 0xC
        DESC 0, 0xFFFFF, 0x92, 0xC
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
        mov bp, 1000
.loop:  mov si, 0x1000
        mov di, 0x2000
        mov cx, 8
.inner: mov ax, [si]
        add ax, cx
        xor ax, 0x5555
        mov [di], ax
        add si, 2
        add di, 2
        shl ax, 3
        push ax
        call .sub
        pop bx
        cmp bx, ax
        loop .inner
        mov si, 0x1000
        mov di, 0x3000
        mov cx, 16
        rep movsw
        mov al, [bp + si]
        and al, 0x0F
        mov bl, 3
        mul bl
        dec bp
        jnz .loop
        mov si, m1 - ROM_BASE
        call rm_puts
        o32 lgdt [cs:gdtr - ROM_BASE]
        mov eax, cr0
        or al, 1
        mov cr0, eax
        jmp dword 0x08:pm
.sub:   inc dx
        ret
gdtr:   dw gdt_end - gdt - 1
        dd gdt

        bits 32
pm:     mov ax, 0x10
        mov ds, ax
        mov es, ax
        mov ss, ax
        mov esp, 0x7000
        mov ebp, 1000
.loop:  mov esi, 0x10000
        mov edi, 0x20000
        mov ecx, 8
.inner: mov eax, [esi + ecx * 4]
        add eax, ecx
        xor eax, 0x55555555
        mov [edi], eax
        add edi, 4
        lea edx, [eax + eax * 2 + 7]
        push edx
        call .sub
        pop ebx
        cmp ebx, edx
        loop .inner
        mov esi, 0x10000
        mov edi, 0x30000
        mov ecx, 16
        rep movsd
        imul eax, ebx, 13
        sar eax, 5
        dec ebp
        jnz .loop
        PUTS `done\n`
        mov al, 0
        out 0xF4, al
.sub:   inc dword [0x500]
        ret

m1:     db "real mode done", 10, 0

%include "pmlib_end.inc"
