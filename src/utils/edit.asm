; =============================================================================
; EDIT.COM - Full-Screen Text Editor for JLITDOS 6.22
; src/utils/edit.asm
;
; Usage: EDIT [filename]
;
; Keys:
;   Arrows / Home / End / PgUp / PgDn : Navigate
;   Typing / Enter / Tab / BkSp / Del : Edit text (supports CP865 / intl keys)
;   F2 or Ctrl+S                      : Save file (DOS CR+LF)
;   Esc or Ctrl+Q or F10              : Quit (prompts to save if modified)
;
; Memory layout (.COM in 64 KB segment):
;   0x0100..0x1000 : Code & Data (~2.5 KB)
;   0x1400         : Private Stack (1 KB)
;   0x1800..0xD7FF : Edit Buffer (48 KB = 49,152 bytes)
;   0xD800..0xD9FF : Save Chunk Buffer (512 bytes)
; =============================================================================

[BITS 16]
[ORG 0x0100]

%include "dos_defs.inc"

%define EDIT_BUF        0x1800
%define MAX_BUF         49152
%define SAVE_BUF        0xD800
%define SAVE_BUF_SZ     512
%define EDIT_STACK_TOP  0x1400
%define EDIT_MIN_PARAS  ((SAVE_BUF + SAVE_BUF_SZ + 15) >> 4)

%define ATTR_BAR        0x70        ; Black on Light Gray (top/bottom bars)
%define ATTR_TEXT       0x1F        ; Bright White on Blue (editor canvas)
%define ATTR_ALERT      0x4F        ; Bright White on Red (prompt / error)
%define VIS_ROWS        23          ; Rows 1..23

start:
    cld
    mov ax, cs
    dec ax
    mov es, ax
    cmp word [es:MCB_SIZE], EDIT_MIN_PARAS
    jae .mcb_ok
    push cs
    pop ds
    mov dx, msg_oom_dos
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C08
    int 0x21
.mcb_ok:
    mov sp, EDIT_STACK_TOP
    push cs
    pop ds
    push cs
    pop es

    ; Parse command-line filename from PSP 0x80
    call parse_cmdline

    ; Try to load existing file (if not found, start new empty buffer)
    call load_file

    ; Main editor loop
.main_loop:
    call compute_cursor_lc
    call render_screen

    ; Wait for keystroke via BIOS INT 16h AH=00h (works with JLITKEYB.SYS!)
    xor ah, ah
    int 0x16

    ; Clear one-shot status message on next keypress
    mov word [status_ptr], 0
    mov byte [status_attr], ATTR_BAR

    ; Check special control / function / navigation keys
    cmp al, 0x13                ; Ctrl+S = Save
    je .do_save
    cmp ah, 0x3C                ; F2 = Save
    je .do_save
    cmp al, 0x11                ; Ctrl+Q = Quit
    je .do_quit
    cmp al, 0x1B                ; Esc = Quit
    je .do_quit
    cmp ah, 0x44                ; F10 = Quit
    je .do_quit

    cmp al, 0x00                ; Extended key?
    je .ext_key
    cmp al, 0xE0                ; Extended key (E0)?
    je .ext_key

    cmp al, 0x08                ; Backspace
    je .do_bksp
    cmp al, 0x0D                ; Enter -> insert '\n' (0x0A)
    je .do_enter
    cmp al, 0x09                ; Tab -> insert 4 spaces
    je .do_tab

    ; Printable ASCII or extended CP865 character (AL >= 0x20, AL != 0x7F)
    cmp al, 0x20
    jb .main_loop
    cmp al, 0x7F
    je .main_loop
    call buf_insert_char
    jmp .main_loop

.ext_key:
    cmp ah, 0x4B                ; Left
    je .do_left
    cmp ah, 0x4D                ; Right
    je .do_right
    cmp ah, 0x48                ; Up
    je .do_up
    cmp ah, 0x50                ; Down
    je .do_down
    cmp ah, 0x47                ; Home
    je .do_home
    cmp ah, 0x4F                ; End
    je .do_end
    cmp ah, 0x49                ; PgUp
    je .do_pgup
    cmp ah, 0x51                ; PgDn
    je .do_pgdn
    cmp ah, 0x77                ; Ctrl+Home
    je .do_ctrl_home
    cmp ah, 0x75                ; Ctrl+End
    je .do_ctrl_end
    cmp ah, 0x53                ; Delete
    je .do_del
    jmp .main_loop

.do_ctrl_home:
    mov word [cursor_pos], 0
    jmp .main_loop

.do_ctrl_end:
    mov ax, [buf_len]
    mov [cursor_pos], ax
    jmp .main_loop

.do_left:
    cmp word [cursor_pos], 0
    je .main_loop
    dec word [cursor_pos]
    jmp .main_loop

.do_right:
    mov ax, [cursor_pos]
    cmp ax, [buf_len]
    jae .main_loop
    inc word [cursor_pos]
    jmp .main_loop

.do_up:
    call move_up
    jmp .main_loop

.do_down:
    call move_down
    jmp .main_loop

.do_home:
    call move_home
    jmp .main_loop

.do_end:
    call move_end
    jmp .main_loop

.do_pgup:
    mov cx, 22
.pgu_lp:
    push cx
    call move_up
    pop cx
    loop .pgu_lp
    jmp .main_loop

.do_pgdn:
    mov cx, 22
.pgd_lp:
    push cx
    call move_down
    pop cx
    loop .pgd_lp
    jmp .main_loop

.do_enter:
    mov al, 0x0A
    call buf_insert_char
    jmp .main_loop

.do_tab:
    mov cx, 4
.tab_lp:
    push cx
    mov al, ' '
    call buf_insert_char
    pop cx
    loop .tab_lp
    jmp .main_loop

.do_bksp:
    cmp word [cursor_pos], 0
    je .main_loop
    dec word [cursor_pos]
    call buf_delete_at_cursor
    jmp .main_loop

.do_del:
    call buf_delete_at_cursor
    jmp .main_loop

.do_save:
    call save_file
    jmp .main_loop

.do_quit:
    cmp byte [modified], 0
    je .exit_clean
    ; Prompt in bottom bar: Save changes? (Y/N/Esc)
    mov word [status_ptr], msg_save_prompt
    mov byte [status_attr], ATTR_ALERT
    call render_screen
.q_wait:
    xor ah, ah
    int 0x16
    cmp al, 0x1B                ; Esc = cancel quit
    je .q_cancel
    or al, 0x20                 ; lowercase
    cmp al, 'n'
    je .exit_clean
    cmp al, 'y'
    jne .q_wait
    call save_file
    jc .main_loop               ; If save failed, stay in editor!
    jmp .exit_clean
.q_cancel:
    mov word [status_ptr], 0
    mov byte [status_attr], ATTR_BAR
    jmp .main_loop

.exit_clean:
    ; Clear screen to standard gray-on-black and home cursor
    mov ax, 0x0600
    mov bh, 0x07
    xor cx, cx
    mov dx, 0x184F
    int 0x10
    mov ah, 0x02
    xor bh, bh
    xor dx, dx
    int 0x10
    mov ax, 0x4C00
    int 0x21

; =============================================================================
; Command-Line Parser: extracts filename into [filename_buf]
; =============================================================================
parse_cmdline:
    mov si, 0x0081
    movzx cx, byte [0x0080]
    jcxz .default_name
.skip_sp:
    mov al, [si]
    cmp al, ' '
    je .nx_sp
    cmp al, 0x09
    jne .copy_fn
.nx_sp:
    inc si
    loop .skip_sp
    jmp .default_name
.copy_fn:
    mov di, filename_buf
    mov bx, 63
.cp_lp:
    jcxz .cp_done
    mov al, [si]
    cmp al, ' '
    jbe .cp_done
    stosb
    inc si
    dec cx
    dec bx
    jnz .cp_lp
.cp_done:
    xor al, al
    stosb
    cmp byte [filename_buf], 0
    jne .ret
.default_name:
    mov si, def_filename
    mov di, filename_buf
.def_lp:
    lodsb
    stosb
    test al, al
    jnz .def_lp
.ret:
    ret

; =============================================================================
; File Load: opens [filename_buf], reads into EDIT_BUF stripping 0x0D ('\r')
; =============================================================================
load_file:
    mov word [buf_len], 0
    mov word [cursor_pos], 0
    mov word [top_line], 0
    mov word [left_col], 0
    mov byte [modified], 0

    mov ax, 0x3D00              ; Open existing read-only
    mov dx, filename_buf
    int 0x21
    jc .open_failed
    mov bx, ax                  ; BX = handle

    mov di, EDIT_BUF
    xor bp, bp                  ; BP = accumulated normalized length
.rd_lp:
    mov ah, 0x3F
    mov cx, SAVE_BUF_SZ
    mov dx, SAVE_BUF
    int 0x21
    jc .rd_err
    test ax, ax
    jz .rd_done
    mov cx, ax
    mov si, SAVE_BUF
.norm_lp:
    lodsb
    cmp al, 0x0D                ; Strip CR (saved back as CR+LF!)
    je .skip_cr
    cmp bp, MAX_BUF
    jae .rd_trunc
    stosb
    inc bp
.skip_cr:
    loop .norm_lp
    jmp .rd_lp

.rd_err:
    mov word [status_ptr], msg_load_err
    mov byte [status_attr], ATTR_ALERT
    jmp .rd_done
.rd_trunc:
    mov word [status_ptr], msg_truncated
    mov byte [status_attr], ATTR_ALERT
.rd_done:
    mov ah, 0x3E                ; Close handle
    int 0x21
    mov [buf_len], bp
    ret

.open_failed:
    cmp ax, ERR_FILE_NOT_FOUND
    je .new_file
    mov word [status_ptr], msg_load_err
    mov byte [status_attr], ATTR_ALERT
    ret
.new_file:
    mov word [status_ptr], msg_new_file
    mov byte [status_attr], ATTR_BAR
    ret

; =============================================================================
; File Save: writes EDIT_BUF to [filename_buf] expanding 0x0A -> 0x0D, 0x0A
; Out: CF=0 success, CF=1 error
; =============================================================================
save_file:
    mov ah, 0x3C                ; Create / truncate file
    xor cx, cx
    mov dx, filename_buf
    int 0x21
    jc .save_err
    mov bx, ax                  ; BX = file handle

    mov si, EDIT_BUF
    mov cx, [buf_len]
    mov di, SAVE_BUF
    xor dx, dx                  ; DX = bytes currently in SAVE_BUF
.sv_lp:
    test cx, cx
    jz .sv_flush_final
    ; Flush if SAVE_BUF has < 2 bytes free (for CR+LF pair)
    cmp dx, SAVE_BUF_SZ - 2
    jb .sv_put
    call .flush_chunk
    jc .sv_close_err
.sv_put:
    lodsb
    dec cx
    cmp al, 0x0A
    jne .sv_one
    mov byte [di], 0x0D
    inc di
    inc dx
.sv_one:
    mov [di], al
    inc di
    inc dx
    jmp .sv_lp

.sv_flush_final:
    test dx, dx
    jz .sv_ok
    call .flush_chunk
    jc .sv_close_err
.sv_ok:
    mov ah, 0x3E
    int 0x21
    mov byte [modified], 0
    mov word [status_ptr], msg_saved_ok
    mov byte [status_attr], ATTR_BAR
    clc
    ret

.sv_close_err:
    mov ah, 0x3E
    int 0x21
.save_err:
    mov word [status_ptr], msg_save_err
    mov byte [status_attr], ATTR_ALERT
    stc
    ret

; Internal: writes DX bytes from SAVE_BUF to handle BX, resets DI=SAVE_BUF, DX=0
.flush_chunk:
    push cx
    push si
    push dx                     ; Save exact byte count to verify full write!
    mov ah, 0x40
    mov cx, dx
    mov dx, SAVE_BUF
    int 0x21
    pop dx
    pop si
    pop cx
    jc .fc_err
    cmp ax, dx                  ; Catch disk-full short writes!
    jne .fc_err
    mov di, SAVE_BUF
    xor dx, dx
    clc
    ret
.fc_err:
    stc
    ret

; =============================================================================
; Buffer Editing Primitives
; =============================================================================
buf_insert_char:
    mov bx, [buf_len]
    cmp bx, MAX_BUF
    jae .full
    mov cx, bx
    sub cx, [cursor_pos]        ; Bytes to shift right
    jz .store
    mov si, EDIT_BUF
    add si, bx
    dec si                      ; Last existing byte
    mov di, si
    inc di                      ; One byte higher
    std
    rep movsb
    cld
.store:
    mov di, EDIT_BUF
    add di, [cursor_pos]
    mov [di], al
    inc word [cursor_pos]
    inc word [buf_len]
    mov byte [modified], 1
    ret
.full:
    mov word [status_ptr], msg_buf_full
    mov byte [status_attr], ATTR_ALERT
    ret

buf_delete_at_cursor:
    mov ax, [cursor_pos]
    cmp ax, [buf_len]
    jae .ret
    mov cx, [buf_len]
    sub cx, ax
    dec cx                      ; Bytes after cursor_pos to shift left
    jz .shrink
    mov di, EDIT_BUF
    add di, ax
    mov si, di
    inc si
    cld
    rep movsb
.shrink:
    dec word [buf_len]
    mov byte [modified], 1
.ret:
    ret

; =============================================================================
; Cursor Movement (Home, End, Up, Down)
; =============================================================================
move_home:
    mov bx, [cursor_pos]
.lp:
    test bx, bx
    jz .done
    cmp byte [EDIT_BUF + bx - 1], 0x0A
    je .done
    dec bx
    jmp .lp
.done:
    mov [cursor_pos], bx
    ret

move_end:
    mov bx, [cursor_pos]
    mov dx, [buf_len]
.lp:
    cmp bx, dx
    jae .done
    cmp byte [EDIT_BUF + bx], 0x0A
    je .done
    inc bx
    jmp .lp
.done:
    mov [cursor_pos], bx
    ret

; Returns BX = offset of start of current line, CX = column (cursor_pos - BX)
get_line_start_col:
    mov bx, [cursor_pos]
    xor cx, cx
.lp:
    test bx, bx
    jz .done
    cmp byte [EDIT_BUF + bx - 1], 0x0A
    je .done
    dec bx
    inc cx
    jmp .lp
.done:
    ret

move_up:
    call get_line_start_col     ; BX = start of cur line, CX = desired col
    test bx, bx
    jz .ret                     ; Already on line 0
    dec bx                      ; Step over '\n' at end of previous line
.find_prev:
    test bx, bx
    jz .adv
    cmp byte [EDIT_BUF + bx - 1], 0x0A
    je .adv
    dec bx
    jmp .find_prev
.adv:
    jcxz .set
    cmp byte [EDIT_BUF + bx], 0x0A
    je .set
    inc bx
    dec cx
    jmp .adv
.set:
    mov [cursor_pos], bx
.ret:
    ret

move_down:
    call get_line_start_col     ; CX = desired col
    mov bx, [cursor_pos]
    mov dx, [buf_len]
.find_nl:
    cmp bx, dx
    jae .ret                    ; Already on last line
    cmp byte [EDIT_BUF + bx], 0x0A
    je .after_nl
    inc bx
    jmp .find_nl
.after_nl:
    inc bx                      ; Start of next line
.adv:
    jcxz .set
    cmp bx, dx
    jae .set
    cmp byte [EDIT_BUF + bx], 0x0A
    je .set
    inc bx
    dec cx
    jmp .adv
.set:
    mov [cursor_pos], bx
.ret:
    ret

; =============================================================================
; Compute (cur_line, cur_col) & Update Scroll Window (top_line, left_col)
; =============================================================================
compute_cursor_lc:
    xor dx, dx                  ; DX = line
    xor bx, bx                  ; BX = col
    mov si, EDIT_BUF
    mov cx, [cursor_pos]
    jcxz .done_scan
.lp:
    lodsb
    cmp al, 0x0A
    jne .not_nl
    inc dx
    xor bx, bx
    jmp .nx
.not_nl:
    inc bx
.nx:
    loop .lp
.done_scan:
    mov [cur_line], dx
    mov [cur_col], bx

    ; Vertical scroll clamp: top_line <= cur_line < top_line + VIS_ROWS
    mov ax, [top_line]
    cmp dx, ax
    jae .chk_bot
    mov [top_line], dx
    jmp .chk_horz
.chk_bot:
    add ax, VIS_ROWS
    cmp dx, ax
    jb .chk_horz
    mov ax, dx
    sub ax, VIS_ROWS - 1
    mov [top_line], ax

.chk_horz:
    mov ax, [left_col]
    cmp bx, ax
    jae .chk_right
    mov [left_col], bx
    ret
.chk_right:
    add ax, 80
    cmp bx, ax
    jb .ret
    mov ax, bx
    sub ax, 79
    mov [left_col], ax
.ret:
    ret

; =============================================================================
; Direct B800:0000 Full-Screen Renderer (Zero Flicker)
; =============================================================================
render_screen:
    push es
    mov ax, 0xB800
    mov es, ax
    cld

    ; --- Row 0: Top Status Bar ---
    xor di, di
    mov ah, ATTR_BAR
    mov al, ' '
    mov cx, 80
    rep stosw

    mov di, 2
    mov si, msg_title
    mov ah, ATTR_BAR
    call vga_puts
    mov si, filename_buf
    call vga_puts_hdr_clamped
    cmp byte [modified], 0
    je .no_mod
    mov si, msg_mod
    call vga_puts_hdr_clamped
.no_mod:
    ; Right side of Row 0: "Ln XXXX Col XXX"
    mov di, 60 * 2
    mov si, msg_ln
    mov ah, ATTR_BAR
    call vga_puts
    mov ax, [cur_line]
    inc ax
    call vga_put_u16
    mov si, msg_col
    call vga_puts
    mov ax, [cur_col]
    inc ax
    call vga_put_u16

    ; --- Rows 1..23: Text Area ---
    ; Skip [top_line] newlines from EDIT_BUF
    mov si, EDIT_BUF
    mov bx, EDIT_BUF
    add bx, [buf_len]           ; BX = end of buffer
    mov cx, [top_line]
    jcxz .draw_rows
.skip_lines:
    cmp si, bx
    jae .draw_rows
    lodsb
    cmp al, 0x0A
    jne .skip_lines
    loop .skip_lines

.draw_rows:
    mov bp, VIS_ROWS
    mov di, 80 * 2              ; Row 1, Col 0
.row_lp:
    ; Skip [left_col] characters on this line (if any before '\n' or EOF)
    mov dx, [left_col]
.skip_h:
    test dx, dx
    jz .draw_cols
    cmp si, bx
    jae .draw_cols
    cmp byte [si], 0x0A
    je .draw_cols
    inc si
    dec dx
    jmp .skip_h

.draw_cols:
    mov cx, 80
    mov ah, ATTR_TEXT
.col_lp:
    cmp si, bx
    jae .pad_row
    mov al, [si]
    cmp al, 0x0A
    je .consume_nl
    cmp al, 0x09
    jne .put_ch
    mov al, ' '
.put_ch:
    stosw
    inc si
    loop .col_lp
    ; Line longer than 80 visible chars: skip remainder until '\n' or EOF
.skip_rest:
    cmp si, bx
    jae .row_done
    lodsb
    cmp al, 0x0A
    jne .skip_rest
    jmp .row_done

.consume_nl:
    inc si                      ; Advance past '\n'
.pad_row:
    mov al, ' '
    rep stosw

.row_done:
    dec bp
    jnz .row_lp

    ; --- Row 24: Bottom Help / Alert Bar ---
    mov di, 24 * 80 * 2
    mov ah, [status_attr]
    mov al, ' '
    mov cx, 80
    rep stosw

    mov di, 24 * 80 * 2 + 2
    mov si, [status_ptr]
    test si, si
    jnz .draw_st
    mov si, msg_help_bar
.draw_st:
    mov ah, [status_attr]
    call vga_puts

    pop es

    ; Position hardware text cursor via BIOS INT 10h AH=02h
    mov ax, [cur_line]
    sub ax, [top_line]
    inc al                      ; Row 1..23
    mov dh, al
    mov ax, [cur_col]
    sub ax, [left_col]
    mov dl, al
    mov ah, 0x02
    xor bh, bh
    int 0x10
    ret

; Writes ASCIIZ DS:SI to ES:DI with attribute AH
vga_puts:
.lp:
    lodsb
    test al, al
    jz .done
    stosw
    jmp .lp
.done:
    ret

; Clamped header puts so long paths never overwrite "Ln XXXX Col XXX" at col 60
vga_puts_hdr_clamped:
.lp:
    cmp di, 58 * 2
    jae .done
    lodsb
    test al, al
    jz .done
    stosw
    jmp .lp
.done:
    ret

; Writes unsigned 16-bit AX in decimal to ES:DI with attribute AH
vga_put_u16:
    push bx
    push cx
    push dx
    mov bx, 10
    xor cx, cx
.div_lp:
    xor dx, dx
    div bx
    push dx
    inc cx
    test ax, ax
    jnz .div_lp
.out_lp:
    pop dx
    mov al, dl
    add al, '0'
    mov ah, ATTR_BAR
    stosw
    loop .out_lp
    pop dx
    pop cx
    pop bx
    ret

; =============================================================================
; Data
; =============================================================================
msg_title       db 'JLITDOS EDIT  ', 0
msg_mod         db ' [Modified]', 0
msg_ln          db 'Ln ', 0
msg_col         db ' Col ', 0
msg_help_bar    db 'F2/Ctrl+S:Save  Esc/Ctrl+Q:Quit  PgUp/PgDn  Home/End  Del/BkSp', 0
msg_new_file    db 'New file (press F2 or Ctrl+S to save)', 0
msg_saved_ok    db 'Saved OK!', 0
msg_save_err    db 'Error saving file (disk full or read-only)!', 0
msg_load_err    db 'Error opening or reading path!', 0
msg_oom_dos     db 'Insufficient memory for EDIT (requires 56 KB).', 13, 10, '$'
msg_buf_full    db 'Buffer full (48 KB limit reached)', 0
msg_truncated   db 'Warning: file truncated to 48 KB', 0
msg_save_prompt db 'Save changes? (Y)es  (N)o  (Esc)Cancel', 0
def_filename    db 'UNTITLED.TXT', 0

buf_len         dw 0
cursor_pos      dw 0
cur_line        dw 0
cur_col         dw 0
top_line        dw 0
left_col        dw 0
status_ptr      dw 0
status_attr     db ATTR_BAR
modified        db 0
filename_buf    times 64 db 0
