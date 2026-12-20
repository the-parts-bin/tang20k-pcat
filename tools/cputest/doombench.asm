; A speed measure for the core's work on Doom (the system testbench's
; --profile gives the clocks per instruction, by address; the listing names
; them): 32-bit flat protected mode, Doom's three hot loops as Doom 1.9 has
; them (the column and span renderers, the screen copy with its VGA writes
; to RAM here), then blocks of simple instructions.
;
;   nasm -f bin -l doombench.lst -o doombench.bin doombench.asm
;   scripts/mkrom.py roms.bin doombench.bin@f0000
;   sim/obj/sys/Vpc_sys --rom roms.bin --fast-rom --ms 20 --profile

        org 0xF0000

; (data above 1 MB, A20 on, off the code's indexes in the 8 KB
; direct-mapped cache: the loops measure the core, not conflict misses)
BUF     equ 0x100C00
TEX     equ 0x110800
DST     equ 0x121000
COUNT   equ 0x131800

%macro DESC 4
        dw (%2) & 0xFFFF
        dw (%1) & 0xFFFF
        db ((%1) >> 16) & 0xFF
        db %3
        db (((%2) >> 16) & 0x0F) | ((%4) << 4)
        db ((%1) >> 24) & 0xFF
%endmacro

gdt:    dq 0
        DESC 0, 0xFFFFF, 0x9A, 0xC
        DESC 0, 0xFFFFF, 0x92, 0xC
gdt_end:
gdtr:   dw gdt_end - gdt - 1
        dd gdt

        bits 16
start:  cli
        cld
        in al, 0x92                 ; A20 on
        or al, 2
        out 0x92, al
        o32 lgdt [cs:gdtr - 0xF0000]
        mov eax, cr0
        or al, 1
        mov cr0, eax
        jmp dword 0x08:pm

        bits 32
pm:     mov ax, 0x10
        mov ds, ax
        mov es, ax
        mov ss, ax
        mov esp, 0x9C00
        mov ebp, 20                 ; rounds

round:
; --- The column renderer (R_DrawColumn's inner loop at 161E0F)
        mov eax, TEX
        mov edx, DST
        mov ebx, 64
        mov esi, 0
col_lp: xor ecx, ecx
        mov cl, [eax + 4]
        movzx si, byte [eax]
        shl ecx, 8
        add edx, 2
        add ecx, esi
        add eax, 8
        mov [edx - 2], cx
        dec ebx
        jnz col_lp

; --- The span renderer (161B48)
        push ebp
        mov esi, TEX
        mov edi, DST
        mov ebp, 1
        mov eax, TEX
        mov edx, 0x0100
        mov ecx, 64
spn_lp: mov al, [esi]
        add dh, dl
        adc esi, ebp
        movsx ebx, byte [eax]
        add [edi], bx
        add edi, 2
        dec ecx
        jnz spn_lp
        pop ebp

; --- The screen copy (163DF8), its VGA writes to RAM
        push ebp
        mov esi, TEX
        mov edi, DST
        mov ebp, 0
        mov eax, TEX
        mov ebx, TEX
        mov dword [COUNT], 32
cpy_lp: mov ecx, ebp
        add ebp, 0x5bfae00
        mov [edi], al
        shr ecx, 0x19
        mov edx, ebp
        add ebp, 0x5bfae00
        mov [edi + 0x50], bl
        shr edx, 0x19
        mov al, [esi + ecx]
        add edi, 0xa0
        mov bl, [esi + edx]
        dec dword [COUNT]
        mov al, [eax]
        mov bl, [ebx]
        jnz cpy_lp
        pop ebp

; --- The span renderer, high detail (164018)
        push ebp
        mov esi, TEX
        mov edi, DST
        mov ebx, TEX
        mov eax, TEX
        mov ebp, 0x12345678
        mov dword [COUNT + 0x40], 32
spn2_lp: shld ecx, ebp, 0x16
        mov dh, [ebx]
        shld ecx, ebp, 0x6
        add ebp, 0xfa9fdba0
        and ecx, 0xfff
        mov [edi], dx
        shld edx, ebp, 0x16
        add edi, 0x2
        shld edx, ebp, 0x6
        add ebp, 0xfa9fdba0
        and edx, 0xfff
        mov al, [esi + ecx]
        mov bl, [esi + edx]
        dec dword [COUNT + 0x40]
        mov dl, [eax]
        jnz spn2_lp
        pop ebp

; --- Simple instructions, eight of each
        mov esi, BUF
        mov ecx, 8
simple: add eax, ebx
        add eax, ebx
        add eax, ebx
        add eax, ebx
        mov eax, ebx
        mov eax, ebx
        mov eax, ebx
        mov eax, ebx
        inc eax
        inc eax
        inc eax
        inc eax
        add eax, 0x12345678
        add eax, 0x12345678
        add eax, 0x12345678
        add eax, 0x12345678
        add eax, 8
        add eax, 8
        add eax, 8
        add eax, 8
        shl eax, 3
        shl eax, 3
        shl eax, 3
        shl eax, 3
        mov eax, [esi]
        mov eax, [esi]
        mov eax, [esi]
        mov eax, [esi]
        mov eax, [esi + 8]
        mov eax, [esi + 8]
        mov eax, [esi + 8]
        mov eax, [esi + 8]
        mov [esi], eax
        mov [esi], eax
        mov [esi], eax
        mov [esi], eax
        add eax, [esi]
        add eax, [esi]
        add eax, [esi]
        add eax, [esi]
        add [esi], eax
        add [esi], eax
        add [esi], eax
        add [esi], eax
        push eax
        push eax
        pop edx
        pop edx
        call nothing
        cmp eax, eax
        jne simple
        lea edx, [eax + ebx * 4 + 8]
        lea edx, [eax + ebx * 4 + 8]
        dec ecx
        jnz simple

        dec ebp
        jnz round
        mov al, 'D'
        out 0xE9, al
        mov al, 10
        out 0xE9, al
        hlt

nothing: ret

        times 0xFFF0 - ($ - $$) db 0xF4
        bits 16
        jmp 0xF000:start - 0xF0000
        times 0x10000 - ($ - $$) db 0xF4
