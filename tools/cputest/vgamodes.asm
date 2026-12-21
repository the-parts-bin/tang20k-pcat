; VGA display paths, a boot sector (the disk image's first sector; the BIOS
; runs it at 0000:7C00): each mode held for 8 frames (vertical retraces),
; its name out port E9h as it starts, for the simulation's frame dumps
; (--frames DIR --every 4):
;   13h  320 x 200, 256 colours: colour (x xor y) and 255
;   12h  640 x 480, 16 colours, planar: plane p's byte at offset o,
;        (o xor o >> 8) rotated right by p
;   01h  40 x 25 text (the half dot clock): the characters 00h-FFh in
;        colour attributes
; nasm -f bin -o vgamodes.bin vgamodes.asm
        org 7c00h
        bits 16
start:  cli
        xor ax, ax
        mov ds, ax
        mov ss, ax
        mov sp, 7c00h
        cld

        ; Mode 13h
        mov si, s_13
        call puts
        mov ax, 0013h
        int 10h
        mov ax, 0a000h
        mov es, ax
        xor di, di
        xor dx, dx                      ; y
.y13:   xor cx, cx                      ; x
.x13:   mov al, cl
        xor al, dl
        stosb
        inc cx
        cmp cx, 320
        jb .x13
        inc dx
        cmp dx, 200
        jb .y13
        call frames8

        ; Mode 12h
        mov si, s_12
        call puts
        mov ax, 0012h
        int 10h
        mov ax, 0a000h
        mov es, ax
        mov dx, 3c4h
        mov bl, 0                       ; plane
.pl:    mov al, 2                       ; map mask
        mov ah, 1
        mov cl, bl
        shl ah, cl
        out dx, ax
        xor di, di
        mov si, 38400                   ; 640 x 480 / 8
.b12:   mov ax, di
        xor al, ah
        mov cl, bl
        ror al, cl
        stosb
        dec si
        jnz .b12
        inc bl
        cmp bl, 4
        jb .pl
        mov ax, 0f02h
        out dx, ax
        call frames8

        ; Mode 01h
        mov si, s_01
        call puts
        mov ax, 0001h
        int 10h
        mov ax, 0b800h
        mov es, ax
        xor di, di
        xor ax, ax
        mov cx, 1000
.t01:   stosw
        inc al
        inc ah
        and ah, 7fh
        jnz .t01n
        inc ah
.t01n:  loop .t01
        call frames8

        mov si, s_end
        call puts
        hlt
        jmp $

; Wait for 8 vertical retraces
frames8:
        mov cx, 8
        mov dx, 3dah
.f:     in al, dx
        test al, 08h
        jnz .f
.g:     in al, dx
        test al, 08h
        jz .g
        loop .f
        ret

puts:   lodsb
        test al, al
        jz .e
        out 0e9h, al
        jmp puts
.e:     ret

s_13:   db "mode 13h", 10, 0
s_12:   db "mode 12h", 10, 0
s_01:   db "mode 01h", 10, 0
s_end:  db "done", 10, 0

        times 510 - ($ - $$) db 0
        dw 0aa55h
