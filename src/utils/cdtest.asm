; =============================================================================
; CDTEST.COM - ATAPI + ISO-9660 + INT 2Fh CD-ROM Verification Suite
; src/utils/cdtest.asm
;
; Verifies:
;   1. INT 2Fh AX=1500h/150Ch/150Bh/150Dh CD-ROM Extension API (Drive D:)
;   2. INT 2Fh AX=1501h UMB Device Header ('JLITCD01' @ >= C800h -> 0B Low RAM!)
;   3. Character device OPEN("JLITCD01") via INT 21h AH=3Dh
;   4. INT 2Fh AX=1508h Absolute Sector Read (LBA 16 ISO-9660 PVD 'CD001')
;   5. INT 2Fh AX=1510h Device Driver READ LONG (0x80) Request Packet
;   6. DOS INT 21h ISO-9660 Directory Enumeration (D:\*.*) & Read-Only Guard
; =============================================================================

[BITS 16]
[ORG 0x0100]

%include "dos_defs.inc"

start:
    cld
    mov ax, cs
    dec ax
    mov es, ax
    mov bx, cd_stack_top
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
    mov sp, cd_stack_top

    mov dx, msg_hdr
    call print_s

    ; 1. INT 2Fh AX=1500h Installation Check
    mov ax, 0x1500
    xor bx, bx
    int 0x2F
    cmp bx, 1
    jb near .no_cd_drive
    mov [cd_drv_num], cx

    mov dx, msg_drv
    call print_s
    mov al, [cd_drv_num]
    add al, 'A'
    call putc
    mov al, ':'
    call putc
    call crlf

    ; 2. INT 2Fh AX=150Ch Version + AX=150Bh Drive Check (0xADAD)
    mov ax, 0x150C
    xor bx, bx
    int 0x2F
    cmp bx, 0x0200
    jb near .fail_api

    mov ax, 0x150B
    mov cx, [cd_drv_num]
    xor bx, bx
    int 0x2F
    cmp bx, 0xADAD
    jne near .fail_api
    test ax, ax
    jz near .fail_api

    ; 3. INT 2Fh AX=1501h Device Header in UMB (>= C800h -> 0 B Conventional RAM!)
    push cs
    pop es
    mov bx, dev_list_buf
    mov ax, 0x1501
    int 0x2F
    mov ax, [dev_list_buf + 3]      ; Driver segment
    cmp ax, 0xC800
    jb near .fail_umb

    mov dx, msg_dev
    call print_s
    mov es, [dev_list_buf + 3]
    mov si, 0x000A
    mov di, dev_open_name
    mov cx, 8
.p_dn:
    mov al, [es:si]
    mov [cs:di], al
    call putc
    inc si
    inc di
    loop .p_dn
    ; Trim trailing spaces in dev_open_name so custom /D:<NAME> opens cleanly!
    mov byte [cs:di], 0
.trim_dn:
    cmp di, dev_open_name
    jbe .dn_ok
    cmp byte [cs:di - 1], ' '
    jne .dn_ok
    dec di
    mov byte [cs:di], 0
    jmp .trim_dn
.dn_ok:
    mov dx, msg_in_umb
    call print_s

    ; Also verify character device OPEN on active CD-ROM device name works
    push cs
    pop es
    mov dx, dev_open_name
    mov ax, 0x3D00
    int 0x21
    jc near .fail_api
    mov bx, ax
    mov ah, 0x3E
    int 0x21

    ; 4. INT 2Fh AX=1508h Absolute Read of LBA 16 (Primary Volume Descriptor)
    push cs
    pop es
    mov bx, sec_buf1
    mov cx, [cd_drv_num]
    xor si, si
    mov di, 16                      ; LBA 16
    mov dx, 1                       ; 1 sector (2048 B)
    mov ax, 0x1508
    int 0x2F
    jc near .no_disc
    cmp dword [sec_buf1 + 1], 'CD00'
    jne near .fail_pvd
    cmp byte [sec_buf1 + 5], '1'
    jne near .fail_pvd

    mov dx, msg_vol
    call print_s
    mov si, sec_buf1 + 40
    mov cx, 32
.p_vol:
    lodsb
    call putc
    loop .p_vol
    call crlf

    ; 5. INT 2Fh AX=1510h Device Driver READ LONG (Command 0x80) for LBA 16
    push cs
    pop es
    mov di, req_pkt
    mov cx, 16
    xor ax, ax
    rep stosw
    mov byte [req_pkt + 0x00], 28
    mov byte [req_pkt + 0x02], 0x80         ; READ LONG
    mov byte [req_pkt + 0x0D], 0            ; HSG / LBA addressing
    mov word [req_pkt + 0x0E], sec_buf2
    mov [req_pkt + 0x10], cs
    mov word [req_pkt + 0x12], 1            ; 1 sector
    mov dword [req_pkt + 0x14], 16          ; LBA 16
    mov bx, req_pkt
    mov cx, [cd_drv_num]
    mov ax, 0x1510
    int 0x2F
    test word [req_pkt + 0x03], 0x8000
    jnz near .fail_api
    cmp dword [sec_buf2 + 1], 'CD00'
    jne near .fail_pvd

    ; 6. DOS INT 21h ISO-9660 Directory Enumeration & Read-Only Enforcement on Drive D:
    mov dx, my_dta
    mov ah, 0x1A
    int 0x21

    mov al, [cd_drv_num]
    add al, 'A'
    mov [find_spec], al
    mov [ro_spec], al

    mov dx, find_spec
    mov cx, ATTR_DIRECTORY
    mov ah, 0x4E
    int 0x21
    jc near .fail_iso

    mov dx, msg_first
    call print_s
    mov si, my_dta + 0x1E
.p_fn:
    lodsb
    test al, al
    jz .fn_done
    call putc
    jmp .p_fn
.fn_done:
    call crlf

    ; Attempt CREATE on read-only CD-ROM -> MUST fail with CF=1!
    mov dx, ro_spec
    xor cx, cx
    mov ah, 0x3C
    int 0x21
    jnc near .fail_ro

    mov dx, msg_pass
    call print_s
    mov ax, 0x4C00
    int 0x21

.no_cd_drive:
    mov dx, msg_err_nodrv
    jmp .err_out
.no_disc:
    mov dx, msg_err_nodisc
    jmp .err_out
.fail_umb:
    mov dx, msg_err_umb
    jmp .err_out
.fail_pvd:
    mov dx, msg_err_pvd
    jmp .err_out
.fail_iso:
    mov dx, msg_err_iso
    jmp .err_out
.fail_ro:
    mov dx, msg_err_ro
    jmp .err_out
.fail_api:
    mov dx, msg_err_api
.err_out:
    call print_s
    mov ax, 0x4C01
    int 0x21

print_s:
    mov ah, 0x09
    int 0x21
    ret

putc:
    push ax
    push dx
    mov dl, al
    mov ah, 0x02
    int 0x21
    pop dx
    pop ax
    ret

crlf:
    mov al, 13
    call putc
    mov al, 10
    call putc
    ret

msg_hdr         db 13, 10, '=== JLITDOS ATAPI + ISO-9660 CD-ROM Diagnostic ===', 13, 10, '$'
msg_drv         db '  CD-ROM Drive    : $'
msg_dev         db '  UMB Device      : $'
msg_in_umb      db ' (Loaded High in UMB -> 0B Conventional RAM!)', 13, 10, '$'
msg_vol         db '  ISO-9660 Vol ID : $'
msg_first       db '  First Root Entry: $'
msg_pass        db '  [OK] ATAPI PIO + ISO-9660 + INT 2Fh AX=15xxh Verified 100%!', 13, 10, '$'

msg_err_nodrv   db '  [ERR] No ATAPI CD-ROM drive registered (load JLITCD.SYS)!', 13, 10, '$'
msg_err_nodisc  db '  [ERR] No ISO-9660 CD-ROM disc inserted in drive!', 13, 10, '$'
msg_err_umb     db '  [ERR] JLITCD.SYS was not loaded in Upper Memory!', 13, 10, '$'
msg_err_pvd     db '  [ERR] Sector 16 does not contain valid CD001 PVD!', 13, 10, '$'
msg_err_iso     db '  [ERR] INT 21h FINDFIRST failed on D:\*.*!', 13, 10, '$'
msg_err_ro      db '  [ERR] Read-only guard failed on D:\!', 13, 10, '$'
msg_err_api     db '  [ERR] INT 2Fh AH=15h CD-ROM API check failed!', 13, 10, '$'

dev_open_name   db 'JLITCD01', 0, 0
find_spec       db 'D:\*.*', 0
ro_spec         db 'D:\ROTEST.TMP', 0

cd_drv_num      dw 3
dev_list_buf    times 10 db 0
req_pkt         times 32 db 0
my_dta          times 64 db 0

section .bss
alignb 16
sec_buf1        resb 2048
sec_buf2        resb 2048
cd_stack        resb 512
cd_stack_top:
