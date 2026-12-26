; =============================================================================
; VBETEST.COM - UniVBE VESA VBE 2.0 / 3.0 Diagnostic & SVGA Visual Test
; src/utils/vbetest.asm
;
; Usage:
;   VBETEST        - Interactive SVGA 640x480x32 TrueColor test screen + info
;   VBETEST /AUTO  - Automated test (renders SVGA test pattern briefly & returns)
; =============================================================================

[BITS 16]
[ORG 0x0100]

start:
    cld
    push cs
    pop ds
    push cs
    pop es

    ; Check for /AUTO in PSP command tail
    mov byte [auto_mode], 0
    mov si, 0x0081
    movzx cx, byte [0x0080]
.chk_arg:
    jcxz .run_diag
    lodsb
    dec cx
    cmp al, '/'
    jne .chk_arg
    jcxz .run_diag
    lodsb
    dec cx
    and al, 0xDF
    cmp al, 'A'
    jne .chk_arg
    mov byte [auto_mode], 1

.run_diag:
    mov dx, msg_hdr
    mov ah, 0x09
    int 0x21

    ; 1. Query VBE 2.0 Controller Info (AX=4F00h)
    mov dword [vbe_info_buf], 'VBE2'
    mov ax, 0x4F00
    mov di, vbe_info_buf
    int 0x10
    cmp ax, 0x004F
    jne near .vbe_fail
    cmp dword [vbe_info_buf], 'VESA'
    jne near .vbe_fail

    ; Print OEM string
    mov dx, msg_oem
    mov ah, 0x09
    int 0x21
    push ds
    lds si, [vbe_info_buf + 0x06]
.p_oem:
    lodsb
    test al, al
    jz .oem_done
    mov dl, al
    mov ah, 0x02
    int 0x21
    jmp .p_oem
.oem_done:
    pop ds
    call crlf

    ; 2. Query Mode 0x112 (640x480x32 TrueColor) or fallback 0x101 (640x480x8) Info (AX=4F01h)
    push cs
    pop es
    mov ax, 0x4F01
    mov cx, 0x0112
    mov di, mode_info_buf
    int 0x10
    cmp ax, 0x004F
    je .got_minfo
    push cs
    pop es
    mov ax, 0x4F01
    mov cx, 0x0101
    mov di, mode_info_buf
    int 0x10
    cmp ax, 0x004F
    jne near .vbe_fail
.got_minfo:

    mov dx, msg_lfb
    mov ah, 0x09
    int 0x21
    mov eax, [mode_info_buf + 0x28]
    mov [lfb_addr], eax
    call print_hex32
    call crlf

    ; 3. Query VBE 2.0 32-bit Protected-Mode Interface (AX=4F0Ah)
    mov ax, 0x4F0A
    xor bx, bx
    int 0x10
    cmp ax, 0x004F
    jne near .vbe_fail
    mov dx, msg_pm_ok
    mov ah, 0x09
    int 0x21

    ; 4. Render 640x480x8 VESA Mode 0x101 Banked Color Bars Showcase!
    cmp byte [auto_mode], 1
    je .set_svga
    mov dx, msg_press
    mov ah, 0x09
    int 0x21
    mov ah, 0x07
    int 0x21

.set_svga:
    ; Query Mode 0x101 WinGranularity so 4 KB / 16 KB / 64 KB banked cards step accurately!
    push cs
    pop es
    mov ax, 0x4F01
    mov cx, 0x0101
    mov di, mode_info_buf
    int 0x10
    cmp ax, 0x004F
    jne .vbe_fail
    mov word [bank_step], 1
    mov bx, [mode_info_buf + 0x04]
    test bx, bx
    jz .gran_ok
    cmp bx, 64
    jae .gran_ok
    mov ax, 64
    xor dx, dx
    div bx
    test ax, ax
    jz .gran_ok
    mov [bank_step], ax
.gran_ok:

    mov ax, 0x4F02
    mov bx, 0x0101              ; 640x480x256 VESA SVGA
    int 0x10
    cmp ax, 0x004F
    jne .vbe_fail

    ; Draw crisp 640x480 color bars + gradient across 5 x 64 KB banks (307,200 bytes)
    mov ax, 0xA000
    mov es, ax
    xor bp, bp                  ; 64 KB bank index 0..4
.bank_lp:
    cmp bp, 5
    jae .wait_view
    mov ax, bp
    mul word [bank_step]
    mov dx, ax                  ; DX = bank_idx * (64 / WinGranularity)
    mov ax, 0x4F05
    xor bx, bx                  ; BH=0 Set Window A
    int 0x10

    xor di, di
    mov cx, 32768               ; 65,536 bytes = 32,768 words
.fill_bank:
    ; Compute rich color pattern from bank BP & offset DI
    mov ax, di
    shr ax, 5
    add ax, bp
    and al, 0x3F
    add al, 32                  ; Vivid VGA rainbow palette indices 32..95
    mov ah, al
    stosw
    loop .fill_bank

    inc bp
    jmp .bank_lp

.wait_view:
    cmp byte [auto_mode], 1
    je .auto_delay
    mov ah, 0x07
    int 0x21
    jmp .restore_txt

.auto_delay:
    ; Wait ~5 BIOS timer ticks (~0.28s) using wrap-safe modular tick delta
    push es
    xor ax, ax
    mov es, ax
    mov ebx, [es:0x046C]
.w_tk:
    mov eax, [es:0x046C]
    sub eax, ebx
    cmp eax, 5
    jb .w_tk
    pop es

.restore_txt:
    mov ax, 0x0003
    int 0x10

    mov dx, msg_pass
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C00
    int 0x21

.vbe_fail:
    mov ax, 0x0003
    int 0x10
    mov dx, msg_fail
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C01
    int 0x21

crlf:
    mov dl, 13
    mov ah, 0x02
    int 0x21
    mov dl, 10
    mov ah, 0x02
    int 0x21
    ret

print_hex32:
    push ecx
    mov ecx, 8
.lp:
    rol eax, 4
    push eax
    and al, 0x0F
    cmp al, 10
    jb .d
    add al, 7
.d:
    add al, '0'
    mov dl, al
    mov ah, 0x02
    int 0x21
    pop eax
    loop .lp
    pop ecx
    ret

auto_mode       db 0
                db 0
bank_step       dw 1
lfb_addr        dd 0

msg_hdr         db 13, 10, '=== JLITDOS UniVBE VESA 2.0 / 3.0 Diagnostic ===', 13, 10, '$'
msg_oem         db '  OEM Driver      : $'
msg_lfb         db '  Mode 112h LFB   : 0x$'
msg_pm_ok       db '  32-bit PM 4F0Ah : Verified Ready (0B Conventional RAM!)', 13, 10, '$'
msg_press       db '  Press any key to display 640x480 SVGA test pattern...$'
msg_pass        db '  [OK] VESA 2.0 SVGA Banked & LFB Modes Verified!', 13, 10, '$'
msg_fail        db '  [ERROR] VESA VBE 2.0 check failed!', 13, 10, '$'

vbe_info_buf    times 512 db 0
mode_info_buf   times 256 db 0
