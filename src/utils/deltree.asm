; =============================================================================
; JLITDOS 6.22 DELTREE.COM - Recursive Directory & File Deletion Utility
; src/utils/deltree.asm
;
; Usage:
;   DELTREE [/Y] <path> [path2 ...]
;
; Features:
;   - Recursively deletes directories, subdirectories (up to 12 levels), and files
;   - Clears Read-Only, Hidden, and System attributes before deleting
;   - Prompts for confirmation unless /Y is specified
;   - Safety guard refuses to delete root ("\", "X:\"), ".", or ".."
; =============================================================================

[BITS 16]
[ORG 0x0100]

%include "dos_defs.inc"

MAX_DEPTH       equ 12
DTA_STRIDE      equ 48

start:
    cld
    mov ax, cs
    dec ax
    mov es, ax
    mov bx, deltree_stack_top
    add bx, 15
    shr bx, 4
    cmp [es:MCB_SIZE], bx
    jae .mcb_ok
    mov ax, 0x4C08
    int 0x21
.mcb_ok:
    mov ax, cs
    mov ds, ax
    mov es, ax
    mov sp, deltree_stack_top

    ; NUL-terminate PSP command tail at 0x0080
    mov si, 0x0081
    movzx cx, byte [0x0080]
    mov bx, si
    add bx, cx
    mov byte [bx], 0

    ; First pass: check for /Y or /? switches anywhere on the line
    mov si, 0x0081
.sw_scan:
    call skip_ws
    mov al, [si]
    test al, al
    jz .sw_done
    cmp al, '/'
    jne .sw_skip_tok
    inc si
    mov al, [si]
    test al, al
    jz .sw_done
    inc si
    cmp al, '?'
    je .show_help
    call to_upper
    cmp al, 'Y'
    jne .sw_scan
    mov byte [opt_yes], 1
    jmp .sw_scan
.sw_skip_tok:
    call skip_tok
    jmp .sw_scan

.show_help:
    mov dx, msg_usage
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C00
    int 0x21

.sw_done:
    ; Second pass: process each positional target path
    mov si, 0x0081
    mov byte [did_any], 0
.arg_lp:
    call skip_ws
    mov al, [si]
    test al, al
    jz .all_done
    cmp al, '/'
    jne .got_target
    call skip_tok
    jmp .arg_lp

.got_target:
    mov di, target_buf
    call read_tok
    mov byte [did_any], 1

    ; Normalize '/' -> '\' and strip trailing '\' (unless root)
    call normalize_target
    call is_unsafe_root
    jc .err_unsafe

    ; Prompt unless /Y was specified
    cmp byte [opt_yes], 1
    je .do_delete
    mov dx, msg_prompt1
    mov ah, 0x09
    int 0x21
    push si
    mov si, target_buf
    call print_asciiz
    pop si
    mov dx, msg_prompt2
    mov ah, 0x09
    int 0x21
    mov ah, 0x01                        ; Read char with echo
    int 0x21
    push ax
    call print_crlf
    pop ax
    call to_upper
    cmp al, 'Y'
    jne .arg_lp

.do_delete:
    push si                             ; Save command-line cursor
    mov dx, msg_deleting
    mov ah, 0x09
    int 0x21
    mov si, target_buf
    call print_asciiz
    mov dx, msg_dots
    mov ah, 0x09
    int 0x21

    ; Check whether target is a directory or file/wildcard
    mov dx, target_buf
    mov ax, 0x4300
    int 0x21
    jc .try_wildcard
    test cx, ATTR_DIRECTORY
    jz .del_single_file

    ; Directory: copy to cur_dir + '\', recursively wipe contents, then RMDIR!
    mov si, target_buf
    mov di, cur_dir
    call strcpy_si_di
    mov byte [di], '\'
    mov byte [di + 1], 0
    mov byte [cur_depth], 0
    call del_tree_contents

    ; Clear attributes on target_buf and RMDIR
    mov dx, target_buf
    xor cx, cx
    mov ax, 0x4301
    int 0x21
    mov dx, target_buf
    mov ah, 0x3A
    int 0x21
    jmp .next_arg

.del_single_file:
    mov dx, target_buf
    xor cx, cx
    mov ax, 0x4301
    int 0x21
    mov dx, target_buf
    mov ah, 0x41
    int 0x21
    jmp .next_arg

.try_wildcard:
    ; Delete all matching files in target_buf
    mov dx, dta_stack
    mov ah, 0x1A
    int 0x21
    mov dx, target_buf
    mov cx, 0x0027
    mov ah, 0x4E
    int 0x21
    jc .next_arg
    ; Extract prefix dir of target_buf into cur_dir
    mov si, target_buf
    mov bx, si
.wf_sep:
    lodsb
    test al, al
    jz .wf_got
    cmp al, '\'
    je .wf_u
    cmp al, ':'
    jne .wf_sep
.wf_u:
    mov bx, si
    jmp .wf_sep
.wf_got:
    mov si, target_buf
    mov di, cur_dir
.wf_cp:
    cmp si, bx
    jae .wf_end
    lodsb
    stosb
    jmp .wf_cp
.wf_end:
    mov byte [di], 0
.wf_lp:
    test byte [dta_stack + 21], (ATTR_DIRECTORY | ATTR_VOLUME_ID)
    jnz .wf_nx
    mov si, cur_dir
    mov di, work_path
    call strcpy_si_di
    mov si, dta_stack + 30
    call strcat_di
    mov dx, work_path
    xor cx, cx
    mov ax, 0x4301
    int 0x21
    mov dx, work_path
    mov ah, 0x41
    int 0x21
.wf_nx:
    mov ah, 0x4F
    int 0x21
    jnc .wf_lp

.next_arg:
    pop si
    jmp .arg_lp

.err_unsafe:
    mov dx, msg_unsafe
    mov ah, 0x09
    int 0x21
    jmp .arg_lp

.all_done:
    cmp byte [did_any], 0
    je near .show_help
    mov ax, 0x4C00
    int 0x21

; =============================================================================
; del_tree_contents: Deletes all files & subdirectories inside cur_dir (ends in '\')
; =============================================================================
del_tree_contents:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    push bp

    movzx ax, byte [cur_depth]
    mov bx, DTA_STRIDE
    mul bx
    add ax, dta_stack
    mov bp, ax

    ; --- PASS 1: Delete all files in cur_dir ---
    mov si, cur_dir
    mov di, work_path
    call strcpy_si_di
    mov si, str_star_all
    call strcat_di

    mov dx, bp
    mov ah, 0x1A
    int 0x21
    mov dx, work_path
    mov cx, 0x0027                      ; ReadOnly + Hidden + System + Archive
    mov ah, 0x4E
    int 0x21
    jc .pass2_subdirs

.f_lp:
    test byte [bp + 21], (ATTR_DIRECTORY | ATTR_VOLUME_ID)
    jnz .f_nx
    mov si, cur_dir
    mov di, work_path
    call strcpy_si_di
    lea si, [bp + 30]
    call strcat_di
    ; Clear R/H/S attributes and unlink
    mov dx, work_path
    xor cx, cx
    mov ax, 0x4301
    int 0x21
    mov dx, work_path
    mov ah, 0x41
    int 0x21
    mov dx, bp
    mov ah, 0x1A
    int 0x21
.f_nx:
    mov ah, 0x4F
    int 0x21
    jnc .f_lp

    ; --- PASS 2: Recurse into subdirectories & RMDIR each ---
.pass2_subdirs:
    cmp byte [cur_depth], (MAX_DEPTH - 1)
    jae .done
.rescan_dirs:
    mov si, cur_dir
    mov di, work_path
    call strcpy_si_di
    mov si, str_star_all
    call strcat_di

    mov dx, bp
    mov ah, 0x1A
    int 0x21
    mov dx, work_path
    mov cx, 0x0017                      ; Directories (including R/H/S)
    mov ah, 0x4E
    int 0x21
    jc .done

.d_lp:
    test byte [bp + 21], ATTR_DIRECTORY
    jz .d_nx
    cmp byte [bp + 30], '.'
    jne .do_sub
    cmp byte [bp + 31], 0
    je .d_nx
    cmp word [bp + 30], 0x2E2E
    jne .do_sub
    cmp byte [bp + 32], 0
    je .d_nx

.do_sub:
    mov si, cur_dir
    call strlen_si
    push cx                             ; Saved cur_dir len

    ; Append subdir + '\' to cur_dir and recurse
    mov di, cur_dir
    lea si, [bp + 30]
    call strcat_di
    mov byte [di], '\'
    mov byte [di + 1], 0

    inc byte [cur_depth]
    call del_tree_contents
    dec byte [cur_depth]

    ; Strip trailing '\' -> RMDIR this subdir
    mov si, cur_dir
    call strlen_si
    mov bx, cx
    mov byte [cur_dir + bx - 1], 0
    mov dx, cur_dir
    xor cx, cx
    mov ax, 0x4301
    int 0x21
    mov dx, cur_dir
    mov ah, 0x3A
    int 0x21
    ; Restore cur_dir (POP and MOV preserve CF from INT 21h!)
    pop bx
    mov byte [cur_dir + bx], 0
    jnc .rescan_dirs                    ; Rescan from start when directory entry was removed
    ; RMDIR failed (e.g. active CWD or non-empty at max depth): restore DTA and continue!
    mov dx, bp
    mov ah, 0x1A
    int 0x21

.d_nx:
    mov ah, 0x4F
    int 0x21
    jnc .d_lp

.done:
    pop bp
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; =============================================================================
; Helpers
; =============================================================================
normalize_target:
    push si
    push di
    mov si, target_buf
.nt_lp:
    mov al, [si]
    test al, al
    jz .nt_end
    cmp al, '/'
    jne .nt_nx
    mov byte [si], '\'
.nt_nx:
    inc si
    jmp .nt_lp
.nt_end:
    mov si, target_buf
    call strlen_si
    cmp cx, 1
    jbe .nt_out
    mov bx, cx
    cmp byte [target_buf + bx - 1], '\'
    jne .nt_out
    cmp cx, 3
    jne .nt_strip
    cmp byte [target_buf + 1], ':'
    je .nt_out
.nt_strip:
    mov byte [target_buf + bx - 1], 0
.nt_out:
    pop di
    pop si
    ret

is_unsafe_root:
    ; Returns CF=1 if target_buf is "", "\", "X:\", "X:", ".", "..", "*\.", or "*\.."
    push bx
    push si
    push cx
    mov si, target_buf
    call strlen_si
    test cx, cx
    jz .bad
    mov bx, cx
    cmp byte [si + bx - 1], '.'
    jne .not_trail_dot
    cmp bx, 1
    je .bad
    cmp byte [si + bx - 2], '\'
    je .bad
    cmp byte [si + bx - 2], ':'
    je .bad
    cmp byte [si + bx - 2], '.'
    jne .not_trail_dot
    cmp bx, 2
    je .bad
    cmp byte [si + bx - 3], '\'
    je .bad
    cmp byte [si + bx - 3], ':'
    je .bad
.not_trail_dot:
    cmp cx, 1
    jne .chk2
    cmp byte [si], '\'
    je .bad
    jmp .ok
.chk2:
    cmp cx, 2
    jne .chk3
    cmp byte [si + 1], ':'              ; "C:"
    je .bad
    jmp .ok
.chk3:
    cmp cx, 3
    jne .ok
    cmp byte [si + 1], ':'
    jne .ok
    cmp byte [si + 2], '\'              ; "C:\"
    je .bad
.ok:
    clc
    pop cx
    pop si
    pop bx
    ret
.bad:
    stc
    pop cx
    pop si
    pop bx
    ret

skip_ws:
    mov al, [si]
    cmp al, ' '
    je .s_i
    cmp al, 9
    je .s_i
    ret
.s_i:
    inc si
    jmp skip_ws

skip_tok:
    cmp byte [si], '/'
    jne .st_lp
    inc si
.st_lp:
    mov al, [si]
    test al, al
    jz .st_r
    cmp al, ' '
    je .st_r
    cmp al, 9
    je .st_r
    cmp al, '/'
    je .st_r
    inc si
    jmp .st_lp
.st_r:
    ret

read_tok:
    mov cx, 120
.rt_lp:
    mov al, [si]
    test al, al
    jz .rt_end
    cmp al, ' '
    je .rt_end
    cmp al, 9
    je .rt_end
    cmp al, '/'
    je .rt_end
    stosb
    inc si
    loop .rt_lp
.rt_end:
    mov byte [di], 0
    ret

to_upper:
    cmp al, 'a'
    jb .u_r
    cmp al, 'z'
    ja .u_r
    sub al, 32
.u_r:
    ret

strlen_si:
    push si
    xor cx, cx
.sl_lp:
    cmp byte [si], 0
    je .sl_done
    inc si
    inc cx
    jmp .sl_lp
.sl_done:
    pop si
    ret

strcpy_si_di:
    push si
.sc_lp:
    lodsb
    stosb
    test al, al
    jnz .sc_lp
    dec di
    pop si
    ret

strcat_di:
    push si
.ca_f:
    cmp byte [di], 0
    je .ca_cp
    inc di
    jmp .ca_f
.ca_cp:
    lodsb
    stosb
    test al, al
    jnz .ca_cp
    dec di
    pop si
    ret

print_asciiz:
    push ax
    push dx
    push si
.pa_lp:
    lodsb
    test al, al
    jz .pa_r
    mov dl, al
    mov ah, 0x02
    int 0x21
    jmp .pa_lp
.pa_r:
    pop si
    pop dx
    pop ax
    ret

print_crlf:
    push ax
    push dx
    mov dl, 13
    mov ah, 0x02
    int 0x21
    mov dl, 10
    mov ah, 0x02
    int 0x21
    pop dx
    pop ax
    ret

; =============================================================================
; Data & BSS
; =============================================================================
str_star_all    db '*.*', 0
msg_usage       db 'Deletes a directory and all the subdirectories and files in it.', 13, 10, 13, 10
                db 'DELTREE [/Y] [drive:]path [[drive:]path...]', 13, 10, 13, 10
                db '  /Y  Suppresses prompting to confirm you want to delete the subdirectory.', 13, 10, '$'
msg_prompt1     db 'Delete directory "$'
msg_prompt2     db '" and all its subdirectories? [yn] $'
msg_deleting    db 'Deleting $'
msg_dots        db '...', 13, 10, '$'
msg_unsafe      db 'DELTREE: Refusing to delete root or relative directory.', 13, 10, '$'

opt_yes         db 0
did_any         db 0
cur_depth       db 0

section .bss
target_buf      resb 128
cur_dir         resb 224
work_path       resb 224
dta_stack       resb (MAX_DEPTH * DTA_STRIDE)
alignb 16
deltree_stack   resb 1024
deltree_stack_top:
