; =============================================================================
; JLITDOS COMMAND.COM - UMB-Resident MS-DOS 6.22 Command Interpreter
; src/shell/command.asm
;
; Loaded into Upper Memory (C800h+) by JLITKERN.SYS -> 0 Bytes Conventional RAM!
;
; Built-in Commands:
;   DIR, CD/CHDIR, MD/MKDIR, RD/RMDIR, TYPE, COPY, DEL/ERASE, REN/RENAME,
;   CLS, VER, MEM (and MEM /C!), SET, PATH, ECHO, REM, PAUSE, LH/LOADHIGH,
;   HELP, EXIT, plus .BAT batch execution and .COM / MZ .EXE launcher!
; =============================================================================

[BITS 16]
[ORG 0x0100]

%include "dos_defs.inc"

start:
    cld
    mov ax, cs
    dec ax
    mov es, ax
    mov bx, shell_stack_top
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

    ; Zero BSS scratch buffers + stack before switching SP into BSS
    mov di, bss_start
    mov cx, (shell_stack_top - bss_start)
    xor al, al
    rep stosb

    ; Shrink our UMB MCB down to exact shell_end + 1 KB stack (so remaining UMB stays free!)
    mov sp, shell_stack_top
    mov bx, shell_stack_top
    add bx, 15
    shr bx, 4
    mov ah, 0x4A
    int 0x21

    mov byte [echo_state], 1
    mov word [saved_stdout_h], 0xFFFF
    mov byte [dir_drv_idx], 2

    ; Restore default MS-DOS 6.22 memory allocation strategy for user programs:
    ; First-Fit Low (0x00) + UMB Unlinked (0x00) -> 636 KB clean Conventional RAM!
    mov ax, 0x5801
    xor bx, bx
    int 0x21
    mov ax, 0x5803
    xor bx, bx
    int 0x21

    ; Parse our own PSP command tail (0x0080) for /P (primary shell) or /C <cmd>
    mov byte [is_primary], 0
    mov si, 0x0081
    movzx cx, byte [0x0080]
    test cx, cx
    jz near .interactive_init
    add cx, si
    mov bx, cx
    mov byte [bx], 0            ; NUL-terminate command tail

.scan_tail:
    lodsb
    test al, al
    jz .interactive_init
    cmp al, ' '
    je .scan_tail
    cmp al, 9
    je .scan_tail
    cmp al, '/'
    jne .scan_tail
    lodsb
    test al, al
    jz .interactive_init
    call to_upper
    cmp al, 'P'
    je .set_primary
    cmp al, 'C'
    je .run_single_c
    jmp .scan_tail

.set_primary:
    mov byte [is_primary], 1
    ; Register our PSP as LS_SHELL_PSP in Low Stub
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov [es:LS_SHELL_PSP], cs
    pop es

    ; Query true boot drive via INT 21h AX=3305h (DL: 1=A:, 3=C:)
    mov ax, 0x3305
    int 0x21
    mov al, dl
    cmp al, 1
    jb .fallback_cur_drv
    cmp al, 26
    ja .fallback_cur_drv
    add al, 'A' - 1
    jmp .stamp_boot_drv
.fallback_cur_drv:
    mov ah, 0x19
    int 0x21
    add al, 'A'
.stamp_boot_drv:
    mov [autoexec_path], al
    mov [boot_dir_dos], al
    mov [boot_dir_games], al
    mov [boot_dir_root], al

    ; Execute <boot>:\AUTOEXEC.BAT if present!
    mov dx, autoexec_path
    mov ax, 0x3D00
    int 0x21
    jc .print_welcome
    mov bx, ax
    mov ah, 0x3E
    int 0x21
    mov si, autoexec_path
    call run_batch_file
    jmp .main_loop

.run_single_c:
    ; Copy remainder at SI into cmd_line_buf, execute once, and propagate exit code!
    cmp byte [si], ' '
    jne .cp_c_init
    inc si
.cp_c_init:
    mov di, cmd_line_buf
    mov cx, 126
.cp_c:
    lodsb
    stosb
    test al, al
    jz .exec_c
    loop .cp_c
    mov byte [di], 0
.exec_c:
    call execute_command_line
    mov al, [last_exit_code]
    mov ah, 0x4C
    int 0x21

.interactive_init:
.print_welcome:
    mov dx, msg_welcome
    call print_dollar

.main_loop:
    ; Ensure DTA points to our own shell_dta before each prompt
    push cs
    pop ds
    mov dx, shell_dta
    mov ah, 0x1A
    int 0x21

    ; Render %PROMPT% (supports $P, $G, $L, $B, $N, $$, $_; defaults to $P$G)
    call print_prompt_str

    ; Read command line using INT 21h AH=0Ah
    mov byte [in_buf + 0], 124
    mov byte [in_buf + 1], 0
    mov dx, in_buf
    mov ah, 0x0A
    int 0x21
    mov al, 10
    call putc

    movzx bx, byte [in_buf + 1]
    mov byte [in_buf + 2 + bx], 0
    mov si, in_buf + 2
    mov di, cmd_line_buf
    push cs
    pop es
.cp_in:
    lodsb
    stosb
    test al, al
    jnz .cp_in

    call execute_command_line
    jmp .main_loop

; =============================================================================
; Command Line Parser & Built-in / External Dispatcher
; =============================================================================
execute_command_line:
    pushad
    push cs
    pop ds
    push cs
    pop es
    mov word [saved_stdout_h], 0xFFFF
    call setup_stdout_redirection
    call execute_command_core
    call restore_stdout_redirection
    popad
    ret

execute_command_core:
    pushad
    mov byte [lh_requested], 0
    mov byte [is_call_cmd], 0
    mov si, cmd_line_buf

.restart_parse:
    call skip_spaces
    mov al, [si]
    test al, al
    jz near .done
    cmp al, ':'                 ; Batch label
    je near .done
    cmp al, ';'
    je near .done
    cmp al, '@'
    jne .check_drive_switch
    inc si
    jmp .restart_parse

.check_drive_switch:
    ; Check "C:" drive change
    cmp byte [si + 1], ':'
    jne .extract_verb
    cmp byte [si + 2], 0
    je .do_drv_chg
    cmp byte [si + 2], ' '
    jne .extract_verb
.do_drv_chg:
    mov al, [si]
    call to_upper
    sub al, 'A'
    mov dl, al
    mov ah, 0x0E
    int 0x21
    mov ah, 0x19
    int 0x21
    cmp al, dl
    je .done
    mov dx, msg_inv_drv
    call print_dollar
    jmp .done

.extract_verb:
    ; Special check: "ECHO.<text>" and "CD.." / "CD\" without space!
    mov di, verb_buf
    mov cx, 63
.v_lp:
    mov al, [si]
    test al, al
    jz .v_end
    cmp al, ' '
    je .v_end
    cmp al, 9
    je .v_end
    cmp al, '/'                 ; Handle "MEM/C", "DIR/W", "CD/D" without space!
    je .v_end
    cmp al, '='                 ; Handle "PATH=..." or "PROMPT=..."!
    je .v_eq_end
    cmp al, '\'
    jne .v_chk_dot
    ; Stop at '\' if verb so far is CD/CHDIR/MD/MKDIR/RD/RMDIR (e.g. "CD\DOS")
    mov byte [di], 0
    call is_dir_builtin_verb
    je .v_end
    mov al, '\'
    jmp .v_take
.v_chk_dot:
    cmp al, '.'
    jne .v_take
    ; If verb so far is ECHO, "ECHO.<text>" prints <text> verbatim!
    mov byte [di], 0
    push si
    mov si, verb_buf
    mov bx, kw_echo
    call streq_ci
    pop si
    je .echo_dot_now
    ; If verb so far is CD/CHDIR/MD/RD and "[si] == ..", stop at '.' so "CD.." works!
    cmp byte [si + 1], '.'
    jne .v_keep_dot
    call is_dir_builtin_verb
    je .v_end
.v_keep_dot:
    mov al, '.'
.v_take:
    call to_upper
    mov [di], al
    inc si
    inc di
    loop .v_lp
    jmp .v_end
.v_eq_end:
    inc si                      ; Skip '=' so args_ptr points to value!
.v_end:
    mov byte [di], 0
    call skip_spaces
    mov [args_ptr], si          ; SI points to arguments!

    ; Match built-in commands
    mov si, verb_buf

    mov bx, kw_rem
    call streq_ci
    je near .done

    mov bx, kw_cls
    call streq_ci
    je near cmd_cls

    mov bx, kw_ver
    call streq_ci
    je near cmd_ver

    mov bx, kw_help
    call streq_ci
    je near cmd_help

    mov bx, kw_mem
    call streq_ci
    je near cmd_mem

    mov bx, kw_dir
    call streq_ci
    je near cmd_dir

    mov bx, kw_echo
    call streq_ci
    je near cmd_echo

    mov bx, kw_type
    call streq_ci
    je near cmd_type

    mov bx, kw_cd
    call streq_ci
    je near cmd_cd
    mov bx, kw_chdir
    call streq_ci
    je near cmd_cd

    mov bx, kw_md
    call streq_ci
    je near cmd_md
    mov bx, kw_mkdir
    call streq_ci
    je near cmd_md

    mov bx, kw_rd
    call streq_ci
    je near cmd_rd
    mov bx, kw_rmdir
    call streq_ci
    je near cmd_rd

    mov bx, kw_del
    call streq_ci
    je near cmd_del
    mov bx, kw_erase
    call streq_ci
    je near cmd_del

    mov bx, kw_copy
    call streq_ci
    je near cmd_copy

    mov bx, kw_ren
    call streq_ci
    je near cmd_ren
    mov bx, kw_rename
    call streq_ci
    je near cmd_ren

    mov bx, kw_set
    call streq_ci
    je near cmd_set

    mov bx, kw_path
    call streq_ci
    je near cmd_path

    mov bx, kw_prompt
    call streq_ci
    je near cmd_prompt

    mov bx, kw_pause
    call streq_ci
    je near cmd_pause

    mov bx, kw_exit
    call streq_ci
    je near cmd_exit

    mov bx, kw_dpmi
    call streq_ci
    je near cmd_dpmi

    mov bx, kw_lh
    call streq_ci
    je .do_lh
    mov bx, kw_loadhigh
    call streq_ci
    je .do_lh

    mov bx, kw_call
    call streq_ci
    je .do_call

    mov bx, kw_goto
    call streq_ci
    je near cmd_goto

    mov bx, kw_if
    call streq_ci
    je near cmd_if

    ; Otherwise: External .COM, .EXE, or .BAT execution!
    call launch_external
    jmp .done

.do_call:
    mov byte [is_call_cmd], 1
    mov si, [args_ptr]
    jmp .restart_parse

.do_lh:
    mov byte [lh_requested], 1
    mov si, [args_ptr]
    jmp .restart_parse

.echo_dot_now:
    inc si                      ; Skip '.' and print remainder verbatim + CRLF
    call print_asciiz
    call print_crlf
.done:
    popad
    ret

is_dir_builtin_verb:
    push si
    push bx
    mov si, verb_buf
    mov bx, kw_cd
    call streq_ci
    je .idb_out
    mov bx, kw_chdir
    call streq_ci
    je .idb_out
    mov bx, kw_md
    call streq_ci
    je .idb_out
    mov bx, kw_mkdir
    call streq_ci
    je .idb_out
    mov bx, kw_rd
    call streq_ci
    je .idb_out
    mov bx, kw_rmdir
    call streq_ci
.idb_out:
    pop bx
    pop si
    ret

; --- Standard MS-DOS '>' and '>>' Output Redirection ---
setup_stdout_redirection:
    pushad
    mov si, cmd_line_buf
.find_gt:
    mov al, [si]
    test al, al
    jz .no_redir
    cmp al, '>'
    je .found_gt
    inc si
    jmp .find_gt

.found_gt:
    mov byte [si], 0
    inc si
    mov byte [redir_append], 0
    cmp byte [si], '>'
    jne .parse_fn
    mov byte [redir_append], 1
    inc si
.parse_fn:
    mov di, redir_file_buf
    call get_token
    cmp byte [redir_file_buf], 0
    je .no_redir

    mov ah, 0x45
    mov bx, 1
    int 0x21
    jc .no_redir
    mov [saved_stdout_h], ax

    cmp byte [redir_append], 1
    jne .create_trunc
    mov dx, redir_file_buf
    mov ax, 0x3D02
    int 0x21
    jc .create_trunc
    mov bx, ax
    push bx
    mov ax, 0x4202
    xor cx, cx
    xor dx, dx
    int 0x21
    pop bx
    jmp .dup_onto_1

.create_trunc:
    mov dx, redir_file_buf
    xor cx, cx
    mov ah, 0x3C
    int 0x21
    jc .undo_save
    mov bx, ax

.dup_onto_1:
    mov cx, 1
    mov ah, 0x46
    int 0x21
    mov ah, 0x3E
    int 0x21
    jmp .no_redir

.undo_save:
    mov bx, [saved_stdout_h]
    mov ah, 0x3E
    int 0x21
    mov word [saved_stdout_h], 0xFFFF
.no_redir:
    popad
    ret

restore_stdout_redirection:
    cmp word [saved_stdout_h], 0xFFFF
    je .ret
    push ax
    push bx
    push cx
    mov bx, [saved_stdout_h]
    mov cx, 1
    mov ah, 0x46
    int 0x21
    mov ah, 0x3E
    int 0x21
    mov word [saved_stdout_h], 0xFFFF
    pop cx
    pop bx
    pop ax
.ret:
    ret

; =============================================================================
; Built-in Command Implementations
; =============================================================================
cmd_cls:
    mov ax, 0x0003
    int 0x10
    popad
    ret

cmd_ver:
    call print_crlf
    mov dx, msg_ver
    call print_dollar
    popad
    ret

cmd_help:
    mov dx, msg_help
    call print_dollar
    popad
    ret

cmd_echo:
    mov si, [args_ptr]
    cmp byte [si], 0
    je .show_echo_state
    mov bx, kw_off
    call streq_ci
    je .set_echo_off
    mov bx, kw_on
    call streq_ci
    je .set_echo_on
    call print_asciiz
    call print_crlf
    jmp .done
.set_echo_off:
    mov byte [echo_state], 0
    jmp .done
.set_echo_on:
    mov byte [echo_state], 1
    jmp .done
.show_echo_state:
    mov dx, msg_echo_on
    cmp byte [echo_state], 0
    jne .pr_es
    mov dx, msg_echo_off
.pr_es:
    call print_dollar
.done:
    popad
    ret

cmd_pause:
    mov dx, msg_pause
    call print_dollar
    mov ah, 0x07
    int 0x21
    call print_crlf
    popad
    ret

cmd_exit:
    cmp byte [is_primary], 1
    je .stay
    mov ax, 0x4C00
    int 0x21
.stay:
    popad
    ret

cmd_dpmi:
    mov si, [args_ptr]
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov bx, kw_off
    call streq_ci
    jne .chk_dpmi_on
    mov byte [es:LS_DPMI_ENABLED], 0
    pop es
    popad
    ret
.chk_dpmi_on:
    mov bx, kw_on
    call streq_ci
    jne .chk_dpmi_auto
    mov byte [es:LS_DPMI_ENABLED], 1
    pop es
    popad
    ret
.chk_dpmi_auto:
    mov bx, kw_auto
    call streq_ci
    jne .show_dpmi
    mov byte [es:LS_DPMI_ENABLED], 2
    pop es
    popad
    ret
.show_dpmi:
    mov al, [es:LS_DPMI_ENABLED]
    pop es
    cmp al, 0
    je .pr_off
    cmp al, 2
    je .pr_auto
    mov dx, msg_dpmi_is_on
    call print_dollar
    popad
    ret
.pr_auto:
    mov dx, msg_dpmi_auto
    call print_dollar
    popad
    ret
.pr_off:
    mov dx, msg_dpmi_is_off
    call print_dollar
    popad
    ret

cmd_cd:
    mov si, [args_ptr]
    cmp byte [si], 0
    jne .do_chdir
    ; Print current drive & directory
    mov ah, 0x19
    int 0x21
    mov dl, al
    call print_drive_cwd_dl
    popad
    ret
.do_chdir:
    ; Support optional "/D" switch ("CD /D D:\GAMES")
    mov byte [tok2_buf], 0
    cmp byte [si], '/'
    jne .cd_tok
    mov al, [si + 1]
    call to_upper
    cmp al, 'D'
    jne .cd_tok
    add si, 2
    call skip_spaces
    mov byte [tok2_buf], 1
.cd_tok:
    mov di, tok1_buf
    call get_token
    cmp byte [tok1_buf], 0
    je .ok
    ; "CD X:" (2 chars ending with ':') prints drive X:'s current directory!
    cmp byte [tok1_buf + 1], ':'
    jne .cd_exec
    cmp byte [tok1_buf + 2], 0
    jne .cd_chk_sw_drv
    cmp byte [tok2_buf], 1
    je .cd_only_drv
    mov al, [tok1_buf]
    call to_upper
    sub al, 'A'
    mov dl, al
    call print_drive_cwd_dl
    popad
    ret
.cd_only_drv:
    mov al, [tok1_buf]
    call to_upper
    sub al, 'A'
    mov dl, al
    mov ah, 0x0E
    int 0x21
    jmp .ok
.cd_chk_sw_drv:
    cmp byte [tok2_buf], 1
    jne .cd_exec
    mov al, [tok1_buf]
    call to_upper
    sub al, 'A'
    mov dl, al
    mov ah, 0x0E
    int 0x21
.cd_exec:
    mov dx, tok1_buf
    mov ah, 0x3B
    int 0x21
    jnc .ok
    mov dx, msg_bad_dir
    call print_dollar
.ok:
    popad
    ret

print_drive_cwd_dl:
    ; DL = 0-based drive index (0=A:, 2=C:)
    push ax
    push dx
    push si
    mov si, cwd_buf
    inc dl
    mov ah, 0x47
    int 0x21
    jc .inv
    dec dl
    mov al, dl
    add al, 'A'
    call putc
    mov al, ':'
    call putc
    mov al, '\'
    call putc
    mov si, cwd_buf
    call print_asciiz
    call print_crlf
    jmp .out
.inv:
    mov dx, msg_inv_drv
    call print_dollar
.out:
    pop si
    pop dx
    pop ax
    ret

cmd_md:
    mov si, [args_ptr]
    mov di, tok1_buf
    call get_token
    cmp byte [tok1_buf], 0
    je .err
    mov dx, tok1_buf
    mov ah, 0x39
    int 0x21
    jnc .ok
.err:
    mov dx, msg_err_op
    call print_dollar
.ok:
    popad
    ret

cmd_rd:
    mov si, [args_ptr]
    mov di, tok1_buf
    call get_token
    cmp byte [tok1_buf], 0
    je .err
    mov dx, tok1_buf
    mov ah, 0x3A
    int 0x21
    jnc .ok
.err:
    mov dx, msg_err_op
    call print_dollar
.ok:
    popad
    ret

cmd_del:
    mov si, [args_ptr]
    mov di, tok1_buf
    call get_token
    cmp byte [tok1_buf], 0
    je near .fnf
    mov si, tok1_buf
    call find_basename_and_wild
    test cl, cl
    jnz .del_do_wild
    mov dx, tok1_buf
    mov ah, 0x41
    int 0x21
    jnc .ok
    jmp .fnf

.del_do_wild:
    ; Prompt on exact "*.*" only when interactive (not inside batch file)
    cmp byte [batch_active], 0
    jne .del_enum
    cmp dword [bx], 0x002A2E2A  ; "*.*", 0
    jne .del_enum
    mov dx, msg_del_sure
    call print_dollar
    mov ah, 0x01
    int 0x21
    push ax
    call print_crlf
    pop ax
    call to_upper
    cmp al, 'Y'
    jne .ok

.del_enum:
    mov dx, shell_dta
    mov ah, 0x1A
    int 0x21
    mov dx, tok1_buf
    xor cx, cx                  ; Normal/archive files only (not dirs or R/O)
    mov ah, 0x4E
    int 0x21
    jc .fnf
    xor bp, bp                  ; Deleted count
.del_wlp:
    test byte [shell_dta + 21], (ATTR_DIRECTORY | ATTR_VOLUME_ID | ATTR_READONLY)
    jnz .del_wnx
    ; Copy prefix [tok1_buf .. bx) + shell_dta name into resolved_path
    mov si, tok1_buf
    mov di, resolved_path
.del_pre:
    cmp si, bx
    jae .del_app
    lodsb
    stosb
    jmp .del_pre
.del_app:
    mov si, shell_dta + 30
.del_nm:
    lodsb
    stosb
    test al, al
    jnz .del_nm
    mov dx, resolved_path
    mov ah, 0x41
    int 0x21
    jc .del_wnx
    inc bp
.del_wnx:
    mov ah, 0x4F
    int 0x21
    jnc .del_wlp
    test bp, bp
    jnz .ok
.fnf:
    mov dx, msg_fnf
    call print_dollar
.ok:
    popad
    ret

cmd_ren:
    mov si, [args_ptr]
    mov di, tok1_buf
    call get_token
    mov di, tok2_buf
    call get_token
    cmp byte [tok1_buf], 0
    je .err
    cmp byte [tok2_buf], 0
    je .err
    ; If tok2_buf has no path prefix while tok1_buf has one, inherit tok1_buf's directory
    mov si, tok2_buf
    call find_basename_and_wild
    cmp bx, tok2_buf
    jne .ren_call
    mov si, tok1_buf
    call find_basename_and_wild
    mov si, tok1_buf
    mov di, resolved_path
.ren_cp1:
    cmp si, bx
    jae .ren_cp2
    lodsb
    stosb
    jmp .ren_cp1
.ren_cp2:
    mov si, tok2_buf
.ren_cp2_lp:
    lodsb
    stosb
    test al, al
    jnz .ren_cp2_lp
    mov dx, tok1_buf
    mov di, resolved_path
    jmp .ren_int
.ren_call:
    mov dx, tok1_buf
    mov di, tok2_buf
.ren_int:
    mov ah, 0x56
    int 0x21
    jnc .ok
.err:
    mov dx, msg_err_op
    call print_dollar
.ok:
    popad
    ret

cmd_type:
    mov si, [args_ptr]
    mov di, tok1_buf
    call get_token
    cmp byte [tok1_buf], 0
    je .err
    mov dx, tok1_buf
    mov ax, 0x3D00
    int 0x21
    jc .err
    mov bx, ax
.rd_lp:
    mov dx, copy_buf
    mov cx, COPY_BUF_SZ
    mov ah, 0x3F
    int 0x21
    jc .cls
    test ax, ax
    jz .cls
    mov cx, ax
    mov si, copy_buf
.pr_lp:
    lodsb
    cmp al, 0x1A                ; Ctrl-Z EOF
    je .cls
    call putc
    loop .pr_lp
    jmp .rd_lp
.cls:
    mov ah, 0x3E
    int 0x21
    popad
    ret
.err:
    mov dx, msg_fnf
    call print_dollar
    popad
    ret

; Returns BX = pointer past last '\', '/', or ':' in DS:SI, CL = 1 if '*' or '?' in basename
find_basename_and_wild:
    push ax
    push si
    mov bx, si
    xor cl, cl
.lp:
    lodsb
    test al, al
    jz .done
    cmp al, '\'
    je .sep
    cmp al, '/'
    je .sep
    cmp al, ':'
    je .sep
    cmp al, '*'
    je .wild
    cmp al, '?'
    jne .lp
.wild:
    mov cl, 1
    jmp .lp
.sep:
    mov bx, si
    xor cl, cl
    jmp .lp
.done:
    pop si
    pop ax
    ret

cmd_copy:
    mov si, [args_ptr]
    mov di, tok1_buf
    call get_token
    cmp byte [tok1_buf], 0
    je near .err
    mov di, tok2_buf
    call get_token

    mov si, tok1_buf
    call find_basename_and_wild
    test cl, cl
    jnz near .copy_wildcard

    mov si, tok1_buf
    mov di, resolved_path
    call copy_build_dst_for_file
    mov si, tok1_buf
    mov di, resolved_path
    call copy_single_pair
    jc .err
    mov dx, msg_copied
    call print_dollar
    popad
    ret

.copy_wildcard:
    mov dx, shell_dta
    mov ah, 0x1A
    int 0x21
    mov dx, tok1_buf
    xor cx, cx
    mov ah, 0x4E
    int 0x21
    jc .fnf_err
    xor bp, bp                  ; Count of copied files
.cw_lp:
    test byte [shell_dta + 21], (ATTR_DIRECTORY | ATTR_VOLUME_ID)
    jnz .cw_nx
    ; Build concrete source path in verb_buf = [tok1_buf..bx) + shell_dta.name
    mov si, tok1_buf
    mov di, verb_buf
.cw_pre:
    cmp si, bx
    jae .cw_nm
    lodsb
    stosb
    jmp .cw_pre
.cw_nm:
    mov si, shell_dta + 30
.cw_nmlp:
    lodsb
    stosb
    test al, al
    jnz .cw_nmlp

    push bx
    mov si, verb_buf
    mov di, resolved_path
    call copy_build_dst_for_file
    mov si, verb_buf
    mov di, resolved_path
    call copy_single_pair
    pop bx
    jc .err
    inc bp
    mov dx, shell_dta
    mov ah, 0x1A
    int 0x21
.cw_nx:
    mov ah, 0x4F
    int 0x21
    jnc .cw_lp
    test bp, bp
    jz .fnf_err
    movzx eax, bp
    mov cx, 9
    call print_u32_width
    mov dx, msg_copied_n
    call print_dollar
    popad
    ret

.fnf_err:
    mov dx, msg_fnf
    call print_dollar
    popad
    ret
.err:
    mov dx, msg_err_op
    call print_dollar
    popad
    ret

; Builds concrete destination path in ES:DI for concrete source path DS:SI using tok2_buf
copy_build_dst_for_file:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    call find_basename_and_wild
    cmp byte [tok2_buf], 0
    jne .has_d2
    mov si, bx
.cp0:
    lodsb
    stosb
    test al, al
    jnz .cp0
    jmp .out
.has_d2:
    mov si, tok2_buf
.cpd2:
    lodsb
    test al, al
    jz .d2_end
    stosb
    jmp .cpd2
.d2_end:
    mov al, [di - 1]
    cmp al, '\'
    je .app_b
    cmp al, '/'
    je .app_b
    cmp al, ':'
    je .app_b
    cmp word [tok2_buf], 0x002E
    je .app_sb
    cmp word [tok2_buf], 0x2E2E
    jne .pr_d
    cmp byte [tok2_buf + 2], 0
    je .app_sb
.pr_d:
    push bx
    push di
    mov dx, tok2_buf
    mov ax, 0x4300
    int 0x21
    pop di
    pop bx
    jc .done_nul
    test cx, ATTR_DIRECTORY
    jz .done_nul
.app_sb:
    mov byte [di], '\'
    inc di
.app_b:
    mov si, bx
.cpb:
    lodsb
    stosb
    test al, al
    jnz .cpb
    jmp .out
.done_nul:
    mov byte [di], 0
.out:
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; Copies single file DS:SI -> DS:DI safely (checks self-copy, write errors & timestamp)
copy_single_pair:
    pushad
    mov bp, di                  ; BP = destination path
    mov [cp_src_ptr], si

    ; Refuse self-copy so AH=3Ch never truncates the source file!
    call paths_refer_same_file
    jc near .fail

    mov dx, [cp_src_ptr]
    mov ax, 0x3D00
    int 0x21
    jc near .fail
    mov [cp_src_h], ax

    mov dx, bp
    xor cx, cx
    mov ah, 0x3C
    int 0x21
    jc .fail_cls_src
    mov [cp_dst_h], ax

.cp_lp:
    mov bx, [cp_src_h]
    mov dx, copy_buf
    mov cx, COPY_BUF_SZ
    mov ah, 0x3F
    int 0x21
    jc .fail_unlink_dst
    test ax, ax
    jz .done_cp
    mov cx, ax
    mov bx, [cp_dst_h]
    mov dx, copy_buf
    mov ah, 0x40
    int 0x21
    jc .fail_unlink_dst
    cmp ax, cx
    jne .fail_unlink_dst
    jmp .cp_lp

.done_cp:
    ; Preserve source modification timestamp on destination handle
    mov bx, [cp_src_h]
    mov ax, 0x5700
    int 0x21
    jc .cls_both
    mov bx, [cp_dst_h]
    mov ax, 0x5701
    int 0x21
.cls_both:
    mov bx, [cp_dst_h]
    mov ah, 0x3E
    int 0x21
    mov bx, [cp_src_h]
    mov ah, 0x3E
    int 0x21
    popad
    clc
    ret

.fail_unlink_dst:
    mov bx, [cp_dst_h]
    mov ah, 0x3E
    int 0x21
    mov dx, bp
    mov ah, 0x41
    int 0x21
.fail_cls_src:
    mov bx, [cp_src_h]
    mov ah, 0x3E
    int 0x21
.fail:
    popad
    stc
    ret

; Canonicalizes DS:SI and DS:DI into copy_buf[0..127] and copy_buf[128..255]; CF=1 if identical
paths_refer_same_file:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    mov bx, di
    mov di, copy_buf
    call canonicalize_path
    mov si, bx
    mov di, copy_buf + 96
    call canonicalize_path
    mov si, copy_buf
    mov di, copy_buf + 96
.cmp_c:
    mov al, [si]
    cmp al, [di]
    jne .diff
    test al, al
    jz .same
    inc si
    inc di
    jmp .cmp_c
.same:
    stc
    jmp .out
.diff:
    clc
.out:
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; Canonicalizes DOS path DS:SI into ES:DI (max 92 B) as "D:\DIR\FILE" (collapsing . and ..)
canonicalize_path:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    mov bp, di                  ; BP = start of output buffer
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
    je .abs_p
    cmp byte [si], '/'
    je .abs_p
    ; Prepend drive's CWD
    push si
    push di
    mov dl, [bp]
    sub dl, 'A' - 1
    mov si, copy_buf + 192
    mov byte [si], 0
    mov ah, 0x47
    int 0x21
    pop di
    mov si, copy_buf + 192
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
.abs_p:
    inc si
.seg_lp:
    cmp byte [si], '\'
    je .sk_sl
    cmp byte [si], '/'
    jne .chk_end
.sk_sl:
    inc si
    jmp .seg_lp
.chk_end:
    cmp byte [si], 0
    je .fin
    ; Check "." or ".." component
    cmp byte [si], '.'
    jne .copy_comp
    mov al, [si + 1]
    cmp al, 0
    je .fin
    cmp al, '\'
    je .dot1
    cmp al, '/'
    je .dot1
    cmp al, '.'
    jne .copy_comp
    mov al, [si + 2]
    cmp al, 0
    je .dot2
    cmp al, '\'
    je .dot2
    cmp al, '/'
    jne .copy_comp
.dot2:
    add si, 2
    ; Pop one parent component back to previous '\' (never before bp+3)
    lea bx, [bp + 3]
    cmp di, bx
    jbe .seg_lp
    dec di
.bk_lp:
    cmp di, bx
    jbe .seg_lp
    cmp byte [di - 1], '\'
    je .seg_lp
    dec di
    jmp .bk_lp
.dot1:
    inc si
    jmp .seg_lp
.copy_comp:
    mov cx, bp
    add cx, 90
.cc_lp:
    lodsb
    test al, al
    jz .fin_no_sl
    cmp al, '\'
    je .comp_sl
    cmp al, '/'
    je .comp_sl
    cmp di, cx
    jae .cc_lp
    call to_upper
    stosb
    jmp .cc_lp
.comp_sl:
    cmp di, cx
    jae .seg_lp
    mov al, '\'
    stosb
    jmp .seg_lp
.fin:
    lea bx, [bp + 3]
    cmp di, bx
    jbe .fin_no_sl
    cmp byte [di - 1], '\'
    jne .fin_no_sl
    dec di
.fin_no_sl:
    mov byte [di], 0
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; --- SET, PATH, and PROMPT ---
cmd_prompt:
    mov si, [args_ptr]
    mov di, tok1_buf
    mov dword [di], 'PROM'
    mov word [di + 4], 'PT'
    mov byte [di + 6], '='
    add di, 7
.cp_pr:
    lodsb
    stosb
    test al, al
    jnz .cp_pr
    mov word [args_ptr], tok1_buf
    jmp cmd_set

cmd_path:
    mov si, [args_ptr]
    cmp byte [si], 0
    jne .set_p
    ; Display current PATH=... from environment (or "No Path") without deleting it!
    mov si, kw_path_eq
    call find_env_var_es_di
    jc .no_path
    mov dx, msg_path_pfx
    call print_dollar
.p_val:
    mov al, [es:di]
    inc di
    test al, al
    jz .p_nl
    call putc
    jmp .p_val
.p_nl:
    call print_crlf
    push cs
    pop es
    popad
    ret
.no_path:
    mov dx, msg_no_path
    call print_dollar
    popad
    ret
.set_p:
    ; "PATH ;" clears PATH
    cmp word [si], 0x003B       ; ";", 0
    jne .build_p
    inc si
.build_p:
    mov di, tok1_buf
    mov ax, 'PA'
    stosw
    mov ax, 'TH'
    stosw
    mov al, '='
    stosb
    mov cx, 72
.cp_p:
    lodsb
    stosb
    test al, al
    jz .do_set_p
    loop .cp_p
    mov byte [di], 0
.do_set_p:
    mov word [args_ptr], tok1_buf
    jmp cmd_set

; Finds variable prefix DS:SI ("PATH=" or "PROMPT=") in [0x002C].
; If found: CF=0 with ES pushed on caller stack? No: returns CF=0, ES:DI -> value (caller pops ES), or CF=1 (ES restored)
find_env_var_es_di:
    push ax
    push bx
    push si
    mov ax, [0x002C]
    test ax, ax
    jz .nf_no_es
    mov es, ax
    xor di, di
.ev_lp:
    cmp byte [es:di], 0
    je .nf
    mov bx, si
    push di
.ev_cmp:
    mov al, [bx]
    test al, al
    jz .ev_hit
    mov ah, [es:di]
    push ax
    mov al, ah
    call to_upper
    mov ah, al
    pop cx
    cmp cl, ah
    jne .ev_nx
    inc bx
    inc di
    jmp .ev_cmp
.ev_hit:
    add sp, 2
    pop si
    pop bx
    pop ax
    clc
    ret
.ev_nx:
    pop di
.ev_sk:
    inc di
    cmp byte [es:di - 1], 0
    jne .ev_sk
    jmp .ev_lp
.nf:
    push cs
    pop es
.nf_no_es:
    pop si
    pop bx
    pop ax
    stc
    ret

print_prompt_str:
    pushad
    push es
    mov si, kw_prompt_eq
    call find_env_var_es_di
    jc .default_prompt
.pr_lp:
    mov al, [es:di]
    inc di
    test al, al
    jz .done
    cmp al, '$'
    jne .lit
    mov al, [es:di]
    test al, al
    jz .done
    inc di
    call to_upper
    cmp al, 'P'
    je .do_p
    cmp al, 'G'
    je .do_g
    cmp al, 'L'
    je .do_l
    cmp al, 'B'
    je .do_b
    cmp al, 'N'
    je .do_n
    cmp al, '$'
    je .lit
    cmp al, '_'
    je .do_nl
    jmp .pr_lp
.do_p:
    call .print_cur_drv_cwd
    jmp .pr_lp
.do_g:
    mov al, '>'
    jmp .lit
.do_l:
    mov al, '<'
    jmp .lit
.do_b:
    mov al, '|'
    jmp .lit
.do_n:
    mov ah, 0x19
    int 0x21
    add al, 'A'
    jmp .lit
.do_nl:
    call print_crlf
    jmp .pr_lp
.lit:
    call putc
    jmp .pr_lp
.default_prompt:
    call .print_cur_drv_cwd
    mov al, '>'
    call putc
.done:
    pop es
    popad
    ret
.print_cur_drv_cwd:
    mov ah, 0x19
    int 0x21
    add al, 'A'
    call putc
    mov al, ':'
    call putc
    mov al, '\'
    call putc
    mov si, cwd_buf
    xor dl, dl
    mov ah, 0x47
    int 0x21
    mov si, cwd_buf
    call print_asciiz
    ret

cmd_set:
    mov si, [args_ptr]
    cmp byte [si], 0
    jne .modify_env

    ; Display all variables in our PSP Environment ([0x002C])
    push es
    mov es, [0x002C]
    xor di, di
.env_lp:
    cmp byte [es:di], 0
    je .env_done
.env_ch:
    mov al, [es:di]
    inc di
    test al, al
    jz .env_nl
    call putc
    jmp .env_ch
.env_nl:
    call print_crlf
    jmp .env_lp
.env_done:
    pop es
    popad
    ret

.modify_env:
    ; Update variable in BOTH our PSP env ([0x002C]) and Master Env ([0061:LS_MASTER_ENV_SEG])!
    mov ax, [0x002C]
    call update_env_seg
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov ax, [es:LS_MASTER_ENV_SEG]
    pop es
    cmp ax, [0x002C]
    je .mod_done
    call update_env_seg
.mod_done:
    popad
    ret

update_env_seg:
    ; AX = environment segment, DS:SI = "KEY=VAL"
    test ax, ax
    jz .ret
    pushad
    push es
    mov es, ax
    mov si, [args_ptr]
    ; Measure key length up to '='
    mov bx, si
    xor cx, cx
.f_eq:
    mov al, [bx]
    test al, al
    jz .out
    inc cx
    inc bx
    cmp al, '='
    jne .f_eq

    xor di, di
.scan:
    cmp byte [es:di], 0
    je .append
    push cx
    push si
    push di
.cmp_lp:
    mov al, [si]
    call to_upper
    mov ah, al
    mov al, [es:di]
    call to_upper
    cmp al, ah
    jne .mismatch
    inc si
    inc di
    loop .cmp_lp
    ; Remove matched entry
    pop bx
    pop si
    pop cx
    mov di, bx
.sk_old:
    inc di
    cmp byte [es:di - 1], 0
    jne .sk_old
    ; If [es:di] == 0, matched entry was the last variable in the environment block!
    cmp byte [es:di], 0
    je .was_last
.sh_dn:
    mov al, [es:di]
    mov [es:bx], al
    inc di
    inc bx
    test al, al
    jnz .sh_dn
    cmp byte [es:di], 0
    jne .sh_dn
.was_last:
    mov byte [es:bx], 0
    mov di, bx
    jmp .append

.mismatch:
    pop di
    pop si
    pop cx
.nx_var:
    inc di
    cmp byte [es:di - 1], 0
    jne .nx_var
    jmp .scan

.append:
    ; Only append if value after '=' is non-empty!
    mov bx, si
    add bx, cx
    cmp byte [bx], 0
    je .out
    ; Ensure di + strlen(si) + 2 <= 512 bytes (32-paragraph env block)
    mov bx, si
    xor dx, dx
.m_kv:
    cmp byte [bx], 0
    je .chk_kv_fit
    inc bx
    inc dx
    jmp .m_kv
.chk_kv_fit:
    mov ax, di
    add ax, dx
    add ax, 2
    cmp ax, 512
    ja .out
.cp_kv:
    mov al, [si]
    cmp al, '='
    je .cp_val_part
    call to_upper
.cp_val_part:
    mov [es:di], al
    inc si
    inc di
    test al, al
    jnz .cp_kv
    mov byte [es:di], 0
.out:
    pop es
    popad
.ret:
    ret

; --- DIR Command (supports /W wide 5-column & /P paged output) ---
cmd_dir:
    mov dx, shell_dta
    mov ah, 0x1A
    int 0x21

    mov byte [dir_wide], 0
    mov byte [dir_paged], 0
    mov byte [tok1_buf], 0
    mov si, [args_ptr]
.dir_arg_lp:
    call skip_spaces
    mov al, [si]
    test al, al
    jz .dir_args_done
    cmp al, '/'
    je .dir_sw
    cmp byte [tok1_buf], 0
    jne .dir_skip_extra
    mov di, tok1_buf
    mov cx, 68
.dir_cp_p:
    mov al, [si]
    test al, al
    jz .dir_p_end
    cmp al, ' '
    je .dir_p_end
    cmp al, 9
    je .dir_p_end
    cmp al, '/'
    je .dir_p_end
    stosb
    inc si
    loop .dir_cp_p
.dir_p_end:
    mov byte [di], 0
    jmp .dir_arg_lp
.dir_skip_extra:
    inc si
    jmp .dir_arg_lp
.dir_sw:
    inc si
    mov al, [si]
    test al, al
    jz .dir_args_done
    inc si
    call to_upper
    cmp al, 'W'
    jne .dir_chk_p
    mov byte [dir_wide], 1
    jmp .dir_arg_lp
.dir_chk_p:
    cmp al, 'P'
    jne .dir_arg_lp
    mov byte [dir_paged], 1
    jmp .dir_arg_lp
.dir_args_done:

    ; Determine target drive for DIR header & free space
    cmp byte [tok1_buf], 0
    je .dir_def_drv
    cmp byte [tok1_buf + 1], ':'
    jne .dir_def_drv
    mov al, [tok1_buf]
    call to_upper
    sub al, 'A'
    jmp .dir_got_drv
.dir_def_drv:
    mov ah, 0x19
    int 0x21
.dir_got_drv:
    mov [dir_drv_idx], al
    add al, 'A'
    mov [msg_dir_drv1], al

    ; Verify target drive is mounted via AH=36h
    mov dl, [dir_drv_idx]
    inc dl
    mov ah, 0x36
    int 0x21
    cmp ax, 0xFFFF
    jne .dir_prep_spec
    mov dx, msg_inv_drv
    call print_dollar
    popad
    ret

.dir_prep_spec:
    cmp byte [tok1_buf], 0
    jne .check_spec
    mov dword [tok1_buf], '*.*'
    jmp .build_hdr_dir

.check_spec:
    cmp byte [tok1_buf + 1], ':'
    jne .check_dir_attr
    cmp byte [tok1_buf + 2], 0
    jne .check_dir_attr
    mov dword [tok1_buf + 2], '*.*'
    jmp .build_hdr_dir

.check_dir_attr:
    mov di, tok1_buf
.f_nul0:
    cmp byte [di], 0
    je .chk_trail_sl
    inc di
    jmp .f_nul0
.chk_trail_sl:
    cmp byte [di - 1], '\'
    je .no_sl
    cmp byte [di - 1], '/'
    je .no_sl
    mov dx, tok1_buf
    mov ax, 0x4300
    int 0x21
    jc .build_hdr_dir
    test cx, ATTR_DIRECTORY
    jz .build_hdr_dir
    mov byte [di], '\'
    inc di
.no_sl:
    mov dword [di], '*.*'

.build_hdr_dir:
    ; Compute canonical directory of tok1_buf into cwd_buf for "Directory of ..."
    mov si, tok1_buf
    call find_basename_and_wild
    mov si, tok1_buf
    mov di, tok2_buf
.cp_dpfx:
    cmp si, bx
    jae .dpfx_end
    lodsb
    stosb
    jmp .cp_dpfx
.dpfx_end:
    mov byte [di], 0
    mov si, tok2_buf
    mov di, cwd_buf
    call canonicalize_path

    ; Query real Volume Label via FINDFIRST(ATTR_VOLUME_ID) on "<drv>:\*.*"
    mov al, [dir_drv_idx]
    add al, 'A'
    mov [vol_query_spec + 0], al
    mov dx, vol_query_spec
    mov cx, ATTR_VOLUME_ID
    mov ah, 0x4E
    int 0x21
    pushf
    mov dx, msg_dir_hdr1
    call print_dollar
    popf
    jc .no_vol_lbl
    mov si, shell_dta + 0x1E
    call print_asciiz
    jmp .after_vol_lbl
.no_vol_lbl:
    mov dx, msg_no_vol
    call print_dollar
.after_vol_lbl:
    mov dx, msg_dir_hdr2
    call print_dollar
    mov si, cwd_buf
    call print_asciiz
    call print_crlf
    call print_crlf

.do_find:
    mov word [dir_files_cnt], 0
    mov dword [dir_bytes_sum], 0
    mov byte [dir_col_idx], 0
    mov byte [dir_line_cnt], 4

    mov dx, tok1_buf
    mov cx, ATTR_DIRECTORY
    mov ah, 0x4E
    int 0x21
    jc near .no_files

.dir_next:
    cmp byte [dir_wide], 1
    je .dir_wide_item

    ; Standard single-column entry
    mov si, shell_dta + 0x1E
    xor cx, cx
.p_nm:
    lodsb
    test al, al
    jz .pad_nm
    call putc
    inc cx
    jmp .p_nm
.pad_nm:
    cmp cx, 15
    jae .chk_isdir
    mov al, ' '
    call putc
    inc cx
    jmp .pad_nm

.chk_isdir:
    test byte [shell_dta + 0x15], ATTR_DIRECTORY
    jz .is_file
    mov dx, msg_dir_tag
    call print_dollar
    jmp .print_eol

.is_file:
    inc word [dir_files_cnt]
    mov eax, [shell_dta + 0x1A]
    add [dir_bytes_sum], eax
    mov cx, 10
    call print_u32_width

.print_eol:
    call print_crlf
    call .dir_inc_line_pause
    jmp .dir_step

.dir_wide_item:
    xor cx, cx
    test byte [shell_dta + 0x15], ATTR_DIRECTORY
    jz .w_file
    mov al, '['
    call putc
    inc cx
    mov si, shell_dta + 0x1E
.w_dnm:
    lodsb
    test al, al
    jz .w_dcl
    call putc
    inc cx
    jmp .w_dnm
.w_dcl:
    mov al, ']'
    call putc
    inc cx
    jmp .w_pad
.w_file:
    inc word [dir_files_cnt]
    mov eax, [shell_dta + 0x1A]
    add [dir_bytes_sum], eax
    mov si, shell_dta + 0x1E
.w_fnm:
    lodsb
    test al, al
    jz .w_pad
    call putc
    inc cx
    jmp .w_fnm
.w_pad:
    inc byte [dir_col_idx]
    cmp byte [dir_col_idx], 5
    jae .w_eol
.w_sp:
    cmp cx, 16
    jae .dir_step
    mov al, ' '
    call putc
    inc cx
    jmp .w_sp
.w_eol:
    mov byte [dir_col_idx], 0
    call print_crlf
    call .dir_inc_line_pause

.dir_step:
    mov ah, 0x4F
    int 0x21
    jnc .dir_next

    cmp byte [dir_col_idx], 0
    je .dir_footer
    call print_crlf

.dir_footer:

    ; Summary footer + Free disk space
    mov dx, msg_sp6
    call print_dollar
    movzx eax, word [dir_files_cnt]
    mov cx, 5
    call print_u32_width
    mov dx, msg_files_lbl
    call print_dollar
    mov eax, [dir_bytes_sum]
    mov cx, 10
    call print_u32_width
    mov dx, msg_bytes_lbl
    call print_dollar

    mov ah, 0x36
    mov dl, [dir_drv_idx]
    inc dl
    int 0x21
    movzx eax, ax
    movzx ebx, bx
    movzx ecx, cx
    imul eax, ebx
    imul eax, ecx
    mov dx, msg_sp16
    call print_dollar
    mov cx, 10
    call print_u32_width
    mov dx, msg_bytes_free
    call print_dollar
    popad
    ret

.no_files:
    mov dx, msg_fnf
    call print_dollar
    popad
    ret

.dir_inc_line_pause:
    cmp byte [dir_paged], 1
    jne .dlp_ret
    inc byte [dir_line_cnt]
    cmp byte [dir_line_cnt], 23
    jb .dlp_ret
    mov byte [dir_line_cnt], 0
    mov dx, msg_pause
    call print_dollar
    mov ah, 0x07
    int 0x21
    call print_crlf
.dlp_ret:
    ret

; =============================================================================
; MEM and MEM /C - Authentic MS-DOS 6.22 Memory & MCB Report!
; =============================================================================
cmd_mem:
    mov byte [mem_classify], 0
    mov si, [args_ptr]
.chk_sw:
    lodsb
    test al, al
    jz .start_mem
    cmp al, '/'
    jne .chk_sw
    lodsb
    call to_upper
    cmp al, 'C'
    jne .chk_sw
    mov byte [mem_classify], 1

.start_mem:
    mov dword [conv_used_b], 0
    mov dword [conv_free_b], 0
    mov dword [conv_largest_b], 0
    mov dword [umb_used_b], 0
    mov dword [umb_free_b], 0
    mov dword [umb_largest_b], 0

    ; Account for IVT + BDA + DOS Comm (0000:0000 .. 0060:0000 = 1,536 B) as low system overhead
    mov dword [conv_used_b], (SYS_MCB_SEG * 16)

    cmp byte [mem_classify], 0
    je .walk_conv
    mov dx, msg_mem_c_hdr
    call print_dollar

.walk_conv:
    ; Get List of Lists (INT 21h AH=52h -> [ES:BX-2] = First MCB!)
    mov ah, 0x52
    int 0x21
    mov ax, [es:bx - 2]         ; First Conventional MCB (0060h)

    push es
    mov cx, LOW_STUB_SEG
    mov es, cx
    mov di, [es:LS_BRIDGE_MCB_SEG]
    mov bp, [es:LS_FIRST_UMB_SEG]
    pop es

.conv_lp:
    cmp ax, di
    jae .walk_umb
    mov es, ax
    movzx edx, word [es:MCB_SIZE]
    inc edx                     ; Include 16-byte MCB header in total footprint
    shl edx, 4                  ; Bytes

    cmp word [es:MCB_OWNER], MCB_OWNER_FREE
    je .conv_is_free
    add [conv_used_b], edx
    cmp byte [mem_classify], 0
    je .conv_nx
    mov bl, 0                   ; 0 = Conventional block
    call print_mcb_row
    jmp .conv_nx

.conv_is_free:
    sub edx, 16                 ; Usable payload bytes in free MCB!
    add [conv_free_b], edx
    cmp edx, [conv_largest_b]
    jbe .conv_nx
    mov [conv_largest_b], edx

.conv_nx:
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .walk_umb
    mov cx, [es:MCB_SIZE]
    inc cx
    add ax, cx
    jmp .conv_lp

.walk_umb:
    mov ax, bp                  ; First UMB MCB (e.g. C800h)
    test ax, ax
    jz .print_summary

.umb_lp:
    mov es, ax
    movzx edx, word [es:MCB_SIZE]
    inc edx
    shl edx, 4

    ; 'SC' system MCBs only span gaps between UMB regions (ROMs / EMS frame): skip!
    cmp word [es:MCB_OWNER], MCB_OWNER_DOS
    jne .umb_not_gap
    cmp word [es:MCB_NAME], 'SC'
    je .umb_nx
.umb_not_gap:
    cmp word [es:MCB_OWNER], MCB_OWNER_FREE
    je .umb_is_free
    add [umb_used_b], edx
    cmp byte [mem_classify], 0
    je .umb_nx
    mov bl, 1                   ; 1 = Upper Memory block
    call print_mcb_row
    jmp .umb_nx

.umb_is_free:
    sub edx, 16
    add [umb_free_b], edx
    cmp edx, [umb_largest_b]
    jbe .umb_nx
    mov [umb_largest_b], edx

.umb_nx:
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .print_summary
    mov cx, [es:MCB_SIZE]
    inc cx
    add ax, cx
    jmp .umb_lp

.print_summary:
    cmp byte [mem_classify], 0
    je .sum_tbl
    ; Print FREE row in MEM /C table
    mov dx, msg_mem_c_free_lbl
    call print_dollar
    mov eax, [conv_free_b]
    add eax, [umb_free_b]
    mov cx, 9
    call print_u32_width
    mov eax, [conv_free_b]
    mov cx, 13
    call print_u32_width
    mov eax, [umb_free_b]
    mov cx, 13
    call print_u32_width
    call print_crlf

.sum_tbl:
    mov dx, msg_mem_sum_hdr
    call print_dollar

    ; 1. Conventional row
    mov dx, msg_row_conv
    call print_dollar
    mov eax, [conv_used_b]
    add eax, [conv_free_b]
    call print_kb_col
    mov eax, [conv_used_b]
    call print_kb_col
    mov eax, [conv_free_b]
    call print_kb_col
    call print_crlf

    ; 2. Upper (UMB) row
    mov dx, msg_row_umb
    call print_dollar
    mov eax, [umb_used_b]
    add eax, [umb_free_b]
    call print_kb_col
    mov eax, [umb_used_b]
    call print_kb_col
    mov eax, [umb_free_b]
    call print_kb_col
    call print_crlf

    ; 3. Extended (XMS) row via XMS 3.0 Query
    xor esi, esi                ; Free XMS KB
    mov ax, 0x4300
    int 0x2F
    cmp al, 0x80
    jne .skip_xms_q
    push es
    mov ax, 0x4310
    int 0x2F
    mov [xms_far_ptr + 0], bx
    mov [xms_far_ptr + 2], es
    pop es
    mov ah, 0x88
    call far [xms_far_ptr]
    mov esi, edx                ; EDX = total free XMS KB
.skip_xms_q:
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov edi, [es:LS_XMS_TOTAL_KB]
    pop es
    cmp edi, esi
    jae .xms_tot_ok
    mov edi, esi
.xms_tot_ok:
    mov dx, msg_row_xms
    call print_dollar
    mov eax, edi
    call print_kb_val
    mov eax, edi
    sub eax, esi
    call print_kb_val
    mov eax, esi
    call print_kb_val
    call print_crlf

    ; 4. Expanded (EMS 4.0) row if active
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov al, [es:LS_EMS_ENABLED]
    pop es
    test al, al
    jz .after_ems_row
    mov ah, 0x42
    int 0x67
    test ah, ah
    jnz .after_ems_row
    movzx edx, dx               ; Total 16KB pages
    movzx ebx, bx               ; Free 16KB pages
    shl edx, 14
    shl ebx, 14
    mov dx, msg_row_ems
    push edx
    call print_dollar
    pop edx
    mov eax, edx
    call print_kb_col
    mov eax, edx
    sub eax, ebx
    call print_kb_col
    mov eax, ebx
    call print_kb_col
    call print_crlf

.after_ems_row:
    mov dx, msg_mem_div
    call print_dollar

    ; Largest executable program size (exact bytes + KB!)
    mov dx, msg_largest_exe
    call print_dollar
    mov eax, [conv_largest_b]
    shr eax, 10
    mov cx, 4
    call print_u32_width
    mov dx, msg_k_open
    call print_dollar
    mov eax, [conv_largest_b]
    mov cx, 7
    call print_u32_width
    mov dx, msg_b_close
    call print_dollar

    ; Largest free UMB
    mov dx, msg_largest_umb
    call print_dollar
    mov eax, [umb_largest_b]
    shr eax, 10
    mov cx, 4
    call print_u32_width
    mov dx, msg_k_open
    call print_dollar
    mov eax, [umb_largest_b]
    mov cx, 7
    call print_u32_width
    mov dx, msg_b_close
    call print_dollar

    ; HMA & Active Zero-Low-RAM Gaming Subsystems status line!
    mov dx, msg_hma_active
    call print_dollar
    popad
    ret

; Prints a single MCB row for MEM /C: ES = MCB segment, EDX = bytes, BL = 0(conv)/1(umb)
print_mcb_row:
    pushad
    mov al, ' '
    call putc
    call putc
    ; If MCB_NAME[0] is printable, print 8 chars; if 'SD', print 'SYSTEM  '
    cmp word [es:MCB_NAME], 'SD'
    jne .chk_nm
    cmp byte [es:MCB_NAME + 2], ' '
    jne .chk_nm
    mov si, str_system8
    mov cx, 8
.p_sys:
    lodsb
    call putc
    loop .p_sys
    jmp .p_cols
.chk_nm:
    mov cx, 8
    mov si, MCB_NAME
.p_m8:
    mov al, [es:si]
    cmp al, 0x20
    jae .ch_ok
    mov al, ' '
.ch_ok:
    call putc
    inc si
    loop .p_m8

.p_cols:
    mov eax, edx
    mov cx, 11
    call print_u32_width
    cmp bl, 0
    jne .is_umb_col
    mov eax, edx
    mov cx, 13
    call print_u32_width
    xor eax, eax
    mov cx, 13
    call print_u32_width
    jmp .row_nl
.is_umb_col:
    xor eax, eax
    mov cx, 13
    call print_u32_width
    mov eax, edx
    mov cx, 13
    call print_u32_width
.row_nl:
    call print_crlf
    popad
    ret

print_kb_col:
    ; EAX = bytes -> prints rounded KB in 10-char column + "K"
    add eax, 512
    shr eax, 10
print_kb_val:
    ; EAX = KB -> prints KB directly without 32-bit byte overflow
    mov cx, 10
    call print_u32_width
    mov al, 'K'
    call putc
    ret

; =============================================================================
; External Program (.COM / .EXE) & Batch (.BAT) Resolver and Runner
; =============================================================================
launch_external:
    ; Build tail buffer for EXEC: [len, ' ', args..., 0x0D]
    mov si, [args_ptr]
    mov di, child_tail + 1
    xor cx, cx
    cmp byte [si], 0
    je .tail_done
    mov byte [di], ' '
    inc di
    inc cx
.cp_t:
    lodsb
    test al, al
    jz .tail_done
    cmp cx, 124
    jae .tail_done
    mov [di], al
    inc di
    inc cx
    jmp .cp_t
.tail_done:
    mov byte [di], 0x0D
    mov [child_tail], cl

    ; 1. Always check current directory / explicit path first ("")
    mov si, dir_cur
    call try_resolve_in_dir
    jnc .found_target

    ; 2. Search %PATH% from environment [0x002C] if set
    mov si, kw_path_eq
    call find_env_var_es_di
    jc .fallback_dirs
.path_seg_lp:
    cmp byte [es:di], 0
    je .path_miss
    cmp byte [es:di], ';'
    jne .copy_pseg
    inc di
    jmp .path_seg_lp
.copy_pseg:
    mov bx, tok2_buf
    mov cx, 68
.cp_ps:
    mov al, [es:di]
    test al, al
    jz .ps_end
    cmp al, ';'
    je .ps_semi
    inc di
    mov [bx], al
    inc bx
    loop .cp_ps
    jmp .sk_ps_rest
.sk_ps_rest:
    mov al, [es:di]
    test al, al
    jz .ps_end
    inc di
    cmp al, ';'
    jne .sk_ps_rest
    jmp .ps_end
.ps_semi:
    inc di
.ps_end:
    cmp bx, tok2_buf
    je .path_seg_lp
    mov al, [bx - 1]
    cmp al, '\'
    je .ps_nul
    cmp al, '/'
    je .ps_nul
    cmp al, ':'
    je .ps_nul
    mov byte [bx], '\'
    inc bx
.ps_nul:
    mov byte [bx], 0
    push es
    push di
    push cs
    pop es
    mov si, tok2_buf
    call try_resolve_in_dir
    pop di
    pop es
    jnc .found_from_path
    jmp .path_seg_lp
.found_from_path:
    push cs
    pop es
    jmp .found_target
.path_miss:
    push cs
    pop es
    jmp .bad_cmd

.fallback_dirs:
    ; Fallback when %PATH% is unset
    mov bx, search_dirs
.dir_lp:
    mov si, [bx]
    test si, si
    jz .bad_cmd
    call try_resolve_in_dir
    jnc .found_target
    add bx, 2
    jmp .dir_lp

.found_target:
    ; Check if resolved file ends in ".BAT" -> run or chain batch interpreter!
    cmp byte [resolved_is_bat], 1
    jne .exec_binary
    cmp byte [batch_active], 0
    je .nest_bat
    cmp byte [is_call_cmd], 1
    je .nest_bat
    ; Batch chaining without CALL: resolved_path is ready for tail-open!
    mov byte [batch_chain_flag], 1
    ret
.nest_bat:
    mov si, resolved_path
    call run_batch_file
    ret

.exec_binary:
    ; Apply LOADHIGH if requested (LH <prog>)!
    cmp byte [lh_requested], 0
    je .do_exec
    mov ax, 0x5803
    mov bx, 1
    int 0x21
    mov ax, 0x5801
    mov bx, ALLOC_HIGH_FIRST
    int 0x21

.do_exec:
    mov ax, [0x002C]
    mov [exec_pblk + 0], ax
    mov word [exec_pblk + 2], child_tail
    mov [exec_pblk + 4], cs
    mov word [exec_pblk + 6], 0x005C
    mov [exec_pblk + 8], cs
    mov word [exec_pblk + 10], 0x006C
    mov [exec_pblk + 12], cs

    mov dx, resolved_path
    mov bx, exec_pblk
    mov ax, 0x4B00
    int 0x21
    pushf
    ; Always restore clean First-Fit Low & UMB Unlinked after child returns!
    push cs
    pop ds
    push cs
    pop es
    mov ax, 0x5801
    xor bx, bx
    int 0x21
    mov ax, 0x5803
    xor bx, bx
    int 0x21
    popf
    jnc .exec_ok
    mov dx, msg_exec_err
    call print_dollar
    ret
.exec_ok:
    mov ah, 0x4D                ; Capture child return code for IF ERRORLEVEL!
    int 0x21
    mov [last_exit_code], al
    ret

.bad_cmd:
    mov dx, msg_bad_cmd
    call print_dollar
    ret

; Checks if verb_buf (with its own extension, or +.COM, +.EXE, +.BAT) exists in prefix CS:SI
try_resolve_in_dir:
    ; If verb_buf already contains '\', '/', or ':', only test when prefix is empty!
    cmp byte [si], 0
    je .build_base
    mov di, verb_buf
.chk_rel:
    mov al, [di]
    test al, al
    jz .build_base
    cmp al, '\'
    je .skip_prefix
    cmp al, '/'
    je .skip_prefix
    cmp al, ':'
    je .skip_prefix
    inc di
    jmp .chk_rel
.skip_prefix:
    stc
    ret

.build_base:
    ; Copy prefix SI + verb_buf into resolved_path, check if final basename has '.'
    mov di, resolved_path
    xor dl, dl                  ; DL = 1 if '.' seen in basename after last separator
.cp_pre:
    lodsb
    test al, al
    jz .cp_v
    stosb
    jmp .cp_pre
.cp_v:
    mov si, verb_buf
.cp_vl:
    lodsb
    test al, al
    jz .base_ready
    cmp al, '.'
    jne .chk_sep_v
    mov dl, 1
    jmp .st_v
.chk_sep_v:
    cmp al, '\'
    je .clr_dot_v
    cmp al, '/'
    je .clr_dot_v
    cmp al, ':'
    jne .st_v
.clr_dot_v:
    xor dl, dl
.st_v:
    stosb
    jmp .cp_vl

.base_ready:
    mov [ext_append_ptr], di
    mov byte [di], 0
    test dl, dl
    jz .try_exts
    ; Has explicit extension: check if .BAT and probe directly
    mov byte [resolved_is_bat], 0
    cmp dword [di - 4], '.BAT'
    jne .probe_one
    mov byte [resolved_is_bat], 1
.probe_one:
    mov dx, resolved_path
    mov ax, 0x4300
    int 0x21
    jc .not_here
    test cx, ATTR_DIRECTORY
    jnz .not_here
    clc
    ret

.try_exts:
    ; 1. .COM
    mov di, [ext_append_ptr]
    mov dword [di], '.COM'
    mov byte [di + 4], 0
    mov byte [resolved_is_bat], 0
    mov dx, resolved_path
    mov ax, 0x4300
    int 0x21
    jc .try_exe
    test cx, ATTR_DIRECTORY
    jz .hit
.try_exe:
    ; 2. .EXE
    mov di, [ext_append_ptr]
    mov dword [di], '.EXE'
    mov byte [di + 4], 0
    mov dx, resolved_path
    mov ax, 0x4300
    int 0x21
    jc .try_bat
    test cx, ATTR_DIRECTORY
    jz .hit
.try_bat:
    ; 3. .BAT
    mov di, [ext_append_ptr]
    mov dword [di], '.BAT'
    mov byte [di + 4], 0
    mov byte [resolved_is_bat], 1
    mov dx, resolved_path
    mov ax, 0x4300
    int 0x21
    jc .not_here
    test cx, ATTR_DIRECTORY
    jz .hit

.not_here:
    stc
    ret
.hit:
    clc
    ret

; =============================================================================
; Standard MS-DOS 6.22 Batch Commands: GOTO, IF (EXIST / ERRORLEVEL / == / NOT)
; =============================================================================
cmd_goto:
    mov si, [args_ptr]
    call skip_spaces
    cmp byte [si], ':'
    jne .g_cp
    inc si
.g_cp:
    mov di, batch_goto_label
    mov cx, 30
.glp:
    lodsb
    test al, al
    jz .gend
    cmp al, ' '
    je .gend
    cmp al, 9
    je .gend
    call to_upper
    mov [di], al
    inc di
    loop .glp
.gend:
    mov byte [di], 0
    mov byte [batch_goto_flag], 1
    jmp execute_command_core.done

cmd_if:
    mov si, [args_ptr]
    mov byte [if_neg], 0
    call skip_spaces
    ; Check optional "NOT " prefix (case-insensitive)
    mov di, tok1_buf
    push si
    call get_token
    mov si, tok1_buf
    mov bx, kw_not
    call streq_ci
    pop bx
    jne .no_not
    mov byte [if_neg], 1
    ; Advance SI past "NOT"
    mov si, bx
    mov di, tok1_buf
    call get_token
    call skip_spaces
    jmp .eval_cond
.no_not:
    mov si, bx

.eval_cond:
    ; Peek first token to check EXIST or ERRORLEVEL vs str1==str2
    push si
    mov di, tok1_buf
    call get_token
    mov bx, si                  ; BX = position right after first token
    mov si, tok1_buf
    mov di, kw_exist
    push bx
    mov bx, di
    call streq_ci
    pop bx
    je .cond_exist

    mov si, tok1_buf
    push bx
    mov bx, kw_errorlevel
    call streq_ci
    pop bx
    je .cond_errlvl

    ; Otherwise: str1==str2 comparison!
    pop si
    mov di, tok1_buf
    mov cx, 78
.s1_lp:
    mov al, [si]
    test al, al
    jz near execute_command_core.done
    cmp al, '='
    jne .s1_st
    cmp byte [si + 1], '='
    je .s1_done
.s1_st:
    mov [di], al
    inc si
    inc di
    loop .s1_lp
    jmp execute_command_core.done
.s1_done:
    mov byte [di], 0
    add si, 2                   ; Skip '=='
    mov di, tok2_buf
    call get_token              ; Reads str2, leaves SI at command remainder!
    ; Compare tok1_buf == tok2_buf (exact match)
    push si
    mov si, tok1_buf
    mov di, tok2_buf
.eq_lp:
    mov al, [si]
    cmp al, [di]
    jne .eq_false
    test al, al
    jz .eq_true
    inc si
    inc di
    jmp .eq_lp
.eq_true:
    pop si
    mov al, 1
    jmp .apply_result
.eq_false:
    pop si
    xor al, al
    jmp .apply_result

.cond_exist:
    add sp, 2                   ; Discard saved SI
    mov si, bx                  ; SI -> <filespec> <cmd>
    mov di, tok1_buf
    call get_token              ; tok1_buf = filespec, SI -> <cmd>
    push si
    call check_path_exists      ; Out: AL = 1 if exists, 0 if not
    pop si
    jmp .apply_result

.cond_errlvl:
    add sp, 2                   ; Discard saved SI
    mov si, bx                  ; SI -> [==] <number> <cmd>
.el_skip_eq:
    mov al, [si]
    cmp al, ' '
    je .el_sk_adv
    cmp al, 9
    je .el_sk_adv
    cmp al, '='
    jne .el_sk_done
.el_sk_adv:
    inc si
    jmp .el_skip_eq
.el_sk_done:
    mov di, tok1_buf
    call get_token              ; tok1_buf = decimal threshold, SI -> <cmd>
    push si
    mov si, tok1_buf
    xor ax, ax
    xor cx, cx
.el_lp:
    mov cl, [si]
    cmp cl, '0'
    jb .el_done
    cmp cl, '9'
    ja .el_done
    sub cl, '0'
    imul ax, 10
    add ax, cx
    cmp ax, 256
    jbe .el_nx
    mov ax, 256
.el_nx:
    inc si
    jmp .el_lp
.el_done:
    pop si
    cmp ax, 255
    ja .el_false
    mov bl, [last_exit_code]
    cmp bl, al
    jae .el_true
.el_false:
    xor al, al
    jmp .apply_result
.el_true:
    mov al, 1

.apply_result:
    xor al, [if_neg]
    test al, al
    jz near execute_command_core.done
    jmp execute_command_core.restart_parse

; Checks if path in tok1_buf exists (handles files, wildcards, and X:\NUL drive check!)
; Out: AL = 1 if exists, 0 if not
check_path_exists:
    push bx
    push cx
    push dx
    push si
    ; Check for "X:\NUL" or "X:NUL" (classic DOS drive/media presence test!)
    mov si, tok1_buf
    cmp byte [si + 1], ':'
    jne .use_findfirst
    mov bx, si
.find_nul_end:
    cmp byte [bx], 0
    je .chk_nul_tail
    inc bx
    jmp .find_nul_end
.chk_nul_tail:
    sub bx, 3
    cmp bx, si
    jb .use_findfirst
    mov al, [bx]
    call to_upper
    cmp al, 'N'
    jne .use_findfirst
    mov al, [bx + 1]
    call to_upper
    cmp al, 'U'
    jne .use_findfirst
    mov al, [bx + 2]
    call to_upper
    cmp al, 'L'
    jne .use_findfirst
    ; Check drive validity via INT 21h AH=36h (DL = 1=A, 3=C, 4=D)
    mov al, [si]
    call to_upper
    sub al, 'A' - 1
    mov dl, al
    mov ah, 0x36
    int 0x21
    cmp ax, 0xFFFF
    je .no_exist
    mov al, 1
    jmp .done
.use_findfirst:
    mov dx, shell_dta
    mov ah, 0x1A
    int 0x21
    mov dx, tok1_buf
    mov cx, 0x0037              ; Include hidden/system/readonly/dirs
    mov ah, 0x4E
    int 0x21
    jc .no_exist
    mov al, 1
    jmp .done
.no_exist:
    xor al, al
.done:
    pop si
    pop dx
    pop cx
    pop bx
    ret

; --- Nestable .BAT Batch Script Runner (4 KB Dynamic MCB + %0..%9 + %VAR% + GOTO!) ---
run_batch_file:
    ; DS:SI = path to .BAT file
    pushad
    push es
    inc byte [cs:batch_active]
.reopen_chained:
    mov byte [cs:batch_chain_flag], 0
    mov dx, si
    mov ax, 0x3D00
    int 0x21
    jc near .done
    mov bp, ax                  ; BP = open file handle

    ; Measure .BAT file size via LSEEK to end (clamped to 3836 bytes) so we
    ; allocate only what is needed, and place the batch frame in UMB first
    ; (0 Bytes Conventional RAM used during batch execution or game launch!)
    mov bx, bp
    xor cx, cx
    xor dx, dx
    mov ax, 0x4202              ; Seek to EOF -> DX:AX = size
    int 0x21
    jc near .close_err
    test dx, dx
    jnz .clamp_sz
    cmp ax, 3836
    jbe .sz_ok
.clamp_sz:
    mov ax, 3836
.sz_ok:
    push ax                     ; Save clamped script byte length
    mov bx, bp
    xor cx, cx
    xor dx, dx
    mov ax, 0x4200              ; Rewind to offset 0
    int 0x21

    ; Paragraphs needed = (256-byte param buf + script_len + 1 NUL + 15) >> 4
    pop cx                      ; CX = clamped script length
    push cx
    mov bx, cx
    add bx, 256 + 1 + 15
    shr bx, 4

    ; Allocate high-first (UMB -> fallback Low) so games launched from .BAT keep 636 KB Low RAM
    push bx
    mov ax, 0x5803
    mov bx, 1
    int 0x21
    mov ax, 0x5801
    mov bx, 0x0080
    int 0x21
    pop bx
    mov ah, 0x48
    int 0x21
    pushf
    push ax
    mov ax, 0x5801
    xor bx, bx
    int 0x21
    mov ax, 0x5803
    xor bx, bx
    int 0x21
    pop ax
    popf
    pop cx                      ; CX = clamped script length
    jc near .close_err
    mov es, ax                  ; ES = private batch segment (UMB!)

    ; Populate ES:0000..00FF with "%0 %1 %2 ..." from verb_buf & args_ptr
    push cx
    xor di, di
    mov si, verb_buf
    mov cx, 60
.cp_p0:
    lodsb
    test al, al
    jz .p0_sp
    mov [es:di], al
    inc di
    loop .cp_p0
.p0_sp:
    mov byte [es:di], ' '
    inc di
    mov si, [args_ptr]
    test si, si
    jz .p_end
    mov cx, 180
.cp_pa:
    lodsb
    test al, al
    jz .p_end
    mov [es:di], al
    inc di
    loop .cp_pa
.p_end:
    mov byte [es:di], 0
    pop cx                      ; CX = clamped script length

    ; Read .BAT file into ES:0100..
    push ds
    push es
    pop ds
    mov bx, bp
    mov dx, 0x0100
    mov ah, 0x3F
    int 0x21
    jnc .rd_ok
    xor ax, ax
.rd_ok:
    mov di, ax
    add di, 0x0100
    mov byte [ds:di], 0
    mov ah, 0x3E
    int 0x21
    pop ds

    mov si, 0x0100              ; Offset inside ES (private batch segment)
.b_line:
    mov al, [es:si]
    test al, al
    jz near .free_done
    cmp al, 13
    je .b_adv
    cmp al, 10
    je .b_adv
    cmp al, 0x1A
    je near .free_done

    ; Copy line into cmd_line_buf while expanding %%, %0..%9, and %VAR%!
    mov di, cmd_line_buf
    mov cx, 122
.b_cp:
    mov al, [es:si]
    test al, al
    jz .b_exec
    cmp al, 13
    je .b_exec
    cmp al, 10
    je .b_exec
    cmp al, 0x1A
    je .b_exec
    inc si
    cmp al, '%'
    jne .b_store
    mov al, [es:si]
    cmp al, '%'
    jne .chk_bparam
    inc si                      ; '%%' -> literal '%'
    jmp .b_store
.chk_bparam:
    cmp al, '0'
    jb .chk_benv
    cmp al, '9'
    ja .chk_benv
    inc si
    sub al, '0'                 ; AL = parameter index 0..9
    call expand_batch_param     ; Appends %N from ES:0F00 into CS:DI (updates DI, CX)
    jmp .b_cp_chk
.chk_benv:
    call expand_batch_envvar    ; Expands %NAME% into CS:DI (updates SI, DI, CX)
    jmp .b_cp_chk
.b_store:
    mov [cs:di], al
    inc di
    dec cx
.b_cp_chk:
    test cx, cx
    jnz .b_cp
    ; Skip remainder of overlong line
.b_sk_eol:
    mov al, [es:si]
    test al, al
    jz .b_exec
    cmp al, 13
    je .b_exec
    cmp al, 10
    je .b_exec
    inc si
    jmp .b_sk_eol

.b_exec:
    mov byte [cs:di], 0
    mov byte [cs:batch_goto_flag], 0
    push es
    push si
    call execute_command_line
    pop si
    pop es

    ; Check if another .BAT was chained without CALL -> free current MCB & tail-open!
    cmp byte [cs:batch_chain_flag], 1
    jne .chk_goto
    mov ah, 0x49
    int 0x21
    push cs
    pop ds
    push cs
    pop es
    mov si, resolved_path
    jmp .reopen_chained

.chk_goto:
    ; Check if GOTO <label> was executed inside this batch file!
    cmp byte [cs:batch_goto_flag], 1
    jne .b_line
    mov byte [cs:batch_goto_flag], 0
    call batch_find_label       ; Scans ES:0000 for :batch_goto_label -> CF=0, SI=next line
    jc .free_done               ; Label not found -> exit batch cleanly (e.g. GOTO EOF)
    jmp .b_line
.b_adv:
    inc si
    jmp .b_line

.free_done:
    mov ah, 0x49
    int 0x21
    jmp .done

.close_err:
    mov bx, bp
    mov ah, 0x3E
    int 0x21
.done:
    dec byte [cs:batch_active]
    pop es
    popad
    ret

; Appends %AL (0..9) from ES:0000 into CS:DI (max CX remaining bytes)
expand_batch_param:
    push ax
    push bx
    push si
    mov bl, al                  ; BL = target token index (0..9)
    xor si, si
.tok_lp:
    ; Skip separators (' ', tab, ',', ';')
.sk:
    mov al, [es:si]
    test al, al
    jz .out
    cmp al, ' '
    je .sk_i
    cmp al, 9
    je .sk_i
    cmp al, ','
    je .sk_i
    cmp al, ';'
    je .sk_i
    jmp .at_tok
.sk_i:
    inc si
    jmp .sk
.at_tok:
    test bl, bl
    jz .copy_tok
    dec bl
.sk_tok:
    mov al, [es:si]
    test al, al
    jz .out
    cmp al, ' '
    je .tok_lp
    cmp al, 9
    je .tok_lp
    cmp al, ','
    je .tok_lp
    cmp al, ';'
    je .tok_lp
    inc si
    jmp .sk_tok
.copy_tok:
    mov al, [es:si]
    test al, al
    jz .out
    cmp al, ' '
    je .out
    cmp al, 9
    je .out
    cmp al, ','
    je .out
    cmp al, ';'
    je .out
    test cx, cx
    jz .out
    mov [cs:di], al
    inc di
    dec cx
    inc si
    jmp .copy_tok
.out:
    pop si
    pop bx
    pop ax
    ret

; Expands %VAR% at ES:SI (pointing right after opening '%') into CS:DI (max CX bytes)
expand_batch_envvar:
    push ax
    push bx
    push dx
    ; Extract var name up to closing '%'
    mov bx, si
    mov dx, tok2_buf
.vn_lp:
    mov al, [es:bx]
    test al, al
    jz .not_closed
    cmp al, 13
    je .not_closed
    cmp al, 10
    je .not_closed
    cmp al, '%'
    je .vn_found
    inc bx
    push bx
    mov bx, dx
    cmp bx, tok2_buf + 30
    jae .vn_sk
    call to_upper
    mov [cs:bx], al
    inc dx
.vn_sk:
    pop bx
    jmp .vn_lp
.not_closed:
    jmp .out
.vn_found:
    inc bx                      ; Advance past closing '%'
    mov si, bx                  ; Commit SI past %VAR%!
    mov bx, dx
    mov byte [cs:bx], 0
    ; Scan our environment [0x002C] for matching "NAME="
    push ds
    push si
    mov ds, [cs:0x002C]
    xor si, si
.env_lp:
    cmp byte [ds:si], 0
    je .env_miss
    mov bx, tok2_buf
    push si
.ecmp:
    mov al, [cs:bx]
    test al, al
    jz .chk_eq
    mov ah, [ds:si]
    push ax
    mov al, ah
    call to_upper
    mov ah, al
    pop dx
    mov al, dl
    cmp al, ah
    jne .enext
    inc bx
    inc si
    jmp .ecmp
.chk_eq:
    cmp byte [ds:si], '='
    jne .enext
    inc si                      ; Found! Copy value from DS:SI into CS:DI
    add sp, 2
.ev_cp:
    lodsb
    test al, al
    jz .env_miss
    test cx, cx
    jz .env_miss
    mov [cs:di], al
    inc di
    dec cx
    jmp .ev_cp
.enext:
    pop si
.esk:
    lodsb
    test al, al
    jnz .esk
    jmp .env_lp
.env_miss:
    pop si
    pop ds
.out:
    pop dx
    pop bx
    pop ax
    ret

; Scans ES:0100 for a line starting with ':' + batch_goto_label (case-insensitive)
; Out: CF=0 -> SI points to start of line after label; CF=1 -> not found
batch_find_label:
    push ax
    push bx
    mov si, 0x0100
.ln:
    mov al, [es:si]
    test al, al
    jz .nf
    ; Skip leading spaces/tabs on line
.sk_ws:
    mov al, [es:si]
    cmp al, ' '
    je .ws_i
    cmp al, 9
    je .ws_i
    jmp .chk_col
.ws_i:
    inc si
    jmp .sk_ws
.chk_col:
    cmp al, ':'
    jne .skip_line
    inc si
    mov bx, batch_goto_label
.cmp_l:
    mov al, [es:si]
    call to_upper
    mov ah, [cs:bx]
    test ah, ah
    jz .chk_end
    cmp al, ah
    jne .skip_line
    inc si
    inc bx
    jmp .cmp_l
.chk_end:
    cmp al, 0
    je .found
    cmp al, 13
    je .found
    cmp al, 10
    je .found
    cmp al, ' '
    je .found
    cmp al, 9
    je .found
.skip_line:
    mov al, [es:si]
    test al, al
    jz .nf
    inc si
    cmp al, 10
    jne .skip_line
    jmp .ln
.found:
    ; Advance SI to start of next line after the label
    mov al, [es:si]
    test al, al
    jz .ok
    inc si
    cmp al, 10
    jne .found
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

; =============================================================================
; String & Output Utilities
; =============================================================================
putc:
    push ax
    push dx
    mov dl, al
    mov ah, 0x02
    int 0x21
    pop dx
    pop ax
    ret

print_crlf:
    mov al, 13
    call putc
    mov al, 10
    call putc
    ret

print_dollar:
    push ax
    mov ah, 0x09
    int 0x21
    pop ax
    ret

print_asciiz:
    push ax
    push si
.lp:
    lodsb
    test al, al
    jz .out
    call putc
    jmp .lp
.out:
    pop si
    pop ax
    ret

print_u32_width:
    ; EAX = unsigned 32-bit int, CX = right-aligned field width
    pushad
    mov si, cx                  ; Save requested field width in SI
    xor bx, bx                  ; Digit count
    mov ecx, 10
.div_lp:
    xor edx, edx
    div ecx
    add dl, '0'
    push dx
    inc bx
    test eax, eax
    jnz .div_lp

    mov cx, si
    sub cx, bx
    jle .digits
.pad_sp:
    mov al, ' '
    call putc
    dec cx
    jnz .pad_sp
.digits:
    pop ax
    call putc
    dec bx
    jnz .digits

    popad
    ret

skip_spaces:
    cmp byte [si], ' '
    je .adv
    cmp byte [si], 9
    jne .ret
.adv:
    inc si
    jmp skip_spaces
.ret:
    ret

get_token:
    ; Extracts next whitespace-delimited token from DS:SI into ES:DI (max 70 B), advances SI
    push cx
    mov cx, 70
    call skip_spaces
.lp:
    mov al, [si]
    test al, al
    jz .end
    cmp al, ' '
    je .end
    cmp al, 9
    je .end
    test cx, cx
    jz .skip_ovf
    mov [di], al
    inc di
    dec cx
.skip_ovf:
    inc si
    jmp .lp
.end:
    mov byte [di], 0
    call skip_spaces
    pop cx
    ret

streq_ci:
    ; Compares DS:SI with DS:BX (uppercase), returns ZF=1 if equal
    push ax
    push si
    push bx
.lp:
    mov al, [si]
    call to_upper
    cmp al, [bx]
    jne .out
    test al, al
    jz .out
    inc si
    inc bx
    jmp .lp
.out:
    pop bx
    pop si
    pop ax
    ret

to_upper:
    cmp al, 'a'
    jb .r
    cmp al, 'z'
    ja .r
    sub al, 32
.r:
    ret

; =============================================================================
; Shell Strings & Data
; =============================================================================
autoexec_path   db 'C:\AUTOEXEC.BAT', 0

kw_rem          db 'REM', 0
kw_cls          db 'CLS', 0
kw_ver          db 'VER', 0
kw_help         db 'HELP', 0
kw_mem          db 'MEM', 0
kw_dir          db 'DIR', 0
kw_echo         db 'ECHO', 0
kw_off          db 'OFF', 0
kw_on           db 'ON', 0
kw_type         db 'TYPE', 0
kw_cd           db 'CD', 0
kw_chdir        db 'CHDIR', 0
kw_md           db 'MD', 0
kw_mkdir        db 'MKDIR', 0
kw_rd           db 'RD', 0
kw_rmdir        db 'RMDIR', 0
kw_del          db 'DEL', 0
kw_erase        db 'ERASE', 0
kw_copy         db 'COPY', 0
kw_ren          db 'REN', 0
kw_rename       db 'RENAME', 0
kw_set          db 'SET', 0
kw_path         db 'PATH', 0
kw_path_eq      db 'PATH=', 0
kw_prompt       db 'PROMPT', 0
kw_prompt_eq    db 'PROMPT=', 0
kw_pause        db 'PAUSE', 0
kw_exit         db 'EXIT', 0
kw_dpmi         db 'DPMI', 0
kw_auto         db 'AUTO', 0
kw_lh           db 'LH', 0
kw_loadhigh     db 'LOADHIGH', 0
kw_call         db 'CALL', 0
kw_goto         db 'GOTO', 0
kw_if           db 'IF', 0
kw_not          db 'NOT', 0
kw_exist        db 'EXIST', 0
kw_errorlevel   db 'ERRORLEVEL', 0

dir_cur         db 0
dir_dos         db '\DOS\', 0
dir_games       db '\GAMES\', 0
dir_root        db '\', 0
boot_dir_dos    db 'C:\DOS\', 0
boot_dir_games  db 'C:\GAMES\', 0
boot_dir_root   db 'C:\', 0
search_dirs     dw dir_cur, dir_dos, dir_games, dir_root, boot_dir_dos, boot_dir_games, boot_dir_root, 0

str_system8     db 'SYSTEM  '

msg_welcome     db 13, 10, 'JLITDOS Version 6.22 (MS-DOS 6.22 Compatible Gaming OS)', 13, 10
                db 'Type HELP for commands or MEM /C for memory map.', 13, 10, 13, 10, '$'

msg_ver         db 'JLITDOS Version 6.22 [HMA Kernel | 0-Low-RAM Gaming Stack]', 13, 10, 13, 10, '$'

msg_help        db 13, 10
                db 'JLITDOS 6.22 Commands & Utilities:', 13, 10
                db '  MEM [/C]   Memory map (636 KB Low + UMB + XMS + EMS + HMA)', 13, 10
                db '  DIR [/W/P] Directory listing     CLS / VER / SET / PATH / PROMPT', 13, 10
                db '  CD / MD / RD / TYPE / COPY / DEL / REN / XCOPY / DELTREE / CHKDSK / SYS', 13, 10
                db '  EDIT <fn>  Text editor           KEYB <XX>  Keyboard (US/NO/DK/SE/DE/UK/FR)', 13, 10
                db '  LH <prog>  Load into UMB         DPMI [AUTO|ON|OFF]  DPMI 0.9 mode', 13, 10
                db '  SELFTEST / VBETEST / SBTEST / CDTEST / STARBLIT / STARBL32', 13, 10, 13, 10, '$'

msg_pause       db 'Press any key to continue . . .$'
msg_echo_on     db 'ECHO is on', 13, 10, '$'
msg_echo_off    db 'ECHO is off', 13, 10, '$'
msg_path_pfx    db 'PATH=$'
msg_no_path     db 'No Path', 13, 10, '$'
msg_del_sure    db 'All files in directory will be deleted!', 13, 10
                db 'Are you sure (Y/N)?$'
msg_dpmi_is_on  db 'Built-in 32-bit DPMI 0.9 Host is ON', 13, 10, '$'
msg_dpmi_is_off db 'Built-in 32-bit DPMI 0.9 Host is OFF (Bare-Metal XMS Mode)', 13, 10, '$'
msg_dpmi_auto   db 'Built-in 32-bit DPMI 0.9 Host is AUTO (Auto-detect DOS extenders)', 13, 10, '$'
msg_bad_cmd     db 'Bad command or file name', 13, 10, '$'
msg_inv_drv     db 'Invalid drive specification', 13, 10, '$'
msg_bad_dir     db 'Invalid directory', 13, 10, '$'
msg_fnf         db 'File not found', 13, 10, '$'
msg_err_op      db 'Access denied or path error', 13, 10, '$'
msg_exec_err    db 'Unable to execute program (insufficient memory)', 13, 10, '$'
msg_copied      db '        1 file(s) copied', 13, 10, '$'
msg_copied_n    db ' file(s) copied', 13, 10, '$'

vol_query_spec  db 'C:\*.*', 0
msg_dir_hdr1    db 13, 10, ' Volume in drive '
msg_dir_drv1    db 'C is $'
msg_no_vol      db 'NO NAME$'
msg_dir_hdr2    db 13, 10, ' Directory of $'
msg_dir_tag     db '   <DIR>     $'
msg_sp6         db '      $'
msg_sp16        db '                $'
msg_files_lbl   db ' file(s)   $'
msg_bytes_lbl   db ' bytes', 13, 10, '$'
msg_bytes_free  db ' bytes free', 13, 10, 13, 10, '$'

msg_mem_c_hdr:
    db 13, 10
    db 'Modules using memory below 1 MB:', 13, 10, 13, 10
    db '  Name           Total       =   Conventional   +   Upper Memory', 13, 10
    db '  --------  ----------------   ----------------   ----------------', 13, 10, '$'

msg_mem_c_free_lbl:
    db '  Free        $'

msg_mem_sum_hdr:
    db 13, 10
    db 'Memory Type        Total  =   Used  +   Free', 13, 10
    db '----------------  -------   -------   -------', 13, 10, '$'

msg_row_conv    db 'Conventional    $'
msg_row_umb     db 'Upper (UMB)     $'
msg_row_xms     db 'Extended (XMS)  $'
msg_row_ems     db 'Expanded (EMS)  $'
msg_mem_div     db '----------------  -------   -------   -------', 13, 10, '$'
msg_largest_exe db 13, 10, 'Largest executable program size     $'
msg_largest_umb db 'Largest free upper memory block     $'
msg_k_open      db 'K ($'
msg_b_close     db ' bytes)', 13, 10, '$'
msg_hma_active  db 'JLITDOS is resident in the high memory area (HMA).', 13, 10
                db 'Active 0-Low-RAM Gaming Stack: UniVBE 2.0 + INT 33h Mouse + SB16/OPL3 + DPMI 0.9', 13, 10, 13, 10, '$'

; --- Uninitialized / Scratch Buffers (Zeroed at startup -> 0 B on disk!) ---
section .bss
bss_start:
is_primary          resb 1
lh_requested        resb 1
is_call_cmd         resb 1
batch_active        resb 1
batch_chain_flag    resb 1
echo_state          resb 1
redir_append        resb 1
mem_classify        resb 1
resolved_is_bat     resb 1
dir_drv_idx         resb 1
dir_wide            resb 1
dir_paged           resb 1
dir_col_idx         resb 1
dir_line_cnt        resb 1
last_exit_code      resb 1
if_neg              resb 1
batch_goto_flag     resb 1
                    resb 1
saved_stdout_h      resw 1
args_ptr            resw 1
ext_append_ptr      resw 1
cp_src_ptr          resw 1
cp_src_h            resw 1
cp_dst_h            resw 1
dir_files_cnt       resw 1
                    resw 1
dir_bytes_sum       resd 1
conv_used_b         resd 1
conv_free_b         resd 1
conv_largest_b      resd 1
umb_used_b          resd 1
umb_free_b          resd 1
umb_largest_b       resd 1
xms_far_ptr         resd 1

COPY_BUF_SZ         equ 288

exec_pblk           resb 14
shell_dta           resb 64
redir_file_buf      resb 68
in_buf:
child_tail          resb 130
cmd_line_buf        resb 130
verb_buf            resb 68
tok1_buf            resb 74
tok2_buf            resb 74
resolved_path       resb 74
cwd_buf             resb 72
batch_goto_label    resb 32
copy_buf            resb COPY_BUF_SZ

alignb 16
shell_stack         resb 384
shell_stack_top:
