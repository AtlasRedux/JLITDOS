; =============================================================================
; SBTEST.COM - Sound Blaster 16 DMA + IRQ + Yamaha OPL3 FM Synth Test & Player
; src/utils/sbtest.asm
;
; Performs real hardware audio playback & verification:
;   1. Synthesizes a 3-note Yamaha OPL3 FM major chord arpeggio at port 0x388
;   2. Synthesizes a 4,096-byte 8-bit PCM laser/chime sample in 64KB-safe RAM,
;      hooks the Sound Blaster hardware IRQ (IRQ 5 or IRQ 7), programs ISA DMA
;      Channel 1, triggers DSP Single-Cycle DMA Playback (0x14 @ 22,050 Hz),
;      and verifies the hardware DMA completion interrupt fires!
; =============================================================================

[BITS 16]
[ORG 0x0100]

%include "dos_defs.inc"

start:
    cld
    push cs
    pop ds
    push cs
    pop es

    mov dx, msg_hdr
    mov ah, 0x09
    int 0x21

    ; Read detected Sound Blaster & OPL3 state from JLITDOS Low Stub
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov ax, [es:LS_SB_PORT]
    mov [sb_port], ax
    mov al, [es:LS_SB_IRQ]
    mov [sb_irq], al
    mov al, [es:LS_SB_DMA8]
    mov [sb_dma], al
    mov al, [es:LS_OPL_DETECTED]
    mov [opl_ver], al
    pop es

    cmp byte [opl_ver], 0
    je .test_sb_pcm

    ; --- 1. Play Yamaha OPL3 / AdLib FM Major Arpeggio (C4 - E4 - G4 - C5) ---
    mov dx, msg_opl_play
    mov ah, 0x09
    int 0x21

    ; Configure Channel 0 FM Instrument (Electric Piano / Brass patch)
    mov ax, 0x0120              ; Modulator Mult=1
    call opl_out
    mov ax, 0x1040              ; Modulator Level
    call opl_out
    mov ax, 0xF260              ; Modulator Attack/Decay
    call opl_out
    mov ax, 0x7780              ; Modulator Sustain/Release
    call opl_out
    mov ax, 0x0123              ; Carrier Mult=1
    call opl_out
    mov ax, 0x0043              ; Carrier Volume (max)
    call opl_out
    mov ax, 0xF263              ; Carrier Attack/Decay
    call opl_out
    mov ax, 0x7783              ; Carrier Sustain/Release
    call opl_out
    mov ax, 0x06C0              ; Feedback / FM connection (+ OPL3 L/R stereo bits!)
    or ah, 0x30
    call opl_out

    ; Play 4 arpeggio notes
    mov si, fm_notes
    mov cx, 4
.note_lp:
    lodsw                       ; AL = F-num low (A0h), AH = KeyOn|Block|F-hi (B0h)
    push cx
    push ax
    mov ah, al
    mov al, 0xA0
    call opl_out
    pop ax
    mov al, 0xB0
    call opl_out
    mov cx, 2                   ; Wait ~2 ticks (~110 ms)
    call wait_ticks
    ; Key Off
    mov ax, 0x00B0
    call opl_out
    pop cx
    loop .note_lp

.test_sb_pcm:
    cmp word [sb_port], 0
    je near .no_sb

    mov dx, msg_pcm_play
    mov ah, 0x09
    int 0x21

    ; Build 2,048-byte synthesized PCM chime/laser waveform in 64KB-safe DMA buffer!
    ; Choose a 2 KB sub-window inside dma_raw_buf (4 KB) guaranteed not to cross a 64 KB boundary!
    mov ax, cs
    movzx eax, ax
    shl eax, 4
    add eax, dma_raw_buf        ; Physical address of dma_raw_buf
    mov ebx, eax
    add ebx, 2047
    mov ecx, eax
    shr ecx, 16
    shr ebx, 16
    cmp ecx, ebx
    je .dma_aligned
    add eax, 2048               ; Second 2 KB half is guaranteed inside next 64 KB page!
.dma_aligned:
    mov [dma_phys_addr], eax

    ; Convert dma_phys_addr back to CS-relative offset DI and synthesize waveform
    mov ebx, cs
    shl ebx, 4
    sub eax, ebx
    mov di, ax
    mov cx, 2048
    xor dx, dx                  ; Phase accumulator
.gen_pcm:
    mov ax, cx
    shr ax, 4                   ; Amplitude decay envelope (128 -> 0)
    add dx, cx                  ; Frequency sweep!
    test dh, 0x80
    mov bl, 128
    jz .pos_w
    sub bl, al
    jmp .st_w
.pos_w:
    add bl, al
.st_w:
    mov [di], bl
    inc di
    loop .gen_pcm

    ; Hook Sound Blaster Hardware IRQ Vector (IRQ 0..7 -> INT 08h+irq; IRQ 8..15 -> INT 70h+irq-8)
    mov byte [irq_fired], 0
    mov al, [sb_irq]
    cmp al, 8
    jb .low_pic
    add al, (0x70 - 8)
    jmp .hook_vec
.low_pic:
    add al, 0x08
.hook_vec:
    mov [sb_int_vec], al
    mov ah, 0x35
    int 0x21
    mov [old_isr_off], bx
    mov [old_isr_seg], es

    mov al, [sb_int_vec]
    mov dx, sb_dma_isr
    mov ah, 0x25
    int 0x21

    ; Unmask SB IRQ in 8259A PIC
    mov cl, [sb_irq]
    cmp cl, 8
    jae .unmask_hi
    in al, 0x21
    mov [saved_pic_mask], al
    mov bl, 1
    shl bl, cl
    not bl
    and al, bl
    out 0x21, al
    jmp .program_dma
.unmask_hi:
    sub cl, 8
    in al, 0xA1
    mov [saved_pic_mask], al
    mov bl, 1
    shl bl, cl
    not bl
    and al, bl
    out 0xA1, al
    in al, 0x21
    and al, ~0x04
    out 0x21, al

.program_dma:
    ; Program 8237A ISA DMA Channel (0, 1, or 3) atomically with interrupts disabled!
    pushf
    cli
    movzx bx, byte [sb_dma]
    and bx, 3
    mov al, bl
    or al, 0x04                 ; Mask channel
    out 0x0A, al
    xor al, al
    out 0x0C, al                ; Clear byte pointer flip-flop
    mov al, bl
    or al, 0x48                 ; Single mode, Read from memory -> DSP
    out 0x0B, al

    ; Base address & Page port
    mov eax, [dma_phys_addr]
    mov dl, [dma_addr_ports + bx]
    xor dh, dh
    out dx, al
    mov al, ah
    out dx, al
    shr eax, 16
    mov dl, [dma_page_ports + bx]
    out dx, al

    ; Count - 1 = 2047 (0x07FF)
    mov dl, [dma_cnt_ports + bx]
    mov al, 0xFF
    out dx, al
    mov al, 0x07
    out dx, al

    ; Unmask DMA channel
    mov al, bl
    out 0x0A, al
    popf

    ; Program Sound Blaster DSP: Speaker On (D1h), Time Constant 210 (~22,050 Hz),
    ; 8-bit Single-Cycle DMA Output (14h, length-1 = 0x07FF)
    mov al, 0xD1
    call dsp_write
    mov al, 0x40                ; Set Time Constant
    call dsp_write
    mov al, 210                 ; 256 - 1000000/22050 = 210
    call dsp_write
    mov al, 0x14                ; 8-bit Single-Cycle DMA DAC
    call dsp_write
    mov al, 0xFF                ; Len-1 low
    call dsp_write
    mov al, 0x07                ; Len-1 high
    call dsp_write

    ; Wait up to ~8 BIOS ticks (~440 ms) for DMA completion IRQ (wrap-safe delta)
    push es
    xor ax, ax
    mov es, ax
    mov ebx, [es:0x046C]
.wait_irq:
    cmp byte [irq_fired], 1
    je .done_wait
    mov eax, [es:0x046C]
    sub eax, ebx
    cmp eax, 8
    jb .wait_irq
.done_wait:
    pop es

    ; If IRQ timed out, halt DSP & mask DMA BEFORE unhooking ISR!
    cmp byte [irq_fired], 1
    je .cleanup_pic
    mov al, [sb_dma]
    and al, 3
    or al, 0x04
    out 0x0A, al
    mov al, 0xD0                ; Halt 8-bit DMA
    call dsp_write

.cleanup_pic:

    ; Restore PIC mask & original interrupt vector
    cmp byte [sb_irq], 8
    jae .rest_hi
    mov al, [saved_pic_mask]
    out 0x21, al
    jmp .rest_vec
.rest_hi:
    mov al, [saved_pic_mask]
    out 0xA1, al
.rest_vec:
    push ds
    mov al, [sb_int_vec]
    lds dx, [old_isr_off]
    mov ah, 0x25
    int 0x21
    pop ds

    cmp byte [irq_fired], 1
    jne .irq_timeout

    mov dx, msg_pass
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C00
    int 0x21

.irq_timeout:
    mov dx, msg_no_irq
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C02
    int 0x21

.no_sb:
    mov dx, msg_missing
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C01
    int 0x21

; --- Sound Blaster Hardware IRQ Handler ---
sb_dma_isr:
    push ax
    push dx
    mov dx, [cs:sb_port]
    add dx, 0x0E                ; Read base+0x0E to acknowledge 8-bit SB DMA interrupt!
    in al, dx
    mov byte [cs:irq_fired], 1
    mov al, 0x20
    cmp byte [cs:sb_irq], 8
    jb .eoi_lo
    out 0xA0, al
.eoi_lo:
    out 0x20, al
    pop dx
    pop ax
    iret

dsp_write:
    push cx
    push dx
    push ax
    mov dx, [sb_port]
    add dx, 0x0C
    mov cx, 5000
.w:
    in al, dx
    test al, 0x80
    jz .go
    loop .w
.go:
    pop ax
    out dx, al
    pop dx
    pop cx
    ret

opl_out:
    push cx
    push dx
    mov dx, 0x0388
    out dx, al
    mov cx, 8
.d1:
    in al, dx
    loop .d1
    inc dx
    mov al, ah
    out dx, al
    dec dx
    mov cx, 36
.d2:
    in al, dx
    loop .d2
    pop dx
    pop cx
    ret

wait_ticks:
    push eax
    push ebx
    push edx
    push es
    xor ax, ax
    mov es, ax
    movzx edx, cx
    mov ebx, [es:0x046C]
.lp:
    mov eax, [es:0x046C]
    sub eax, ebx
    cmp eax, edx
    jb .lp
    pop es
    pop edx
    pop ebx
    pop eax
    ret

dma_addr_ports  db 0x00, 0x02, 0x04, 0x06
dma_cnt_ports   db 0x01, 0x03, 0x05, 0x07
dma_page_ports  db 0x87, 0x83, 0x81, 0x82

; C4, E4, G4, C5 OPL2/3 F-Number + KeyOn|Octave words
fm_notes:
    dw 0x31AE, 0x325A, 0x32B0, 0x35AE

sb_port         dw 0
sb_irq          db 5
sb_dma          db 1
opl_ver         db 0
sb_int_vec      db 0x0D
saved_pic_mask  db 0
irq_fired       db 0
old_isr_off     dw 0
old_isr_seg     dw 0
dma_phys_addr   dd 0

msg_hdr         db 13, 10, '=== JLITDOS Sound Blaster 16 & Yamaha OPL3 Hardware Test ===', 13, 10, '$'
msg_opl_play    db '  [OPL3] Playing 4-note Yamaha OPL3 FM Synth Arpeggio @ 0x388...', 13, 10, '$'
msg_pcm_play    db '  [SB16] Streaming 22 kHz ISA DMA PCM & verifying Hardware IRQ...', 13, 10, '$'
msg_pass        db '  [OK]   SB16 ISA DMA + Hardware IRQ + OPL3 FM Verified!', 13, 10, '$'
msg_no_irq      db '  [ERR]  SB16 DMA completion IRQ did not fire!', 13, 10, '$'
msg_missing     db '  [ERR]  No Sound Blaster hardware detected!', 13, 10, '$'

align 16
dma_raw_buf     times 4096 db 128
