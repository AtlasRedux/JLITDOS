; =============================================================================
; JLITDOS 6.22 XCOPY.COM - Recursive Directory & Wildcard Copy Utility
; src/utils/xcopy.asm
;
; Usage:
;   XCOPY <source> [destination] [/S] [/E] [/Y] [/Q] [/H]
;
; Features:
;   - 32 KB fast copy buffer (64x faster than 512-byte COPY on CD-ROMs!)
;   - Wildcard support (*.EXE, *.*), single-file copy, and directory copy
;   - /S : Copy non-empty subdirectories recursively (up to 12 levels deep)
;   - /E : Copy all subdirectories, including empty ones (implies /S)
;   - /Q : Quiet mode (suppress per-file listing)
;   - /H : Include hidden and system files
;   - /Y, /I, /R, /K, /C, /V, /F accepted for MS-DOS batch compatibility
;   - Automatically creates missing destination directory trees
; =============================================================================

[BITS 16]
[ORG 0x0100]

%include "dos_defs.inc"

MAX_DEPTH       equ 12
DTA_STRIDE      equ 48
COPY_CHUNK      equ 0x8000              ; 32 KB fast transfer buffer

start:
    cld
    mov ax, cs
    dec ax
    mov es, ax
    mov bx, xcopy_stack_top
    add bx, 15
    shr bx, 4
    cmp [es:MCB_SIZE], bx
    jae .mcb_ok
    mov ax, cs
    mov ds, ax
    mov dx, msg_oom
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C08
    int 0x21
.mcb_ok:
    mov ax, cs
    mov ds, ax
    mov es, ax
    mov sp, xcopy_stack_top

    ; Parse PSP command tail at 0x0080
    mov si, 0x0081
    movzx cx, byte [0x0080]
    mov bx, si
    add bx, cx
    mov byte [bx], 0

    mov byte [arg_count], 0
.parse_lp:
    call skip_ws
    mov al, [si]
    test al, al
    jz .parse_done
    cmp al, '/'
    je .parse_sw

    ; Positional argument (arg 0 = raw_src, arg 1 = raw_dst)
    cmp byte [arg_count], 0
    je .take_src
    cmp byte [arg_count], 1
    je .take_dst
    ; Extra args ignored
    call skip_tok
    jmp .parse_lp

.take_src:
    mov di, raw_src
    call read_tok
    inc byte [arg_count]
    jmp .parse_lp

.take_dst:
    mov di, raw_dst
    call read_tok
    inc byte [arg_count]
    jmp .parse_lp

.parse_sw:
    inc si
    mov al, [si]
    test al, al
    jz .parse_done
    inc si
    cmp al, '?'
    je .show_help
    call to_upper
    cmp al, 'S'
    je .sw_s
    cmp al, 'E'
    je .sw_e
    cmp al, 'Q'
    je .sw_q
    cmp al, 'H'
    je .sw_h
    ; Accept /Y /I /R /K /C /V /F /D /M /A /P /W cleanly
    jmp .parse_lp
.sw_s:
    mov byte [opt_subdirs], 1
    jmp .parse_lp
.sw_e:
    mov byte [opt_subdirs], 1
    mov byte [opt_empty], 1
    jmp .parse_lp
.sw_q:
    mov byte [opt_quiet], 1
    jmp .parse_lp
.sw_h:
    mov byte [opt_hidden], 1
    jmp .parse_lp

.show_help:
    mov dx, msg_usage
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C00
    int 0x21

.parse_done:
    cmp byte [arg_count], 0
    je .show_help

    ; Default destination = "." if omitted
    cmp byte [arg_count], 2
    jae .prep_src
    mov word [raw_dst], 0x002E          ; "."

.prep_src:
    ; Check if raw_src contains '*' or '?'
    mov si, raw_src
    xor bl, bl
.chk_wild:
    lodsb
    test al, al
    jz .wild_done
    cmp al, '*'
    je .is_wild
    cmp al, '?'
    jne .chk_wild
.is_wild:
    mov bl, 1
.wild_done:
    test bl, bl
    jnz .split_src

    ; No wildcard: check if raw_src is a directory, ".", "..", or ends with '\' or ':'
    mov si, raw_src
    call strlen_si
    test cx, cx
    jz .show_help
    mov bx, cx
    mov al, [raw_src + bx - 1]
    cmp al, '\'
    je .src_is_dir
    cmp al, '/'
    je .src_is_dir
    cmp al, ':'
    je .src_is_dir
    cmp word [raw_src], 0x002E          ; "."
    je .src_is_dir
    cmp word [raw_src], 0x2E2E          ; ".."
    jne .probe_src_dir
    cmp byte [raw_src + 2], 0
    je .src_is_dir
.probe_src_dir:
    mov dx, raw_src
    mov ax, 0x4300
    int 0x21
    jc .split_src
    test cx, ATTR_DIRECTORY
    jz .split_src

.src_is_dir:
    ; Entire raw_src is directory -> src_dir = raw_src + '\', src_mask = "*.*"
    mov si, raw_src
    mov di, src_dir
    call strcpy_norm_dir
    mov dword [src_mask], 0x002A2E2A    ; "*.*", 0
    jmp .prep_dst

.split_src:
    ; Split raw_src at last '\', '/', or ':' into src_dir + src_mask
    mov si, raw_src
    mov bx, si                          ; BX = start of filename/mask
.f_sep:
    lodsb
    test al, al
    jz .got_sep
    cmp al, '\'
    je .upd_sep
    cmp al, '/'
    je .upd_sep
    cmp al, ':'
    jne .f_sep
.upd_sep:
    mov bx, si
    jmp .f_sep
.got_sep:
    ; Copy [raw_src .. BX) into src_dir
    mov si, raw_src
    mov di, src_dir
.cp_sd:
    cmp si, bx
    jae .sd_end
    lodsb
    cmp al, '/'
    jne .sd_st
    mov al, '\'
.sd_st:
    stosb
    jmp .cp_sd
.sd_end:
    mov byte [di], 0
    ; Copy [BX .. NUL] into src_mask
    mov si, bx
    mov di, src_mask
    call strcpy_si_di

.prep_dst:
    ; Copy raw_dst into dst_dir and normalize with trailing '\'
    mov si, raw_dst
    mov di, dst_dir
    call strcpy_norm_dir

    ; Canonicalize src_dir & dst_dir to reject self-copy truncation and /S cyclic recursion!
    mov si, src_dir
    mov di, copy_buf
    call canonicalize_dir
    mov si, dst_dir
    mov di, copy_buf + 256
    call canonicalize_dir

    mov si, copy_buf
    mov di, copy_buf + 256
.cmp_cyc:
    mov al, [si]
    cmp al, [di]
    jne .chk_sub_cyc
    test al, al
    jz .err_self
    inc si
    inc di
    jmp .cmp_cyc
.chk_sub_cyc:
    ; If [si] == 0 and opt_subdirs == 1, dst_dir is inside src_dir -> cyclic copy!
    test al, al
    jnz .start_copy
    cmp byte [opt_subdirs], 1
    je .err_cyclic
    jmp .start_copy

.err_self:
    mov dx, msg_self_err
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C04
    int 0x21
.err_cyclic:
    mov dx, msg_cyclic_err
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C04
    int 0x21

.start_copy:
    ; Start recursive copy at depth 0
    mov byte [cur_depth], 0
    mov byte [had_io_err], 0
    mov dword [files_copied], 0
    call copy_tree

    ; Print summary: "<N> File(s) copied"
    mov eax, [files_copied]
    call print_u32
    mov dx, msg_summary
    mov ah, 0x09
    int 0x21
    mov al, [had_io_err]
    mov ah, 0x4C
    int 0x21

; =============================================================================
; copy_tree: Recursively copies files matching src_mask from src_dir -> dst_dir
; =============================================================================
copy_tree:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    push bp

    ; Compute cur_dta = dta_stack + cur_depth * DTA_STRIDE -> BP
    movzx ax, byte [cur_depth]
    mov bx, DTA_STRIDE
    mul bx
    add ax, dta_stack
    mov bp, ax

    ; Track whether we created dst_dir at this level (lazy if /E is off)
    xor al, al
    cmp byte [opt_empty], 1
    jne .no_pre_mk
    call ensure_dst_dir
    mov al, 1
.no_pre_mk:
    push ax                             ; [SP] = dst_dir_created flag

    ; --- PASS 1: Copy matching files in src_dir ---
    mov si, src_dir
    mov di, work_path
    call strcpy_si_di
    mov si, src_mask
    call strcat_di

    mov dx, bp
    mov ah, 0x1A
    int 0x21

    mov dx, work_path
    mov cx, 0x0021                      ; Archive + ReadOnly
    cmp byte [opt_hidden], 1
    jne .ff_files
    mov cx, 0x0027                      ; + Hidden + System
.ff_files:
    mov ah, 0x4E
    int 0x21
    jc .pass2_dirs

.file_lp:
    test byte [bp + 21], (ATTR_DIRECTORY | ATTR_VOLUME_ID)
    jnz .next_file

    ; Ensure destination directory exists before first file write
    pop ax
    test al, al
    jnz .dst_ready
    call ensure_dst_dir
    mov al, 1
.dst_ready:
    push ax

    ; Build src_file = src_dir + dta.name
    mov si, src_dir
    mov di, src_file_buf
    call strcpy_si_di
    lea si, [bp + 30]
    call strcat_di

    ; Build dst_file = dst_dir + dta.name
    mov si, dst_dir
    mov di, dst_file_buf
    call strcpy_si_di
    lea si, [bp + 30]
    call strcat_di

    ; Print source file path unless /Q
    cmp byte [opt_quiet], 1
    je .do_cp
    mov si, src_file_buf
    call print_asciiz
    call print_crlf
.do_cp:
    call copy_one_file

    ; Restore DTA before FindNext
    mov dx, bp
    mov ah, 0x1A
    int 0x21
.next_file:
    mov ah, 0x4F
    int 0x21
    jnc .file_lp

    ; --- PASS 2: Recurse into subdirectories if /S or /E ---
.pass2_dirs:
    pop ax                              ; Discard dst_dir_created flag
    cmp byte [opt_subdirs], 1
    jne near .tree_done
    cmp byte [cur_depth], (MAX_DEPTH - 1)
    jae near .tree_done

    mov si, src_dir
    mov di, work_path
    call strcpy_si_di
    mov si, str_star_all
    call strcat_di

    mov dx, bp
    mov ah, 0x1A
    int 0x21

    mov dx, work_path
    mov cx, 0x0010                      ; Directories
    cmp byte [opt_hidden], 1
    jne .ff_dirs
    mov cx, 0x0016
.ff_dirs:
    mov ah, 0x4E
    int 0x21
    jc .tree_done

.dir_lp:
    test byte [bp + 21], ATTR_DIRECTORY
    jz .next_dir
    ; Skip "." and ".."
    cmp byte [bp + 30], '.'
    jne .enter_dir
    cmp byte [bp + 31], 0
    je .next_dir
    cmp word [bp + 30], 0x2E2E
    jne .enter_dir
    cmp byte [bp + 32], 0
    je .next_dir

.enter_dir:
    ; Save current lengths of src_dir and dst_dir
    mov si, src_dir
    call strlen_si
    push cx                             ; Saved src_dir len
    mov si, dst_dir
    call strlen_si
    push cx                             ; Saved dst_dir len

    ; Append subdir + '\' to src_dir and dst_dir
    mov di, src_dir
    lea si, [bp + 30]
    call strcat_di
    mov byte [di], '\'
    mov byte [di + 1], 0

    mov di, dst_dir
    lea si, [bp + 30]
    call strcat_di
    mov byte [di], '\'
    mov byte [di + 1], 0

    inc byte [cur_depth]
    call copy_tree
    dec byte [cur_depth]

    ; Restore src_dir and dst_dir
    pop bx
    mov byte [dst_dir + bx], 0
    pop bx
    mov byte [src_dir + bx], 0

    ; Restore DTA for this depth
    mov dx, bp
    mov ah, 0x1A
    int 0x21
.next_dir:
    mov ah, 0x4F
    int 0x21
    jnc .dir_lp

.tree_done:
    pop bp
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; =============================================================================
; copy_one_file: Fast 32 KB buffered copy from src_file_buf -> dst_file_buf
; =============================================================================
copy_one_file:
    push ax
    push bx
    push cx
    push dx

    mov dx, src_file_buf
    mov ax, 0x3D00
    int 0x21
    jc .out
    mov [src_h], ax

    mov dx, dst_file_buf
    xor cx, cx
    mov ah, 0x3C
    int 0x21
    jc .cls_src
    mov [dst_h], ax

.lp:
    mov bx, [src_h]
    mov dx, copy_buf
    mov cx, COPY_CHUNK
    mov ah, 0x3F
    int 0x21
    jc .err_unlink
    test ax, ax
    jz .done_cp
    mov cx, ax
    mov bx, [dst_h]
    mov dx, copy_buf
    mov ah, 0x40
    int 0x21
    jc .err_unlink
    cmp ax, cx
    jne .err_unlink
    jmp .lp

.done_cp:
    ; Preserve source file modification timestamp
    mov bx, [src_h]
    mov ax, 0x5700
    int 0x21
    jc .cls_ok
    mov bx, [dst_h]
    mov ax, 0x5701
    int 0x21
.cls_ok:
    inc dword [files_copied]
    mov bx, [dst_h]
    mov ah, 0x3E
    int 0x21
    jmp .cls_src

.err_unlink:
    mov byte [had_io_err], 4
    mov bx, [dst_h]
    mov ah, 0x3E
    int 0x21
    mov dx, dst_file_buf
    mov ah, 0x41
    int 0x21
    mov dx, msg_io_err
    mov ah, 0x09
    int 0x21
.cls_src:
    mov bx, [src_h]
    mov ah, 0x3E
    int 0x21
.out:
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; =============================================================================
; ensure_dst_dir: Recursively creates every directory component in dst_dir
; =============================================================================
ensure_dst_dir:
    push ax
    push bx
    push si
    push di
    mov si, dst_dir
    mov di, mk_buf
    call strcpy_si_di
    ; Strip trailing '\' unless root ("\" or "X:\")
    mov si, mk_buf
    call strlen_si
    test cx, cx
    jz .done
    mov bx, cx
    cmp byte [mk_buf + bx - 1], '\'
    jne .walk
    cmp bx, 1
    je .done
    cmp bx, 3
    jne .strip
    cmp byte [mk_buf + 1], ':'
    je .done
.strip:
    mov byte [mk_buf + bx - 1], 0

.walk:
    ; Walk mk_buf, calling INT 21h AH=39h at each '\' boundary and at the end
    mov si, mk_buf
    cmp byte [si + 1], ':'
    jne .w_chk0
    add si, 2
.w_chk0:
    cmp byte [si], '\'
    jne .w_lp
    inc si
.w_lp:
    mov al, [si]
    test al, al
    jz .w_last
    cmp al, '\'
    jne .w_nx
    mov byte [si], 0
    mov dx, mk_buf
    mov ah, 0x39
    int 0x21
    mov byte [si], '\'
.w_nx:
    inc si
    jmp .w_lp
.w_last:
    mov dx, mk_buf
    mov ah, 0x39
    int 0x21
.done:
    pop di
    pop si
    pop bx
    pop ax
    ret

; =============================================================================
; String & Output Helpers
; =============================================================================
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
    jmp skip_tok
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
    dec di                              ; DI points at NUL
    pop si
    ret

strcpy_norm_dir:
    ; Copies SI -> DI, converting '/' -> '\', and ensures trailing '\' (unless empty or "X:")
    push si
    mov bx, di
.nd_lp:
    lodsb
    test al, al
    jz .nd_end
    cmp al, '/'
    jne .nd_st
    mov al, '\'
.nd_st:
    stosb
    jmp .nd_lp
.nd_end:
    cmp di, bx
    je .nd_nul
    ; If "." -> leave empty (current directory)
    mov ax, di
    sub ax, bx
    cmp ax, 1
    jne .nd_chk_tr
    cmp byte [bx], '.'
    jne .nd_chk_tr
    mov di, bx
    jmp .nd_nul
.nd_chk_tr:
    mov al, [di - 1]
    cmp al, '\'
    je .nd_nul
    cmp al, ':'
    je .nd_nul
    mov al, '\'
    stosb
.nd_nul:
    mov byte [di], 0
    pop si
    ret

strcat_di:
    ; Appends SI onto NUL-terminated string at DI, leaving DI at new NUL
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

; Canonicalizes directory path DS:SI into ES:DI as "D:\PATH\" (collapsing . and ..)
canonicalize_dir:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    push bp
    mov bp, di
    cmp byte [si + 1], ':'
    jne .def_d
    mov al, [si]
    call to_upper
    add si, 2
    jmp .got_d
.def_d:
    push si
    mov ah, 0x19
    int 0x21
    pop si
    add al, 'A'
.got_d:
    mov [di], al
    mov word [di + 1], ':\'
    add di, 3
    cmp byte [si], '\'
    je .abs_d
    cmp byte [si], '/'
    je .abs_d
    push si
    push di
    mov dl, [bp]
    sub dl, 'A' - 1
    mov si, copy_buf + 512
    mov byte [si], 0
    mov ah, 0x47
    int 0x21
    pop di
    mov si, copy_buf + 512
    cmp byte [si], 0
    je .cwd_done
.cp_cwd:
    lodsb
    test al, al
    jz .cwd_sl
    call to_upper
    stosb
    jmp .cp_cwd
.cwd_sl:
    mov al, '\'
    stosb
.cwd_done:
    pop si
    jmp .seg_lp
.abs_d:
    inc si
.seg_lp:
    cmp byte [si], '\'
    je .sk_s
    cmp byte [si], '/'
    jne .chk_e
.sk_s:
    inc si
    jmp .seg_lp
.chk_e:
    cmp byte [si], 0
    je .fin
    cmp byte [si], '.'
    jne .cp_c
    mov al, [si + 1]
    cmp al, 0
    je .fin
    cmp al, '\'
    je .d1
    cmp al, '/'
    je .d1
    cmp al, '.'
    jne .cp_c
    mov al, [si + 2]
    cmp al, 0
    je .d2
    cmp al, '\'
    je .d2
    cmp al, '/'
    jne .cp_c
.d2:
    add si, 2
    lea bx, [bp + 3]
    cmp di, bx
    jbe .seg_lp
    dec di
.bk:
    cmp di, bx
    jbe .seg_lp
    cmp byte [di - 1], '\'
    je .seg_lp
    dec di
    jmp .bk
.d1:
    inc si
    jmp .seg_lp
.cp_c:
    mov cx, bp
    add cx, 220
.c_lp:
    lodsb
    test al, al
    jz .fin_sl
    cmp al, '\'
    je .fin_sl_cont
    cmp al, '/'
    je .fin_sl_cont
    cmp di, cx
    jae .c_lp
    call to_upper
    stosb
    jmp .c_lp
.fin_sl_cont:
    mov al, '\'
    stosb
    jmp .seg_lp
.fin_sl:
    mov al, '\'
    stosb
.fin:
    mov byte [di], 0
    pop bp
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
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

print_u32:
    pushad
    mov ebx, 10
    xor cx, cx
.pu_d:
    xor edx, edx
    div ebx
    add dl, '0'
    push dx
    inc cx
    test eax, eax
    jnz .pu_d
.pu_p:
    pop dx
    mov ah, 0x02
    int 0x21
    loop .pu_p
    popad
    ret

; =============================================================================
; Data & BSS
; =============================================================================
str_star_all    db '*.*', 0
msg_usage       db 'Copies files and directory trees.', 13, 10, 13, 10
                db 'XCOPY source [destination] [/S] [/E] [/Y] [/Q] [/H]', 13, 10, 13, 10
                db '  /S  Copies directories and subdirectories except empty ones.', 13, 10
                db '  /E  Copies directories and subdirectories, including empty ones.', 13, 10
                db '  /Q  Quiet mode (does not display file names while copying).', 13, 10
                db '  /H  Copies hidden and system files also.', 13, 10
                db '  /Y  Suppresses prompting to overwrite existing files.', 13, 10, '$'
msg_summary     db ' File(s) copied', 13, 10, '$'
msg_self_err    db 'File cannot be copied onto itself', 13, 10, '$'
msg_cyclic_err  db 'Cannot perform a cyclic copy', 13, 10, '$'
msg_io_err      db 'Disk full or write error during XCOPY', 13, 10, '$'
msg_oom         db 'Insufficient memory for XCOPY', 13, 10, '$'

arg_count       db 0
opt_subdirs     db 0
opt_empty       db 0
opt_quiet       db 0
opt_hidden      db 0
cur_depth       db 0
had_io_err      db 0
src_h           dw 0
dst_h           dw 0
files_copied    dd 0

section .bss
raw_src         resb 128
raw_dst         resb 128
src_dir         resb 192
src_mask        resb 32
dst_dir         resb 192
work_path       resb 224
src_file_buf    resb 224
dst_file_buf    resb 224
mk_buf          resb 224
dta_stack       resb (MAX_DEPTH * DTA_STRIDE)
copy_buf        resb COPY_CHUNK
alignb 16
xcopy_stack     resb 1024
xcopy_stack_top:
