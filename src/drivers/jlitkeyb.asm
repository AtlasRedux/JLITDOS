; =============================================================================
; JLITKEYB.SYS - Zero-Conventional-RAM International Keyboard & CP865 Font Driver
; src/drivers/jlitkeyb.asm
;
; Loaded via DEVICEHIGH=C:\DOS\JLITKEYB.SYS [NO|US|SE|DK|DE|UK|FR] in CONFIG.SYS
; -> Resides in Upper Memory (~1.6 KB in UMB, 0 Bytes Conventional RAM!).
;
; Features:
;   - Supports 7 layouts: US, NO (Norwegian), DK (Danish), SE (Swedish),
;     DE (German QWERTZ), UK (British), FR (French AZERTY).
;   - Full ISO 102-key support (scancode 0x56 '< > |'), AltGr (E0 38) support
;     (even when host OS injects LCtrl alongside AltGr!), Shift + CapsLock
;     (including Æ/Ø/Å and Ä/Ö/Ü), and dead keys (¨ ^ ~ ` ´).
;   - Automatic CP865 Nordic VGA font support (patches 'ø' 0x9B and 'Ø' 0x9D
;     into VGA 8x16 font RAM while preserving 100% of CP437 box-drawing chars,
;     re-applied cleanly after any text mode reset INT 10h AH=00h!).
;   - Live runtime layout switching via KEYB.COM (far entry registered in Low Stub).
; =============================================================================

[BITS 16]
[ORG 0x0000]

%include "dos_defs.inc"

; Dead-key marker bytes (0x01..0x05 — never normal printable ASCII)
%define DEAD_DIAER      0x01    ; ¨ -> ä ö ü Ä Ö Ü
%define DEAD_CIRC       0x02    ; ^ -> â ê î ô û
%define DEAD_TILDE      0x03    ; ~ -> ñ Ñ (or '~' on space)
%define DEAD_GRAVE      0x04    ; ` -> à è ì ò ù
%define DEAD_ACUTE      0x05    ; ´ -> é É á í ó ú

; --- Standard MS-DOS Character Device Header ---
dev_header:
    dd 0xFFFFFFFF
    dw 0x8000
    dw dev_strategy
    dw dev_interrupt
    db 'JLITKEYB'

req_ptr_off     dw 0
req_ptr_seg     dw 0

old_int09_off   dw 0
old_int09_seg   dw 0
old_int10_off   dw 0
old_int10_seg   dw 0

cur_layout_id   dw 'US'         ; Active 2-char uppercase layout ('NO', 'US', ...)
cur_table_ptr   dw 0            ; CS offset of active sparse override table (0 = US)
cur_codepage    dw 437          ; 437 (US/DE/UK/FR) or 865 (NO/DK/SE Nordic)
ext_prefix      db 0            ; 1 if previous byte from port 0x60 was 0xE0
altgr_down      db 0            ; 1 while Right-Alt (E0 38) is held
pending_dead    db 0            ; 0 or DEAD_DIAER..DEAD_ACUTE

dev_strategy:
    mov [cs:req_ptr_off], bx
    mov [cs:req_ptr_seg], es
    retf

dev_interrupt:
    push ds
    push es
    push bx
    mov es, [cs:req_ptr_seg]
    mov bx, [cs:req_ptr_off]
    cmp byte [es:bx + 2], 0
    jne .unk
    call keyb_driver_init
    mov es, [cs:req_ptr_seg]
    mov bx, [cs:req_ptr_off]
    mov word [es:bx + 0x0E], resident_end
    mov [es:bx + 0x10], cs
    mov word [es:bx + 3], 0x0100
    jmp short .ret
.unk:
    mov word [es:bx + 3], 0x8103
.ret:
    pop bx
    pop es
    pop ds
    retf

; =============================================================================
; Far API for KEYB.COM (Called via LOW_STUB_SEG:[LS_KEYB_SEG:LS_KEYB_SET_OFF])
;   In:  AX = 0 -> query only; else 2-char uppercase ID (AL=1st, AH=2nd, e.g. 'NO')
;   Out: CF=0 -> AX = active 2-char layout ID, BX = active codepage (437/865)
;        CF=1 -> Unknown layout ID
; =============================================================================
keyb_set_layout_far:
    push ds
    push si
    push cs
    pop ds
    test ax, ax
    jz .query_only
    call select_layout_ax
    jc .bad
    call apply_codepage_font
.query_only:
    mov ax, [cur_layout_id]
    mov bx, [cur_codepage]
    pop si
    pop ds
    clc
    retf
.bad:
    pop si
    pop ds
    stc
    retf

; Internal: matches AX (e.g. 'NO' = AL:'N', AH:'O') against layout_dir
select_layout_ax:
    mov si, layout_dir
.lp:
    cmp word [cs:si], 0
    je .not_found
    cmp [cs:si], ax
    je .found
    add si, 6
    jmp .lp
.found:
    cli
    mov [cs:cur_layout_id], ax
    mov ax, [cs:si + 2]
    mov [cs:cur_table_ptr], ax
    mov ax, [cs:si + 4]
    mov [cs:cur_codepage], ax
    mov byte [cs:pending_dead], 0
    mov byte [cs:ext_prefix], 0
    mov byte [cs:altgr_down], 0
    sti
    clc
    ret
.not_found:
    stc
    ret

; =============================================================================
; Resident INT 10h Hook: Re-applies CP865 Nordic Glyphs after Text Mode Reset
; =============================================================================
int10_font_hook:
    cmp word [cs:cur_codepage], 865
    jne .chain
    cmp ah, 0x00
    je .chk_al_txt
    cmp ax, 0x4F02
    jne .chain
    push bx
    and bx, 0x3FFF
    cmp bx, 0x0003
    pop bx
    ja .chain
    jmp short .do_mode_then_patch
.chk_al_txt:
    push ax
    and al, 0x7F                ; Ignore bit 7 (no-clear-VRAM flag)
    cmp al, 0x03
    pop ax
    ja .chain
.do_mode_then_patch:
    ; Call original INT 10h to set text mode, then patch ø (0x9B) & Ø (0x9D)
    pushf
    call far [cs:old_int10_off]
    call apply_cp865_glyphs_via_old10
    iret
.chain:
    jmp far [cs:old_int10_off]

; Applies CP865 glyphs or restores CP437 ROM font (safe to call from KEYB.COM/INIT)
apply_codepage_font:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    push bp
    push ds
    push es
    cmp word [cs:cur_codepage], 865
    je .load_865
    ; Restore standard CP437 8x16 ROM font (only if currently in 8x16 text mode <= 3)
    xor ax, ax
    mov es, ax
    cmp byte [es:0x0449], 0x03
    ja .done
    cmp byte [es:0x0485], 14
    jb .done
    mov ax, 0x1104
    xor bl, bl
    pushf
    call far [cs:old_int10_off]
    jmp .done
.load_865:
    call apply_cp865_glyphs_via_old10
.done:
    pop es
    pop ds
    pop bp
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

apply_cp865_glyphs_via_old10:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    push bp
    push ds
    push es
    xor ax, ax
    mov es, ax
    cmp byte [es:0x0449], 0x03  ; Only patch font in VGA text modes 0..3!
    ja .out
    cmp byte [es:0x0485], 14    ; Protect 80x43 / 80x50 8x8 text modes!
    jb .out
    push cs
    pop es
    ; Patch 0x9B ('ø') — 8x16 glyph
    mov ax, 0x1100
    mov bx, 0x1000              ; BH=16 bytes/char, BL=block 0
    mov cx, 1
    mov dx, 0x009B
    mov bp, glyph_o_slash_lo
    pushf
    call far [cs:old_int10_off]
    ; Patch 0x9D ('Ø') — 8x16 glyph
    mov ax, 0x1100
    mov bx, 0x1000
    mov cx, 1
    mov dx, 0x009D
    mov bp, glyph_o_slash_hi
    pushf
    call far [cs:old_int10_off]
.out:
    pop es
    pop ds
    pop bp
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; =============================================================================
; Resident IRQ 1 (INT 09h) International Scancode Translator
; =============================================================================
int09_handler:
    ; Zero-overhead pass-through when US layout is active!
    cmp word [cs:cur_table_ptr], 0
    je .chain_fast

    push ax
    in al, 0x60

    ; Track 0xE0 extended prefix
    cmp al, 0xE0
    jne .not_e0
    mov byte [cs:ext_prefix], 1
    pop ax
.chain_fast:
    jmp far [cs:old_int09_off]

.not_e0:
    cmp byte [cs:ext_prefix], 0
    je .normal_scan
    mov byte [cs:ext_prefix], 0
    ; Track Right-Alt (AltGr: E0 38 make, E0 B8 break)
    cmp al, 0x38
    jne .chk_altgr_up
    mov byte [cs:altgr_down], 1
    pop ax
    jmp far [cs:old_int09_off]
.chk_altgr_up:
    cmp al, 0xB8
    jne .ext_other_key
    mov byte [cs:altgr_down], 0
    jmp short .chain_pop
.ext_other_key:
    ; Extended navigation make-key (arrows/Home/End/Del) cancels & flushes any pending dead key!
    test al, 0x80
    jnz .chain_pop
    call flush_pending_dead_now
.chain_pop:
    pop ax
    jmp far [cs:old_int09_off]

.normal_scan:
    ; Ignore break codes (bit 7 == 1) and pure modifier make codes (Ctrl/Shift/Alt/Caps)
    test al, 0x80
    jnz .chain_pop
    cmp al, 0x1D                ; LCtrl
    je .chain_pop
    cmp al, 0x2A                ; LShift
    je .chain_pop
    cmp al, 0x36                ; RShift
    je .chain_pop
    cmp al, 0x38                ; LAlt
    je .chain_pop
    cmp al, 0x3A                ; CapsLock
    je .chain_pop
    cmp al, 0x02
    jb .flush_and_chain
    cmp al, 0x56
    ja .flush_and_chain
    cmp al, 0x35
    jbe .in_range
    cmp al, 0x39                ; Spacebar!
    je .in_range
    cmp al, 0x56                ; ISO 102nd key ('< > |' next to Left Shift)
    je .in_range
.flush_and_chain:
    call flush_pending_dead_now
    jmp short .chain_pop

.in_range:
    ; Read BIOS shift flags at 0040:0017
    push bx
    push cx
    push dx
    push si
    push ds
    xor bx, bx
    mov ds, bx
    mov bl, [ds:0x0417]         ; bit 0=RShift, 1=LShift, 2=Ctrl, 3=Alt, 6=CapsLock

    ; If AltGr is NOT down, handle Ctrl+Letter remapping (QWERTZ Z/Y, AZERTY A/Q/Z/W!)
    cmp byte [cs:altgr_down], 0
    jne .lookup
    test bl, 0x08               ; Left-Alt held -> flush pending dead & chain to BIOS
    jnz .flush_chain_all
    test bl, 0x04               ; Ctrl held (without AltGr/LAlt)?
    jz .lookup
    mov byte [cs:pending_dead], 0
    mov si, [cs:cur_table_ptr]
.ctrl_scan:
    mov dl, [cs:si]
    test dl, dl
    jz .chain_all
    cmp dl, al
    je .ctrl_hit
    add si, 4
    jmp .ctrl_scan
.ctrl_hit:
    mov dl, [cs:si + 1]
    cmp dl, 'a'
    jb .chain_all
    cmp dl, 'z'
    ja .chain_all
    sub dl, ('a' - 1)           ; 'a'..'z' -> 0x01..0x1A (exact Ctrl+A..Ctrl+Z control byte!)
    jmp .inject_dl

.lookup:
    ; Search active sparse override table for scancode AL
    mov si, [cs:cur_table_ptr]
.scan_tbl:
    mov dl, [cs:si]
    test dl, dl
    jz .not_in_table
    cmp dl, al
    je .found_in_table
    add si, 4
    jmp .scan_tbl

.not_in_table:
    ; Key is not overridden in this layout:
    ; If a dead key is pending, translate US letter/space to combine, OR flush standalone accent first!
    cmp byte [cs:pending_dead], 0
    je .chain_all
    cmp byte [cs:altgr_down], 0
    jne .flush_chain_all
    call scancode_to_us_ascii   ; Out: CF=0 -> DL = ASCII ('a'..'z'/'A'..'Z'/' ')
    jnc .apply_dead_key
.flush_chain_all:
    call flush_pending_dead_ds0
    jmp .chain_all

.found_in_table:
    ; Entry at CS:SI = [scancode, normal, shift, altgr]
    cmp byte [cs:altgr_down], 0
    je .chk_shift
    mov dl, [cs:si + 3]         ; AltGr column
    test dl, dl
    jz .chain_all               ; No AltGr char -> let BIOS handle
    jmp .apply_dead_key

.chk_shift:
    mov dl, [cs:si + 1]         ; Normal
    mov dh, [cs:si + 2]         ; Shifted
    ; Compute effective shift = (LShift | RShift) XOR (CapsLock if entry is a letter)
    xor cl, cl
    test bl, 0x03               ; Either Shift?
    jz .no_sh
    mov cl, 1
.no_sh:
    test bl, 0x40               ; CapsLock?
    jz .pick_sh
    call is_letter_dl
    jnc .pick_sh
    xor cl, 1
.pick_sh:
    test cl, cl
    jz .apply_dead_key
    mov dl, dh
    test dl, dl
    jz .chain_all

.apply_dead_key:
    ; Check if DL is a dead-key initiator (0x01..0x05)
    cmp dl, DEAD_ACUTE
    ja .not_new_dead
    test dl, dl
    jz .chain_all
    ; If same dead key pressed twice, emit the standalone spacing mark!
    cmp [cs:pending_dead], dl
    jne .arm_dead
    mov byte [cs:pending_dead], 0
    call dead_to_standalone     ; DL -> spacing ASCII ('"', '^', '~', '`', ''')
    jmp .inject_dl
.arm_dead:
    mov [cs:pending_dead], dl
    jmp .swallow_eoi

.not_new_dead:
    ; If a dead key was pending, try to combine (pending_dead, DL)!
    mov dh, [cs:pending_dead]
    test dh, dh
    jz .inject_dl
    mov byte [cs:pending_dead], 0
    cmp dl, ' '
    jne .try_combo
    ; Dead key + Space -> emit standalone spacing mark (^, ~, `, etc.)
    mov dl, dh
    call dead_to_standalone
    jmp .inject_dl

.try_combo:
    push ax
    call combine_dead_key       ; In: DH=dead, DL=base -> CF=0: DL=accented char
    pop ax
    jnc .inject_dl
    ; Uncombinable: emit the standalone dead mark first, then the typed char!
    push dx
    mov dl, dh
    call dead_to_standalone
    call push_bios_key
    pop dx

.inject_dl:
    call push_bios_key
.swallow_eoi:
    ; Send PIC EOI to Master 8259A (port 0x20) and return cleanly!
    mov al, 0x20
    out 0x20, al
    pop ds
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    iret

.chain_all:
    pop ds
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    jmp far [cs:old_int09_off]

; Flushes any pending dead key as its standalone ASCII character into BDA ring buffer
flush_pending_dead_now:
    cmp byte [cs:pending_dead], 0
    je .ret
    push ds
    push dx
    xor dx, dx
    mov ds, dx
    call flush_pending_dead_ds0
    pop dx
    pop ds
.ret:
    ret

flush_pending_dead_ds0:
    mov dl, [cs:pending_dead]
    test dl, dl
    jz .r
    mov byte [cs:pending_dead], 0
    call dead_to_standalone
    push ax
    xor al, al
    call push_bios_key
    pop ax
.r:
    ret

; Pushes (AH = AL_scancode, AL = DL_ascii) into BIOS keyboard ring buffer (DS = 0)
push_bios_key:
    push ax
    push bx
    push cx
    mov ah, al                  ; AH = hardware scancode
    mov al, dl                  ; AL = translated ASCII
    mov bx, [ds:0x041C]         ; Buffer tail pointer
    mov cx, bx
    add cx, 2
    cmp cx, [ds:0x0482]         ; Buffer end (default 0x003E)
    jb .wrap_ok
    mov cx, [ds:0x0480]         ; Buffer start (default 0x001E)
.wrap_ok:
    cmp cx, [ds:0x041A]         ; Buffer full (next_tail == head)?
    je .full
    mov [ds:0x0400 + bx], ax
    mov [ds:0x041C], cx
.full:
    pop cx
    pop bx
    pop ax
    ret

; CF=1 if DL is a lowercase letter (ASCII a..z or Nordic/German æ ø å ä ö ü)
is_letter_dl:
    cmp dl, 'a'
    jb .chk_ext
    cmp dl, 'z'
    jbe .yes
.chk_ext:
    cmp dl, 0x86                ; å
    je .yes
    cmp dl, 0x91                ; æ
    je .yes
    cmp dl, 0x9B                ; ø
    je .yes
    cmp dl, 0x84                ; ä
    je .yes
    cmp dl, 0x94                ; ö
    je .yes
    cmp dl, 0x81                ; ü
    je .yes
    clc
    ret
.yes:
    stc
    ret

; Translates un-overridden US scancode AL (with BDA shift flags BL) -> CF=0, DL=ASCII
; Covers Space (0x39) and ALL 26 US letters (scancodes 0x10..0x32) so dead keys flush cleanly!
scancode_to_us_ascii:
    push ax
    push bx
    cmp al, 0x39                ; Space
    jne .chk_l
    mov dl, ' '
    jmp short .ok
.chk_l:
    cmp al, 0x10
    jb .nf
    cmp al, 0x32
    ja .nf
    movzx bx, al
    mov dl, [cs:us_alpha_map + bx - 0x10]
    test dl, dl
    jz .nf
    pop bx
    push bx
    xor ah, ah
    test bl, 0x03
    jz .nsh
    mov ah, 1
.nsh:
    test bl, 0x40
    jz .ap
    xor ah, 1
.ap:
    test ah, ah
    jz .ok
    sub dl, 32
.ok:
    pop bx
    pop ax
    clc
    ret
.nf:
    pop bx
    pop ax
    stc
    ret

; Maps dead key ID DL (1..5) -> standalone spacing character in DL
dead_to_standalone:
    cmp dl, DEAD_DIAER
    jne .d2
    mov dl, '"'
    ret
.d2:
    cmp dl, DEAD_CIRC
    jne .d3
    mov dl, '^'
    ret
.d3:
    cmp dl, DEAD_TILDE
    jne .d4
    mov dl, '~'
    ret
.d4:
    cmp dl, DEAD_GRAVE
    jne .d5
    mov dl, '`'
    ret
.d5:
    mov dl, 0x27                ; '\''
    ret

; Combines DH=dead_id, DL=base_char -> CF=0, DL=CP437/CP865 accented char; else CF=1
combine_dead_key:
    mov si, dead_combo_tbl
.lp:
    cmp byte [cs:si], 0
    je .nf
    cmp [cs:si], dh
    jne .nx
    cmp [cs:si + 1], dl
    jne .nx
    mov dl, [cs:si + 2]
    clc
    ret
.nx:
    add si, 3
    jmp .lp
.nf:
    stc
    ret

; =============================================================================
; Resident Tables: CP865 Glyphs, Dead-Key Combos & 7 Compact Sparse Layouts
; =============================================================================
; Crisp 8x16 VGA font glyphs for CP865 Nordic 'ø' (0x9B) and 'Ø' (0x9D):
glyph_o_slash_lo:
    db 0x00, 0x00, 0x00, 0x00, 0x02, 0x3C, 0x6E, 0x76
    db 0x76, 0x66, 0x66, 0x3C, 0x40, 0x00, 0x00, 0x00
glyph_o_slash_hi:
    db 0x00, 0x02, 0x3C, 0x66, 0xCB, 0xCB, 0xD3, 0xD3
    db 0xE3, 0xE3, 0x66, 0x3C, 0x40, 0x00, 0x00, 0x00

; Direct 35-byte US QWERTY letter map for scancodes 0x10..0x32 (0 = non-letter)
us_alpha_map:
    db 'q','w','e','r','t','y','u','i','o','p', 0, 0, 0, 0
    db 'a','s','d','f','g','h','j','k','l', 0, 0, 0, 0, 0
    db 'z','x','c','v','b','n','m'

; Dead-key combination table: [dead_id, base_char, result_cp437_865]
dead_combo_tbl:
    db DEAD_DIAER,'a',0x84, DEAD_DIAER,'A',0x8E, DEAD_DIAER,'e',0x89, DEAD_DIAER,'i',0x8B
    db DEAD_DIAER,'o',0x94, DEAD_DIAER,'O',0x99, DEAD_DIAER,'u',0x81, DEAD_DIAER,'U',0x9A, DEAD_DIAER,'y',0x98
    db DEAD_CIRC, 'a',0x83, DEAD_CIRC, 'e',0x88, DEAD_CIRC, 'i',0x8C, DEAD_CIRC, 'o',0x93, DEAD_CIRC, 'u',0x96
    db DEAD_TILDE,'n',0xA4, DEAD_TILDE,'N',0xA5
    db DEAD_GRAVE,'a',0x85, DEAD_GRAVE,'e',0x8A, DEAD_GRAVE,'i',0x8D, DEAD_GRAVE,'o',0x95, DEAD_GRAVE,'u',0x97
    db DEAD_ACUTE,'e',0x82, DEAD_ACUTE,'E',0x90, DEAD_ACUTE,'a',0xA0, DEAD_ACUTE,'i',0xA1, DEAD_ACUTE,'o',0xA2, DEAD_ACUTE,'u',0xA3
    db 0

; Layout Directory: [2-char ID (LE word), table ptr, codepage]
layout_dir:
    dw 'US', 0,           437
    dw 'NO', tbl_no,      865
    dw 'DK', tbl_dk,      865
    dw 'SE', tbl_se,      865
    dw 'DE', tbl_de,      437
    dw 'UK', tbl_uk,      437
    dw 'FR', tbl_fr,      437
    dw 0

; Sparse layout format: [scancode, normal, shift, altgr], terminated by 0
; --- Norwegian (NO, CP865 Nordic: Æ Ø Å æ ø å) ---
tbl_no:
    db 0x29, '|',  0x15, '|'        ; | / §
    db 0x02, '1',  '!',  0xAD       ; 1 / ! / ¡
    db 0x03, '2',  '"',  '@'        ; 2 / " / @
    db 0x04, '3',  '#',  0x9C       ; 3 / # / £
    db 0x05, '4',  '$',  '$'        ; 4 / ¤($) / $
    db 0x07, '6',  '&',  0          ; 6 / &
    db 0x08, '7',  '/',  '{'        ; 7 / / / {
    db 0x09, '8',  '(',  '['        ; 8 / ( / [
    db 0x0A, '9',  ')',  ']'        ; 9 / ) / ]
    db 0x0B, '0',  '=',  '}'        ; 0 / = / }
    db 0x0C, '+',  '?',  0          ; + / ?
    db 0x0D, '\',  DEAD_GRAVE, DEAD_ACUTE ; \ / ` / ´
    db 0x1A, 0x86, 0x8F, 0          ; å / Å
    db 0x1B, DEAD_DIAER, DEAD_CIRC, DEAD_TILDE ; ¨ / ^ / ~
    db 0x27, 0x9B, 0x9D, 0          ; ø / Ø
    db 0x28, 0x91, 0x92, 0          ; æ / Æ
    db 0x2B, 0x27, '*',  0          ; ' / *
    db 0x33, ',',  ';',  0          ; , / ;
    db 0x34, '.',  ':',  0          ; . / :
    db 0x35, '-',  '_',  0          ; - / _
    db 0x56, '<',  '>',  '|'        ; ISO 102nd key: < / > / |
    db 0

; --- Danish (DK, CP865 Nordic: Æ Ø Å æ ø å) ---
tbl_dk:
    db 0x29, 0xAB, 0x15, '|'        ; ½ / §
    db 0x03, '2',  '"',  '@'
    db 0x04, '3',  '#',  0x9C
    db 0x05, '4',  '$',  '$'
    db 0x07, '6',  '&',  0
    db 0x08, '7',  '/',  '{'
    db 0x09, '8',  '(',  '['
    db 0x0A, '9',  ')',  ']'
    db 0x0B, '0',  '=',  '}'
    db 0x0C, '+',  '?',  0
    db 0x0D, DEAD_ACUTE, DEAD_GRAVE, '|'
    db 0x1A, 0x86, 0x8F, 0          ; å / Å
    db 0x1B, DEAD_DIAER, DEAD_CIRC, DEAD_TILDE
    db 0x27, 0x91, 0x92, 0          ; æ / Æ
    db 0x28, 0x9B, 0x9D, 0          ; ø / Ø
    db 0x2B, 0x27, '*',  0
    db 0x33, ',',  ';',  0
    db 0x34, '.',  ':',  0
    db 0x35, '-',  '_',  0
    db 0x56, '<',  '>',  '\'
    db 0

; --- Swedish (SE, CP865/437: Å Ä Ö å ä ö) ---
tbl_se:
    db 0x29, 0x15, 0xAB, 0          ; § / ½
    db 0x03, '2',  '"',  '@'
    db 0x04, '3',  '#',  0x9C
    db 0x05, '4',  '$',  '$'
    db 0x07, '6',  '&',  0
    db 0x08, '7',  '/',  '{'
    db 0x09, '8',  '(',  '['
    db 0x0A, '9',  ')',  ']'
    db 0x0B, '0',  '=',  '}'
    db 0x0C, '+',  '?',  '\'
    db 0x0D, DEAD_ACUTE, DEAD_GRAVE, 0
    db 0x1A, 0x86, 0x8F, 0          ; å / Å
    db 0x1B, DEAD_DIAER, DEAD_CIRC, DEAD_TILDE
    db 0x27, 0x94, 0x99, 0          ; ö / Ö
    db 0x28, 0x84, 0x8E, 0          ; ä / Ä
    db 0x2B, 0x27, '*',  0
    db 0x33, ',',  ';',  0
    db 0x34, '.',  ':',  0
    db 0x35, '-',  '_',  0
    db 0x56, '<',  '>',  '|'
    db 0

; --- German (DE, QWERTZ, CP437: Ä Ö Ü ä ö ü ß) ---
tbl_de:
    db 0x29, DEAD_CIRC, 0xF8, 0     ; ^ / °
    db 0x03, '2',  '"',  0xFD       ; 2 / " / ²
    db 0x04, '3',  0x15, 0          ; 3 / §
    db 0x07, '6',  '&',  0
    db 0x08, '7',  '/',  '{'
    db 0x09, '8',  '(',  '['
    db 0x0A, '9',  ')',  ']'
    db 0x0B, '0',  '=',  '}'
    db 0x0C, 0xE1, '?',  '\'        ; ß / ? / \
    db 0x0D, DEAD_ACUTE, DEAD_GRAVE, 0
    db 0x10, 'q',  'Q',  '@'        ; AltGr+Q = @
    db 0x15, 'z',  'Z',  0          ; QWERTZ swap Y->Z
    db 0x1A, 0x81, 0x9A, 0          ; ü / Ü
    db 0x1B, '+',  '*',  '~'
    db 0x27, 0x94, 0x99, 0          ; ö / Ö
    db 0x28, 0x84, 0x8E, 0          ; ä / Ä
    db 0x2B, '#',  0x27, 0
    db 0x2C, 'y',  'Y',  0          ; QWERTZ swap Z->Y
    db 0x33, ',',  ';',  0
    db 0x34, '.',  ':',  0
    db 0x35, '-',  '_',  0
    db 0x56, '<',  '>',  '|'
    db 0

; --- United Kingdom (UK, CP437: £) ---
tbl_uk:
    db 0x29, '`',  0xAA, '|'
    db 0x03, '2',  '"',  0
    db 0x04, '3',  0x9C, 0          ; 3 / £
    db 0x28, 0x27, '@',  0
    db 0x2B, '#',  '~',  0
    db 0x56, '\',  '|',  0
    db 0

; --- French (FR, AZERTY, CP437: é è ç à ù) ---
tbl_fr:
    db 0x29, 0xFD, 0,    0
    db 0x02, '&',  '1',  0
    db 0x03, 0x82, '2',  '~'        ; é / 2 / ~
    db 0x04, '"',  '3',  '#'
    db 0x05, 0x27, '4',  '{'
    db 0x06, '(',  '5',  '['
    db 0x07, '-',  '6',  '|'
    db 0x08, 0x8A, '7',  '`'        ; è / 7 / `
    db 0x09, '_',  '8',  '\'
    db 0x0A, 0x87, '9',  '^'        ; ç / 9 / ^
    db 0x0B, 0x85, '0',  '@'        ; à / 0 / @
    db 0x0C, ')',  0xF8, ']'
    db 0x0D, '=',  '+',  '}'
    db 0x10, 'a',  'A',  0
    db 0x11, 'z',  'Z',  0
    db 0x1A, DEAD_CIRC, DEAD_DIAER, 0
    db 0x1B, '$',  0x9C, 0
    db 0x1E, 'q',  'Q',  0
    db 0x27, 'm',  'M',  0
    db 0x28, 0x97, '%',  0          ; ù / %
    db 0x2B, '*',  0xE6, 0
    db 0x2C, 'w',  'W',  0
    db 0x32, ',',  '?',  0
    db 0x33, ';',  '.',  0
    db 0x34, ':',  '/',  0
    db 0x35, '!',  0x15, 0
    db 0x56, '<',  '>',  0
    db 0

align 16
resident_end:

; =============================================================================
; Transient Initialization Section (Discarded from UMB after INIT completes!)
; =============================================================================
keyb_driver_init:
    pushad
    push ds
    push es

    ; Save old INT 09h and INT 10h vectors
    mov ax, 0x3509
    int 0x21
    mov [cs:old_int09_off], bx
    mov [cs:old_int09_seg], es

    mov ax, 0x3510
    int 0x21
    mov [cs:old_int10_off], bx
    mov [cs:old_int10_seg], es

    ; Parse optional 2-letter layout argument from CONFIG.SYS command line!
    ; Request packet +12h = far pointer to command line ("C:\DOS\JLITKEYB.SYS NO\r\n")
    mov es, [cs:req_ptr_seg]
    mov bx, [cs:req_ptr_off]
    lds si, [es:bx + 0x12]
    ; Skip driver filename token
.sk_drv:
    mov al, [ds:si]
    cmp al, 0x20
    jbe .sk_sp
    inc si
    jmp .sk_drv
.sk_sp:
    mov al, [ds:si]
    cmp al, ' '
    je .adv_sp
    cmp al, 9
    je .adv_sp
    jmp .parse_arg
.adv_sp:
    inc si
    jmp .sk_sp
.parse_arg:
    mov al, [ds:si]
    cmp al, ' '
    jbe .default_us
    mov ah, [ds:si + 1]
    cmp ah, ' '
    jbe .default_us
    and ax, 0xDFDF              ; Uppercase both letters (e.g. 'no' -> 'NO')
    call select_layout_ax
    jnc .install_hooks
.default_us:
    mov ax, 'US'
    call select_layout_ax

.install_hooks:
    push cs
    pop ds
    mov dx, int09_handler
    mov ax, 0x2509
    int 0x21
    mov dx, int10_font_hook
    mov ax, 0x2510
    int 0x21

    ; Register our resident segment & far switcher in JLITDOS Low Stub!
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov [es:LS_KEYB_SEG], cs
    mov word [es:LS_KEYB_SET_OFF], keyb_set_layout_far

    ; Apply CP865 Nordic font if NO/DK/SE selected
    call apply_codepage_font

    ; Print concise boot banner
    mov ax, [cur_layout_id]
    mov [msg_id_patch], ax
    mov dx, msg_kb_prefix
    mov ah, 0x09
    int 0x21
    mov dx, msg_cp_437
    cmp word [cur_codepage], 865
    jne .pr_cp
    mov dx, msg_cp_865
.pr_cp:
    mov ah, 0x09
    int 0x21

    pop es
    pop ds
    popad
    ret

msg_kb_prefix   db '  [JLITKEYB] Keyboard Layout ['
msg_id_patch    db 'US'
                db '] Loaded in UMB ($'
msg_cp_437      db 'CP437, 0B Low RAM)', 13, 10, '$'
msg_cp_865      db 'CP865 Nordic, 0B Low RAM)', 13, 10, '$'
