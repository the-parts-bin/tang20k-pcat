; Shared by the protected mode test ROMs: printing, exception stubs, the
; reset vector. Included at the end.

        bits 32
; Print the zero-terminated string after the call
puts_inline:
        xchg esi, [esp]
        push eax
.l:     mov al, [cs:esi]
        inc esi
        test al, al
        jz .e
        out 0xE9, al
        jmp .l
.e:     pop eax
        xchg esi, [esp]
        ret

hex32:  push eax
        push ecx
        mov ecx, 8
        jmp hexn
hex16:  push eax
        push ecx
        shl eax, 16
        mov ecx, 4
        jmp hexn
hex8:   push eax
        push ecx
        shl eax, 24
        mov ecx, 2
hexn:   rol eax, 4
        push eax
        and al, 15
        add al, '0'
        cmp al, '9'
        jbe .p
        add al, 7
.p:     out 0xE9, al
        pop eax
        loop hexn
        pop ecx
        pop eax
        ret
nl:     push eax
        mov al, 10
        out 0xE9, al
        pop eax
        ret
hex32_nl: call hex32
        jmp nl
hex16_nl: call hex16
        jmp nl
hex8_nl: call hex8
        jmp nl
; The value and ZF (z or -)
hex32_zf: pushfd
        call hex32
        jmp zf1
hex16_zf: pushfd
        call hex16
        jmp zf1
zf:     pushfd
zf1:    push eax
        mov al, ' '
        out 0xE9, al
        mov al, '-'
        test byte [esp + 4], 0x40
        jz .n
        mov al, 'z'
.n:     out 0xE9, al
        pop eax
        popfd
        ret

        bits 16
puts_inline16:
        push bp
        mov bp, sp
        push si
        push ax
        mov si, [bp + 2]
.l:     mov al, [cs:si]
        inc si
        test al, al
        jz .e
        out 0xE9, al
        jmp .l
.e:     mov [bp + 2], si
        pop ax
        pop si
        pop bp
        ret
rm_puts:
        push ax
.l:     cs lodsb
        test al, al
        jz .e
        out 0xE9, al
        jmp .l
.e:     pop ax
        ret
rm_hex16:
        push cx
        mov cx, 4
.l:     rol ax, 4
        push ax
        and al, 15
        add al, '0'
        cmp al, '9'
        jbe .p
        add al, 7
.p:     out 0xE9, al
        pop ax
        loop .l
        pop cx
        ret

; ---------------------------------------------------------------------------
; Exception stubs: 16 bytes each, vector n at stubs + 16n

        bits 32
        align 16
stubs:
%ifndef NSTUBS
%define NSTUBS 48
%endif
%assign v 0
%rep NSTUBS
        align 16
%if v == 8 || (v >= 10 && v <= 14) || v == 17
        push dword v
%else
        push dword 0xEEEEEEEE
        push dword v
%endif
        jmp common_exc
%assign v v + 1
%endrep

%ifndef CUSTOM_EXC
; [esp] vector, error code, EIP, CS, EFLAGS
common_exc:
        push eax
        push ds
        mov ax, 0x10
        mov ds, ax
        mov eax, [esp + 8]
        mov [EXC_LAST], eax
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
        call hex32_nl
        mov eax, [esp + 8]
        ; INT 41h, INT3 and INTO return after the instruction
        cmp eax, 0x41
        je .ret
        cmp eax, 3
        je .ret
        cmp eax, 4
        je .ret
        mov ax, 0x10
        mov es, ax
        mov fs, ax
        mov gs, ax
        mov ss, ax
        mov esp, [RESUME_ESP]
        jmp [RESUME]
.ret:   pop ds
        pop eax
        add esp, 8
        iretd
%endif

; ---------------------------------------------------------------------------
; The reset vector

        bits 16
        times 0xFFF0 - ($ - $$) db 0xFF
        jmp 0xF000:rm_start - ROM_BASE
        times 0x10000 - ($ - $$) db 0xFF
