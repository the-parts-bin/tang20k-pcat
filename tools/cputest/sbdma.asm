; Sound Blaster DMA test, a boot sector (the machine's disk image's first
; sector; the BIOS runs it at 0000:7C00). Text out port E9h:
;   ch3 <address> <count>     channel 3's registers as written (1234 5678)
;   single tc <st> cnt <c> adr <a> mask <m>
;                             256 bytes on channel 1, single cycle: the
;                             status had TC 1 (st bit 1), count FFFF,
;                             address 0100, channel 1 masked (m bit 1)
;   auto tcs <n> cnt <c> adr <a> mask <m>
;                             the DSP's 256 bytes from a 64-byte auto-
;                             initialised buffer: 4 terminal counts, count
;                             003F and address 0000 again, not masked
; The bytes: 00-FF at 10000h (sum 7F80h for the first transfer; the
; simulation's "dma:" line adds both).
; nasm -f bin -o sbdma.bin sbdma.asm
        org 7c00h
        bits 16
start:  cli
        xor ax, ax
        mov ds, ax
        mov ss, ax
        mov sp, 7c00h
        mov ax, 1000h
        mov es, ax
        xor di, di
        xor al, al
.fill:  stosb
        inc al
        jnz .fill

        ; Channel 3's registers, written and read back
        out 0ch, al
        mov al, 34h
        out 06h, al
        mov al, 12h
        out 06h, al
        mov al, 78h
        out 07h, al
        mov al, 56h
        out 07h, al
        mov si, s_ch3
        call puts
        out 0ch, al
        mov dx, 06h
        call rd16
        call hex16
        call space
        mov dx, 07h
        call rd16
        call hex16
        call nl

        call dsp_reset
        mov al, 0d1h                    ; speaker on
        call dsp_w
        mov al, 40h                     ; time constant: 22 kHz
        call dsp_w
        mov al, 0d3h
        call dsp_w

        ; Single cycle: 256 bytes
        mov al, 49h                     ; single, increment, read, channel 1
        mov bx, 00ffh
        call dma_setup
        mov al, 14h
        call dsp_w
        mov al, 0ffh
        call dsp_w
        xor al, al
        call dsp_w
        xor cx, cx                      ; wait for the terminal count
        xor bp, bp
.wait1: in al, 08h
        test al, 02h
        jnz .tc1
        loop .wait1
        dec bp
        jnz .wait1
.tc1:   mov bl, al
        mov si, s_single
        call puts
        mov al, bl
        call hex8
        call report
        mov dx, 22eh                    ; (the DSP's interrupt taken)
        in al, dx

        ; Auto-initialised: the DSP's 256 bytes from a 64-byte buffer
        mov al, 59h                     ; single, auto-init, increment, read, channel 1
        mov bx, 003fh
        call dma_setup
        mov al, 14h
        call dsp_w
        mov al, 0ffh
        call dsp_w
        xor al, al
        call dsp_w
        xor bx, bx                      ; terminal counts seen
        xor cx, cx
        mov bp, 4
.wait2: in al, 08h
        test al, 02h
        jz .no
        inc bx
        cmp bx, 4
        je .done2
.no:    loop .wait2
        dec bp
        jnz .wait2
.done2: mov si, s_auto
        call puts
        mov al, bl
        call hex8
        ; (the last byte's transfer reloads the registers: give it time)
        mov cx, 1000
.dly:   loop .dly
        call report
        mov dx, 22eh
        in al, dx
        mov si, s_end
        call puts
        hlt
        jmp $

; Channel 1: mode al, count bx, address 0000h in page 01h
dma_setup:
        push ax
        mov al, 05h
        out 0ah, al                     ; mask channel 1
        out 0ch, al
        pop ax
        out 0bh, al
        xor al, al
        out 02h, al
        out 02h, al
        mov al, 01h
        out 83h, al
        mov al, bl
        out 03h, al
        mov al, bh
        out 03h, al
        mov al, 01h
        out 0ah, al                     ; unmask
        ret

; " cnt <count> adr <address> mask <mask>"
report: mov si, s_cnt
        call puts
        out 0ch, al
        mov dx, 03h
        call rd16
        call hex16
        mov si, s_adr
        call puts
        mov dx, 02h
        call rd16
        call hex16
        mov si, s_mask
        call puts
        in al, 0fh
        call hex8
        jmp nl

rd16:   in al, dx
        mov ah, al
        in al, dx
        xchg al, ah
        ret

dsp_reset:
        mov dx, 226h
        mov al, 1
        out dx, al
        mov cx, 100
.d:     loop .d
        xor al, al
        out dx, al
        mov dx, 22eh
.w:     in al, dx
        test al, 80h
        jz .w
        mov dx, 22ah
        in al, dx
        ret

dsp_w:  mov ah, al
        mov dx, 22ch
.w:     in al, dx
        test al, 80h
        jnz .w
        mov al, ah
        out dx, al
        ret

puts:   lodsb
        test al, al
        jz .e
        out 0e9h, al
        jmp puts
.e:     ret
space:  mov al, ' '
        out 0e9h, al
        ret
nl:     mov al, 10
        out 0e9h, al
        ret
hex16:  push ax
        mov al, ah
        call hex8
        pop ax
hex8:   push ax
        shr al, 4
        call hex4
        pop ax
hex4:   and al, 0fh
        add al, '0'
        cmp al, '9'
        jbe .o
        add al, 7
.o:     out 0e9h, al
        ret

s_ch3:    db "ch3 ", 0
s_single: db "single tc ", 0
s_auto:   db "auto tcs ", 0
s_cnt:    db " cnt ", 0
s_adr:    db " adr ", 0
s_mask:   db " mask ", 0
s_end:    db "done", 10, 0

        times 510 - ($ - $$) db 0
        dw 0aa55h
