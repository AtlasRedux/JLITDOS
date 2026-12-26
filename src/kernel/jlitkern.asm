; =============================================================================
; JLITDOS Transient Bootstrap Loader (JLITKERN.SYS, loaded at 1000:0000)
; src/kernel/jlitkern.asm
;
; Actions:
;   1. Enables A20 Gate (BIOS INT 15h + Fast Port 0x92 + 8042 KBC fallback)
;   2. Installs 1,520-byte Low-Memory Anchor (lowstub.bin) at 0061:0000
;   3. Copies HMA Resident Kernel (hmakern.bin) to FFFF:0010 (physical 0x100000)
;   4. Jumps to FFFF:0010 (hma_kernel_init), freeing 1000:0000 completely!
; =============================================================================

[BITS 16]
[ORG 0x0000]

%include "dos_defs.inc"

boot_entry:
    cli
    mov bx, cs
    mov ds, bx
    mov ss, bx
    mov sp, 0xFFF0
    sti
    cld

    mov [saved_drive], dl
    mov [saved_part_lba], eax

    ; 1. Enable A20 Line via BIOS INT 15h AX=2401h, Port 0x92, and 8042 KBC
    mov ax, 0x2401
    int 0x15

    in al, 0x92
    cmp al, 0xFF
    je .skip_p92
    or al, 0x02
    and al, 0xFE
    out 0x92, al
.skip_p92:

    call verify_a20
    jnc .a20_ready
    call enable_a20_kbc
.a20_ready:

    ; 2. Copy Low Stub (lowstub_end - lowstub_start = 1,520 B) to 0061:0000
    mov ax, LOW_STUB_SEG
    mov es, ax
    xor di, di
    mov si, lowstub_start
    mov cx, (lowstub_end - lowstub_start) / 2
    rep movsw

    ; 3. Copy HMA Kernel (hmakern_end - hmakern_start) to FFFF:0010!
    ;    Handle payloads > 32 KB cleanly by normalizing source DS:SI in 4 KB chunks.
    mov ax, HMA_SEG
    mov es, ax
    mov di, HMA_OFFSET          ; FFFF:0010 = physical 0x100000
    mov edx, (hmakern_end - hmakern_start)

    ; Compute linear address of hmakern_start = (CS << 4) + hmakern_start
    movzx ebx, word [cs_val_init]
    mov bx, cs
    movzx ebx, bx
    shl ebx, 4
    add ebx, hmakern_start

.copy_hma_chunk:
    test edx, edx
    jz .jump_to_hma
    mov ecx, 0x1000             ; 4 KB chunk
    cmp edx, ecx
    jae .chunk_sz_ok
    mov ecx, edx
.chunk_sz_ok:
    mov eax, ebx
    shr eax, 4
    mov ds, ax
    mov si, bx
    and si, 0x000F
    push cx
    rep movsb
    pop cx
    add ebx, ecx
    sub edx, ecx
    jmp .copy_hma_chunk

.jump_to_hma:
    mov bx, cs
    mov ds, bx
    mov dl, [saved_drive]
    mov eax, [saved_part_lba]
    jmp HMA_SEG:HMA_OFFSET

; --- A20 Verification & 8042 KBC Fallback ---
verify_a20:
    push ds
    push es
    xor ax, ax
    mov ds, ax
    mov ax, 0xFFFF
    mov es, ax
    mov al, [ds:0x0500]
    mov ah, [es:0x0510]
    push ax
    mov byte [ds:0x0500], 0x00
    mov byte [es:0x0510], 0xFF
    cmp byte [ds:0x0500], 0xFF
    pop ax
    mov [es:0x0510], ah
    mov [ds:0x0500], al
    pop es
    pop ds
    je .wrapped
    clc
    ret
.wrapped:
    stc
    ret

enable_a20_kbc:
    cli
    call .wait_in
    mov al, 0xAD
    out 0x64, al
    call .wait_in
    mov al, 0xD0
    out 0x64, al
    call .wait_out
    in al, 0x60
    push ax
    call .wait_in
    mov al, 0xD1
    out 0x64, al
    call .wait_in
    pop ax
    or al, 2
    out 0x60, al
    call .wait_in
    mov al, 0xAE
    out 0x64, al
    call .wait_in
    sti
    ret
.wait_in:
    push cx
    mov cx, 8000
.wi_lp:
    in al, 0x64
    test al, 2
    jz .wi_ok
    loop .wi_lp
.wi_ok:
    pop cx
    ret
.wait_out:
    push cx
    mov cx, 8000
.wo_lp:
    in al, 0x64
    test al, 1
    jnz .wo_ok
    loop .wo_lp
.wo_ok:
    pop cx
    ret

saved_drive     db 0x80
cs_val_init     dw 0
saved_part_lba  dd 0

align 16
lowstub_start:
    incbin "lowstub.bin"
lowstub_end:

align 16
hmakern_start:
    incbin "hmakern.bin"
hmakern_end:
