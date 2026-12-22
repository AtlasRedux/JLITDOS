; =============================================================================
; JLITDOS Clean x86 Master Boot Record (MBR) - 512 bytes (code area 446 bytes)
; src/boot/mbr.asm
;
; Relocates from 0000:7C00 to 0000:0600, locates active partition (0x80),
; loads partition VBR via BIOS INT 13h Extensions (AH=42h LBA) with CHS
; fallback (AH=02h) to 0000:7C00, sets DL=0x80, DS:SI=partition entry, and jumps!
; =============================================================================

[BITS 16]
[ORG 0x0600]

mbr_start:
    cli
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov sp, 0x7C00
    sti
    cld

    mov si, 0x7C00
    mov di, 0x0600
    mov cx, 256
    rep movsw
    mov word [0x7DFE], 0        ; Clear old MBR 0xAA55 at 0x7DFE so VBR load is verified!
    jmp 0x0000:relocated

relocated:
    ; Scan 4 partition entries at 0x07BE
    mov si, 0x07BE
    mov cx, 4
.find_act:
    cmp byte [si], 0x80
    je .found
    add si, 16
    loop .find_act
    jmp short halt_err

.found:
    ; Verify BIOS INT 13h Extensions (AH=41h, BX=55AAh -> BX=AA55h, CX&1) BEFORE AH=42h!
    mov eax, [si + 8]           ; Partition LBA start
    mov [dap_lba], eax
    push si
    mov dl, [si]                ; 0x80
    mov bx, 0x55AA
    mov ah, 0x41
    int 0x13
    jc .pop_chs
    cmp bx, 0xAA55
    jne .pop_chs
    test cl, 1
    jz .pop_chs

    pop si
    push si
    mov dl, [si]
    mov si, dap
    mov ah, 0x42
    int 0x13
    pop si
    jc .chs_fallback
    cmp word [0x7DFE], 0xAA55
    je .boot_vbr

.chs_fallback:
    ; Fallback to INT 13h AH=02h CHS read
    mov word [0x7DFE], 0
    mov dl, [si]
    mov dh, [si + 1]
    mov cx, [si + 2]
    mov bx, 0x7C00
    mov ax, 0x0201
    int 0x13
    jc halt_err
    jmp short .boot_vbr

.pop_chs:
    pop si
    jmp short .chs_fallback

.boot_vbr:
    cmp word [0x7DFE], 0xAA55
    jne halt_err
    mov dl, [si]
    jmp 0x0000:0x7C00

halt_err:
    hlt
    jmp short halt_err

align 4
dap:
    db 0x10, 0x00
    dw 1
    dw 0x7C00, 0x0000
dap_lba:
    dd 0
    dd 0

times 446 - ($ - $$) db 0
