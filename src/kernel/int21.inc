; =============================================================================
; JLITDOS MS-DOS 6.22 Compatible INT 21h / INT 2Fh / MCB / EXEC Engine
; src/kernel/int21.inc (Runs in HMA at FFFF:xxxx, Zero Conventional RAM!)
; =============================================================================

; Saved caller register frame on user's stack during INT 21h (32-bit upper-word safe!):
;   push es (+30), push ds (+28), push edi (+24), push esi (+20),
;   push edx (+16), push ecx (+12), push ebx (+8), push eax (+4), push ebp (+0)
;   [BP + 32] = IP, [BP + 34] = CS, [BP + 36] = FLAGS
%define FR_BP       0
%define FR_AX       4
%define FR_BX       8
%define FR_CX       12
%define FR_DX       16
%define FR_SI       20
%define FR_DI       24
%define FR_DS       28
%define FR_ES       30
%define FR_IP       32
%define FR_CS       34
%define FR_FLAGS    36

; =============================================================================
; Console & Serial Mirror Helpers
; =============================================================================
con_init_serial:
    ; Probe COM1 (0x3F8) for a Microsoft Serial Mouse (1200 7N1, RTS toggle -> 'M')
    ; BEFORE enabling 115200 8N1 serial console mirroring! If a Serial Mouse is
    ; attached to COM1, mark LS_COM1_IS_MOUSE=1 so mouse
    ; movement never injects phantom console keystrokes and JLITMOUS.SYS claims IRQ4!
    push ax
    push bx
    push cx
    push dx
    push ds

    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov byte [ds:LS_COM1_IS_MOUSE], 0

    mov dx, 0x3FD
    in al, dx
    cmp al, 0xFF
    je .done

    ; Disable COM1 interrupts & drop DTR/RTS low to power-reset serial mouse
    mov dx, 0x3F9
    xor al, al
    out dx, al
    mov dx, 0x3FC
    xor al, al
    out dx, al

    ; Set 1200 baud (divisor 96 = 0x0060), 7N1 (LCR = 0x02)
    mov dx, 0x3FB
    mov al, 0x80
    out dx, al
    mov dx, 0x3F8
    mov al, 0x60
    out dx, al
    mov dx, 0x3F9
    xor al, al
    out dx, al
    mov dx, 0x3FB
    mov al, 0x02
    out dx, al
    mov dx, 0x3FA
    mov al, 0x07                ; Reset & clear FIFOs
    out dx, al

    ; Hold RTS low ~4 ms (4000 ISA port reads) & flush stale RX byte
    mov dx, 0x3FD
    mov cx, 4000
.hold_low:
    in al, dx
    loop .hold_low
    mov dx, 0x3F8
    in al, dx

    ; Raise DTR | RTS (0x03) and listen up to ~25 ms for 'M' (0x4D) signature!
    mov dx, 0x3FC
    mov al, 0x03
    out dx, al
    mov cx, 28000
.wait_sig:
    mov dx, 0x3FD
    in al, dx
    test al, 0x01
    jz .next_sig
    mov dx, 0x3F8
    in al, dx
    and al, 0x7F
    cmp al, 'M'
    je .found_serial_mouse
.next_sig:
    loop .wait_sig

    ; No Serial Mouse on COM1 -> Initialize COM1 115200 8N1 for headless telemetry/I/O
    mov dx, 0x3F9
    xor al, al
    out dx, al
    mov dx, 0x3FB
    mov al, 0x80
    out dx, al
    mov dx, 0x3F8
    mov al, 0x01
    out dx, al
    mov dx, 0x3F9
    xor al, al
    out dx, al
    mov dx, 0x3FB
    mov al, 0x03
    out dx, al
    mov dx, 0x3FA
    mov al, 0xC7
    out dx, al
    mov dx, 0x3FC
    mov al, 0x0B
    out dx, al
    jmp .done

.found_serial_mouse:
    mov byte [ds:LS_COM1_IS_MOUSE], 1

.done:
    pop ds
    pop dx
    pop cx
    pop bx
    pop ax
    ret

stdout_putc:
    ; Writes AL to STDOUT (handle 1): fast path con_putc if CON, discard if NUL, else disk SFT write!
    push bx
    push si
    push es
    mov bx, 1
    call jft_get_sft_off
    jc .direct_con
    mov es, [cs:sft_seg]
    test word [es:si + SFT_MODE], 0x8000
    jnz .chk_char_id
    ; Redirected to a disk file! Write 1 byte from CS:stdout_tmp_ch
    push ax
    push cx
    push dx
    push ds
    mov [cs:stdout_tmp_ch], al
    push cs
    pop ds
    mov dx, stdout_tmp_ch
    mov cx, 1
    call fat_sft_write
    pop ds
    pop dx
    pop cx
    pop ax
.discard_out:
    pop es
    pop si
    pop bx
    ret
.chk_char_id:
    cmp byte [es:si + SFT_DEV_ID], 3    ; NUL or non-console char device -> discard!
    jae .discard_out
.direct_con:
    pop es
    pop si
    pop bx
    call con_putc
    ret
stdout_tmp_ch db 0

con_putc:
    ; Outputs AL to BIOS TTY (INT 10h AH=0Eh) AND mirrors to COM1 (when not a Serial Mouse!)
    push ax
    push bx
    push dx
    mov ah, 0x0E
    mov bx, 0x0007
    call LOW_STUB_SEG:LS_CALL_INT10
    pop dx
    pop bx
    pop ax
    ; Skip COM1 mirror if a Serial Mouse owns COM1
    push ax
    push cx
    push dx
    push ds
    mov cx, LOW_STUB_SEG
    mov ds, cx
    cmp byte [ds:LS_COM1_IS_MOUSE], 0
    jne .no_ser
    mov ah, al
    mov dx, 0x3FD
    in al, dx
    cmp al, 0xFF
    je .no_ser
    mov cx, 2000
.wait_tx:
    in al, dx
    test al, 0x20
    jnz .send_tx
    loop .wait_tx
    jmp .no_ser
.send_tx:
    mov dx, 0x3F8
    mov al, ah
    out dx, al
.no_ser:
    pop ds
    pop dx
    pop cx
    pop ax
    ret

con_check_key:
    ; Returns ZF=0 (key ready) or ZF=1 (no key)
    ; Checks buffered second scan-code byte, BIOS keyboard (INT 16h AH=01h), and COM1 RX!
    cmp byte [cs:pending_ext_key], 0
    jne .ready
    mov ah, 0x01
    call LOW_STUB_SEG:LS_CALL_INT16
    jnz .ready
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    cmp byte [ds:LS_COM1_IS_MOUSE], 0
    pop ds
    jne .none
    push dx
    mov dx, 0x3FD
    in al, dx
    pop dx
    cmp al, 0xFF
    je .none
    test al, 0x01
    jnz .ready
.none:
    xor al, al                  ; ZF = 1
    ret
.ready:
    or al, 1                    ; ZF = 0
    ret

con_getc:
    ; Blocking read of 1 character -> AL (handles extended BIOS keys & COM1 RX)
    cmp byte [cs:pending_ext_key], 0
    je .poll
    mov al, [cs:pending_ext_key]
    mov byte [cs:pending_ext_key], 0
    ret
.poll:
    mov ah, 0x01
    call LOW_STUB_SEG:LS_CALL_INT16
    jnz .from_bios
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    cmp byte [ds:LS_COM1_IS_MOUSE], 0
    pop ds
    jne .idle
    mov dx, 0x3FD
    in al, dx
    cmp al, 0xFF
    je .idle
    test al, 0x01
    jnz .from_ser
.idle:
    int 0x28                    ; DOS Idle hook
    jmp .poll
.from_bios:
    xor ah, ah
    call LOW_STUB_SEG:LS_CALL_INT16
    test al, al
    jnz .got
    mov [cs:pending_ext_key], ah
    xor al, al
.got:
    ret
.from_ser:
    mov dx, 0x3F8
    in al, dx
    cmp al, 0x0A                ; Map lone LF from unix pipes to CR
    jne .got
    mov al, 0x0D
    ret

con_print_cstr_cs:
    ; Prints NUL-terminated string at CS:SI
    push ax
    push si
.lp:
    mov al, [cs:si]
    test al, al
    jz .out
    call con_putc
    inc si
    jmp .lp
.out:
    pop si
    pop ax
    ret

; =============================================================================
; MCB Memory Manager (Conventional RAM + UMBs, exact MS-DOS 6.22 semantics!)
; =============================================================================
mcb_init_chains:
    pushad
    push ds
    push es

    ; Query BIOS Conventional Memory size in KB via INT 12h (e.g. 639 or 640 KB)
    call LOW_STUB_SEG:LS_CALL_INT12 ; AX = KB (e.g. 639 -> 0x9FC0, 640 -> 0xA000)
    shl ax, 6                   ; Convert KB to paragraphs (64 paras/KB)
    cmp ax, 0x8000
    jae .top_ok
    mov ax, 0x9FC0
.top_ok:
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov [ds:LS_TOP_CONV_SEG], ax
    dec ax
    mov [ds:LS_BRIDGE_MCB_SEG], ax      ; Reserve 1 top paragraph for 'SC' UMB bridge MCB!

    ; 1. System MCB #0 at 0060:0000 owning Low Stub (0061..00BF = 0x5F paras = 1,520 B)
    mov cx, SYS_MCB_SEG
    mov es, cx
    mov byte [es:MCB_TYPE], MCB_SIG_CONT
    mov word [es:MCB_OWNER], MCB_OWNER_DOS
    mov word [es:MCB_SIZE], LOW_STUB_PARAS
    mov dword [es:MCB_NAME], 'SD  '
    mov dword [es:MCB_NAME + 4], '    '

    ; 2. Primary Free Conventional RAM MCB at 00C0:0000 .. BRIDGE_MCB_SEG - 1!
    ;    Size = BRIDGE_MCB_SEG - FIRST_USER_MCB_SEG - 1
    ;    (e.g. 0x9FBF - 0x00C0 - 1 = 0x9EFE paras = 651,232 bytes = 636.0 KB FREE!!)
    mov cx, FIRST_USER_MCB_SEG
    mov es, cx
    mov byte [es:MCB_TYPE], MCB_SIG_END ; Unlinked by default ('Z')
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    mov dx, [ds:LS_BRIDGE_MCB_SEG]
    sub dx, FIRST_USER_MCB_SEG
    dec dx
    mov word [es:MCB_SIZE], dx
    mov dword [es:MCB_NAME], 0
    mov dword [es:MCB_NAME + 4], 0

    mov byte [ds:LS_ALLOC_STRAT], ALLOC_FIRST_FIT
    mov byte [ds:LS_UMB_LINK_STATE], 0

    pop es
    pop ds
    popad
    ret

; Sets UMB link state (AL = 0 unlink, AL = 1 link)
mcb_set_umb_link:
    push ax
    push bx
    push cx
    push ds
    push es
    mov bx, LOW_STUB_SEG
    mov ds, bx
    cmp word [ds:LS_FIRST_UMB_SEG], 0
    je .done                    ; Cannot link if no UMBs exist
    and al, 1
    mov [ds:LS_UMB_LINK_STATE], al

    ; Walk conventional MCBs starting at SYS_MCB_SEG to find the MCB right before LS_BRIDGE_MCB_SEG
    mov bx, SYS_MCB_SEG
.walk:
    mov es, bx
    mov cx, [es:MCB_SIZE]
    inc cx
    add cx, bx                  ; Next MCB segment
    cmp cx, [ds:LS_BRIDGE_MCB_SEG]
    je .found_last_conv
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .found_last_conv
    mov bx, cx
    jmp .walk

.found_last_conv:
    cmp al, 1
    je .do_link
    mov byte [es:MCB_TYPE], MCB_SIG_END
    jmp .done
.do_link:
    mov byte [es:MCB_TYPE], MCB_SIG_CONT
.done:
    pop es
    pop ds
    pop cx
    pop bx
    pop ax
    ret

; Validates that AX is a genuine user-manageable MCB segment in Conventional or UMB chain
; (Rejects SYS_MCB_SEG, LS_BRIDGE_MCB_SEG, and unaligned/forged pointers).
; Out: CF=0 if valid, CF=1 if invalid.
mcb_validate_seg:
    push bx
    push cx
    push ds
    push es
    mov bx, LOW_STUB_SEG
    mov ds, bx
    cmp ax, SYS_MCB_SEG
    jbe .bad
    cmp ax, [ds:LS_BRIDGE_MCB_SEG]
    je .bad

    ; 1. Search Conventional MCB chain
    mov bx, SYS_MCB_SEG
.v_conv:
    cmp bx, [ds:LS_BRIDGE_MCB_SEG]
    jae .v_try_umb
    cmp ax, bx
    je .valid
    mov es, bx
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .v_try_umb
    mov cx, [es:MCB_SIZE]
    inc cx
    add bx, cx
    jc .v_try_umb
    jmp .v_conv

.v_try_umb:
    mov bx, [ds:LS_FIRST_UMB_SEG]
    test bx, bx
    jz .bad
.v_umb:
    cmp bx, 0xF000
    jae .bad
    cmp ax, bx
    je .valid
    mov es, bx
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .bad
    mov cx, [es:MCB_SIZE]
    inc cx
    add bx, cx
    jc .bad
    jmp .v_umb

.valid:
    pop es
    pop ds
    pop cx
    pop bx
    clc
    ret
.bad:
    pop es
    pop ds
    pop cx
    pop bx
    stc
    ret

; Coalesces adjacent free MCBs starting from segment AX (stops at 'Z' or bridge)
mcb_coalesce_from:
    push ax
    push bx
    push cx
    push dx
    push ds
    push es
    mov bx, LOW_STUB_SEG
    mov ds, bx
.lp:
    mov es, ax
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .done
    mov bx, [es:MCB_SIZE]
    inc bx
    add bx, ax                  ; BX = next MCB
    cmp bx, [ds:LS_BRIDGE_MCB_SEG]
    je .done
    cmp word [es:MCB_OWNER], MCB_OWNER_FREE
    jne .adv
    push es
    mov es, bx
    cmp word [es:MCB_OWNER], MCB_OWNER_FREE
    mov cl, [es:MCB_TYPE]
    mov dx, [es:MCB_SIZE]
    pop es
    jne .adv
    ; Merge BX into AX!
    inc dx
    add [es:MCB_SIZE], dx
    mov [es:MCB_TYPE], cl
    jmp .lp                     ; Re-check merged block with its new neighbor
.adv:
    mov ax, bx
    jmp .lp
.done:
    pop es
    pop ds
    pop dx
    pop cx
    pop bx
    pop ax
    ret

mcb_coalesce_umbs:
    push ax
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ax, [ds:LS_FIRST_UMB_SEG]
    test ax, ax
    jz .out
    call mcb_coalesce_from
.out:
    pop ds
    pop ax
    ret

mcb_coalesce_all:
    push ax
    mov ax, SYS_MCB_SEG
    call mcb_coalesce_from
    call mcb_coalesce_umbs
    pop ax
    ret

; Allocates CX paragraphs from a single chain starting at segment SI (stops before DI_LIMIT)
; Strategy in BL (0=first, 1=best, 2=last), Owner in DX
; Out: CF=0 -> AX = allocated payload segment (MCB + 1)
;      CF=1 -> BX = largest free block in this chain
mcb_alloc_in_chain:
    push si
    push di
    push bp
    push es

    mov ax, si
    call mcb_coalesce_from

    xor bp, bp                  ; BP = chosen MCB segment (0 = none)
    mov word [cs:alloc_best_sz], 0xFFFF
    mov word [cs:alloc_max_free], 0

.scan:
    cmp si, di
    jae .finish_scan
    mov es, si
    cmp word [es:MCB_OWNER], MCB_OWNER_FREE
    jne .next_mcb
    mov ax, [es:MCB_SIZE]
    cmp ax, [cs:alloc_max_free]
    jbe .chk_fit
    mov [cs:alloc_max_free], ax
.chk_fit:
    cmp ax, cx
    jb .next_mcb

    ; Block fits! Apply strategy BL & 3:
    mov bh, bl
    and bh, 3
    cmp bh, ALLOC_FIRST_FIT
    je .pick_immediately
    cmp bh, ALLOC_LAST_FIT
    je .pick_candidate
    ; Best fit:
    cmp ax, [cs:alloc_best_sz]
    jae .next_mcb
    mov [cs:alloc_best_sz], ax
.pick_candidate:
    mov bp, si
    jmp .next_mcb

.pick_immediately:
    mov bp, si
    jmp .finish_scan

.next_mcb:
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .finish_scan
    mov ax, [es:MCB_SIZE]
    inc ax
    add si, ax
    jmp .scan

.finish_scan:
    test bp, bp
    jz .no_fit

    ; Split MCB at BP if [BP:MCB_SIZE] > CX + 1
    mov es, bp
    mov ax, [es:MCB_SIZE]
    mov bh, [es:MCB_TYPE]
    sub ax, cx
    cmp ax, 2                   ; At least 1 header + 1 payload para for remainder?
    jb .take_whole

    ; Create remainder free MCB at BP + 1 + CX
    dec ax                      ; Remainder payload paragraphs
    mov [es:MCB_SIZE], cx
    mov byte [es:MCB_TYPE], MCB_SIG_CONT
    mov [es:MCB_OWNER], dx

    mov si, bp
    inc si
    add si, cx
    mov es, si
    mov [es:MCB_TYPE], bh
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    mov [es:MCB_SIZE], ax
    mov dword [es:MCB_NAME], 0
    mov dword [es:MCB_NAME + 4], 0
    jmp .ok_ret

.take_whole:
    mov [es:MCB_OWNER], dx

.ok_ret:
    mov ax, bp
    inc ax                      ; Return payload segment (MCB + 1)
    pop es
    pop bp
    pop di
    pop si
    clc
    ret

.no_fit:
    mov bx, [cs:alloc_max_free]
    pop es
    pop bp
    pop di
    pop si
    stc
    ret

; Direct UMB allocator for Kernel/XMS/DeviceHigh: CX=paras, DX=owner -> AX=seg (or CF=1, DX=max)
umb_raw_alloc:
    push bx
    push si
    push di
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov si, [ds:LS_FIRST_UMB_SEG]
    test si, si
    jz .none
    mov di, 0xF000
    mov bl, ALLOC_FIRST_FIT
    call mcb_alloc_in_chain
    jc .fail
    mov dx, cx
    pop ds
    pop di
    pop si
    pop bx
    clc
    ret
.fail:
    mov dx, bx
    pop ds
    pop di
    pop si
    pop bx
    stc
    ret
.none:
    xor dx, dx
    pop ds
    pop di
    pop si
    pop bx
    stc
    ret

; Kernel system table allocator: UMB first, Conventional RAM fallback
alloc_sys_umb_or_low:
    call umb_raw_alloc
    jnc .ok
    push bx
    push si
    push di
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov si, SYS_MCB_SEG
    mov di, [ds:LS_BRIDGE_MCB_SEG]
    mov bl, ALLOC_FIRST_FIT
    call mcb_alloc_in_chain
    pop ds
    pop di
    pop si
    pop bx
.ok:
    ret

; Full DOS INT 21h AH=48h Allocator (respects LS_ALLOC_STRAT & LS_UMB_LINK_STATE!)
; In: CX = paras, DX = owner PSP -> Out: CF=0, AX=seg; CF=1, BX=max_free
dos_alloc_mem:
    push si
    push di
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov bl, [ds:LS_ALLOC_STRAT]

    ; Check if High-Only (0x40), High-First (0x80), or Last-Fit (0x02) when UMBs are linked!
    cmp byte [ds:LS_UMB_LINK_STATE], 0
    je .low_only
    test bl, (ALLOC_HIGH_ONLY | ALLOC_HIGH_FIRST)
    jnz .try_umb_first
    mov bh, bl
    and bh, 3
    cmp bh, ALLOC_LAST_FIT
    jne .low_or_umb

.try_umb_first:
    ; Try UMB chain first!
    mov word [cs:tmp_umb_max], 0
    mov si, [ds:LS_FIRST_UMB_SEG]
    test si, si
    jz .after_high_try
    mov di, 0xF000
    push bx
    call mcb_alloc_in_chain
    jnc .high_ok
    mov [cs:tmp_umb_max], bx
    pop bx
    jmp .after_high_try
.high_ok:
    add sp, 2
    pop ds
    pop di
    pop si
    clc
    ret

.after_high_try:
    test bl, ALLOC_HIGH_ONLY
    jz .low_only_merge_max
    mov bx, [cs:tmp_umb_max]
    pop ds
    pop di
    pop si
    stc
    ret

.low_only_merge_max:
    mov si, SYS_MCB_SEG
    mov di, [ds:LS_BRIDGE_MCB_SEG]
    call mcb_alloc_in_chain
    jnc .ret_ok
    cmp bx, [cs:tmp_umb_max]
    jae .ret_err
    mov bx, [cs:tmp_umb_max]
    jmp .ret_err

.low_or_umb:
    ; Low first, then UMB if UMBs are linked!
    mov si, SYS_MCB_SEG
    mov di, [ds:LS_BRIDGE_MCB_SEG]
    push bx
    call mcb_alloc_in_chain
    jnc .high_ok
    mov [cs:tmp_umb_max], bx
    pop bx
    mov si, [ds:LS_FIRST_UMB_SEG]
    test si, si
    jz .ret_umb_max
    mov di, 0xF000
    call mcb_alloc_in_chain
    jnc .ret_ok
    cmp bx, [cs:tmp_umb_max]
    jae .ret_err
.ret_umb_max:
    mov bx, [cs:tmp_umb_max]
    jmp .ret_err

.low_only:
    mov si, SYS_MCB_SEG
    mov di, [ds:LS_BRIDGE_MCB_SEG]
    call mcb_alloc_in_chain
    jc .ret_err

.ret_ok:
    pop ds
    pop di
    pop si
    clc
    ret
.ret_err:
    pop ds
    pop di
    pop si
    stc
    ret

; Frees all MCBs (Conventional & UMB) owned by PSP segment DX
mcb_free_by_owner:
    push ax
    push bx
    push ds
    push es
    mov ax, LOW_STUB_SEG
    mov ds, ax

    ; 1. Conventional chain
    mov bx, SYS_MCB_SEG
.c_lp:
    cmp bx, [ds:LS_BRIDGE_MCB_SEG]
    jae .u_start
    mov es, bx
    cmp [es:MCB_OWNER], dx
    jne .c_nx
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    mov dword [es:MCB_NAME], 0
    mov dword [es:MCB_NAME + 4], 0
.c_nx:
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .u_start
    mov ax, [es:MCB_SIZE]
    inc ax
    add bx, ax
    jmp .c_lp

.u_start:
    mov bx, [ds:LS_FIRST_UMB_SEG]
    test bx, bx
    jz .coalesce
.u_lp:
    mov es, bx
    cmp [es:MCB_OWNER], dx
    jne .u_nx
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    mov dword [es:MCB_NAME], 0
    mov dword [es:MCB_NAME + 4], 0
.u_nx:
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .coalesce
    mov ax, [es:MCB_SIZE]
    inc ax
    add bx, ax
    jmp .u_lp

.coalesce:
    call mcb_coalesce_all
    pop es
    pop ds
    pop bx
    pop ax
    ret

; =============================================================================
; Process Handle Table (JFT inside PSP+0x18) <-> Global SFT Helpers
; =============================================================================
psp_init_jft:
    ; ES = PSP segment
    push ax
    push cx
    push di
    mov di, 0x0018
    mov cx, 20
    mov al, 0xFF
    rep stosb
    ; Standard handles 0,1,2 -> SFT 0 (CON), 3 -> SFT 1 (AUX), 4 -> SFT 2 (PRN)
    mov byte [es:0x0018 + 0], 0
    mov byte [es:0x0018 + 1], 0
    mov byte [es:0x0018 + 2], 0
    mov byte [es:0x0018 + 3], 1
    mov byte [es:0x0018 + 4], 2
    mov word [es:0x0032], 20
    mov word [es:0x0034], 0x0018
    mov [es:0x0036], es
    pop di
    pop cx
    pop ax
    ret

jft_get_sft_off:
    ; BX = user handle -> Out: CF=0, SI = byte offset in [sft_seg] (index * 32); CF=1 bad handle
    cmp bx, 20
    jae .bad
    push ds
    push ax
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ds, [ds:LS_CUR_PSP]
    mov al, [ds:0x0018 + bx]
    cmp al, 0xFF
    je .bad_pop
    cmp al, MAX_SFT_ENTRIES
    jae .bad_pop
    movzx si, al
    shl si, 5                   ; * 32
    pop ax
    pop ds
    clc
    ret
.bad_pop:
    pop ax
    pop ds
.bad:
    stc
    ret

jft_alloc_handle:
    ; Allocates free user handle (0..19) & free SFT slot (4..MAX_SFT_ENTRIES-1)
    ; Out: CF=0 -> BX = handle, SI = SFT byte offset, AL = SFT index
    push cx
    push di
    push ds
    push es
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ds, [ds:LS_CUR_PSP]
    xor bx, bx
.find_jft:
    cmp bx, 20
    jae .full
    cmp byte [ds:0x0018 + bx], 0xFF
    je .got_jft
    inc bx
    jmp .find_jft

.got_jft:
    mov es, [cs:sft_seg]
    mov cx, 4                   ; Slots 0..3 reserved for CON/AUX/PRN/NUL; top slot reserved for EXEC
.find_sft:
    cmp cx, (MAX_SFT_ENTRIES - 1)
    jae .full
    mov si, cx
    shl si, 5
    cmp word [es:si + SFT_REF_COUNT], 0
    je .got_sft
    inc cx
    jmp .find_sft

.got_sft:
    ; Zero SFT slot
    push di
    push cx
    mov di, si
    mov cx, 16
    xor ax, ax
    rep stosw
    pop cx
    pop di
    mov word [es:si + SFT_REF_COUNT], 1
    mov [ds:0x0018 + bx], cl
    mov al, cl
    pop es
    pop ds
    pop di
    pop cx
    clc
    ret

.full:
    pop es
    pop ds
    pop di
    pop cx
    stc
    ret

sft_close_handle:
    ; BX = user handle in LS_CUR_PSP
    cmp bx, 20
    jae .bad
    push ax
    push si
    push ds
    push es
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ds, [ds:LS_CUR_PSP]
    mov al, [ds:0x0018 + bx]
    cmp al, 0xFF
    je .bad_p
    mov byte [ds:0x0018 + bx], 0xFF
    movzx si, al
    shl si, 5
    mov es, [cs:sft_seg]
    cmp word [es:si + SFT_REF_COUNT], 0
    je .ok_p
    cmp word [es:si + SFT_REF_COUNT], 1
    ja .dec_only
    call fat_sft_commit_dir
.dec_only:
    dec word [es:si + SFT_REF_COUNT]
.ok_p:
    pop es
    pop ds
    pop si
    pop ax
    clc
    ret
.bad_p:
    pop es
    pop ds
    pop si
    pop ax
.bad:
    stc
    ret

psp_close_all_handles:
    ; Closes handles 5..19 (and any redirected 0..4 >= SFT 4) for LS_CUR_PSP
    push bx
    mov bx, 0
.lp:
    push ds
    push ax
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ds, [ds:LS_CUR_PSP]
    mov al, [ds:0x0018 + bx]
    pop ax
    pop ds
    cmp bx, 5
    jae .do_cls
    ; For 0..4, only close if redirected to a disk/extra SFT (>=4)
    push ds
    push ax
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ds, [ds:LS_CUR_PSP]
    cmp byte [ds:0x0018 + bx], 4
    pop ax
    pop ds
    jb .nx
.do_cls:
    call sft_close_handle
.nx:
    inc bx
    cmp bx, 20
    jb .lp
    pop bx
    ret

; =============================================================================
; INT 20h / INT 27h / INT 28h / INT 29h / INT 23h / INT 24h / INT 2Fh Handlers
; =============================================================================
hma_int28_handler:
    iret

hma_int23_default:
    clc
    iret

hma_int24_default:
    mov al, 3                   ; Fail system call cleanly (no hang)
    iret

hma_int29_handler:
    call con_putc
    iret

hma_int20_handler:
    xor ax, ax                  ; Equivalent to INT 21h AH=00h
    jmp hma_int21_handler

hma_int27_handler:
    ; DX = byte offset in CS to keep resident -> convert to paragraphs (overflow-safe for DX >= 0xFFF1!)
    add dx, 15
    rcr dx, 1
    shr dx, 3
    mov ax, 0x3100
    jmp hma_int21_handler

; --- INT 25h / INT 26h Absolute Disk Read & Write (Returns via RETF with FLAGS on stack!) ---
hma_int25_handler:
    mov byte [cs:abs_rw_is_write], 0
    jmp short hma_int25_26_common
hma_int26_handler:
    mov byte [cs:abs_rw_is_write], 1

hma_int25_26_common:
    pushad
    push ds
    push es
    cld
    mov bp, sp
    ; Select target FAT volume AL (0=A:, 2=C:; reject D: CD-ROM)
    cmp al, 3
    je .abs_bad_unit
    call fat_select_volume
    jc .abs_bad_unit

    cmp cx, 0xFFFF
    je .abs_ext_pkt
    movzx eax, dx               ; 16-bit relative sector
    mov di, bx                  ; DS:DI = transfer buffer
    mov dx, ds
    jmp .abs_chk_bounds

.abs_ext_pkt:
    ; DOS 4.0+ >32 MB packet at DS:BX: +0 dword sector, +4 word count, +6 far ptr buffer
    mov eax, [ds:bx + 0]
    mov cx,  [ds:bx + 4]
    mov di,  [ds:bx + 6]
    mov dx,  [ds:bx + 8]

.abs_chk_bounds:
    jcxz .abs_ok
    cmp eax, [cs:bpb_total_secs]
    jae .abs_sec_nf
    mov ebx, [cs:bpb_total_secs]
    sub ebx, eax
    movzx esi, cx
    cmp esi, ebx
    ja .abs_sec_nf

    add eax, [cs:part_lba_start]
    cmp byte [cs:abs_rw_is_write], 0
    je .abs_loop
    call fat_flush_cache
    mov word [cs:cached_fat_idx], 0xFFFF

.abs_loop:
    ; Normalize DX:DI -> ES:BX so single-sector I/O never wraps 64 KB
    mov bx, di
    shr bx, 4
    add dx, bx
    and di, 0x000F
    mov es, dx
    mov bx, di
    cmp byte [cs:abs_rw_is_write], 0
    jne .abs_do_wr
    call disk_read_sector
    jc .abs_io_fail
    jmp short .abs_next
.abs_do_wr:
    call disk_write_sector
    jc .abs_io_fail
.abs_next:
    add dx, 0x0020              ; +512 bytes (32 paragraphs)
    inc eax
    loop .abs_loop

.abs_ok:
    pop es
    pop ds
    popad
    clc
    retf                        ; Leave original FLAGS word on caller stack!

.abs_bad_unit:
    mov word [ss:bp + 4 + 28], 0x0201
    jmp short .abs_err_out
.abs_sec_nf:
    mov word [ss:bp + 4 + 28], 0x0408
    jmp short .abs_err_out
.abs_io_fail:
    mov word [ss:bp + 4 + 28], 0x0402
.abs_err_out:
    pop es
    pop ds
    popad
    stc
    retf
abs_rw_is_write db 0

; --- INT 2Fh Multiplex Interrupt (CD-ROM 15xxh, XMS 3.0, DPMI 0.9, HMA, Idle) ---
hma_int2f_handler:
    cmp ah, 0x15
    je near iso_int2f_15_handler
    cmp ax, 0x4300
    je .xms_chk
    cmp ax, 0x4310
    je .xms_ent
    cmp ax, 0x1687
    je .dpmi_chk
    cmp ax, 0x1680
    je .idle_slice
    cmp ax, 0x4A01
    je .hma_query
    cmp ax, 0x4A02
    je .hma_alloc
    iret

.xms_chk:
    mov al, 0x80                ; XMS 3.0 installed!
    iret

.xms_ent:
    mov bx, LOW_STUB_SEG
    mov es, bx
    mov bx, LS_XMS_ENTRY_OFF    ; 0061:0100
    iret

.dpmi_chk:
    push ax
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov al, [ds:LS_DPMI_ENABLED]        ; 0=OFF, 1=ON, 2=AUTO
    pop ds
    test al, al
    jz .dpmi_off
    cmp al, 2
    jne .dpmi_adv
    cmp byte [cs:dpmi_auto_suppress], 0
    jne .dpmi_off                       ; AUTO: self-extending EXE active -> bare-metal XMS!
.dpmi_adv:
    pop ax
    xor ax, ax                  ; 0000h = DPMI installed!
    mov bx, 0x0001              ; Bit 0 = 32-bit programs supported!
    mov cl, 0x04                ; 80486+ processor
    mov dx, 0x005A              ; DPMI v0.90 (DH=0, DL=90)
    xor si, si                  ; 0 paragraphs of conventional private data needed!
    mov di, LOW_STUB_SEG
    mov es, di
    mov di, LS_DPMI_SWITCH_OFF  ; 0061:0120 mode-switch entry point!
    iret
.dpmi_off:
    pop ax
    iret

.idle_slice:
    xor al, al
    iret

.hma_query:
    ; Return free HMA bytes in BX and pointer FFFF:DI
    mov di, [cs:hma_free_ptr]
    mov bx, 0xFFF0
    sub bx, di
    jae .hq_ok
    xor bx, bx
    mov di, 0xFFFF
.hq_ok:
    mov ax, HMA_SEG
    mov es, ax
    iret

.hma_alloc:
    ; BX = bytes requested in HMA -> ES:DI
    mov di, [cs:hma_free_ptr]
    mov ax, 0xFFF0
    sub ax, di
    cmp ax, bx
    jb .ha_fail
    add bx, 15
    and bx, 0xFFF0
    add [cs:hma_free_ptr], bx
    mov ax, HMA_SEG
    mov es, ax
    iret
.ha_fail:
    mov di, 0xFFFF
    mov ax, di
    mov es, ax
    xor bx, bx
    iret

; =============================================================================
; Main MS-DOS 6.22 INT 21h Dispatcher
; =============================================================================
hma_int21_handler:
    ; Switch to dedicated <1 MB UMB INT 21h stack (fat_buf_seg:0B00..0FE0, 1,248 B)
    ; so callers with tiny stacks (e.g. DOS/4GW stub ~140 B calling AX=4B03h) never
    ; overflow! Only 6 bytes (CPU IRET frame) stay on the caller's stack.
    cli
    cld
    mov [cs:i21_tmp_ax], ax
    mov ax, [cs:fat_buf_seg]
    test ax, ax
    jz .no_kstk
    mov [cs:i21_tmp_ss], ss
    cmp [cs:i21_tmp_ss], ax
    je .no_kstk
    cmp word [cs:i21_kstack_top], 0x0BC0
    jb .no_kstk

    mov [cs:i21_tmp_sp], sp
    mov [cs:i21_tmp_ds], ds
    mov [cs:i21_tmp_si], si
    mov ss, ax
    mov sp, [cs:i21_kstack_top]
    push word [cs:i21_tmp_ss]       ; [bp + 40] = caller SS
    push word [cs:i21_tmp_sp]       ; [bp + 38] = caller SP (points to IP, CS, FLAGS)
    mov ds, [cs:i21_tmp_ss]
    mov si, [cs:i21_tmp_sp]
    push word [ds:si + 4]           ; [bp + 36] = copy of FLAGS
    push word [ds:si + 2]           ; [bp + 34] = copy of CS
    push word [ds:si + 0]           ; [bp + 32] = copy of IP
    mov si, [cs:i21_tmp_si]
    mov ds, [cs:i21_tmp_ds]
.no_kstk:
    mov ax, [cs:i21_tmp_ax]
    sti
    push es
    push ds
    push edi
    push esi
    push edx
    push ecx
    push ebx
    push eax
    push ebp
    mov bp, sp

    ; Increment InDOS flag
    push ax
    mov ax, LOW_STUB_SEG
    mov ds, ax
    inc byte [ds:LS_INDOS_FLAG]
    pop ax
    mov ds, [ss:bp + FR_DS]

    ; Dispatch on AH
    cmp ah, 0x00
    je near .fn_00_term
    cmp ah, 0x01
    je near .fn_01_getc_echo
    cmp ah, 0x02
    je near .fn_02_putc
    cmp ah, 0x06
    je near .fn_06_direct_con
    cmp ah, 0x07
    je near .fn_07_getc
    cmp ah, 0x08
    je near .fn_07_getc
    cmp ah, 0x09
    je near .fn_09_print_str
    cmp ah, 0x0A
    je near .fn_0a_buf_input
    cmp ah, 0x0B
    je near .fn_0b_kb_stat
    cmp ah, 0x0C
    je near .fn_0c_flush_in
    cmp ah, 0x0D
    je near .fn_0d_disk_reset
    cmp ah, 0x0E
    je near .fn_0e_set_drv
    cmp ah, 0x19
    je near .fn_19_get_drv
    cmp ah, 0x1A
    je near .fn_1a_set_dta
    cmp ah, 0x25
    je near .fn_25_set_vec
    cmp ah, 0x29
    je near .fn_29_parse_fcb
    cmp ah, 0x2A
    je near .fn_2a_get_date
    cmp ah, 0x2B
    je near .fn_2b_set_date
    cmp ah, 0x2C
    je near .fn_2c_get_time
    cmp ah, 0x2D
    je near .fn_2d_set_time
    cmp ah, 0x2F
    je near .fn_2f_get_dta
    cmp ah, 0x30
    je near .fn_30_get_ver
    cmp ah, 0x31
    je near .fn_31_tsr
    cmp ah, 0x33
    je near .fn_33_ext_ctrl
    cmp ah, 0x34
    je near .fn_34_indos
    cmp ah, 0x35
    je near .fn_35_get_vec
    cmp ah, 0x36
    je near .fn_36_disk_free
    cmp ah, 0x37
    je near .fn_37_switchar
    cmp ah, 0x38
    je near .fn_38_country
    cmp ah, 0x39
    je near .fn_39_mkdir
    cmp ah, 0x3A
    je near .fn_3a_rmdir
    cmp ah, 0x3B
    je near .fn_3b_chdir
    cmp ah, 0x3C
    je near .fn_3c_create
    cmp ah, 0x3D
    je near .fn_3d_open
    cmp ah, 0x3E
    je near .fn_3e_close
    cmp ah, 0x3F
    je near .fn_3f_read
    cmp ah, 0x40
    je near .fn_40_write
    cmp ah, 0x41
    je near .fn_41_unlink
    cmp ah, 0x42
    je near .fn_42_lseek
    cmp ah, 0x43
    je near .fn_43_chmod
    cmp ah, 0x44
    je near .fn_44_ioctl
    cmp ah, 0x45
    je near .fn_45_dup
    cmp ah, 0x46
    je near .fn_46_dup2
    cmp ah, 0x47
    je near .fn_47_getcwd
    cmp ah, 0x48
    je near .fn_48_alloc
    cmp ah, 0x49
    je near .fn_49_free
    cmp ah, 0x4A
    je near .fn_4a_resize
    cmp ah, 0x4B
    je near .fn_4b_exec
    cmp ah, 0x4C
    je near .fn_4c_exit
    cmp ah, 0x4D
    je near .fn_4d_wait_rc
    cmp ah, 0x4E
    je near .fn_4e_findfirst
    cmp ah, 0x4F
    je near .fn_4f_findnext
    cmp ah, 0x50
    je near .fn_50_set_psp
    cmp ah, 0x51
    je near .fn_51_get_psp
    cmp ah, 0x52
    je near .fn_52_sysvars
    cmp ah, 0x56
    je near .fn_56_rename
    cmp ah, 0x57
    je near .fn_57_ftime
    cmp ah, 0x58
    je near .fn_58_mem_strat
    cmp ah, 0x5A
    je near .fn_5a_create_temp
    cmp ah, 0x5B
    je near .fn_3c_create
    cmp ah, 0x60
    je near .fn_unimpl_err
    cmp ah, 0x62
    je near .fn_51_get_psp
    cmp ah, 0x65
    je near .fn_unimpl_err
    cmp ah, 0x67
    je near .fn_67_handles
    cmp ah, 0x68
    je near .fn_68_commit
    cmp ah, 0x6C
    je near .fn_6c_ext_open

    ; Unknown / unsupported DOS function:
    ; - Legacy < 6Dh dummy calls: AL = 0, preserve caller's Carry Flag
    ; - >= 6Dh (e.g. 71h Win95 LFN, 73h FAT32): AL = 0, CF = 1 so DJGPP/Watcom fall back to 8.3!
    mov byte [ss:bp + FR_AX], 0
    cmp ah, 0x6D
    jb .exit_keep_cf
    or byte [ss:bp + FR_FLAGS], 0x01
    jmp short .exit_keep_cf

.exit_err:
    mov [ss:bp + FR_AX], ax
    or byte [ss:bp + FR_FLAGS], 0x01
    jmp short .exit_keep_cf

.exit_ok:
    and byte [ss:bp + FR_FLAGS], 0xFE
.exit_keep_cf:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    dec byte [ds:LS_INDOS_FLAG]
    cli
    mov ax, ss
    cmp ax, [cs:fat_buf_seg]
    jne .exit_direct
    mov ax, bp
    add ax, 42
    cmp ax, [cs:i21_kstack_top]
    jne .exit_direct
    mov ax, [ss:bp + FR_FLAGS]
    mov ds, [ss:bp + 40]            ; caller SS
    mov si, [ss:bp + 38]            ; caller SP
    mov [ds:si + 4], ax             ; propagate updated FLAGS (CF, etc.)
    mov [cs:i21_tmp_ss], ds
    mov [cs:i21_tmp_sp], si
    pop ebp
    pop eax
    pop ebx
    pop ecx
    pop edx
    pop esi
    pop edi
    pop ds
    pop es
    mov ss, [cs:i21_tmp_ss]
    mov sp, [cs:i21_tmp_sp]
    iret
.exit_direct:
    pop ebp
    pop eax
    pop ebx
    pop ecx
    pop edx
    pop esi
    pop edi
    pop ds
    pop es
    iret

; --- Console Functions ---
.fn_01_getc_echo:
    call con_getc
    call con_putc
    mov [ss:bp + FR_AX], al
    jmp .exit_ok

.fn_02_putc:
    mov al, dl
    call stdout_putc
    mov [ss:bp + FR_AX], al
    jmp .exit_ok

.fn_06_direct_con:
    cmp dl, 0xFF
    je .fn_06_in
    mov al, dl
    call con_putc
    mov [ss:bp + FR_AX], al
    jmp .exit_ok
.fn_06_in:
    call con_check_key
    jz .fn_06_none
    call con_getc
    mov [ss:bp + FR_AX], al
    and byte [ss:bp + FR_FLAGS], ~0x40  ; ZF = 0 (char available)
    jmp .exit_ok
.fn_06_none:
    mov byte [ss:bp + FR_AX], 0
    or byte [ss:bp + FR_FLAGS], 0x40    ; ZF = 1 (no char)
    jmp .exit_ok

.fn_07_getc:
    call con_getc
    mov [ss:bp + FR_AX], al
    jmp .exit_ok

.fn_09_print_str:
    mov si, dx
.p9_lp:
    lodsb
    cmp al, '$'
    je .p9_done
    call stdout_putc
    jmp .p9_lp
.p9_done:
    mov byte [ss:bp + FR_AX], '$'
    jmp .exit_ok

.fn_0a_buf_input:
    mov si, dx
    mov cl, [ds:si]             ; Max chars (including CR)
    test cl, cl
    jz .exit_ok
    dec cl                      ; Max non-CR chars
    xor ch, ch                  ; Current count
    lea di, [si + 2]
.in_lp:
    call con_getc
    cmp al, 0x0D
    je .in_cr
    cmp al, 0x08
    je .in_bs
    cmp al, 0x7F
    je .in_bs
    cmp al, 0x20
    jb .in_lp
    cmp ch, cl
    jae .in_lp
    mov [ds:di], al
    inc di
    inc ch
    call con_putc
    jmp .in_lp
.in_bs:
    test ch, ch
    jz .in_lp
    dec di
    dec ch
    mov al, 8
    call con_putc
    mov al, ' '
    call con_putc
    mov al, 8
    call con_putc
    jmp .in_lp
.in_cr:
    mov byte [ds:di], 0x0D
    mov [ds:si + 1], ch
    mov al, 0x0D
    call con_putc
    jmp .exit_ok

.fn_0b_kb_stat:
    call con_check_key
    mov al, 0x00
    jz .kb_st_out
    mov al, 0xFF
.kb_st_out:
    mov [ss:bp + FR_AX], al
    jmp .exit_ok

.fn_0c_flush_in:
    mov byte [cs:pending_ext_key], 0
.fl_lp:
    mov ah, 0x01
    call LOW_STUB_SEG:LS_CALL_INT16
    jz .fl_done
    xor ah, ah
    call LOW_STUB_SEG:LS_CALL_INT16
    jmp .fl_lp
.fl_done:
    mov al, [ss:bp + FR_AX]
    cmp al, 0x01
    je .fn_01_getc_echo
    cmp al, 0x06
    je .fn_06_direct_con
    cmp al, 0x07
    je .fn_07_getc
    cmp al, 0x08
    je .fn_07_getc
    cmp al, 0x0A
    je .fn_0a_buf_input
    jmp .exit_ok

; --- Drive / System State Functions ---
.fn_0d_disk_reset:
    call fat_disk_reset
    jmp .exit_ok

.fn_0e_set_drv:
    mov al, dl
    call fat_select_volume
    jc .drv_ret
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov [ds:LS_CUR_DRIVE], dl
.drv_ret:
    mov byte [ss:bp + FR_AX], 26
    jmp .exit_ok

.fn_19_get_drv:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov al, [ds:LS_CUR_DRIVE]
    mov [ss:bp + FR_AX], al
    jmp .exit_ok

.fn_1a_set_dta:
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov [es:LS_CUR_DTA_OFF], dx
    mov [es:LS_CUR_DTA_SEG], ds
    jmp .exit_ok

.fn_2f_get_dta:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov bx, [ds:LS_CUR_DTA_OFF]
    mov ax, [ds:LS_CUR_DTA_SEG]
    mov [ss:bp + FR_BX], bx
    mov [ss:bp + FR_ES], ax
    jmp .exit_ok

.fn_25_set_vec:
    xor bx, bx
    mov es, bx
    movzx bx, al
    shl bx, 2
    cli
    mov [es:bx + 0], dx
    mov [es:bx + 2], ds
    sti
    jmp .exit_ok

.fn_35_get_vec:
    xor bx, bx
    mov es, bx
    movzx bx, al
    shl bx, 2
    mov ax, [es:bx + 0]
    mov cx, [es:bx + 2]
    mov [ss:bp + FR_BX], ax
    mov [ss:bp + FR_ES], cx
    jmp .exit_ok

.fn_29_parse_fcb:
    ; Standard DOS FCB Filename Parser (DS:SI -> string, ES:DI -> 37-byte FCB, AL = flags)
    mov es, [ss:bp + FR_ES]
    call parse_fcb_helper
    mov [ss:bp + FR_SI], si
    mov [ss:bp + FR_AX], al
    jmp .exit_ok

.fn_2a_get_date:
    ; Query RTC date via INT 1Ah AH=04h (BCD -> binary), fallback 1994-06-22
    call query_rtc_date_bin     ; Out: BX = year, DH = month, DL = day, AL = day_of_week (0=Sun..6=Sat)
    mov [ss:bp + FR_CX], bx
    mov [ss:bp + FR_DX], dx
    mov [ss:bp + FR_AX], al
    jmp .exit_ok

.fn_2b_set_date:
    ; Validate MS-DOS date range (CX=1980..2099, DH=1..12, DL=1..31) so DESQview/
    ; vendor probes like AX=2B01h CX='DE' DX='SQ' properly get AL=0FFh!
    mov cx, [ss:bp + FR_CX]
    mov dx, [ss:bp + FR_DX]
    cmp cx, 1980
    jb .invalid_dt
    cmp cx, 2099
    ja .invalid_dt
    cmp dh, 1
    jb .invalid_dt
    cmp dh, 12
    ja .invalid_dt
    cmp dl, 1
    jb .invalid_dt
    cmp dl, 31
    ja .invalid_dt
    mov byte [ss:bp + FR_AX], 0x00
    jmp .exit_ok

.fn_2d_set_time:
    ; Validate MS-DOS time range (CH=0..23, CL=0..59, DH=0..59, DL=0..99)
    mov cx, [ss:bp + FR_CX]
    mov dx, [ss:bp + FR_DX]
    cmp ch, 23
    ja .invalid_dt
    cmp cl, 59
    ja .invalid_dt
    cmp dh, 59
    ja .invalid_dt
    cmp dl, 99
    ja .invalid_dt
    mov byte [ss:bp + FR_AX], 0x00
    jmp .exit_ok

.invalid_dt:
    mov byte [ss:bp + FR_AX], 0xFF
    jmp .exit_ok

.fn_2c_get_time:
    ; Exact monotonic 24-hour BIOS 18.2065 Hz tick -> HH:MM:SS.CC conversion (never overflows 60/24!)
    call query_bios_time_bin    ; Out: CH=hour(0..23), CL=min(0..59), DH=sec(0..59), DL=csec(0..99)
    mov [ss:bp + FR_CX], cx
    mov [ss:bp + FR_DX], dx
    jmp .exit_ok

.fn_30_get_ver:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov al, [ds:LS_SETVER_MAJOR]
    mov ah, [ds:LS_SETVER_MINOR]
    mov [ss:bp + FR_AX], ax
    mov word [ss:bp + FR_BX], (DOS_OEM_ID << 8)
    mov word [ss:bp + FR_CX], 0
    jmp .exit_ok

.fn_33_ext_ctrl:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov al, [ss:bp + FR_AX]
    cmp al, 0x00
    je .ctrl_get
    cmp al, 0x01
    je .ctrl_set
    cmp al, 0x05
    je .boot_drv
    cmp al, 0x06
    je .true_ver
    jmp .exit_ok
.ctrl_get:
    mov dl, [ds:LS_CTRL_BREAK]
    mov [ss:bp + FR_DX], dl
    jmp .exit_ok
.ctrl_set:
    mov [ds:LS_CTRL_BREAK], dl
    jmp .exit_ok
.boot_drv:
    mov dl, [ds:LS_SYSVARS + 0x43]      ; Immutable boot drive (1=A:, 3=C:)
    mov [ss:bp + FR_DX], dl
    jmp .exit_ok
.true_ver:
    ; MS-DOS 6.22 True Version + DH=10h (DOS running in HMA!)
    mov word [ss:bp + FR_BX], (DOS_VER_MINOR << 8) | DOS_VER_MAJOR
    mov word [ss:bp + FR_DX], 0x1000
    jmp .exit_ok

.fn_34_indos:
    mov word [ss:bp + FR_ES], LOW_STUB_SEG
    mov word [ss:bp + FR_BX], LS_INDOS_FLAG
    jmp .exit_ok

.fn_37_switchar:
    ; AL=00h: Get switch character -> DL, AL=00h (preserve CF)
    ; AL=01h: Set switch character <- DL, AL=00h (preserve CF)
    ; Other AL: return AL=FFh (preserve CF)
    mov al, [ss:bp + FR_AX]
    cmp al, 0x00
    je .sw_get
    cmp al, 0x01
    je .sw_set
    mov byte [ss:bp + FR_AX], 0xFF
    jmp .exit_keep_cf
.sw_get:
    mov al, [cs:dos_switchar]
    mov [ss:bp + FR_DX], al
    mov byte [ss:bp + FR_AX], 0x00
    jmp .exit_keep_cf
.sw_set:
    mov al, [ss:bp + FR_DX]
    mov [cs:dos_switchar], al
    mov byte [ss:bp + FR_AX], 0x00
    jmp .exit_keep_cf

.fn_38_country:
    cmp dx, 0xFFFF
    je .country_set_err
    mov di, dx
    push ds
    pop es
    xor ax, ax
    mov cx, 17
    rep stosw
    mov di, dx
    mov byte [es:di + 2], '$'
    mov byte [es:di + 7], ','
    mov byte [es:di + 9], '.'
    mov byte [es:di + 11], '-'
    mov byte [es:di + 13], ':'
    mov word [es:di + 0x12], LS_CASEMAP_FAR
    mov word [es:di + 0x14], LOW_STUB_SEG
    mov word [ss:bp + FR_AX], 1
    mov word [ss:bp + FR_BX], 1
    jmp .exit_ok
.fn_unimpl_err:
.country_set_err:
    mov ax, ERR_INVALID_FUNC
    jmp .exit_err

.fn_50_set_psp:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov [ds:LS_CUR_PSP], bx
    jmp .exit_ok

.fn_51_get_psp:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov bx, [ds:LS_CUR_PSP]
    mov [ss:bp + FR_BX], bx
    jmp .exit_ok

.fn_52_sysvars:
    mov word [ss:bp + FR_ES], LOW_STUB_SEG
    mov word [ss:bp + FR_BX], LS_SYSVARS
    jmp .exit_ok

.fn_67_handles:
    jmp .exit_ok

; --- Memory Allocation Functions (48h, 49h, 4Ah, 58h) ---
.fn_48_alloc:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov dx, [ds:LS_CUR_PSP]
    mov cx, bx
    call dos_alloc_mem
    jc .alloc_48_err
    mov [ss:bp + FR_AX], ax
    jmp .exit_ok
.alloc_48_err:
    mov [ss:bp + FR_BX], bx
    mov ax, ERR_INSUFFICIENT_MEM
    jmp .exit_err

.fn_49_free:
    mov ax, [ss:bp + FR_ES]
    cmp ax, FIRST_USER_MCB_SEG
    jb .bad_mcb_49
    dec ax
    call mcb_validate_seg
    jc .bad_mcb_49
    mov es, ax
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    mov dword [es:MCB_NAME], 0
    mov dword [es:MCB_NAME + 4], 0
    call mcb_coalesce_all
    jmp .exit_ok
.bad_mcb_49:
    mov ax, ERR_INVALID_BLOCK
    jmp .exit_err

.fn_4a_resize:
    ; ES = payload segment, BX = new size in paragraphs
    ; Must NEVER mutate [es:MCB_SIZE] when BX > available paragraphs!
    call mcb_coalesce_all
    mov ax, [ss:bp + FR_ES]
    cmp ax, FIRST_USER_MCB_SEG
    jb .bad_mcb_49
    dec ax
    call mcb_validate_seg
    jc .bad_mcb_49
    mov es, ax

    ; Compute max_avail = cur_size (+ 1 + next_size if next MCB is free & not bridge)
    mov cx, [es:MCB_SIZE]       ; CX = max_avail
    xor di, di                  ; DI = 1 if free neighbor exists
    push ds
    mov dx, LOW_STUB_SEG
    mov ds, dx
    cmp byte [es:MCB_TYPE], MCB_SIG_END
    je .chk_fit_4a
    mov si, cx
    inc si
    add si, ax                  ; SI = next MCB segment
    cmp si, [ds:LS_BRIDGE_MCB_SEG]
    je .chk_fit_4a
    push es
    mov es, si
    cmp word [es:MCB_OWNER], MCB_OWNER_FREE
    mov dl, [es:MCB_TYPE]
    mov si, [es:MCB_SIZE]
    pop es
    jne .chk_fit_4a
    inc si
    add cx, si                  ; CX = cur_size + 1 + next_size (read-only!)
    mov di, 1

.chk_fit_4a:
    pop ds
    cmp bx, cx
    ja .too_big_4a

    ; Request fits! Commit merge with free neighbor if DI == 1
    test di, di
    jz .split_4a
    mov [es:MCB_SIZE], cx
    mov [es:MCB_TYPE], dl

.split_4a:
    mov dx, cx
    sub dx, bx
    cmp dx, 2
    jb .fit_exact_4a
    ; Split tail into free MCB!
    dec dx
    mov si, ax
    inc si
    add si, bx
    mov cl, [es:MCB_TYPE]
    mov [es:MCB_SIZE], bx
    mov byte [es:MCB_TYPE], MCB_SIG_CONT
    mov es, si
    mov [es:MCB_TYPE], cl
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    mov [es:MCB_SIZE], dx
    mov dword [es:MCB_NAME], 0
    mov dword [es:MCB_NAME + 4], 0
    call mcb_coalesce_all
.fit_exact_4a:
    jmp .exit_ok
.too_big_4a:
    mov [ss:bp + FR_BX], cx
    mov ax, ERR_INSUFFICIENT_MEM
    jmp .exit_err

.fn_58_mem_strat:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov al, [ss:bp + FR_AX]
    cmp al, 0x00
    je .s58_get_st
    cmp al, 0x01
    je .s58_set_st
    cmp al, 0x02
    je .s58_get_umb
    cmp al, 0x03
    je .s58_set_umb
    mov ax, ERR_INVALID_FUNC
    jmp .exit_err
.s58_get_st:
    movzx ax, byte [ds:LS_ALLOC_STRAT]
    mov [ss:bp + FR_AX], ax
    jmp .exit_ok
.s58_set_st:
    mov [ds:LS_ALLOC_STRAT], bl
    jmp .exit_ok
.s58_get_umb:
    movzx ax, byte [ds:LS_UMB_LINK_STATE]
    mov [ss:bp + FR_AX], ax
    jmp .exit_ok
.s58_set_umb:
    cmp word [ds:LS_FIRST_UMB_SEG], 0
    je .s58_no_umb
    mov al, bl
    call mcb_set_umb_link
    jmp .exit_ok
.s58_no_umb:
    mov ax, ERR_INVALID_FUNC
    jmp .exit_err

; --- Disk & Filesystem Functions ---
.fn_36_disk_free:
    ; DL = drive (0=default, 1=A:, 3=C:). Scan FAT12/FAT16 table for free clusters!
    mov al, dl
    test al, al
    jnz .df_explicit
    push ds
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov al, [ds:LS_CUR_DRIVE]
    pop ds
    jmp .df_sel
.df_explicit:
    dec al
.df_sel:
    call fat_select_volume
    jnc .df_vol_ok
    mov word [ss:bp + FR_AX], 0xFFFF
    jmp .exit_ok
.df_vol_ok:
    cmp byte [cs:active_vol_idx], 3
    jne .df_fat
    mov word [ss:bp + FR_AX], 4         ; 4 * 512 = 2048 bytes/block
    mov word [ss:bp + FR_BX], 0         ; 0 free blocks on read-only CD-ROM!
    mov word [ss:bp + FR_CX], 512
    mov eax, [cs:iso_total_blocks]
    cmp eax, 0xFFFF
    jbe .df_cd_dx
    mov eax, 0xFFFF
.df_cd_dx:
    mov [ss:bp + FR_DX], ax
    jmp .exit_ok
.df_fat:
    push es
    xor bx, bx
    mov cx, [cs:total_clusters]
    mov dx, 2
.df_lp:
    mov ax, dx
    call fat_get_next_cluster
    test ax, ax
    jnz .df_nx
    inc bx
.df_nx:
    inc dx
    loop .df_lp
    pop es
    movzx ax, byte [cs:bpb_sec_per_clus]
    mov [ss:bp + FR_AX], ax
    mov [ss:bp + FR_BX], bx
    mov word [ss:bp + FR_CX], 512
    mov ax, [cs:total_clusters]
    mov [ss:bp + FR_DX], ax
    jmp .exit_ok

.fn_39_mkdir:
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:active_vol_idx], 3
    je near .acc_denied
    cmp byte [cs:path_is_root], 1
    je near .acc_denied
    call fat_validate_exact_name11
    jc near .path_nf
    cmp byte [cs:fat_name11], '.'
    je near .acc_denied
    mov di, ax                  ; DI = parent dir cluster
    mov si, fat_name11
    call fat_find_in_dir
    jnc near .acc_denied        ; Already exists!
    call fat_alloc_cluster
    jc near .acc_denied
    mov cx, ax                  ; CX = new subdir cluster
    push cx
    call dos_get_packed_datetime
    mov [cs:tmp_open_time], cx
    mov [cs:tmp_open_date], dx
    pop cx
    ; Zero all sectors of new subdir cluster & write '.' and '..' entries!
    push es
    mov es, [cs:fat_buf_seg]
    push di
    mov di, DBUF_DATA_OFF
    push cx
    mov cx, 256
    xor ax, ax
    rep stosw
    pop cx
    pop di
    ; '.' entry at DBUF_DATA_OFF + 0, '..' at DBUF_DATA_OFF + 32
    push di
    mov di, DBUF_DATA_OFF
    mov al, ' '
    push cx
    mov cx, 11
    rep stosb
    mov di, DBUF_DATA_OFF + 32
    mov cx, 11
    rep stosb
    pop cx
    pop di
    mov byte [es:DBUF_DATA_OFF + 0], '.'
    mov byte [es:DBUF_DATA_OFF + 11], ATTR_DIRECTORY
    mov ax, [cs:tmp_open_time]
    mov [es:DBUF_DATA_OFF + 22], ax
    mov [es:DBUF_DATA_OFF + 32 + 22], ax
    mov ax, [cs:tmp_open_date]
    mov [es:DBUF_DATA_OFF + 24], ax
    mov [es:DBUF_DATA_OFF + 32 + 24], ax
    mov [es:DBUF_DATA_OFF + 26], cx
    mov word [es:DBUF_DATA_OFF + 32], '..'
    mov byte [es:DBUF_DATA_OFF + 32 + 11], ATTR_DIRECTORY
    mov [es:DBUF_DATA_OFF + 32 + 26], di

    mov ax, cx
    call fat_cluster_to_lba
    mov bx, DBUF_DATA_OFF
    call disk_write_sector
    ; Zero remaining sectors in cluster (preserve 32-bit LBA in EAX across xor ax, ax!)
    push eax
    push di
    mov di, DBUF_DATA_OFF
    push cx
    mov cx, 32
    xor ax, ax
    rep stosw
    pop cx
    pop di
    pop eax
    push cx
    movzx cx, byte [cs:bpb_sec_per_clus]
    dec cx
    jz .mk_link_parent
.mk_z:
    inc eax
    mov bx, DBUF_DATA_OFF
    call disk_write_sector
    loop .mk_z
.mk_link_parent:
    pop cx
    pop es
    ; Allocate directory entry in parent DI (free cluster CX if parent full!)
    mov ax, di
    call fat_alloc_dir_entry
    jnc .mk_fill_parent
    mov ax, cx
    call fat_free_chain
    jmp .acc_denied
.mk_fill_parent:
    push si
    push di
    mov si, fat_name11
    mov di, bx
    push cx
    mov cx, 11
.mk_cp:
    mov al, [cs:si]
    mov [es:di], al
    inc si
    inc di
    loop .mk_cp
    pop cx
    pop di
    pop si
    mov byte [es:bx + 11], ATTR_DIRECTORY
    mov ax, [cs:tmp_open_time]
    mov [es:bx + 22], ax
    mov ax, [cs:tmp_open_date]
    mov [es:bx + 24], ax
    mov [es:bx + 26], cx
    mov dword [es:bx + 28], 0
    mov eax, [cs:found_dir_lba]
    mov bx, DBUF_DIR_OFF
    call disk_write_sector
    jmp .exit_ok

.acc_denied:
    mov ax, ERR_ACCESS_DENIED
    jmp .exit_err

.fn_3a_rmdir:
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:active_vol_idx], 3
    je .acc_denied
    cmp byte [cs:path_is_root], 1
    je .rm_cur_dir_err
    call fat_validate_exact_name11
    jc near .path_nf
    cmp byte [cs:fat_name11], '.'
    je .acc_denied
    mov si, fat_name11
    call fat_find_in_dir
    jc near .path_nf
    test byte [es:bx + 11], ATTR_DIRECTORY
    jz .acc_denied
    test byte [es:bx + 11], ATTR_READONLY
    jnz .acc_denied
    mov ax, [es:bx + 26]
    cmp ax, [cs:cur_dir_cluster]
    je .rm_cur_dir_err
    cmp ax, 2
    jb .acc_denied

    ; Save parent directory sector LBA & entry offset before verifying directory is empty!
    mov edx, [cs:found_dir_lba]
    mov [cs:ren_old_lba], edx
    mov dx, [cs:found_dir_off]
    mov [cs:ren_old_off], dx
    call fat_check_dir_empty    ; In: AX = subdir start cluster -> CF=0 if empty, CF=1 if non-empty
    jc .acc_denied

    ; Re-read parent directory sector, mark entry 0xE5, write back, and free cluster chain AX
    push ax
    mov es, [cs:fat_buf_seg]
    mov eax, [cs:ren_old_lba]
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    jc .rm_pop_err
    mov di, DBUF_DIR_OFF
    add di, [cs:ren_old_off]
    mov byte [es:di], 0xE5
    call disk_write_sector
    jc .rm_pop_err
    pop ax
    call fat_free_chain
    jmp .exit_ok
.rm_pop_err:
    pop ax
    jmp .acc_denied
.rm_cur_dir_err:
    mov ax, ERR_CURRENT_DIR
    jmp .exit_err

.fn_3b_chdir:
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:active_vol_idx], 3
    je .cd_iso
    cmp byte [cs:path_is_root], 1
    jne .cd_sub
    mov word [cs:cur_dir_cluster], 0
    call fat_sync_active_to_slot
    call fat_get_active_cwd_ptr
    mov byte [cs:bx], 0
    jmp .exit_ok
.cd_sub:
    mov si, fat_name11
    call fat_find_in_dir
    jc .path_nf
    test byte [es:bx + 11], ATTR_DIRECTORY
    jz .path_nf
    mov ax, [es:bx + 26]
    mov [cs:cur_dir_cluster], ax
    call fat_sync_active_to_slot
    test ax, ax
    jnz .cd_upd_str
    call fat_get_active_cwd_ptr
    mov byte [cs:bx], 0
    jmp .exit_ok

.cd_iso:
    cmp byte [cs:path_is_root], 1
    jne .cd_iso_sub
    mov eax, [cs:iso_root_lba]
    mov [cs:iso_cwd_lba], eax
    mov eax, [cs:iso_root_len]
    mov [cs:iso_cwd_len], eax
    mov byte [cs:vol_cwd_d], 0
    jmp .exit_ok
.cd_iso_sub:
    mov dword [cs:iso_scan_off], 0
    mov si, fat_name11
    call iso_find_in_dir
    jc .path_nf
    test byte [es:bx + 11], ATTR_DIRECTORY
    jz .path_nf
    mov eax, [cs:iso_found_lba]
    mov [cs:iso_cwd_lba], eax
    mov edx, [cs:iso_found_size]
    mov [cs:iso_cwd_len], edx
    cmp eax, [cs:iso_root_lba]
    jne .cd_upd_str
    mov byte [cs:vol_cwd_d], 0
    jmp .exit_ok

.cd_upd_str:
    ; Update active volume's CWD display string cleanly
    call update_cwd_display_str
    jmp .exit_ok
.path_nf:
    mov ax, ERR_PATH_NOT_FOUND
    jmp .exit_err
.file_nf:
    mov ax, ERR_FILE_NOT_FOUND
    jmp .exit_err

.fn_47_getcwd:
    ; DS:SI = 64-byte buffer for current directory (no leading '\'), DL = drive (0=def, 1=A:, 3=C:)
    mov al, dl
    test al, al
    jnz .gc_exp
    push ds
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov al, [ds:LS_CUR_DRIVE]
    pop ds
    jmp .gc_sel
.gc_exp:
    dec al
.gc_sel:
    call fat_select_volume
    jnc .gc_vol_ok
    mov ax, ERR_INVALID_DRIVE
    jmp .exit_err
.gc_vol_ok:
    mov di, si
    push ds
    pop es
    call fat_get_active_cwd_ptr
    mov si, bx
.cwd_cp:
    mov al, [cs:si]
    mov [es:di], al
    inc si
    inc di
    test al, al
    jnz .cwd_cp
    mov word [ss:bp + FR_AX], 0x0100
    jmp .exit_ok

.fn_6c_ext_open:
    ; Extended Open/Create (DOS 4.0+):
    ;   DS:SI = filename, BX = open mode, CX = attributes, DX = action flags:
    ;     DL low nibble  (if exists)     : 0=fail, 1=open, 2=truncate/replace
    ;     DL high nibble (if not exists) : 0=fail, 1=create
    ;   Out: AX = handle, CX = action taken (1=opened, 2=created, 3=replaced)
    mov al, [ss:bp + FR_DX]             ; Validate action flags in DX
    test byte [ss:bp + FR_DX + 1], 0xFF
    jnz .ext_open_inv
    mov ah, al
    and ah, 0x0F
    cmp ah, 2
    ja .ext_open_inv
    mov ch, al
    and ch, 0xF0
    cmp ch, 0x10
    ja .ext_open_inv
    test al, 0x1F
    jz .ext_open_inv

    mov cl, [ss:bp + FR_CX]
    mov [cs:tmp_create_attr], cl        ; Preserve requested attributes before FR_CX becomes action!
    mov al, [ss:bp + FR_BX]             ; Open mode (0=R, 1=W, 2=RW)
    mov [cs:tmp_open_mode], al
    mov dx, si                          ; DS:DX = filename
    mov al, [ss:bp + FR_DX]             ; AL = action flags
    test al, 0x10                       ; Bit 4: create if not exists?
    jnz .fn_3c_create_go
    ; Do NOT create if missing: open existing (or truncate existing if low nibble == 2)
    and al, 0x0F
    cmp al, 0x02
    je .fn_3c_create_go
    mov word [ss:bp + FR_CX], 1         ; Action taken = 1 (opened)
    mov al, [cs:tmp_open_mode]
    jmp .fn_3d_open_core
.ext_open_inv:
    mov ax, ERR_INVALID_FUNC
    jmp .exit_err

.fn_5a_create_temp:
    ; DS:DX = ASCIZ directory path (with >= 13 bytes trailing room), CX = attributes
    mov al, [ss:bp + FR_CX]
    mov [cs:tmp_create_attr], al
    mov byte [cs:tmp_open_mode], 2      ; Always open Read/Write
    mov si, dx
.t5a_find_end:
    cmp byte [ds:si], 0
    je .t5a_at_end
    inc si
    jmp .t5a_find_end
.t5a_at_end:
    mov [cs:t5a_orig_nul], si
    mov di, si
    cmp si, dx
    je .t5a_gen_init
    mov al, [ds:si - 1]
    cmp al, '\'
    je .t5a_gen_init
    cmp al, '/'
    je .t5a_gen_init
    mov byte [ds:di], '\'
    inc di
.t5a_gen_init:
    mov [cs:t5a_name_ptr], di
    ; Mix HMA counter with BIOS tick count for uniqueness across runs
    push es
    xor ax, ax
    mov es, ax
    mov ax, [es:0x046C]
    pop es
    xor [cs:temp_file_seq], ax
    mov cx, 256
.t5a_try:
    push cx
    inc word [cs:temp_file_seq]
    mov ax, [cs:temp_file_seq]
    mov di, [cs:t5a_name_ptr]
    mov byte [ds:di + 0], 'J'
    mov byte [ds:di + 1], 'L'
    mov byte [ds:di + 2], 'T'
    mov byte [ds:di + 3], '0'
    ; Format AX as 4 uppercase hex digits at [ds:di+4..di+7] + NUL
    push bx
    mov cx, 4
    add di, 4
.t5a_hex:
    rol ax, 4
    mov bl, al
    and bl, 0x0F
    add bl, '0'
    cmp bl, '9'
    jbe .t5a_hd
    add bl, 7
.t5a_hd:
    mov [ds:di], bl
    inc di
    loop .t5a_hex
    mov byte [ds:di], 0
    pop bx

    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc .t5a_fail_pop
    cmp byte [cs:active_vol_idx], 3
    je .t5a_acc_pop
    cmp byte [cs:path_is_root], 1
    je .t5a_acc_pop
    call fat_validate_exact_name11
    jc .t5a_pnf_pop
    mov di, ax                  ; DI = parent dir cluster
    mov si, fat_name11
    call fat_find_in_dir
    jnc .t5a_exists
    pop cx
    jmp .create_new_ent
.t5a_exists:
    pop cx
    loop .t5a_try
    mov si, [cs:t5a_orig_nul]
    mov byte [ds:si], 0
    mov ax, ERR_ACCESS_DENIED
    jmp .exit_err
.t5a_acc_pop:
    mov ax, ERR_ACCESS_DENIED
    jmp .t5a_fail_pop
.t5a_pnf_pop:
    mov ax, ERR_PATH_NOT_FOUND
.t5a_fail_pop:
    pop cx
    mov si, [cs:t5a_orig_nul]
    mov byte [ds:si], 0
    jmp .exit_err

.fn_3c_create:
    ; DS:DX = filename, CX = attributes
    mov al, [ss:bp + FR_CX]
    mov [cs:tmp_create_attr], al
    mov byte [cs:tmp_open_mode], 2      ; AH=3Ch/5Bh always open Read/Write
.fn_3c_create_go:
    call check_char_device_open
    jnc near .char_dev_opened
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:active_vol_idx], 3
    je near .acc_denied
    cmp byte [cs:path_is_root], 1
    je near .acc_denied
    call fat_validate_exact_name11
    jc near .path_nf
    cmp byte [cs:fat_name11], '.'
    je near .acc_denied
    mov di, ax                  ; DI = parent dir cluster
    mov si, fat_name11
    call fat_find_in_dir
    jc .create_new_ent
    ; Existing entry: reject if directory or volume label
    test byte [es:bx + 11], (ATTR_DIRECTORY | ATTR_VOLUME_ID)
    jnz near .acc_denied
    cmp byte [ss:bp + FR_AX + 1], 0x5B  ; AH=5Bh Create New fails if file exists!
    je .file_exists_5b
    cmp byte [ss:bp + FR_AX + 1], 0x6C
    jne .trunc_existing
    mov al, [ss:bp + FR_DX]
    and al, 0x0F
    jz .file_exists_5b                  ; 6Ch action 0x10: fail if exists!
    cmp al, 0x01
    jne .c6c_repl
    ; 6Ch action 0x11: open existing without truncating -> check Read-Only vs write mode!
    test byte [es:bx + 11], ATTR_READONLY
    jz .c6c_open_ok
    mov al, [cs:tmp_open_mode]
    and al, 0x03
    jnz near .acc_denied
.c6c_open_ok:
    mov word [ss:bp + FR_CX], 1
    jmp .bind_sft_to_entry
.c6c_repl:
    mov word [ss:bp + FR_CX], 3         ; 6Ch action 0x02/0x12: replaced existing
.trunc_existing:
    ; Cannot truncate/overwrite a Read-Only file!
    test byte [es:bx + 11], ATTR_READONLY
    jnz near .acc_denied
    mov ax, [es:bx + 26]
    mov word [es:bx + 26], 0
    mov dword [es:bx + 28], 0
    mov cl, [cs:tmp_create_attr]
    and cl, 0x27
    or cl, ATTR_ARCHIVE
    mov [es:bx + 11], cl
    push ax
    call dos_get_packed_datetime
    mov [es:bx + 22], cx
    mov [es:bx + 24], dx
    pop ax
    push ax
    push bx
    mov eax, [cs:found_dir_lba]
    mov bx, DBUF_DIR_OFF
    call disk_write_sector
    pop bx
    pop ax
    call fat_free_chain
    jmp .bind_sft_to_entry
.file_exists_5b:
    mov ax, ERR_FILE_EXISTS
    jmp .exit_err

.create_new_ent:
    cmp byte [ss:bp + FR_AX + 1], 0x6C
    jne .do_alloc_ent
    test byte [ss:bp + FR_DX], 0x10
    jz near .file_nf                    ; 6Ch action 0x02 (replace existing only): fail if missing!
.do_alloc_ent:
    mov ax, di
    call fat_alloc_dir_entry
    jc near .acc_denied
    push si
    push di
    mov si, fat_name11
    mov di, bx
    mov cx, 11
.cr_cp:
    mov al, [cs:si]
    mov [es:di], al
    inc si
    inc di
    loop .cr_cp
    pop di
    pop si
    mov cl, [cs:tmp_create_attr]
    and cl, 0x27
    or cl, ATTR_ARCHIVE
    mov [es:bx + 11], cl
    call dos_get_packed_datetime
    mov [es:bx + 22], cx
    mov [es:bx + 24], dx
    mov word [es:bx + 26], 0
    mov dword [es:bx + 28], 0
    push bx
    mov eax, [cs:found_dir_lba]
    mov bx, DBUF_DIR_OFF
    call disk_write_sector
    pop bx
    cmp byte [ss:bp + FR_AX + 1], 0x6C
    jne .bind_sft_to_entry
    mov word [ss:bp + FR_CX], 2         ; 6Ch action taken = 2 (created)
    jmp .bind_sft_to_entry

.fn_3d_open:
    mov al, [ss:bp + FR_AX]
.fn_3d_open_core:
    mov ah, al
    and ah, 0x07
    cmp ah, 2
    ja near .ext_open_inv               ; Access mode bits 0..2 must be 0 (R), 1 (W), or 2 (RW)
    mov [cs:tmp_open_mode], al
    call check_char_device_open
    jnc .char_dev_opened
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:path_is_root], 1
    je near .file_nf
    call fat_validate_exact_name11
    jc near .file_nf
    cmp byte [cs:active_vol_idx], 3
    je .open_iso_file
    mov si, fat_name11
    call fat_find_in_dir
    jc near .file_nf
    test byte [es:bx + 11], (ATTR_DIRECTORY | ATTR_VOLUME_ID)
    jnz near .acc_denied
    ; Reject Write / Read-Write open on ATTR_READONLY files!
    test byte [es:bx + 11], ATTR_READONLY
    jz .bind_sft_to_entry
    mov al, [cs:tmp_open_mode]
    and al, 0x03
    jnz near .acc_denied
    jmp .bind_sft_to_entry

.open_iso_file:
    test byte [cs:tmp_open_mode], 0x03  ; Reject Write-Only / Read-Write on CD-ROM
    jnz near .acc_denied
    mov dword [cs:iso_scan_off], 0
    mov si, fat_name11
    call iso_find_in_dir
    jc near .file_nf
    test byte [es:bx + 11], (ATTR_DIRECTORY | ATTR_VOLUME_ID)
    jnz near .acc_denied
    mov eax, [cs:iso_found_lba]
    mov [cs:found_dir_lba], eax
    mov word [cs:found_dir_off], 0

.bind_sft_to_entry:
    ; ES:BX points to 32-byte dir entry in [fat_buf_seg:DBUF_DIR_OFF + found_dir_off]
    mov cx, [es:bx + 26]        ; Start cluster
    mov edx, [es:bx + 28]       ; File size
    mov al, [es:bx + 11]        ; Attr
    mov [cs:tmp_open_attr], al
    mov ax, [es:bx + 22]
    mov [cs:tmp_open_time], ax
    mov ax, [es:bx + 24]
    mov [cs:tmp_open_date], ax

    call jft_alloc_handle       ; Out: BX = user handle, SI = SFT offset
    jc .too_many_files
    mov es, [cs:sft_seg]
    movzx ax, byte [cs:tmp_open_mode]
    and ax, 0x007F
    mov [es:si + SFT_MODE], ax
    mov al, [cs:tmp_open_attr]
    mov [es:si + SFT_ATTR], al
    mov al, [cs:active_vol_idx]
    or al, 0x80
    mov [es:si + SFT_DEV_ID], al
    mov [es:si + SFT_START_CLUSTER], cx
    mov [es:si + SFT_CUR_CLUSTER], cx
    mov word [es:si + SFT_CUR_CLUSTER_IDX], 0
    mov [es:si + SFT_FILE_SIZE], edx
    mov dword [es:si + SFT_FILE_POS], 0
    mov eax, [cs:found_dir_lba]
    mov [es:si + SFT_DIR_SECTOR], eax
    mov ax, [cs:found_dir_off]
    mov [es:si + SFT_DIR_OFFSET], ax
    mov ax, [cs:tmp_open_time]
    mov [es:si + SFT_TIME], ax
    mov ax, [cs:tmp_open_date]
    mov [es:si + SFT_DATE], ax
    mov word [es:si + SFT_FLAGS], 0
    mov [ss:bp + FR_AX], bx
    jmp .exit_ok

.char_dev_opened:
    mov [ss:bp + FR_AX], bx
    jmp .exit_ok

.too_many_files:
    mov ax, ERR_TOO_MANY_FILES
    jmp .exit_err

.fn_3e_close:
    call sft_close_handle
    jc .bad_hdl
    jmp .exit_ok
.bad_hdl:
    mov ax, ERR_INVALID_HANDLE
    jmp .exit_err

.fn_68_commit:
    call jft_get_sft_off
    jc .bad_hdl
    call fat_sft_commit_dir
    jmp .exit_ok

.fn_3f_read:
    call jft_get_sft_off
    jc .bad_hdl
    mov es, [cs:sft_seg]
    test word [es:si + SFT_MODE], 0x8000
    jnz .read_char_dev
    mov al, [es:si + SFT_MODE]
    and al, 0x03
    cmp al, 1                           ; Write-Only handle?
    je near .acc_denied
    call fat_sft_read
    jc near .exit_err
    mov [ss:bp + FR_AX], ax
    jmp .exit_ok
.read_char_dev:
    cmp byte [es:si + SFT_DEV_ID], 1    ; AUX/PRN/NUL/EMMXXXX0/JLITCD -> EOF (0 bytes)
    jae .read_nul
    jcxz .read_nul
    ; Read from CON until CR or CX bytes
    mov di, dx
    xor bx, bx
.rc_lp:
    cmp bx, cx
    jae .rc_done
    call con_getc
    cmp al, 0x0D
    je .rc_cr
    mov [ds:di], al
    inc di
    inc bx
    call con_putc
    jmp .rc_lp
.rc_cr:
    mov byte [ds:di], 0x0D
    inc di
    inc bx
    mov al, 0x0D
    call con_putc
    cmp bx, cx
    jae .rc_done
    mov byte [ds:di], 0x0A
    inc bx
    mov al, 0x0A
    call con_putc
.rc_done:
    mov [ss:bp + FR_AX], bx
    jmp .exit_ok
.read_nul:
    mov word [ss:bp + FR_AX], 0
    jmp .exit_ok

.fn_40_write:
    call jft_get_sft_off
    jc near .bad_hdl
    mov es, [cs:sft_seg]
    test word [es:si + SFT_MODE], 0x8000
    jnz .write_char_dev
    cmp byte [es:si + SFT_DEV_ID], 0x83
    je near .acc_denied
    mov al, [es:si + SFT_MODE]
    and al, 0x03
    cmp al, 0                           ; Read-Only handle?
    je near .acc_denied
    call fat_sft_write
    jc near .exit_err
    mov [ss:bp + FR_AX], ax
    jmp .exit_ok
.write_char_dev:
    cmp byte [es:si + SFT_DEV_ID], 1    ; AUX/PRN/NUL/char drv -> discard all CX bytes!
    jae .write_nul
    mov si, dx
    mov bx, cx
    jcxz .write_nul
.wc_lp:
    lodsb
    call con_putc
    loop .wc_lp
    mov [ss:bp + FR_AX], bx
    jmp .exit_ok
.write_nul:
    mov [ss:bp + FR_AX], cx
    jmp .exit_ok

.fn_41_unlink:
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:active_vol_idx], 3
    je near .acc_denied
    cmp byte [cs:path_is_root], 1
    je near .acc_denied
    call fat_validate_exact_name11
    jc near .file_nf
    mov si, fat_name11
    call fat_find_in_dir
    jc near .file_nf
    test byte [es:bx + 11], (ATTR_DIRECTORY | ATTR_VOLUME_ID | ATTR_READONLY)
    jnz near .acc_denied
    ; Refuse unlinking a file that currently has an open SFT entry!
    call fat_is_entry_open_in_sft
    jc near .acc_denied
    mov byte [es:bx], 0xE5
    mov ax, [es:bx + 26]
    push ax
    mov eax, [cs:found_dir_lba]
    mov bx, DBUF_DIR_OFF
    call disk_write_sector
    pop ax
    call fat_free_chain
    jmp .exit_ok

.fn_42_lseek:
    call jft_get_sft_off
    jc .bad_hdl
    mov es, [cs:sft_seg]
    mov ax, cx
    shl eax, 16
    mov ax, dx                  ; EAX = signed 32-bit offset
    mov cl, [ss:bp + FR_AX]     ; AL = origin (0, 1, 2)
    cmp cl, 0
    je .seek_set
    cmp cl, 1
    je .seek_cur
    cmp cl, 2
    je .seek_end
    mov ax, ERR_INVALID_FUNC
    jmp .exit_err
.seek_cur:
    add eax, [es:si + SFT_FILE_POS]
    jmp .seek_set
.seek_end:
    add eax, [es:si + SFT_FILE_SIZE]
.seek_set:
    test eax, eax
    jns .seek_store
    xor eax, eax
.seek_store:
    mov [es:si + SFT_FILE_POS], eax
    mov [ss:bp + FR_AX], ax
    shr eax, 16
    mov [ss:bp + FR_DX], ax
    jmp .exit_ok

.fn_43_chmod:
    mov al, [ss:bp + FR_AX]
    cmp al, 1
    ja near .ext_open_inv
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:path_is_root], 1
    jne .chm_lookup
    cmp byte [ss:bp + FR_AX], 0
    jne near .acc_denied
    mov word [ss:bp + FR_CX], ATTR_DIRECTORY
    jmp .exit_ok
.chm_lookup:
    call fat_validate_exact_name11
    jc near .file_nf
    cmp byte [cs:active_vol_idx], 3
    je .chm_iso
    mov si, fat_name11
    call fat_find_in_dir
    jc .file_nf
    cmp byte [ss:bp + FR_AX], 0
    jne .chm_set
    movzx cx, byte [es:bx + 11]
    mov [ss:bp + FR_CX], cx
    jmp .exit_ok
.chm_iso:
    cmp byte [ss:bp + FR_AX], 0
    jne near .acc_denied
    mov dword [cs:iso_scan_off], 0
    mov si, fat_name11
    call iso_find_in_dir
    jc near .file_nf
    movzx cx, byte [es:bx + 11]
    mov [ss:bp + FR_CX], cx
    jmp .exit_ok
.chm_set:
    mov al, [es:bx + 11]
    and al, ATTR_DIRECTORY
    mov cl, [ss:bp + FR_CX]
    and cl, 0x27
    or al, cl
    mov [es:bx + 11], al
    mov eax, [cs:found_dir_lba]
    mov bx, DBUF_DIR_OFF
    call disk_write_sector
    jmp .exit_ok

.fn_44_ioctl:
    mov al, [ss:bp + FR_AX]
    cmp al, 0x00
    je .ioctl_get_info
    cmp al, 0x01
    je .ioctl_set_info
    cmp al, 0x02
    je .ioctl_cd_rw
    cmp al, 0x03
    je .ioctl_cd_rw
    cmp al, 0x06
    je .ioctl_ready
    cmp al, 0x07
    je .ioctl_ready
    cmp al, 0x08
    je .ioctl_fixed
    cmp al, 0x09
    je .ioctl_local
    mov ax, ERR_INVALID_FUNC
    jmp .exit_err
.ioctl_set_info:
    call jft_get_sft_off
    jc near .bad_hdl
    test byte [ss:bp + FR_DX + 1], 0xFF
    jnz near .ext_open_inv
    jmp .exit_ok
.ioctl_get_info:
    call jft_get_sft_off
    jc near .bad_hdl
    mov es, [cs:sft_seg]
    test word [es:si + SFT_MODE], 0x8000
    jz .ioctl_disk
    mov dx, 0x80D3                      ; CON: Char device, STDIN/STDOUT, ready
    mov al, [es:si + SFT_DEV_ID]
    cmp al, 0
    je .ioctl_set_dx
    mov dx, 0x8084                      ; NUL
    cmp al, 3
    je .ioctl_set_dx
    mov dx, 0xC080                      ; EMMXXXX0 / JLITCD01 (bit 14 = IOCTL R/W supported!)
    cmp al, 4
    jae .ioctl_set_dx
    mov dx, 0x80A0                      ; AUX / PRN
.ioctl_set_dx:
    mov [ss:bp + FR_DX], dx
    jmp .exit_ok
.ioctl_disk:
    movzx dx, byte [es:si + SFT_DEV_ID]
    and dx, 0x001F
    mov [ss:bp + FR_DX], dx
    jmp .exit_ok

.ioctl_cd_rw:
    ; AX=4402h (IOCTL Read -> CMD 03h) / AX=4403h (IOCTL Write -> CMD 0Ch) on JLITCD01!
    call jft_get_sft_off
    jc near .bad_hdl
    mov es, [cs:sft_seg]
    cmp byte [es:si + SFT_DEV_ID], 4
    jne near .ext_open_inv
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    cmp byte [ds:LS_CD_LOADED], 1
    mov di, [ds:LS_CD_DEV_SEG]
    pop ds
    jne near .acc_denied
    ; Build 26-byte driver request packet in CS:ioctl_req_pkt
    mov byte [cs:ioctl_req_pkt + 0], 26
    mov byte [cs:ioctl_req_pkt + 1], 0
    mov al, 0x03
    cmp byte [ss:bp + FR_AX], 0x02
    je .ic_cmd_ok
    mov al, 0x0C
.ic_cmd_ok:
    mov [cs:ioctl_req_pkt + 2], al
    mov word [cs:ioctl_req_pkt + 3], 0
    mov ax, [ss:bp + FR_DX]
    mov [cs:ioctl_req_pkt + 14], ax
    mov ax, [ss:bp + FR_DS]
    mov [cs:ioctl_req_pkt + 16], ax
    mov ax, [ss:bp + FR_CX]
    mov [cs:ioctl_req_pkt + 18], ax
    push ds
    push es
    mov ds, di
    push cs
    pop es
    mov bx, ioctl_req_pkt
    mov ax, [ds:0x0006]
    mov [cs:iso_dev_call + 0], ax
    mov [cs:iso_dev_call + 2], di
    call far [cs:iso_dev_call]
    mov ax, [ds:0x0008]
    mov [cs:iso_dev_call + 0], ax
    call far [cs:iso_dev_call]
    pop es
    pop ds
    test word [cs:ioctl_req_pkt + 3], 0x8000
    jnz .ic_drv_err
    mov ax, [cs:ioctl_req_pkt + 18]
    mov [ss:bp + FR_AX], ax
    jmp .exit_ok
.ic_drv_err:
    mov ax, ERR_NOT_READY
    jmp .exit_err

.ioctl_ready:
    call jft_get_sft_off
    jc near .bad_hdl
    mov byte [ss:bp + FR_AX], 0xFF      ; Ready (crucial for EMMXXXX0 check!)
    jmp .exit_ok
.ioctl_fixed:
    ; BL = drive (0=default, 1=A:, 3=C:, 4=D:) -> 0=removable, 1=fixed
    mov al, [ss:bp + FR_BX]
    test al, al
    jnz .ic_f_exp
    push ds
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov al, [ds:LS_CUR_DRIVE]
    inc al
    pop ds
.ic_f_exp:
    cmp al, 4
    je .ic_f_cd
    dec al
    call fat_select_volume
    jc .ic_l_bad_drv
    mov word [ss:bp + FR_AX], 0x0001    ; Fixed disk (C:)
    cmp byte [cs:active_vol_idx], 2
    je .exit_ok
    mov word [ss:bp + FR_AX], 0x0000    ; Removable (A:)
    jmp .exit_ok
.ic_f_cd:
    push ds
    mov bx, LOW_STUB_SEG
    mov ds, bx
    cmp byte [ds:LS_CD_LOADED], 1
    pop ds
    jne .ic_l_bad_drv
    mov word [ss:bp + FR_AX], 0x0000    ; Removable (D: CD-ROM)
    jmp .exit_ok
.ioctl_local:
    ; BL = drive (0=default, 1=A:, 3=C:, 4=D: CD-ROM) -> DX bit 12 = Remote/Redirector
    mov al, [ss:bp + FR_BX]
    test al, al
    jnz .ic_l_exp
    push ds
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov al, [ds:LS_CUR_DRIVE]
    inc al
    pop ds
.ic_l_exp:
    cmp al, 4
    jne .ic_l_not_cd
    push ds
    mov bx, LOW_STUB_SEG
    mov ds, bx
    cmp byte [ds:LS_CD_LOADED], 1
    pop ds
    jne .ic_l_bad_drv
    mov word [ss:bp + FR_DX], 0x1000    ; Bit 12 = Remote / MSCDEX Redirector drive!
    jmp .exit_ok
.ic_l_not_cd:
    dec al
    call fat_select_volume
    jc .ic_l_bad_drv
    mov word [ss:bp + FR_DX], 0x0000
    jmp .exit_ok
.ic_l_bad_drv:
    mov ax, ERR_INVALID_DRIVE
    jmp .exit_err

.fn_45_dup:
    call jft_get_sft_off
    jc near .bad_hdl
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ds, [ds:LS_CUR_PSP]
    mov cl, [ds:0x0018 + bx]
    xor di, di
.dup_f:
    cmp di, 20
    jae .dup_full
    cmp byte [ds:0x0018 + di], 0xFF
    je .dup_ok
    inc di
    jmp .dup_f
.dup_ok:
    mov [ds:0x0018 + di], cl
    pop ds
    mov es, [cs:sft_seg]
    inc word [es:si + SFT_REF_COUNT]
    mov [ss:bp + FR_AX], di
    jmp .exit_ok
.dup_full:
    pop ds
    jmp .too_many_files

.fn_46_dup2:
    call jft_get_sft_off        ; Verify BX valid
    jc near .bad_hdl
    cmp cx, 20
    jae near .bad_hdl
    cmp bx, cx
    je near .exit_ok            ; dup2(fd, fd) is a no-op (never close or corrupt SFT!)
    push bx
    mov bx, cx
    call sft_close_handle       ; Close target CX if open
    pop bx
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ds, [ds:LS_CUR_PSP]
    mov al, [ds:0x0018 + bx]
    mov di, cx
    mov [ds:0x0018 + di], al
    movzx si, al
    shl si, 5
    pop ds
    mov es, [cs:sft_seg]
    inc word [es:si + SFT_REF_COUNT]
    jmp .exit_ok

.fn_56_rename:
    ; DS:DX = old path, ES:DI = new path (supports in-place rename & same-drive move!)
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:active_vol_idx], 3
    je near .acc_denied
    cmp byte [cs:path_is_root], 1
    je near .acc_denied
    call fat_validate_exact_name11
    jc near .file_nf
    cmp byte [cs:fat_name11], '.'
    je near .acc_denied
    mov [cs:ren_old_dir_clus], ax
    mov si, fat_name11
    call fat_find_in_dir
    jc near .file_nf
    test byte [es:bx + 11], ATTR_VOLUME_ID
    jnz near .acc_denied
    ; Refuse renaming an open file
    call fat_is_entry_open_in_sft
    jc near .acc_denied
    ; Save old entry LBA, offset, volume & full 32-byte directory entry
    mov eax, [cs:found_dir_lba]
    mov [cs:ren_old_lba], eax
    mov ax, [cs:found_dir_off]
    mov [cs:ren_old_off], ax
    mov al, [cs:active_vol_idx]
    mov [cs:ren_old_vol], al
    push si
    push di
    mov si, bx
    mov di, ren_saved_ent
    mov cx, 32
.ren_sv:
    mov al, [es:si]
    mov [cs:di], al
    inc si
    inc di
    loop .ren_sv
    pop di
    pop si

    ; Parse new destination path from ES:DI
    push ds
    mov ds, [ss:bp + FR_ES]
    mov dx, [ss:bp + FR_DI]
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    pop ds
    jc near .exit_err
    mov [cs:ren_new_dir_clus], ax
    mov al, [cs:active_vol_idx]
    cmp al, [cs:ren_old_vol]
    je .ren_same_vol
    mov ax, ERR_NOT_SAME_DEV
    jmp .exit_err
.ren_same_vol:
    cmp byte [cs:path_is_root], 1
    je near .acc_denied
    call fat_validate_exact_name11
    jc near .acc_denied
    cmp byte [cs:fat_name11], '.'
    je near .acc_denied
    ; Fail if target filename already exists in destination directory!
    mov ax, [cs:ren_new_dir_clus]
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    mov si, fat_name11
    call fat_find_in_dir
    jnc near .acc_denied

    mov ax, [cs:ren_new_dir_clus]
    cmp ax, [cs:ren_old_dir_clus]
    jne .ren_cross_dir

    ; Same directory: overwrite 11-byte name in-place
    mov es, [cs:fat_buf_seg]
    mov eax, [cs:ren_old_lba]
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    jc near .acc_denied
    mov di, DBUF_DIR_OFF
    add di, [cs:ren_old_off]
    mov si, fat_name11
    mov cx, 11
.ren_cp:
    mov al, [cs:si]
    mov [es:di], al
    inc si
    inc di
    loop .ren_cp
    mov eax, [cs:ren_old_lba]         ; Restore LBA (AL was clobbered by .ren_cp!)
    mov bx, DBUF_DIR_OFF
    call disk_write_sector
    jmp .exit_ok

.ren_cross_dir:
    ; Prevent moving a directory into itself!
    test byte [cs:ren_saved_ent + 11], ATTR_DIRECTORY
    jz .ren_alloc_new
    mov dx, [cs:ren_saved_ent + 26]
    cmp ax, dx
    je near .acc_denied
.ren_alloc_new:
    call fat_alloc_dir_entry
    jc near .acc_denied
    ; Copy ren_saved_ent (32B) into ES:BX, replacing first 11 bytes with fat_name11
    mov di, bx
    mov si, ren_saved_ent
    mov cx, 32
.ren_cp32:
    mov al, [cs:si]
    mov [es:di], al
    inc si
    inc di
    loop .ren_cp32
    mov di, bx
    mov si, fat_name11
    mov cx, 11
.ren_cp11:
    mov al, [cs:si]
    mov [es:di], al
    inc si
    inc di
    loop .ren_cp11
    mov eax, [cs:found_dir_lba]
    mov bx, DBUF_DIR_OFF
    call disk_write_sector
    jc near .acc_denied

    ; Delete old entry
    mov eax, [cs:ren_old_lba]
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    jc near .acc_denied
    mov di, DBUF_DIR_OFF
    add di, [cs:ren_old_off]
    mov byte [es:di], 0xE5
    call disk_write_sector

    ; If moved entry was a subdirectory, update its '..' parent cluster pointer!
    test byte [cs:ren_saved_ent + 11], ATTR_DIRECTORY
    jz .ren_done_ok
    mov ax, [cs:ren_saved_ent + 26]
    cmp ax, 2
    jb .ren_done_ok
    call fat_cluster_to_lba
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    jc .ren_done_ok
    cmp word [es:DBUF_DIR_OFF + 32], '..'
    jne .ren_done_ok
    mov dx, [cs:ren_new_dir_clus]
    mov [es:DBUF_DIR_OFF + 32 + 26], dx
    call disk_write_sector
.ren_done_ok:
    jmp .exit_ok

.fn_57_ftime:
    mov al, [ss:bp + FR_AX]
    cmp al, 1
    ja near .ext_open_inv
    call jft_get_sft_off
    jc near .bad_hdl
    mov es, [cs:sft_seg]
    cmp al, 0
    jne .ft_set
    mov cx, [es:si + SFT_TIME]
    mov dx, [es:si + SFT_DATE]
    mov [ss:bp + FR_CX], cx
    mov [ss:bp + FR_DX], dx
    jmp .exit_ok
.ft_set:
    mov [es:si + SFT_TIME], cx
    mov [es:si + SFT_DATE], dx
    or word [es:si + SFT_FLAGS], 1      ; Mark SFT dirty so CLOSE commits timestamp to disk!
    jmp .exit_ok

; --- FINDFIRST (4Eh) / FINDNEXT (4Fh) ---
.fn_4e_findfirst:
    ; DS:DX = wildcard filespec, CX = search attribute mask
    mov word [cs:dir_start_idx], 0
    mov [cs:dir_want_vol], cl
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:path_is_root], 1
    je .no_more_files

    ; Populate DTA search state at [LS_CUR_DTA_SEG:LS_CUR_DTA_OFF]:
    ;   +00: word dir_cluster
    ;   +02: word next_entry_idx
    ;   +04: byte search_attr
    ;   +05: 11-byte wildcard pattern
    push ds
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov es, [ds:LS_CUR_DTA_SEG]
    mov di, [ds:LS_CUR_DTA_OFF]
    pop ds
    mov [es:di + 0], ax
    mov word [es:di + 2], 0
    mov cl, [ss:bp + FR_CX]
    mov [es:di + 4], cl
    mov al, [cs:active_vol_idx]
    mov [es:di + 0x10], al
    cmp al, 3
    jne .ff_fat_vol_chk
    ; For ISO-9660 (Drive D:), pack 24-bit dir LBA in DTA[0..2], dir sector count in DTA[3],
    ; and 32-bit byte scan offset in DTA[0x11..0x14]!
    cmp cl, ATTR_VOLUME_ID
    jne .ff_iso_dir_ok
    ; Exclusive ATTR_VOLUME_ID (0x08): always query the disc's root PVD volume label!
    mov eax, [cs:iso_root_lba]
    mov [cs:iso_cur_dir_lba], eax
    mov eax, [cs:iso_root_len]
    mov [cs:iso_cur_dir_len], eax
.ff_iso_dir_ok:
    mov eax, [cs:iso_cur_dir_lba]
    mov [es:di + 0], eax
    mov eax, [cs:iso_cur_dir_len]
    add eax, 2047
    shr eax, 11
    test eax, eax
    jnz .ff_iso_sc_nz
    mov al, 1
.ff_iso_sc_nz:
    cmp eax, 255
    jbe .ff_iso_sc_ok
    mov al, 255
.ff_iso_sc_ok:
    mov [es:di + 3], al
    mov dword [es:di + 0x11], 0
    test byte [ss:bp + FR_CX], ATTR_VOLUME_ID
    jz .ff_copy_pat
    mov eax, [cs:iso_cur_dir_lba]
    cmp eax, [cs:iso_root_lba]
    jne .ff_copy_pat
    mov dword [es:di + 0x11], 0xFFFFFFFF ; Check PVD volume label first!
    jmp short .ff_copy_pat
.ff_fat_vol_chk:
    cmp cl, ATTR_VOLUME_ID
    jne .ff_copy_pat
    mov word [es:di + 0], 0             ; Exclusive ATTR_VOLUME_ID (0x08): always search root dir!
.ff_copy_pat:
    push di
    add di, 5
    mov si, fat_name11
    mov cx, 11
.ff_pat:
    mov al, [cs:si]
    mov [es:di], al
    inc si
    inc di
    loop .ff_pat
    pop di

.fn_4f_findnext:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ds, [ds:LS_CUR_DTA_SEG]
    mov di, [ss:bp + FR_DI]     ; keep safe, load DTA offset into SI_DTA
    push ax
    mov es, ax
    mov si, [es:LS_CUR_DTA_OFF] ; DS:SI -> DTA!
    pop ax

    mov al, [ds:si + 0x10]
    call fat_select_volume
    jc near .no_more_files

    ; Copy 11-byte pattern from DTA+5 to CS:fat_name11
    push di
    mov cx, 11
    mov di, fat_name11
.fn_cp_p:
    mov al, [ds:si + 5]
    mov [cs:di], al
    inc si
    inc di
    loop .fn_cp_p
    sub si, 11
    pop di

.fn_retry:
    cmp byte [ds:si + 0x10], 3
    je .fn_retry_iso

    mov ax, [ds:si + 0]         ; dir_cluster
    mov cx, [ds:si + 2]         ; next_entry_idx
    mov [cs:dir_start_idx], cx
    mov cl, [ds:si + 4]         ; search_attr
    mov [cs:dir_want_vol], cl

    push ds
    push si
    mov si, fat_name11
    call fat_find_in_dir        ; Out: ES:BX = matched 32-byte dir entry
    pop si
    pop ds
    jc near .no_more_files

    ; Advance next_entry_idx in DTA to found_entry_idx + 1
    mov ax, [cs:found_entry_idx]
    inc ax
    mov [ds:si + 2], ax
    jmp .fn_attr_filter

.fn_retry_iso:
    mov eax, [ds:si + 0]
    and eax, 0x00FFFFFF
    mov [cs:iso_cur_dir_lba], eax
    movzx eax, byte [ds:si + 3]
    shl eax, 11
    mov [cs:iso_cur_dir_len], eax
    mov eax, [ds:si + 0x11]
    mov [cs:iso_scan_off], eax
    mov cl, [ds:si + 4]
    mov [cs:dir_want_vol], cl

    push ds
    push si
    mov si, fat_name11
    call iso_find_in_dir
    pop si
    pop ds
    jc .no_more_files

    mov eax, [cs:iso_next_off]
    mov [ds:si + 0x11], eax

.fn_attr_filter:
    ; Filter by DOS search attribute rules:
    ; Normal search (attr=0) matches normal/RO/archive; Directory/Hidden/System/Vol require mask bit!
    mov al, [es:bx + 11]
    mov cl, [ds:si + 4]
    cmp cl, ATTR_VOLUME_ID
    jne .fn_chk_attr
    test al, ATTR_VOLUME_ID
    jz .fn_retry
    jmp .fn_fill_dta
.fn_chk_attr:
    mov ah, al
    and ah, (ATTR_HIDDEN | ATTR_SYSTEM | ATTR_DIRECTORY | ATTR_VOLUME_ID)
    jz .fn_fill_dta
    not cl
    test ah, cl
    jnz .fn_retry

.fn_fill_dta:
    mov [ds:si + 0x15], al
    mov ax, [es:bx + 22]
    mov [ds:si + 0x16], ax
    mov ax, [es:bx + 24]
    mov [ds:si + 0x18], ax
    mov eax, [es:bx + 28]
    mov [ds:si + 0x1A], eax

    ; Format 8.3 ASCIIZ filename into DTA + 0x1E
    lea di, [si + 0x1E]
    ; Check "." or ".."
    cmp byte [es:bx], '.'
    jne .fn_fmt_std
    mov byte [ds:di], '.'
    inc di
    cmp byte [es:bx + 1], '.'
    jne .fn_nul_term
    mov byte [ds:di], '.'
    inc di
    jmp .fn_nul_term

.fn_fmt_std:
    test byte [es:bx + 11], ATTR_VOLUME_ID
    jz .fn_fmt_83
    ; Volume ID: copy up to 11 chars without inserting '.' and trim trailing spaces!
    mov cx, 11
    mov dx, di
.fn_vol_cp:
    mov al, [es:bx]
    mov [ds:di], al
    inc bx
    inc di
    loop .fn_vol_cp
.fn_vol_trim:
    cmp di, dx
    jbe .fn_nul_term
    cmp byte [ds:di - 1], ' '
    jne .fn_nul_term
    dec di
    jmp .fn_vol_trim

.fn_fmt_83:
    mov cx, 8
    mov dx, bx
.fn_stem:
    mov al, [es:bx]
    cmp al, ' '
    je .fn_stem_end
    mov [ds:di], al
    inc di
    inc bx
    loop .fn_stem
.fn_stem_end:
    mov bx, dx
    cmp byte [es:bx + 8], ' '
    je .fn_nul_term
    mov byte [ds:di], '.'
    inc di
    add bx, 8
    mov cx, 3
.fn_ext:
    mov al, [es:bx]
    cmp al, ' '
    je .fn_nul_term
    mov [ds:di], al
    inc di
    inc bx
    loop .fn_ext
.fn_nul_term:
    mov byte [ds:di], 0
    jmp .exit_ok

.no_more_files:
    mov ax, ERR_NO_MORE_FILES
    jmp .exit_err

; =============================================================================
; Program Execution (AX=4B00h Load & Execute: .COM and MZ .EXE!) & Termination
; =============================================================================
.fn_4b_exec:
    mov al, [ss:bp + FR_AX]
    mov [cs:exec_subfn], al
    cmp al, 0x00
    je .exec_load_go
    cmp al, 0x03
    je .exec_load_go
    mov ax, ERR_INVALID_FUNC
    jmp .exit_err

.exec_load_go:
    ; DS:DX = program/overlay path, ES:BX = parameter block:
    ;   AL=00h: +00 word env_seg, +02 far ptr cmd_tail, +06 fcb1, +0A fcb2
    ;   AL=03h: +00 word load_seg, +02 word reloc_factor (Load Overlay!)
    mov es, [ss:bp + FR_ES]
    cmp byte [cs:exec_subfn], 0x03
    je .save_ovl_pb
    mov ax, [es:bx + 0x00]
    mov [cs:exec_req_env], ax
    mov ax, [es:bx + 0x02]
    mov [cs:exec_tail_off], ax
    mov ax, [es:bx + 0x04]
    mov [cs:exec_tail_seg], ax
    jmp .cp_exec_path
.save_ovl_pb:
    mov ax, [es:bx + 0x00]
    mov [cs:mz_load_seg], ax
    mov ax, [es:bx + 0x02]
    mov [cs:mz_reloc_fac], ax
.cp_exec_path:

    ; Copy caller's program path string into CS:exec_path_buf
    push si
    push di
    mov si, dx
    mov di, exec_path_buf
    mov cx, 63
.ep_cp:
    lodsb
    call to_upper_al
    mov [cs:di], al
    inc di
    test al, al
    jz .ep_done
    loop .ep_cp
    mov byte [cs:di], 0
.ep_done:
    pop di
    pop si

    ; Extract 8-char program stem for MCB_NAME (so MEM /C shows exact names!)
    call extract_exec_mcb_name
    mov byte [cs:exec_child_ext], 0

    ; Open target executable via internal file lookup
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    call fat_resolve_parent
    jc near .exit_err
    cmp byte [cs:path_is_root], 1
    je near .file_nf
    mov si, fat_name11
    cmp byte [cs:active_vol_idx], 3
    je .exec_find_iso
    call fat_find_in_dir
    jc near .file_nf
    jmp .exec_found_ok
.exec_find_iso:
    mov dword [cs:iso_scan_off], 0
    call iso_find_in_dir
    jc near .file_nf
    mov eax, [cs:iso_found_lba]
    mov [cs:found_dir_lba], eax
.exec_found_ok:
    test byte [es:bx + 11], (ATTR_DIRECTORY | ATTR_VOLUME_ID)
    jnz near .acc_denied

    ; Bind temporary kernel SFT slot (MAX_SFT_ENTRIES - 1) to read executable
    mov cx, [es:bx + 26]
    mov edx, [es:bx + 28]
    mov [cs:exec_file_size], edx
    mov si, (MAX_SFT_ENTRIES - 1) * SFT_ENTRY_SIZE
    mov es, [cs:sft_seg]
    mov word [es:si + SFT_REF_COUNT], 1
    mov word [es:si + SFT_MODE], 0
    mov al, [cs:active_vol_idx]
    or al, 0x80
    mov [es:si + SFT_DEV_ID], al
    mov [es:si + SFT_START_CLUSTER], cx
    mov [es:si + SFT_CUR_CLUSTER], cx
    mov word [es:si + SFT_CUR_CLUSTER_IDX], 0
    mov [es:si + SFT_FILE_SIZE], edx
    mov dword [es:si + SFT_FILE_POS], 0
    mov eax, [cs:found_dir_lba]
    mov [es:si + SFT_DIR_SECTOR], eax

    ; Zero CS:exec_mz_hdr before reading first 32 bytes (prevents stale 'MZ' on <32B .COM!)
    push es
    push di
    push cs
    pop es
    mov di, exec_mz_hdr
    mov cx, 16
    xor ax, ax
    rep stosw
    pop di
    pop es

    push ds
    push cs
    pop ds
    mov dx, exec_mz_hdr
    mov cx, 32
    call fat_sft_read
    pop ds
    jc near .exec_bad_fmt

    ; AL=03h (Load Overlay): skip environment & PSP allocation, load directly into mz_load_seg!
    cmp byte [cs:exec_subfn], 0x03
    je near .load_overlay_4b03

    ; Build child Environment Block (allocated in UMB first so it takes 0 B low RAM!)
    mov word [cs:exec_env_seg], 0
    call exec_build_child_env   ; Out: CF=0, [cs:exec_env_seg]; CF=1 on OOM
    jc near .exec_oom

    ; Check MZ header
    mov ax, [cs:exec_mz_hdr + 0]
    cmp ax, 0x5A4D              ; 'MZ'
    je near .load_mz_exe
    cmp ax, 0x4D5A              ; 'ZM'
    je near .load_mz_exe

    ; --- .COM Binary Loader ---
    ; Validate 1 <= exec_file_size <= 0xFEFE (must fit in 64KB segment with 256B PSP + 2B RET!)
    mov eax, [cs:exec_file_size]
    test eax, eax
    jz near .exec_bad_fmt
    cmp eax, 0xFEFE
    ja near .exec_bad_fmt

    ; Minimum paragraphs required to hold 256B PSP + .COM image + 64B initial stack
    add eax, 0x014F
    shr eax, 4
    mov di, ax                  ; DI = min_com_paras

    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov dx, MCB_OWNER_DOS       ; Temporary owner until PSP segment known
    cmp byte [ds:LS_UMB_LINK_STATE], 0
    je .com_low_max
    mov bl, [ds:LS_ALLOC_STRAT]
    test bl, (ALLOC_HIGH_ONLY | ALLOC_HIGH_FIRST)
    jz .com_low_max
    ; When LOADHIGH is active: allocate the entire largest free UMB block (if >= min_com_paras)!
    ; That supports .COM programs with large .bss (like COMMAND.COM, CHKDSK, EDIT) while letting
    ; UMB TSRs/COMMAND.COM shrink their block cleanly via AH=4Ah!
    mov cx, 0xFFFF
    call umb_raw_alloc          ; Out: CF=1, DX = largest free UMB paragraphs
    cmp dx, di
    jb .com_umb_miss
    mov cx, dx
    mov dx, MCB_OWNER_DOS
    call umb_raw_alloc
    jnc .com_got_blk
.com_umb_miss:
    test byte [ds:LS_ALLOC_STRAT], ALLOC_HIGH_ONLY
    jnz near .exec_oom

.com_low_max:
    ; Query max free Conventional paragraphs & verify >= min_com_paras before loading!
    push si
    push di
    mov si, SYS_MCB_SEG
    mov di, [ds:LS_BRIDGE_MCB_SEG]
    mov cx, 0xFFFF
    mov bl, ALLOC_FIRST_FIT
    call mcb_alloc_in_chain     ; Out: CF=1, BX = largest free low block
    pop di
    pop si
    cmp bx, di
    jb near .exec_oom
    cmp bx, 0x0040
    jb near .exec_oom
    push si
    push di
    mov si, SYS_MCB_SEG
    mov di, [ds:LS_BRIDGE_MCB_SEG]
    mov cx, bx
    mov dx, MCB_OWNER_DOS
    mov bl, [ds:LS_ALLOC_STRAT]
    call mcb_alloc_in_chain
    pop di
    pop si
    jc near .exec_oom

.com_got_blk:
    mov [cs:exec_psp_seg], ax
    ; Stamp owner = PSP segment & 8-char name on MCB and env MCB!
    call exec_stamp_mcb_owners
    call exec_init_child_psp

    ; Rewind file to 0 and read entire .COM image into [exec_psp_seg : 0x0100]
    mov es, [cs:sft_seg]
    mov si, (MAX_SFT_ENTRIES - 1) * SFT_ENTRY_SIZE
    mov dword [es:si + SFT_FILE_POS], 0
    push ds
    mov ds, [cs:exec_psp_seg]
    mov dx, 0x0100
    mov ecx, [cs:exec_file_size]
    call fat_sft_read
    pop ds
    jc near .exec_load_fail
    mov es, [cs:sft_seg]
    mov word [es:si + SFT_REF_COUNT], 0

    ; Compute initial SP for .COM (min(block_paras * 16, 0xFFFE) & ~1, push 0x0000!)
    mov ax, [cs:exec_psp_seg]
    dec ax
    mov es, ax
    mov bx, [es:MCB_SIZE]
    cmp bx, 0x1000
    jb .com_small_sp
    mov bx, 0xFFFE
    jmp .com_set_entry
.com_small_sp:
    shl bx, 4
    sub bx, 2
    and bx, 0xFFFE
.com_set_entry:
    mov es, [cs:exec_psp_seg]
    mov word [es:bx], 0x0000    ; Near RET -> PSP:0000 (INT 20h)!
    mov [cs:exec_init_ss], es
    mov [cs:exec_init_sp], bx
    mov [cs:exec_init_cs], es
    mov word [cs:exec_init_ip], 0x0100
    jmp .launch_child_process

.load_overlay_4b03:
    mov ax, [cs:exec_mz_hdr + 0]
    cmp ax, 0x5A4D              ; 'MZ'
    je .ovl_mz
    cmp ax, 0x4D5A              ; 'ZM'
    je .ovl_mz
    ; Raw binary overlay: load entire file at mz_load_seg:0000 with 0 relocations
    mov dword [cs:mz_hdr_bytes], 0
    mov eax, [cs:exec_file_size]
    mov [cs:mz_img_bytes], eax
    mov word [cs:exec_mz_hdr + 0x06], 0
    jmp .mz_read_image
.ovl_mz:
    movzx eax, word [cs:exec_mz_hdr + 0x04]
    test eax, eax
    jz near .exec_bad_fmt
    shl eax, 9
    movzx ebx, word [cs:exec_mz_hdr + 0x02]
    cmp ebx, 512
    jae .ovl_exact
    test bx, bx
    jz .ovl_exact
    sub eax, 512
    add eax, ebx
.ovl_exact:
    movzx ebx, word [cs:exec_mz_hdr + 0x08]
    shl ebx, 4
    cmp eax, ebx
    jb near .exec_bad_fmt
    mov [cs:mz_hdr_bytes], ebx
    sub eax, ebx
    mov [cs:mz_img_bytes], eax
    jmp .mz_read_image

    ; --- MZ .EXE Binary Loader (with Full Relocation Fixups!) ---
.load_mz_exe:
    ; MZ Header fields:
    ; +02: last_page_bytes, +04: total_512_pages, +06: reloc_count, +08: hdr_paras
    ; +0A: min_extra_paras, +0C: max_extra_paras, +0E: init_ss, +10: init_sp
    ; +14: init_ip, +16: init_cs, +18: reloc_table_off
    movzx eax, word [cs:exec_mz_hdr + 0x04]
    test eax, eax
    jz near .exec_bad_fmt
    shl eax, 9                  ; pages * 512
    movzx ebx, word [cs:exec_mz_hdr + 0x02]
    cmp ebx, 512
    jae .mz_pages_exact
    test bx, bx
    jz .mz_pages_exact
    sub eax, 512
    add eax, ebx
.mz_pages_exact:
    ; Detect appended 32-bit DOS extender payload (LE/LX/W4/3P/COFF: DOS/4GW,
    ; DJGPP/CWSDPMI, PMODE/W, CauseWay, Phar Lap) when file extends >512B past MZ image.
    mov edx, eax
    add edx, 512
    cmp [cs:exec_file_size], edx
    jbe .mz_no_ext
    mov byte [cs:exec_child_ext], 1
.mz_no_ext:
    movzx ebx, word [cs:exec_mz_hdr + 0x08]
    shl ebx, 4                  ; header bytes
    cmp eax, ebx
    jb near .exec_bad_fmt
    mov [cs:mz_hdr_bytes], ebx
    sub eax, ebx                ; EAX = load module image bytes
    mov [cs:mz_img_bytes], eax

    add eax, 15
    shr eax, 4                  ; Image paragraphs
    add eax, 0x10               ; +16 paragraphs for 256-byte PSP!
    cmp eax, 0xFFFF
    ja near .exec_oom
    mov [cs:mz_base_paras], ax

    movzx ebx, word [cs:exec_mz_hdr + 0x0A]     ; minalloc
    add ebx, eax
    cmp ebx, 0xFFFF
    jbe .mz_min_ok
    mov ebx, 0xFFFF
.mz_min_ok:
    mov [cs:mz_min_paras], bx

    ; Compute desired paragraphs = base + maxalloc (clamped to 0xFFFF)
    movzx ecx, word [cs:mz_base_paras]
    movzx edx, word [cs:exec_mz_hdr + 0x0C]
    test dx, dx
    jnz .mz_calc_des
    movzx ecx, word [cs:mz_min_paras] ; If maxalloc==0, allocate min_paras
    jmp .mz_do_alloc
.mz_calc_des:
    add ecx, edx
    cmp ecx, 0xFFFF
    jbe .mz_do_alloc
    mov ecx, 0xFFFF

.mz_do_alloc:
    mov dx, MCB_OWNER_DOS
    call dos_alloc_mem
    jnc .mz_got_blk
    ; BX = largest free block; check if BX >= mz_min_paras!
    cmp bx, [cs:mz_min_paras]
    jb .exec_oom
    mov cx, bx
    mov dx, MCB_OWNER_DOS
    call dos_alloc_mem
    jc .exec_oom

.mz_got_blk:
    mov [cs:exec_psp_seg], ax
    add ax, 0x0010              ; Load segment right after 256-byte PSP!
    mov [cs:mz_load_seg], ax
    mov [cs:mz_reloc_fac], ax
    call exec_stamp_mcb_owners
    call exec_init_child_psp

.mz_read_image:
    ; Seek to mz_hdr_bytes and read mz_img_bytes in 32 KB chunks into mz_load_seg:0000!
    mov es, [cs:sft_seg]
    mov si, (MAX_SFT_ENTRIES - 1) * SFT_ENTRY_SIZE
    mov eax, [cs:mz_hdr_bytes]
    mov [es:si + SFT_FILE_POS], eax

    mov edi, [cs:mz_img_bytes]
    mov bx, [cs:mz_load_seg]
.mz_rd_lp:
    test edi, edi
    jz .mz_apply_relocs
    mov ecx, 0x8000             ; Read 32 KB per chunk
    cmp edi, ecx
    jae .mz_chunk_ok
    mov ecx, edi
.mz_chunk_ok:
    push ds
    push bx
    push edi
    mov ds, bx
    xor dx, dx
    call fat_sft_read
    pop edi
    pop bx
    pop ds
    jc near .exec_load_fail
    movzx eax, ax
    test eax, eax
    jz .mz_apply_relocs
    sub edi, eax
    add bx, 0x0800              ; Advance destination segment by 32 KB (0x800 paras)
    jmp .mz_rd_lp

.mz_apply_relocs:
    mov cx, [cs:exec_mz_hdr + 0x06]     ; Relocation count
    jcxz .mz_relocs_done
    movzx eax, word [cs:exec_mz_hdr + 0x18]
    mov es, [cs:sft_seg]
    mov si, (MAX_SFT_ENTRIES - 1) * SFT_ENTRY_SIZE
    mov [es:si + SFT_FILE_POS], eax

    mov di, cx                  ; Remaining relocations
.mz_rel_lp:
    test di, di
    jz .mz_relocs_done
    ; Read 1 relocation entry (4 bytes: word offset, word rel_seg)
    push ds
    push di
    push cs
    pop ds
    mov dx, mz_reloc_pair
    mov cx, 4
    call fat_sft_read
    pop di
    pop ds
    jc .mz_relocs_done
    cmp ax, 4
    jne .mz_relocs_done
    mov bx, [cs:mz_reloc_pair + 0]      ; Offset
    mov ax, [cs:mz_reloc_pair + 2]      ; Relative segment
    add ax, [cs:mz_load_seg]
    ; Normalize ES:BX so offset == 0xFFFF never triggers #GP(0) or wraps 64 KB!
    mov cx, bx
    shr cx, 4
    add ax, cx
    and bx, 0x000F
    mov es, ax
    mov dx, [cs:mz_reloc_fac]
    add [es:bx], dx                     ; Apply segment relocation!
    dec di
    jmp .mz_rel_lp

.mz_relocs_done:
    mov es, [cs:sft_seg]
    mov si, (MAX_SFT_ENTRIES - 1) * SFT_ENTRY_SIZE
    mov word [es:si + SFT_REF_COUNT], 0
    cmp byte [cs:exec_subfn], 0x03
    je near .exit_ok

    mov ax, [cs:mz_load_seg]
    add ax, [cs:exec_mz_hdr + 0x0E]
    mov [cs:exec_init_ss], ax
    mov ax, [cs:exec_mz_hdr + 0x10]
    mov [cs:exec_init_sp], ax
    mov ax, [cs:mz_load_seg]
    add ax, [cs:exec_mz_hdr + 0x16]
    mov [cs:exec_init_cs], ax
    mov ax, [cs:exec_mz_hdr + 0x14]
    mov [cs:exec_init_ip], ax

.launch_child_process:
    ; Save Parent's SS:SP & Current DTA inside Parent's PSP!
    mov ax, LOW_STUB_SEG
    mov ds, ax
    dec byte [ds:LS_INDOS_FLAG]         ; Child starts with InDOS == 0!

    mov es, [ds:LS_CUR_PSP]             ; Parent PSP
    mov [es:0x002E], sp
    mov [es:0x0030], ss
    mov ax, ss
    cmp ax, [cs:fat_buf_seg]
    jne .lcp_no_kstk
    mov ax, sp
    add ax, 42
    cmp ax, [cs:i21_kstack_top]
    jne .lcp_no_kstk
    mov [cs:i21_kstack_top], sp         ; Reserve parent's 42-byte EXEC frame
.lcp_no_kstk:
    mov ax, [ds:LS_CUR_DTA_OFF]
    mov [es:0x0038], ax
    mov ax, [ds:LS_CUR_DTA_SEG]
    mov [es:0x003A], ax
    mov al, [cs:dpmi_auto_suppress]
    mov [es:0x003C], al                 ; Save parent's DPMI-auto-suppress state
    mov al, [cs:exec_child_ext]
    or  [cs:dpmi_auto_suppress], al     ; Suppress built-in DPMI for self-extending child & its spawns

    ; Activate Child PSP & default DTA = child_psp:0080
    mov ax, [cs:exec_psp_seg]
    mov [ds:LS_CUR_PSP], ax
    mov word [ds:LS_CUR_DTA_OFF], 0x0080
    mov [ds:LS_CUR_DTA_SEG], ax

    ; Switch to Child SS:SP, DS=ES=child_psp, and jump to Child CS:IP!
    cli
    mov ss, [cs:exec_init_ss]
    mov sp, [cs:exec_init_sp]
    mov ds, ax
    mov es, ax
    push word 0x0202                    ; IF = 1
    push word [cs:exec_init_cs]
    push word [cs:exec_init_ip]
    xor ax, ax
    xor bx, bx
    xor cx, cx
    xor dx, dx
    xor si, si
    xor di, di
    xor bp, bp
    iret

.exec_load_fail:
    cmp byte [cs:exec_subfn], 0x03
    je .exec_bad_fmt
    mov dx, [cs:exec_psp_seg]
    call mcb_free_by_owner
    mov word [cs:exec_env_seg], 0
.exec_bad_fmt:
    mov ax, ERR_INVALID_FORMAT
    jmp short .exec_cleanup_err

.exec_oom:
    mov ax, ERR_INSUFFICIENT_MEM
.exec_cleanup_err:
    push ax
    mov es, [cs:sft_seg]
    mov si, (MAX_SFT_ENTRIES - 1) * SFT_ENTRY_SIZE
    mov word [es:si + SFT_REF_COUNT], 0
    cmp byte [cs:exec_subfn], 0x03
    je .exec_err_pop
    mov ax, [cs:exec_env_seg]
    test ax, ax
    jz .exec_err_pop
    dec ax
    mov es, ax
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    call mcb_coalesce_all
.exec_err_pop:
    pop ax
    jmp .exit_err

; --- Termination: AH=00h, AH=4Ch, and TSR AH=31h ---
.fn_00_term:
    mov byte [ss:bp + FR_AX], 0
.fn_4c_exit:
    movzx ax, byte [ss:bp + FR_AX]      ; AL = exit code, AH = 0 (normal exit)
    mov byte [cs:term_is_tsr], 0
    jmp .terminate_common

.fn_31_tsr:
    movzx ax, byte [ss:bp + FR_AX]
    mov ah, 0x03                        ; AH = 3 (TSR termination type)
    mov byte [cs:term_is_tsr], 1
    mov dx, [ss:bp + FR_DX]             ; Paragraphs to keep resident
    mov [cs:term_tsr_paras], dx

.terminate_common:
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov [ds:LS_LAST_RC], ax
    mov byte [ds:LS_INDOS_FLAG], 0

    mov cx, [ds:LS_CUR_PSP]
    cmp cx, [ds:LS_SHELL_PSP]
    je .ignore_shell_exit               ; Root COMMAND.COM never terminates!

    mov es, cx
    mov di, [es:0x0016]                 ; Parent PSP segment!
    ; Restore saved INT 22h, 23h, 24h from terminating PSP
    push ds
    xor bx, bx
    mov ds, bx
    mov ax, [es:0x000A]
    mov [ds:0x22*4 + 0], ax
    mov ax, [es:0x000C]
    mov [ds:0x22*4 + 2], ax
    mov ax, [es:0x000E]
    mov [ds:0x23*4 + 0], ax
    mov ax, [es:0x0010]
    mov [ds:0x23*4 + 2], ax
    mov ax, [es:0x0012]
    mov [ds:0x24*4 + 0], ax
    mov ax, [es:0x0014]
    mov [ds:0x24*4 + 2], ax
    pop ds

    cmp byte [cs:term_is_tsr], 1
    je .do_tsr_shrink

    ; Normal exit: close handles and free ALL MCBs owned by child PSP CX!
    call psp_close_all_handles
    mov dx, cx
    call mcb_free_by_owner
    jmp .restore_parent

.do_tsr_shrink:
    ; Shrink PSP MCB to term_tsr_paras (do NOT auto-free [PSP:002Ch], matching real MS-DOS 6.22!)
    mov ax, cx
    dec ax
    mov es, ax
    mov bx, [cs:term_tsr_paras]
    cmp bx, [es:MCB_SIZE]
    jae .tsr_done_shrink
    mov dx, [es:MCB_SIZE]
    sub dx, bx
    cmp dx, 2
    jb .tsr_done_shrink
    dec dx
    mov al, [es:MCB_TYPE]
    mov [es:MCB_SIZE], bx
    mov byte [es:MCB_TYPE], MCB_SIG_CONT
    mov si, cx
    add si, bx
    mov es, si
    mov [es:MCB_TYPE], al
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    mov [es:MCB_SIZE], dx
    mov dword [es:MCB_NAME], 0
    mov dword [es:MCB_NAME + 4], 0
.tsr_done_shrink:
    call mcb_coalesce_all

.restore_parent:
    ; Activate Parent PSP DI, restore Parent DTA & Parent SS:SP!
    mov [ds:LS_CUR_PSP], di
    mov es, di
    mov ax, [es:0x0038]
    mov [ds:LS_CUR_DTA_OFF], ax
    mov ax, [es:0x003A]
    mov [ds:LS_CUR_DTA_SEG], ax
    mov al, [es:0x003C]
    mov [cs:dpmi_auto_suppress], al     ; Restore parent's DPMI-auto-suppress state

    cli
    mov ss, [es:0x0030]
    mov sp, [es:0x002E]
    mov bp, sp
    mov word [ss:bp + FR_AX], 0
    and byte [ss:bp + FR_FLAGS], 0xFE   ; CF = 0 on return from EXEC!
    mov ax, ss
    cmp ax, [cs:fat_buf_seg]
    jne .rp_direct
    cmp sp, [cs:i21_kstack_top]
    jne .rp_direct
    mov ax, bp
    add ax, 42
    mov [cs:i21_kstack_top], ax         ; Release parent's 42-byte EXEC frame
    mov ax, [ss:bp + FR_FLAGS]
    mov ds, [ss:bp + 40]                ; parent caller SS
    mov si, [ss:bp + 38]                ; parent caller SP
    mov [ds:si + 4], ax                 ; propagate CF=0
    mov [cs:i21_tmp_ss], ds
    mov [cs:i21_tmp_sp], si
    pop ebp
    pop eax
    pop ebx
    pop ecx
    pop edx
    pop esi
    pop edi
    pop ds
    pop es
    mov ss, [cs:i21_tmp_ss]
    mov sp, [cs:i21_tmp_sp]
    iret
.rp_direct:
    pop ebp
    pop eax
    pop ebx
    pop ecx
    pop edx
    pop esi
    pop edi
    pop ds
    pop es
    iret

.ignore_shell_exit:
    jmp .exit_ok

.fn_4d_wait_rc:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ax, [ds:LS_LAST_RC]
    mov word [ds:LS_LAST_RC], 0
    mov [ss:bp + FR_AX], ax
    jmp .exit_ok

; =============================================================================
; Internal Helpers for EXEC, Character Device Open, BCD, and PSP Creation
; =============================================================================
bcd_to_bin:
    push cx
    mov cl, al
    and al, 0x0F
    shr cl, 4
    imul cx, 10
    add al, cl
    pop cx
    ret

check_char_device_open:
    ; Checks if DS:DX matches 'CON', 'NUL', 'AUX', 'PRN', or 'EMMXXXX0'!
    ; If so, allocates a user JFT handle pointing to SFT 0..3 and returns CF=0, BX=handle!
    push ax
    push cx
    push dx
    push si
    push di
    push es

    ; Find last '\' or ':' in DS:DX
    mov si, dx
    mov di, dx
.sc_p:
    mov al, [ds:si]
    test al, al
    jz .got_base
    cmp al, '\'
    je .set_b
    cmp al, '/'
    je .set_b
    cmp al, ':'
    jne .nx_c
.set_b:
    lea di, [si + 1]
.nx_c:
    inc si
    jmp .sc_p

.got_base:
    mov si, di
    mov di, fat_name11
    call fat_format_component

    ; Compare CS:fat_name11 (first 8 chars) against CON, AUX/COM1, PRN/LPT1, NUL/CLOCK$, EMMXXXX0, JLITCD01
    mov dl, 0                   ; SFT 0 = CON
    cmp dword [cs:fat_name11], 'CON '
    jne .chk_aux
    cmp dword [cs:fat_name11 + 4], '    '
    je .match_sft
.chk_aux:
    mov dl, 1                   ; SFT 1 = AUX / COM1
    cmp dword [cs:fat_name11], 'AUX '
    jne .chk_com1
    cmp dword [cs:fat_name11 + 4], '    '
    je .match_sft
.chk_com1:
    cmp dword [cs:fat_name11], 'COM1'
    jne .chk_prn
    cmp dword [cs:fat_name11 + 4], '    '
    je .match_sft
.chk_prn:
    mov dl, 2                   ; SFT 2 = PRN / LPT1
    cmp dword [cs:fat_name11], 'PRN '
    jne .chk_lpt1
    cmp dword [cs:fat_name11 + 4], '    '
    je .match_sft
.chk_lpt1:
    cmp dword [cs:fat_name11], 'LPT1'
    jne .chk_nul
    cmp dword [cs:fat_name11 + 4], '    '
    je .match_sft
.chk_nul:
    mov dl, 3                   ; SFT 3 = NUL / CLOCK$
    cmp dword [cs:fat_name11], 'NUL '
    jne .chk_clock
    cmp dword [cs:fat_name11 + 4], '    '
    je .match_sft
.chk_clock:
    cmp dword [cs:fat_name11], 'CLOC'
    jne .chk_emm
    cmp dword [cs:fat_name11 + 4], 'K$  '
    je .match_sft
.chk_emm:
    ; Only match 'EMMXXXX0' if EMS 4.0 is enabled! (Use SFT_DEV_ID = 5 so IOCTL 4400h reports bit 14)
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov al, [ds:LS_EMS_ENABLED]
    pop ds
    test al, al
    jz .chk_cd_dev
    cmp dword [cs:fat_name11], 'EMMX'
    jne .chk_cd_dev
    cmp dword [cs:fat_name11 + 4], 'XXX0'
    mov ah, 5
    je .alloc_custom_char_dev

.chk_cd_dev:
    ; Also match JLITCD.SYS device name (e.g. 'JLITCD01' or /D: custom name) -> SFT_DEV_ID = 4!
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    cmp byte [ds:LS_CD_LOADED], 1
    jne .no_cd_dev
    mov ds, [ds:LS_CD_DEV_SEG]
    mov eax, [ds:0x000A]
    cmp eax, [cs:fat_name11 + 0]
    jne .no_cd_dev
    mov eax, [ds:0x000E]
    cmp eax, [cs:fat_name11 + 4]
    pop ds
    mov ah, 4
    je .alloc_custom_char_dev
    jmp .not_dev
.no_cd_dev:
    pop ds

.not_dev:
    pop es
    pop di
    pop si
    pop dx
    pop cx
    pop ax
    stc
    ret

.alloc_custom_char_dev:
    ; AH = SFT_DEV_ID (4 = JLITCD01, 5 = EMMXXXX0) -> allocate dedicated SFT entry with 0x80C2 mode
    mov cl, ah
    call jft_alloc_handle
    jc .not_dev
    mov es, [cs:sft_seg]
    mov word [es:si + SFT_MODE], 0x80C2
    mov [es:si + SFT_DEV_ID], cl
    pop es
    pop di
    pop si
    pop dx
    pop cx
    pop ax
    clc
    ret

.match_sft:
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ds, [ds:LS_CUR_PSP]
    xor bx, bx
.f_j:
    cmp bx, 20
    jae .no_j
    cmp byte [ds:0x0018 + bx], 0xFF
    je .ok_j
    inc bx
    jmp .f_j
.ok_j:
    mov [ds:0x0018 + bx], dl
    movzx si, dl
    shl si, 5
    mov es, [cs:sft_seg]
    inc word [es:si + SFT_REF_COUNT]
    pop ds
    pop es
    pop di
    pop si
    pop dx
    pop cx
    pop ax
    clc
    ret
.no_j:
    pop ds
    jmp .not_dev

update_cwd_display_str:
    ; Updates active volume's 66-byte CWD string (handling \, ., .., and relative subdirs)
    push ax
    push bx
    push si
    push di
    call fat_get_active_cwd_ptr ; BX -> CS:vol_cwd_a or CS:vol_cwd_c
    mov si, [ss:bp + FR_DX]
    cmp byte [ds:si + 1], ':'
    jne .chk_root
    add si, 2
.chk_root:
    cmp byte [ds:si], '\'
    je .reset_root
    cmp byte [ds:si], '/'
    jne .comp_lp
.reset_root:
    mov byte [cs:bx], 0
.sk_lead:
    cmp byte [ds:si], '\'
    je .adv_lead
    cmp byte [ds:si], '/'
    jne .comp_lp
.adv_lead:
    inc si
    jmp .sk_lead

.comp_lp:
    mov al, [ds:si]
    test al, al
    jz .done
    cmp al, '.'
    jne .append_comp
    mov al, [ds:si + 1]
    cmp al, '.'
    je .chk_dd
    cmp al, 0
    je .skip_dot
    cmp al, '\'
    je .skip_dot
    cmp al, '/'
    je .skip_dot
    jmp .append_comp
.skip_dot:
    inc si
    jmp .skip_sep
.chk_dd:
    mov al, [ds:si + 2]
    cmp al, 0
    je .do_dd
    cmp al, '\'
    je .do_dd
    cmp al, '/'
    jne .append_comp
.do_dd:
    add si, 2
    mov di, bx
.find_end_dd:
    cmp byte [cs:di], 0
    je .scan_back_dd
    inc di
    jmp .find_end_dd
.scan_back_dd:
    cmp di, bx
    jbe .zero_dd
    dec di
    cmp byte [cs:di], '\'
    jne .scan_back_dd
.zero_dd:
    mov byte [cs:di], 0
    jmp .skip_sep

.append_comp:
    mov di, bx
.find_end_ap:
    cmp byte [cs:di], 0
    je .at_end_ap
    inc di
    jmp .find_end_ap
.at_end_ap:
    push dx
    mov dx, bx
    add dx, 63                  ; Guard 64-byte DOS CWD limit (66B buffer)
    cmp di, bx
    je .cp_ch
    cmp di, dx
    jae .skip_rest_ap
    mov byte [cs:di], '\'
    inc di
.cp_ch:
    mov al, [ds:si]
    test al, al
    jz .term_ap
    cmp al, '\'
    je .term_ap
    cmp al, '/'
    je .term_ap
    inc si
    cmp di, dx
    jae .cp_ch
    call to_upper_al
    mov [cs:di], al
    inc di
    jmp .cp_ch
.skip_rest_ap:
    mov al, [ds:si]
    test al, al
    jz .term_ap
    cmp al, '\'
    je .term_ap
    cmp al, '/'
    je .term_ap
    inc si
    jmp .skip_rest_ap
.term_ap:
    pop dx
    mov byte [cs:di], 0

.skip_sep:
    cmp byte [ds:si], '\'
    je .adv_sep
    cmp byte [ds:si], '/'
    jne .comp_lp
.adv_sep:
    inc si
    jmp .comp_lp

.done:
    pop di
    pop si
    pop bx
    pop ax
    ret

extract_exec_mcb_name:
    push ax
    push cx
    push si
    push di
    mov si, exec_path_buf
    mov di, si
.find_base:
    mov al, [cs:si]
    test al, al
    jz .copy8
    cmp al, '\'
    je .mark
    cmp al, '/'
    je .mark
    cmp al, ':'
    jne .nx
.mark:
    lea di, [si + 1]
.nx:
    inc si
    jmp .find_base
.copy8:
    mov si, di
    mov di, exec_mcb_name
    mov cx, 8
.c8:
    mov al, [cs:si]
    test al, al
    jz .pad
    cmp al, '.'
    je .pad
    mov [cs:di], al
    inc si
    inc di
    loop .c8
    jmp .out
.pad:
    jcxz .out
.p_lp:
    mov byte [cs:di], ' '
    inc di
    loop .p_lp
.out:
    pop di
    pop si
    pop cx
    pop ax
    ret

exec_build_child_env:
    ; Copies source environment (exec_req_env or parent PSP[0x2C] or LS_MASTER_ENV_SEG)
    ; into a new UMB (preferred, 0 B low RAM!) or low MCB, appending \0\1\0 + canonical argv[0].
    ; Out: CF=0, [cs:exec_env_seg] set; CF=1 on OOM.
    pushad
    push ds
    push es

    mov ax, [cs:exec_req_env]
    test ax, ax
    jnz .got_src_env
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov es, [ds:LS_CUR_PSP]
    mov ax, [es:0x002C]
    test ax, ax
    jnz .got_src_env
    mov ax, [ds:LS_MASTER_ENV_SEG]

.got_src_env:
    mov [cs:tmp_src_env], ax
    ; Measure source environment byte length up to double-NUL (bounded to 8192 bytes)
    xor cx, cx                  ; CX = measured env bytes
    test ax, ax
    jz .size_measured
    mov ds, ax
    xor si, si
.meas_lp:
    cmp cx, 8192
    jae .size_measured
    lodsb
    inc cx
    test al, al
    jnz .meas_lp
    cmp byte [ds:si], 0
    jne .meas_lp

.size_measured:
    mov bp, cx                  ; BP = max bytes to copy from source env
    add cx, 76 + 15             ; + room for \0\1\0 + canonical 68-byte argv[0] path
    shr cx, 4
    cmp cx, 6
    jae .chk_shell_min
    mov cx, 6
.chk_shell_min:
    ; Give primary COMMAND.COM (/P, before LS_SHELL_PSP is registered) full 512 B (32 paras)
    ; for interactive SET variables, while keeping child program envs compact in UMB!
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    cmp word [ds:LS_SHELL_PSP], 0
    pop ds
    jne .alloc_env
    cmp cx, 32
    jae .alloc_env
    mov cx, 32                  ; Minimum 32 paragraphs (512 B) for primary shell
.alloc_env:
    mov dx, MCB_OWNER_DOS
    call alloc_sys_umb_or_low
    jc .oom_env
    mov [cs:exec_env_seg], ax

    mov es, ax
    xor di, di
    mov ax, [cs:tmp_src_env]
    test ax, ax
    jz .empty_env
    test bp, bp
    jz .empty_env
    mov ds, ax
    xor si, si
    mov cx, bp
.cp_env:
    lodsb
    stosb
    test al, al
    jnz .nx_ch
    cmp byte [ds:si], 0
    je .end_vars
.nx_ch:
    loop .cp_env
    xor al, al
    stosb
    jmp short .end_vars
.empty_env:
    xor al, al
    stosb
.end_vars:
    xor al, al
    stosb                       ; Second NUL terminating env vars
    mov ax, 0x0001              ; Word count = 1 (argv[0] follows!)
    stosw
    ; Append full canonical path ("X:\[cwd\]exec_path_buf") for argv[0] (DOS/4GW!)
    mov si, exec_path_buf
    cmp byte [cs:exec_path_buf + 1], ':'
    je .has_drv_prefix
    mov al, [cs:active_vol_idx]
    add al, 'A'
    stosb
    mov al, ':'
    stosb
    jmp short .chk_rel_after_drv

.has_drv_prefix:
    mov al, [cs:si]
    stosb
    mov al, ':'
    stosb
    add si, 2

.chk_rel_after_drv:
    cmp byte [cs:si], '\'
    je .cp_prog_si
    cmp byte [cs:si], '/'
    je .cp_prog_si
    mov al, '\'
    stosb
    ; Insert active volume's CWD if non-empty!
    call fat_get_active_cwd_ptr
    cmp byte [cs:bx], 0
    je .cp_prog_si
    push si
    mov si, bx
.cp_cwd_env:
    mov al, [cs:si]
    test al, al
    jz .end_cwd_env
    stosb
    inc si
    jmp .cp_cwd_env
.end_cwd_env:
    pop si
    mov al, '\'
    stosb

.cp_prog_si:
    mov al, [cs:si]
    cmp al, '/'
    jne .st_p_ch
    mov al, '\'
.st_p_ch:
    stosb
    inc si
    test al, al
    jnz .cp_prog_si

    pop es
    pop ds
    popad
    clc
    ret

.oom_env:
    mov word [cs:exec_env_seg], 0
    pop es
    pop ds
    popad
    stc
    ret

exec_stamp_mcb_owners:
    push ax
    push bx
    push si
    push di
    push es
    mov bx, [cs:exec_psp_seg]
    mov ax, [cs:exec_env_seg]
    test ax, ax
    jz .stamp_main
    dec ax
    mov es, ax
    mov [es:MCB_OWNER], bx
    mov eax, [cs:exec_mcb_name + 0]
    mov [es:MCB_NAME + 0], eax
    mov eax, [cs:exec_mcb_name + 4]
    mov [es:MCB_NAME + 4], eax
.stamp_main:
    mov ax, bx
    dec ax
    mov es, ax
    mov [es:MCB_OWNER], bx
    mov eax, [cs:exec_mcb_name + 0]
    mov [es:MCB_NAME + 0], eax
    mov eax, [cs:exec_mcb_name + 4]
    mov [es:MCB_NAME + 4], eax
    pop es
    pop di
    pop si
    pop bx
    pop ax
    ret

exec_init_child_psp:
    pushad
    push ds
    push es

    mov es, [cs:exec_psp_seg]
    xor di, di
    mov cx, 128
    xor ax, ax
    rep stosw

    ; +00h: INT 20h (CD 20)
    mov word [es:0x0000], 0x20CD
    ; +02h: Segment of first paragraph beyond allocated memory block (MCB + 1 + MCB_SIZE)
    mov ax, [cs:exec_psp_seg]
    dec ax
    mov ds, ax
    mov ax, [ds:MCB_SIZE]
    add ax, [cs:exec_psp_seg]
    mov [es:0x0002], ax
    mov bx, LOW_STUB_SEG
    mov ds, bx
    ; +05h: CP/M CALL 5 compatibility dispatcher (9A 60 03 61 00 -> CALL FAR 0061:LS_CPM_CALL5)
    mov byte [es:0x0005], 0x9A
    mov word [es:0x0006], LS_CPM_CALL5
    mov word [es:0x0008], LOW_STUB_SEG

    ; +0Ah..15h: Saved INT 22h, 23h, 24h vectors from IVT
    push ds
    xor bx, bx
    mov ds, bx
    mov eax, [ds:0x22 * 4]
    mov [es:0x000A], eax
    mov eax, [ds:0x23 * 4]
    mov [es:0x000E], eax
    mov eax, [ds:0x24 * 4]
    mov [es:0x0012], eax
    pop ds

    ; +16h: Parent PSP segment
    mov ax, [ds:LS_CUR_PSP]
    mov [es:0x0016], ax

    ; +18h: JFT (inherit parent's open handles!)
    call psp_init_jft
    test ax, ax
    jz .no_inherit
    push ds
    mov ds, ax                  ; Parent PSP
    mov si, 0x0018
    mov di, 0x0018
    mov cx, 20
.inh_lp:
    lodsb
    mov [es:di], al
    inc di
    cmp al, 0xFF
    je .inh_nx
    push es
    movzx bx, al
    shl bx, 5
    mov es, [cs:sft_seg]
    inc word [es:bx + SFT_REF_COUNT]
    pop es
.inh_nx:
    loop .inh_lp
    pop ds

.no_inherit:
    ; +2Ch: Environment segment
    mov ax, [cs:exec_env_seg]
    mov [es:0x002C], ax

    ; +50h: INT 21h / RETF (CD 21 CB)
    mov word [es:0x0050], 0x21CD
    mov byte [es:0x0052], 0xCB

    ; +5Ch & +6Ch: Initialize default FCB 1 & FCB 2 (blank 11-space filenames, then parse tail!)
    mov di, 0x005D
    mov cx, 11
    mov al, ' '
    rep stosb
    mov di, 0x006D
    mov cx, 11
    rep stosb

    ; +80h: Copy 128-byte command tail from [exec_tail_seg : exec_tail_off]
    mov ax, [cs:exec_tail_seg]
    test ax, ax
    jz .empty_tail
    mov ds, ax
    mov si, [cs:exec_tail_off]
    mov di, 0x0080
    movzx cx, byte [ds:si]
    cmp cl, 126
    jbe .tail_ok
    mov cl, 126
.tail_ok:
    mov dl, cl
    inc cx                      ; Include length byte
    rep movsb
    mov [es:0x0080], dl         ; Store clamped length byte!
    mov byte [es:di], 0x0D
    ; Populate default FCB 1 (+5Ch) and FCB 2 (+6Ch) from the copied command tail
    push es
    pop ds
    mov si, 0x0081
    mov di, 0x005C
    mov al, 0x01
    call parse_fcb_helper
    mov di, 0x006C
    mov al, 0x01
    call parse_fcb_helper
    jmp .done
.empty_tail:
    mov word [es:0x0080], 0x0D00

.done:
    pop es
    pop ds
    popad
    ret

; -----------------------------------------------------------------------------
; Additional DOS 6.22 Validation, Date/Time, Directory & FCB Helpers
; -----------------------------------------------------------------------------

; Validates CS:fat_name11 is an exact 8.3 name (no '?' wildcards, non-blank stem)
; Out: CF=0 valid, CF=1 invalid
fat_validate_exact_name11:
    push ax
    push bx
    push cx
    cmp byte [cs:fat_name11], ' '
    je .bad
    mov bx, fat_name11
    mov cx, 11
.lp:
    mov al, [cs:bx]
    cmp al, '?'
    je .bad
    cmp al, '*'
    je .bad
    inc bx
    loop .lp
    pop cx
    pop bx
    pop ax
    clc
    ret
.bad:
    pop cx
    pop bx
    pop ax
    stc
    ret

; Checks if directory entry ([cs:active_vol_idx], [cs:found_dir_lba], [cs:found_dir_off])
; is currently open in any active SFT slot. Out: CF=1 if open, CF=0 if not open.
fat_is_entry_open_in_sft:
    push ax
    push cx
    push edx
    push si
    push es
    mov es, [cs:sft_seg]
    mov al, [cs:active_vol_idx]
    or al, 0x80
    mov edx, [cs:found_dir_lba]
    mov cx, 4
    mov si, 4 * SFT_ENTRY_SIZE
.lp:
    cmp cx, (MAX_SFT_ENTRIES - 1)
    jae .not_open
    cmp word [es:si + SFT_REF_COUNT], 0
    je .nx
    cmp [es:si + SFT_DEV_ID], al
    jne .nx
    cmp [es:si + SFT_DIR_SECTOR], edx
    jne .nx
    push ax
    mov ax, [cs:found_dir_off]
    cmp [es:si + SFT_DIR_OFFSET], ax
    pop ax
    je .is_open
.nx:
    add si, SFT_ENTRY_SIZE
    inc cx
    jmp .lp
.not_open:
    pop es
    pop si
    pop edx
    pop cx
    pop ax
    clc
    ret
.is_open:
    pop es
    pop si
    pop edx
    pop cx
    pop ax
    stc
    ret

; Verifies subdirectory cluster chain AX contains no entries other than '.' and '..'
; Out: CF=0 if empty, CF=1 if non-empty or read error
fat_check_dir_empty:
    push eax
    push bx
    push cx
    push dx
    push si
    push es
    mov es, [cs:fat_buf_seg]
    mov si, ax                  ; SI = current cluster
.cl_lp:
    cmp si, 2
    jb .empty_ok
    cmp si, 0xFFF8
    jae .empty_ok
    mov ax, si
    call fat_cluster_to_lba
    movzx cx, byte [cs:bpb_sec_per_clus]
.sc_lp:
    push cx
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    pop cx
    jc .not_empty
    mov bx, DBUF_DIR_OFF
    mov dx, 16
.en_lp:
    mov al, [es:bx]
    test al, al
    jz .empty_ok                ; 0x00 = end of directory!
    cmp al, 0xE5
    je .en_nx
    ; Allow VFAT orphaned LFN entries? No, skip 0x0F LFN fragments only if orphaned,
    ; or allow '.' and '..' directory entries:
    cmp al, '.'
    jne .not_empty
    cmp dword [es:bx + 2], '    '
    jne .not_empty
    cmp dword [es:bx + 6], '    '
    jne .not_empty
    cmp byte [es:bx + 10], ' '
    jne .not_empty
    mov al, [es:bx + 1]
    cmp al, ' '
    je .en_nx
    cmp al, '.'
    je .en_nx
    jmp .not_empty
.en_nx:
    add bx, 32
    dec dx
    jnz .en_lp
    inc eax
    loop .sc_lp
    mov ax, si
    call fat_get_next_cluster
    mov si, ax
    jmp .cl_lp
.empty_ok:
    pop es
    pop si
    pop dx
    pop cx
    pop bx
    pop eax
    clc
    ret
.not_empty:
    pop es
    pop si
    pop dx
    pop cx
    pop bx
    pop eax
    stc
    ret

; Queries RTC date (BCD->bin) & computes Day of Week (0=Sun..6=Sat)
; Out: BX = year (1980..2099), DH = month (1..12), DL = day (1..31), AL = dow
query_rtc_date_bin:
    push cx
    mov ah, 0x04
    call LOW_STUB_SEG:LS_CALL_INT1A
    jc .fallback
    mov al, ch
    call bcd_to_bin
    mov bl, 100
    mul bl
    mov bx, ax
    mov al, cl
    call bcd_to_bin
    xor ah, ah
    add bx, ax
    cmp bx, 1980
    jb .fallback
    cmp bx, 2099
    ja .fallback
    mov al, dh
    call bcd_to_bin
    cmp al, 1
    jb .fallback
    cmp al, 12
    ja .fallback
    mov dh, al
    mov al, dl
    call bcd_to_bin
    cmp al, 1
    jb .fallback
    cmp al, 31
    ja .fallback
    mov dl, al
    ; Sakamoto's Day-of-Week formula: (y + y/4 - y/100 + y/400 + t[m-1] + d) % 7
    push bx
    push dx
    mov ax, bx                  ; AX = y
    cmp dh, 3
    jae .dow_y_ok
    dec ax
.dow_y_ok:
    mov cx, ax                  ; CX = sum = y
    shr ax, 2
    add cx, ax                  ; + y/4
    sub cx, 15                  ; For 1980..2099: -y/100 + y/400 = -15 (2000..2099) or -15+1=-14 (1980..1999)
    cmp bx, 2000
    jae .dow_c_ok
    inc cx
.dow_c_ok:
    movzx bx, dh
    mov al, [cs:.dow_tbl + bx - 1]
    xor ah, ah
    add cx, ax
    movzx ax, dl
    add ax, cx
    xor dx, dx
    mov bx, 7
    div bx
    mov al, dl                  ; Remainder 0..6 = Sun..Sat!
    pop dx
    pop bx
    pop cx
    ret
.fallback:
    mov bx, 1994
    mov dx, 0x0616
    mov al, 3
    pop cx
    ret
.dow_tbl db 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4

; Exact 64-bit monotonic BIOS 18.2065 Hz tick -> HH:MM:SS.CC converter
; Out: CH = hour (0..23), CL = min (0..59), DH = sec (0..59), DL = hundredths (0..99)
query_bios_time_bin:
    push eax
    push ebx
    push es
    xor ax, ax
    mov es, ax
    mov eax, [es:0x046C]        ; Ticks since midnight (0 .. 1,573,039)
    pop es
    cmp eax, 1573040
    jb .ticks_ok
    xor edx, edx
    mov ebx, 1573040
    div ebx
    mov eax, edx
.ticks_ok:
    mov ebx, 8640000            ; Centiseconds per 24h day
    mul ebx                     ; EDX:EAX = ticks * 8,640,000
    mov ebx, 1573040
    div ebx                     ; EAX = centiseconds since midnight (0 .. 8,639,999)
    xor edx, edx
    mov ebx, 100
    div ebx
    mov bh, dl                  ; BH = hundredths (0..99)
    xor edx, edx
    mov ecx, 60
    div ecx
    mov dh, dl                  ; DH = seconds (0..59)
    mov dl, bh                  ; DL = hundredths (0..99)
    push dx
    xor edx, edx
    div ecx                     ; EAX = hours (0..23), EDX = minutes (0..59)
    mov ch, al
    mov cl, dl
    pop dx
    pop ebx
    pop eax
    ret

; Returns packed FAT16 DOS Time in CX and packed DOS Date in DX
dos_get_packed_datetime:
    push ax
    push bx
    call query_bios_time_bin    ; CH=hour, CL=min, DH=sec
    movzx ax, ch
    shl ax, 11
    movzx bx, cl
    shl bx, 5
    or ax, bx
    shr dh, 1
    and dh, 0x1F
    or al, dh
    push ax                     ; Save packed time
    call query_rtc_date_bin     ; BX=year, DH=month, DL=day
    sub bx, 1980
    shl bx, 9
    movzx ax, dh
    and ax, 0x0F
    shl ax, 5
    or bx, ax
    and dl, 0x1F
    or bl, dl
    mov dx, bx                  ; DX = packed date
    pop cx                      ; CX = packed time
    pop bx
    pop ax
    ret

; Standard FCB Parser: DS:SI -> text, ES:DI -> FCB, AL = parse control flags
; Out: AL = 00h (no wildcards), 01h (wildcards present), FFh (invalid drive), SI advanced
parse_fcb_helper:
    push bx
    push cx
    push dx
    push di
    mov bl, al                  ; BL = control flags
    xor bh, bh                  ; BH = return status (0 or 1)
    test bl, 0x01
    jz .no_lead_skip
.sk_ld:
    mov al, [ds:si]
    cmp al, ' '
    je .adv_ld
    cmp al, 9
    je .adv_ld
    cmp al, ','
    je .adv_ld
    cmp al, ';'
    je .adv_ld
    cmp al, '='
    jne .no_lead_skip
.adv_ld:
    inc si
    jmp .sk_ld
.no_lead_skip:
    ; Initialize FCB drive & 8.3 name unless keep-flags set
    test bl, 0x02
    jnz .chk_drv
    mov byte [es:di], 0
.chk_drv:
    cmp byte [ds:si], 0
    je .init_blanks
    cmp byte [ds:si], 0x0D
    je .init_blanks
    cmp byte [ds:si + 1], ':'
    jne .init_blanks
    mov al, [ds:si]
    call to_upper_al
    sub al, 'A'
    jb .bad_drv_fcb
    cmp al, 25
    ja .bad_drv_fcb
    inc al
    mov [es:di], al
    add si, 2
    jmp short .init_blanks
.bad_drv_fcb:
    mov bh, 0xFF
    add si, 2
.init_blanks:
    test bl, 0x04
    jnz .chk_stem
    push di
    inc di
    mov cx, 8
    mov al, ' '
    rep stosb
    pop di
.chk_stem:
    test bl, 0x08
    jnz .parse_stem
    push di
    add di, 9
    mov cx, 3
    mov al, ' '
    rep stosb
    pop di
.parse_stem:
    lea dx, [di + 1]
    mov cx, 8
.st_lp:
    mov al, [ds:si]
    call is_fcb_delim
    je .after_stem
    inc si
    cmp al, '*'
    je .st_star
    cmp al, '?'
    jne .st_ch
    cmp bh, 0xFF
    je .st_ch
    mov bh, 1
.st_ch:
    test cx, cx
    jz .st_lp
    call to_upper_al
    push di
    mov di, dx
    mov [es:di], al
    pop di
    inc dx
    dec cx
    jmp .st_lp
.st_star:
    cmp bh, 0xFF
    je .st_fill
    mov bh, 1
.st_fill:
    test cx, cx
    jz .st_lp
    push di
    mov di, dx
    mov byte [es:di], '?'
    pop di
    inc dx
    dec cx
    jmp .st_fill

.after_stem:
    cmp byte [ds:si], '.'
    jne .zero_tail
    inc si
    lea dx, [di + 9]
    mov cx, 3
.ex_lp:
    mov al, [ds:si]
    call is_fcb_delim
    je .zero_tail
    inc si
    cmp al, '*'
    je .ex_star
    cmp al, '?'
    jne .ex_ch
    cmp bh, 0xFF
    je .ex_ch
    mov bh, 1
.ex_ch:
    test cx, cx
    jz .ex_lp
    call to_upper_al
    push di
    mov di, dx
    mov [es:di], al
    pop di
    inc dx
    dec cx
    jmp .ex_lp
.ex_star:
    cmp bh, 0xFF
    je .ex_fill
    mov bh, 1
.ex_fill:
    test cx, cx
    jz .ex_lp
    push di
    mov di, dx
    mov byte [es:di], '?'
    pop di
    inc dx
    dec cx
    jmp .ex_fill

.zero_tail:
    mov word [es:di + 12], 0
    mov word [es:di + 14], 0
    mov al, bh
    pop di
    pop dx
    pop cx
    pop bx
    ret

is_fcb_delim:
    cmp al, 0
    je .y
    cmp al, 0x0D
    je .y
    cmp al, ' '
    je .y
    cmp al, 9
    je .y
    cmp al, '.'
    je .y
    cmp al, '/'
    je .y
    cmp al, '\'
    je .y
    cmp al, ':'
    je .y
    cmp al, ';'
    je .y
    cmp al, ','
    je .y
    cmp al, '='
.y:
    ret

; --- INT 21h / EXEC State in HMA ---
i21_kstack_top      dw DBUF_INT21_STACK_TOP
i21_tmp_ax          dw 0
i21_tmp_ss          dw 0
i21_tmp_sp          dw 0
i21_tmp_ds          dw 0
i21_tmp_si          dw 0
temp_file_seq       dw 0x1000
t5a_orig_nul        dw 0
t5a_name_ptr        dw 0
pending_ext_key     db 0
exec_subfn          db 0
dpmi_auto_suppress  db 0
dos_switchar        db '/'
exec_child_ext      db 0
term_is_tsr         db 0
term_tsr_paras      dw 0
alloc_best_sz       dw 0
alloc_max_free      dw 0
tmp_umb_max         dw 0
tmp_open_mode       db 0
tmp_open_attr       db 0
tmp_create_attr     db 0
tmp_open_time       dw 0
tmp_open_date       dw 0
exec_req_env        dw 0
exec_tail_off       dw 0
exec_tail_seg       dw 0
exec_env_seg        dw 0
exec_psp_seg        dw 0
tmp_src_env         dw 0
mz_load_seg         dw 0
mz_reloc_fac        dw 0
mz_base_paras       dw 0
mz_min_paras        dw 0
exec_init_ss        dw 0
exec_init_sp        dw 0
exec_init_cs        dw 0
exec_init_ip        dw 0

align 4
ren_old_lba         dd 0
ren_old_off         dw 0
ren_old_dir_clus    dw 0
ren_new_dir_clus    dw 0
ren_old_vol         db 0
                    db 0
ren_saved_ent       times 32 db 0
ioctl_req_pkt       times 28 db 0
exec_file_size      dd 0
mz_hdr_bytes        dd 0
mz_img_bytes        dd 0
mz_reloc_pair       dd 0

exec_mcb_name       times 8 db ' '
exec_path_buf       times 68 db 0
exec_mz_hdr         times 32 db 0
