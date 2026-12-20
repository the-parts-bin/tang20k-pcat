; A RAM test for the machine (rtl/pcat.sv) in place of the system BIOS at
; F0000h: real mode, no stack in RAM until RAM has passed. Each pass fills
; 10000h-9FFFFh with a pattern a dword at a time, then reads it back, and
; reports the first errors at port E9h ("E addr wrote read"); then the same
; with words and bytes written. "P n" after each pass, its error count.
;
;   nasm -f bin -o memtest.bin memtest.asm  (64K)
        bits 16
        org 0

%macro  putc 1
        mov al, %1
        out 0xe9, al
%endmacro

start:  cli
        cld
        xor bp, bp                      ; the pass
pass:   xor si, si                      ; errors this pass
        ; ---- fill: dwords (pattern: the address, xor the pass's mask)
        mov dx, 0x1000
.f1:    mov es, dx
        xor di, di
.f2:    call pat                        ; eax: the pattern for es:di
        test bp, 2
        jnz .fw
        mov [es:di], eax
        jmp .fn
.fw:    test bp, 1
        jnz .fb
        mov [es:di], ax
        ror eax, 16
        mov [es:di+2], ax
        jmp .fn
.fb:    mov [es:di], al
        mov [es:di+1], ah
        ror eax, 16
        mov [es:di+2], al
        mov [es:di+3], ah
.fn:    add di, 4
        jnz .f2
        add dx, 0x1000
        cmp dx, 0xa000
        jb .f1
        ; ---- check
        mov dx, 0x1000
.c1:    mov es, dx
        xor di, di
.c2:    call pat
        mov ebx, [es:di]
        cmp ebx, eax
        je .cn
        inc si
        cmp si, 8
        ja .cn
        push eax
        putc 'E'
        putc ' '
        mov ax, es
        call hex16
        mov ax, di
        call hex16
        putc ' '
        pop eax
        call hex32
        putc ' '
        mov eax, ebx
        call hex32
        putc 10
.cn:    add di, 4
        jnz .c2
        add dx, 0x1000
        cmp dx, 0xa000
        jb .c1
        call ctest
        putc 'P'
        mov ax, bp
        call hex16
        putc ' '
        mov ax, si
        call hex16
        putc 10
        inc bp
        jmp pass

; The cache: reads that hit, writes that hit, and the BIOS's stack case
; (push, push, read the dword back at once), over 2000h-3FFFh. Errors
; count in si; the first are reported as "C kind addr wanted got".
ctest:  mov ax, 0x200
        mov es, ax
        ; fill, read (misses), read again (hits)
        xor di, di
.a1:    mov eax, edi
        xor eax, 0xa5c3f00f
        mov [es:di], eax
        add di, 4
        cmp di, 0x2000
        jb .a1
        mov cx, 2
.a2:    xor di, di
.a3:    mov eax, edi
        xor eax, 0xa5c3f00f
        mov ebx, [es:di]
        cmp eax, ebx
        je .a4
        mov dl, 'H'
        call cerr
.a4:    add di, 4
        cmp di, 0x2000
        jb .a3
        loop .a2
        ; a word written into a cached line, read back at once
        xor di, di
.b1:    mov eax, [es:di]                ; (cached)
        mov ax, di
        xor ax, 0xc000
        mov [es:di+2], ax
        mov ebx, [es:di]
        mov eax, edi
        xor eax, 0xa5c3f00f
        mov dx, di
        xor dx, 0xc000
        shl edx, 16
        and eax, 0xffff
        or eax, edx
        mov ebx, [es:di]
        cmp eax, ebx
        je .b2
        mov dl, 'W'
        call cerr
.b2:    add di, 4
        cmp di, 0x2000
        jb .b1
        ; the stack case
        mov ax, ss
        mov fs, ax
        mov gs, sp
        mov ax, 0x300
        mov ss, ax
        mov sp, 0x1000
.s1:    mov cx, 0xc000
        add cx, sp
        push cx
        push word 3
        mov bp, sp
        mov ebx, [bp]
        add sp, 4
        mov eax, ecx
        shl eax, 16
        mov ax, 3
        cmp eax, ebx
        je .s2
        mov di, sp
        mov dl, 'S'
        call cerr                       ; (on the test's stack, below it)
.s2:    sub sp, 2
        cmp sp, 0x10
        ja .s1
        mov ax, fs
        mov ss, ax
        mov sp, gs
        ret

; An error: kind dl, at es:di (or the stack's), wanted eax, got ebx
cerr:   inc si
        cmp si, 8
        ja .x
        push eax
        putc 'C'
        mov al, dl
        out 0xe9, al
        putc ' '
        mov ax, di
        call hex16
        putc ' '
        pop eax
        push eax
        call hex32
        putc ' '
        mov eax, ebx
        call hex32
        putc 10
        pop eax
.x:     ret

; eax: the pattern for es:di in pass bp: the linear address, inverted in
; odd passes of four, rotated by the pass
pat:    mov ax, es
        movzx eax, ax
        shl eax, 4
        movzx ecx, di
        add eax, ecx
        test bp, 4
        jz .p1
        not eax
.p1:    mov cx, bp
        rol eax, cl
        ret

; Hex out (the stack: the first 1K of RAM, which the test leaves alone)
hex32:  push eax
        shr eax, 16
        call hex16
        pop eax
hex16:  push ax
        mov al, ah
        call hex8
        pop ax
hex8:   push ax
        shr al, 4
        call hex4
        pop ax
hex4:   and al, 15
        add al, '0'
        cmp al, '9'
        jbe .h
        add al, 7
.h:     out 0xe9, al
        ret

        times 0xfff0 - ($ - $$) db 0xff
reset:  xor ax, ax
        mov ss, ax
        mov sp, 0x400
        jmp 0xf000:start
        times 0x10000 - ($ - $$) db 0xff
