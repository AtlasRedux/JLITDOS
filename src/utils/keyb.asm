; =============================================================================
; KEYB.COM - Live Keyboard Layout & Codepage Switcher for JLITKEYB.SYS
; src/utils/keyb.asm
;
; Usage:
;   KEYB            - Display active keyboard layout and codepage
;   KEYB <XX>       - Switch layout live (US, NO, DK, SE, DE, UK, FR)
;                     Also accepts MS-DOS syntax e.g. KEYB NO,865
;   KEYB /?         - Show usage help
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

    ; Verify JLITKEYB.SYS is loaded in UMB via Low Stub
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov bx, [es:LS_KEYB_SEG]
    mov dx, [es:LS_KEYB_SET_OFF]
    pop es
    test bx, bx
    jz near .not_loaded
    mov [kb_far_off], dx
    mov [kb_far_seg], bx

    ; Parse PSP command tail (0x0080)
    mov si, 0x0081
    movzx cx, byte [0x0080]
.sk_sp:
    jcxz .query_only
    mov al, [si]
    cmp al, ' '
    je .adv
    cmp al, 9
    je .adv
    jmp .got_arg
.adv:
    inc si
    dec cx
    jmp .sk_sp

.got_arg:
    cmp al, '/'
    je .show_help
    cmp cx, 2
    jb .bad_layout
    je .do_set_kb
    mov dl, [si + 2]
    cmp dl, ' '
    jbe .do_set_kb
    cmp dl, ','
    je .do_set_kb
    cmp dl, '/'
    jne .bad_layout
.do_set_kb:
    mov al, [si]
    mov ah, [si + 1]
    and ax, 0xDFDF              ; Uppercase 2-letter code ('no' -> 'NO')
    call far [kb_far_off]
    jc .bad_layout
    jmp .show_status

.query_only:
    xor ax, ax                  ; AX = 0 -> query active layout & codepage
    call far [kb_far_off]

.show_status:
    mov [out_id], ax
    mov dx, msg_active
    mov ah, 0x09
    int 0x21
    mov dx, msg_cp437
    cmp bx, 865
    jne .pr_cp
    mov dx, msg_cp865
.pr_cp:
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C00
    int 0x21

.bad_layout:
    mov dx, msg_bad
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C01
    int 0x21

.show_help:
    mov dx, msg_help
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C00
    int 0x21

.not_loaded:
    mov dx, msg_nodrv
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C02
    int 0x21

kb_far_off  dw 0
kb_far_seg  dw 0

msg_active  db 'Active keyboard layout: '
out_id      db 'US'
            db '  (Codepage $'
msg_cp437   db '437)', 13, 10, '$'
msg_cp865   db '865 Nordic: ', 0x92, ' ', 0x9D, ' ', 0x8F, ' ', 0x91, ' ', 0x9B, ' ', 0x86, ')', 13, 10, '$'
msg_bad     db 'Invalid keyboard layout. Supported: US, NO, DK, SE, DE, UK, FR', 13, 10, '$'
msg_help    db 'JLITDOS 6.22 International Keyboard Switcher (0B Low RAM via JLITKEYB.SYS)', 13, 10
            db 'Usage: KEYB [US | NO | DK | SE | DE | UK | FR]', 13, 10, '$'
msg_nodrv   db 'JLITKEYB.SYS is not loaded in CONFIG.SYS.', 13, 10, '$'
