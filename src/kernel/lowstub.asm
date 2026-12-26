; =============================================================================
; JLITDOS Low-Memory Anchor Stub (Loaded at LOW_STUB_SEG = 0061:0000)
; src/kernel/lowstub.asm
;
; Total size: Fixed 1,520 bytes (0x05F0 = 95 paragraphs, 0061:0000..00BF:000F)
; Owned by System MCB at 0060:0000 ('M', owner 0x0008, size 0x005F, name 'SD').
; First Free User Conventional RAM MCB begins immediately at 00C0:0000!
;
; Contains:
;   - MS-DOS 6.22 compatible List of Lists (SYSVARS, with [BX-2] = 0060h)
;   - InDOS / Critical Error / Current PSP / DTA / Memory Strategy state
;   - A20-safe Real-Mode Interrupt Trampolines jumping into HMA (FFFF:0010+)
;   - Far callable XMS 3.0 entry stub (0061:0100) & DPMI 0.9 switch stub (0061:0120)
; =============================================================================

[BITS 16]
[ORG 0x0000]

%include "dos_defs.inc"

; HMA fixed entry vector offsets are defined in dos_defs.inc

; --- 0x0000: Magic & Header ---
db 'JLIT'                       ; 0x0000: LS_MAGIC
dw DOS_VER_MAJOR, DOS_VER_MINOR ; 0x0004
times (LS_FIRST_MCB_WRAP - ($ - $$)) db 0

; --- 0x001E: First MCB Segment pointer right before SYSVARS ([ES:BX-2]) ---
dw SYS_MCB_SEG                  ; 0x001E: [SYSVARS-2] = 0060h!

; --- 0x0020: MS-DOS 5.0 / 6.22 List of Lists (SYSVARS, INT 21h AH=52h) ---
sysvars_base:
    dd 0x00610200               ; +00h: Far ptr to first DPB
    dd 0x00000000               ; +04h: Far ptr to first SFT (filled at init -> UMB)
    dd 0x00610240               ; +08h: Far ptr to CLOCK$ device header
    dd 0x00610252               ; +0Ch: Far ptr to CON device header
    dw 512                      ; +10h: Max bytes per sector of any block device
    dd 0x00000000               ; +12h: Disk buffer info ptr
    dd 0x00000000               ; +16h: Current Directory Structure (CDS) array ptr
    dd 0x00000000               ; +1Ah: System FCB table ptr
    dw 0                        ; +1Eh: Protected FCB count
    db 4                        ; +20h: Number of block devices
    db 26                       ; +21h: LASTDRIVE (A..Z = 26)
    ; +22h: NUL device header (18 bytes, required inline inside SYSVARS!)
nul_dev_hdr:
    dd 0xFFFFFFFF               ; Next device ptr
    dw 0x8004                   ; Char device + NUL attribute
    dw dev_strat_ret            ; Strategy offset
    dw dev_intr_ret             ; Interrupt offset
    db 'NUL     '               ; 8-byte device name
    db 0                        ; +34h: JOINed drives
    dw 0                        ; +35h
    dd 0                        ; +37h: SETVER list ptr
    dw 0                        ; +3Bh: DOS=HIGH A20 fixup offset
    dw 0xFFFF                   ; +3Dh: PSP of last EXEC if DOS in HMA
    dw 20                       ; +3Fh: BUFFERS=(x,y) x
    dw 0                        ; +41h: BUFFERS y
    db 3                        ; +43h: Boot drive (1=A:, 3=C:, patched at boot)
    db 1                        ; +44h: 1 = 80386+ CPU
    dw 0                        ; +45h: Extended memory size in KB (capped 64MB here)
    times (0x64 - ($ - sysvars_base)) db 0
    dw 0xFFFF                   ; +64h: Start of UMB MCB chain (patched at boot!)

times (LS_INDOS_FLAG - ($ - $$)) db 0

; --- 0x0090: Fixed Shared Kernel State Variables ---
db 0                            ; 0x0090: LS_INDOS_FLAG
db 0                            ; 0x0091: LS_CRITERR_FLAG
dw 0                            ; 0x0092: LS_CUR_PSP
dw 0x0080                       ; 0x0094: LS_CUR_DTA_OFF
dw 0                            ; 0x0096: LS_CUR_DTA_SEG
db 2                            ; 0x0098: LS_CUR_DRIVE (2 = C:)
db 0x80                         ; 0x0099: LS_BOOT_DRIVE_BIOS
db 0                            ; 0x009A: LS_ALLOC_STRAT
db 0                            ; 0x009B: LS_UMB_LINK_STATE
dw 0x9FC0                       ; 0x009C: LS_TOP_CONV_SEG
dw 0x9FBF                       ; 0x009E: LS_BRIDGE_MCB_SEG
dw 0                            ; 0x00A0: LS_FIRST_UMB_SEG
dw 0                            ; 0x00A2: LS_UMB_TOTAL_PARAS
db 1                            ; 0x00A4: LS_EMS_ENABLED
db 0                            ; 0x00A5: alignment pad!
dw 0                            ; 0x00A6: LS_EMS_DEV_SEG
db 2                            ; 0x00A8: LS_DPMI_ENABLED (0=OFF, 1=ON, 2=AUTO)
db 0                            ; 0x00A9: pad
dw 0                            ; 0x00AA: LS_LAST_RC
db 0                            ; 0x00AC: LS_VERIFY_FLAG
db 0                            ; 0x00AD: LS_CTRL_BREAK
times (LS_SETVER_MAJOR - ($ - $$)) db 0
db DOS_VER_MAJOR                ; 0x00AE: LS_SETVER_MAJOR
db DOS_VER_MINOR                ; 0x00AF: LS_SETVER_MINOR
dw 0                            ; 0x00B0: LS_SFT_SEG
dw 0                            ; 0x00B2: LS_DISK_BUF_SEG
dw 0                            ; 0x00B4: LS_SHELL_PSP
dw 0                            ; 0x00B6: LS_MASTER_ENV_SEG
dd 0                            ; 0x00B8: LS_XMS_TOTAL_KB
db 0                            ; 0x00BC: LS_VBE_LOADED
db 0                            ; 0x00BD: LS_MOUSE_LOADED
dw 0                            ; 0x00BE: LS_SB_PORT
db 0                            ; 0x00C0: LS_SB_IRQ
db 0                            ; 0x00C1: LS_SB_DMA8
db 0                            ; 0x00C2: LS_SB_DMA16
db 0                            ; 0x00C3: pad
dw 0                            ; 0x00C4: LS_SB_DSP_VER
db 0                            ; 0x00C6: LS_OPL_DETECTED
db 0                            ; 0x00C7: pad
dd 0                            ; 0x00C8: LS_PART_LBA_BASE

times (LS_XMS_ENTRY_OFF - ($ - $$)) db 0

; --- 0x0100: Standard XMS 3.0 Far Entry Point (EB 03 90 90 90 short-jump header!) ---
; Many DOS extenders (DOS/4GW, HIMEM checks) verify the 5-byte XMS hookable header:
;   jmp short $+5 ; nop ; nop ; nop
xms_entry_far:
    jmp short .go
    nop
    nop
    nop
.go:
    call ls_ensure_a20_preserve_all
    jmp HMA_SEG:HMA_VEC_XMS

times (LS_DPMI_SWITCH_OFF - ($ - $$)) db 0

; --- 0x0120: DPMI 0.9 Real->Protected Mode Entry Point (INT 2Fh AX=1687h ES:DI) ---
dpmi_switch_far:
    call ls_ensure_a20_preserve_all
    jmp HMA_SEG:HMA_VEC_DPMI

times (LS_EMS_TRAMP_OFF - ($ - $$)) db 0

; --- 0x0130: LIM EMS 4.0 INT 67h A20-Safe Entry Trampoline ---
tramp_int67:
    call ls_ensure_a20_preserve_all
    jmp HMA_SEG:HMA_VEC_EMS

; --- Macro for A20-safe Interrupt Trampolines into HMA ---
%macro HMA_TRAMPOLINE 2
global_tramp_%1:
    call ls_ensure_a20_preserve_all
    jmp HMA_SEG:%2
%endmacro

times (0x0140 - ($ - $$)) db 0
; Fixed Interrupt Trampoline Table inside 0061:xxxx:
; 0x0140: INT 20h
tramp_int20: HMA_TRAMPOLINE int20, HMA_VEC_INT20
times (0x0158 - ($ - $$)) db 0
; 0x0158: INT 21h
tramp_int21: HMA_TRAMPOLINE int21, HMA_VEC_INT21
times (0x0170 - ($ - $$)) db 0
; 0x0170: INT 23h (Ctrl-C)
tramp_int23: HMA_TRAMPOLINE int23, HMA_VEC_INT23
times (0x0188 - ($ - $$)) db 0
; 0x0188: INT 24h (Critical Error)
tramp_int24: HMA_TRAMPOLINE int24, HMA_VEC_INT24
times (0x01A0 - ($ - $$)) db 0
; 0x01A0: INT 27h (TSR)
tramp_int27: HMA_TRAMPOLINE int27, HMA_VEC_INT27
times (0x01B8 - ($ - $$)) db 0
; 0x01B8: INT 28h (DOS Idle)
tramp_int28: HMA_TRAMPOLINE int28, HMA_VEC_INT28
times (0x01D0 - ($ - $$)) db 0
; 0x01D0: INT 29h (Fast Console Out)
tramp_int29: HMA_TRAMPOLINE int29, HMA_VEC_INT29
times (0x01E8 - ($ - $$)) db 0
; 0x01E8: INT 2Fh (Multiplex)
tramp_int2f: HMA_TRAMPOLINE int2f, HMA_VEC_INT2F

times (0x0200 - ($ - $$)) db 0
; --- 0x0200: Minimal Default DPB (Drive Parameter Block, 33 bytes for DOS 4.0-6.22) ---
default_dpb:
    db 2                        ; Drive number (C: = 2)
    db 0                        ; Unit
    dw 512                      ; Bytes/sector
    db 3                        ; Sectors/cluster - 1
    db 2                        ; Cluster shift
    dw 1                        ; Reserved sectors
    db 2                        ; Num FATs
    dw 512                      ; Root entries
    dw 161                      ; First data sector
    dw 16000                    ; Highest cluster + 1
    dw 64                       ; Sectors per FAT
    dw 129                      ; First dir sector
    dd 0                        ; Device header ptr
    db 0xF8                     ; Media descriptor
    db 0                        ; Access flag
    dd 0xFFFFFFFF               ; Next DPB
    dw 2                        ; Next free cluster search
    dw 0xFFFF                   ; Free cluster count (unknown)

times (0x0240 - ($ - $$)) db 0
; --- 0x0240: Dummy CLOCK$ & CON Device Headers for SYSVARS compatibility ---
clock_dev_hdr:
    dd 0x00610252
    dw 0x8008
    dw dev_strat_ret
    dw dev_intr_ret
    db 'CLOCK$  '               ; 18 bytes -> ends at 0x0252
con_dev_hdr:
    dd 0xFFFFFFFF
    dw 0x8013
    dw dev_strat_ret
    dw dev_intr_ret
    db 'CON     '

dev_strat_ret:
    retf
dev_intr_ret:
    retf

; --- 0x0270: A20-Safe <640 KB BIOS Interrupt & Driver Call Wrappers ---
; A BIOS may legally disable A20 inside its own interrupt handlers (some INT 13h
; implementations write 0 to Port 0x92 before IRET). Calling BIOS interrupts through these
; 0061h (<640 KB) stubs ensures IRET always lands in <640 KB memory and re-enables
; A20 (via both Port 0x92 and 8042 KBC fallback) before returning to FFFF:xxxx HMA!
times (LS_CALL_INT10 - ($ - $$)) db 0
ls_call_int10:
    int 0x10
    jmp short ls_bios_ret

times (LS_CALL_INT11 - ($ - $$)) db 0
ls_call_int11:
    int 0x11
    jmp short ls_bios_ret

times (LS_CALL_INT12 - ($ - $$)) db 0
ls_call_int12:
    int 0x12
    jmp short ls_bios_ret

times (LS_CALL_INT13 - ($ - $$)) db 0
ls_call_int13:
    int 0x13
    jmp short ls_bios_ret

times (LS_CALL_INT15 - ($ - $$)) db 0
ls_call_int15:
    int 0x15
    jmp short ls_bios_ret

times (LS_CALL_INT16 - ($ - $$)) db 0
ls_call_int16:
    int 0x16
    jmp short ls_bios_ret

times (LS_CALL_INT1A - ($ - $$)) db 0
ls_call_int1a:
    int 0x1A
    jmp short ls_bios_ret

times (LS_CALL_FAR_DRV - ($ - $$)) db 0
ls_call_far_drv:
    call far [cs:LS_DRV_CALL_PTR]
    jmp short ls_bios_ret

times (LS_CALL_DYN_INT - ($ - $$)) db 0
ls_call_dyn_int:
    push ax
    mov al, [cs:LS_DYN_INT_VEC]
    mov [cs:.dyn_op + 1], al
    pop ax
    jmp short .dyn_op           ; Flush 486 prefetch queue after opcode patch!
.dyn_op:
    int 0x21

ls_bios_ret:
    pushf
    call ls_ensure_a20_preserve_all
    popf
    retf

; Verifies physical A20 is enabled by testing actual memory wraparound between
; 0000:0610 ('JLIT' at 0061:0000) and FFFF:0620 (0x100610 in HMA). Never fooled
; by unmapped Port 0x92 returning 0xFF, and preserves ALL registers (except FLAGS).
ls_ensure_a20_preserve_all:
    push ds
    push es
    push ax
    xor ax, ax
    mov ds, ax
    mov ax, 0xFFFF
    mov es, ax
    mov ax, [ds:0x0610]
    cmp ax, [es:0x0620]
    jne .a20_ok
    mov ax, [ds:0x0612]
    cmp ax, [es:0x0622]
    jne .a20_ok

    ; A20 wrapped! Re-enable via Fast A20 Port 0x92 (guarding 0xFF & bit 0 reset)
    in al, 0x92
    cmp al, 0xFF
    jne .p92_set
    xor al, al
.p92_set:
    or al, 0x02
    and al, 0xFE
    out 0x92, al

    ; Re-check physical memory wraparound; fall back to 8042 KBC if still wrapped
    mov ax, [ds:0x0610]
    cmp ax, [es:0x0620]
    jne .a20_ok
    mov ax, [ds:0x0612]
    cmp ax, [es:0x0622]
    jne .a20_ok
    call ls_enable_a20_kbc

.a20_ok:
    pop ax
    pop es
    pop ds
    ret

ls_enable_a20_kbc:
    push cx
    pushf
    cli
    call .w_in
    mov al, 0xAD
    out 0x64, al
    call .w_in
    mov al, 0xD0
    out 0x64, al
    call .w_out
    in al, 0x60
    push ax
    call .w_in
    mov al, 0xD1
    out 0x64, al
    call .w_in
    pop ax
    or al, 0x02
    out 0x60, al
    call .w_in
    mov al, 0xAE
    out 0x64, al
    call .w_in
    popf
    pop cx
    ret
.w_in:
    mov cx, 8000
.w_in_lp:
    in al, 0x64
    test al, 0x02
    jz .w_ret
    loop .w_in_lp
.w_ret:
    ret
.w_out:
    mov cx, 8000
.w_out_lp:
    in al, 0x64
    test al, 0x01
    jnz .w_ret
    loop .w_out_lp
    ret

; --- 0x0360: CP/M CALL 5 Compatibility Stub ([PSP:0005h] = CALL FAR 0061:0360) ---
; Converts [0x000A, user_CS, user_IP] stack frame into [user_IP, user_CS, FLAGS],
; maps CL <= 0x24 -> AH, and jumps into INT 21h without clobbering any register.
times (LS_CPM_CALL5 - ($ - $$)) db 0
ls_cpm_call5:
    push bp
    mov bp, sp
    push ax
    pushf
    pop ax
    xchg ax, [ss:bp + 6]
    mov [ss:bp + 2], ax
    pop ax
    pop bp
    cmp cl, 0x24
    ja .skip_cl
    mov ah, cl
.skip_cl:
    jmp tramp_int21

; --- 0x0378: Far Call to Real-Mode IRET Procedure (for DPMI INT 31h AX=0302h) ---
times (LS_CALL_FAR_IRET - ($ - $$)) db 0
ls_call_far_iret:
    pushf
    call far [cs:LS_DRV_CALL_PTR]
    jmp near ls_bios_ret

; --- 0x0380 / 0x0388: INT 25h & INT 26h Absolute Disk Read/Write Trampolines ---
times (LS_TRAMP_INT25 - ($ - $$)) db 0
tramp_int25: HMA_TRAMPOLINE int25, HMA_VEC_INT25

times (LS_TRAMP_INT26 - ($ - $$)) db 0
tramp_int26: HMA_TRAMPOLINE int26, HMA_VEC_INT26

; --- 0x0390: DOS Country Case-Map Far Routine (INT 21h AH=38h [buf+12h]) ---
; Maps CP437/CP850 international lowercase AL >= 0x80 to uppercase, preserving all regs.
times (LS_CASEMAP_FAR - ($ - $$)) db 0
ls_casemap_far:
    cmp al, 0x80
    jb .cm_ret
    cmp al, 0x84                ; a-umlaut -> A-umlaut
    jne .c1
    mov al, 0x8E
    retf
.c1:
    cmp al, 0x94                ; o-umlaut -> O-umlaut
    jne .c2
    mov al, 0x99
    retf
.c2:
    cmp al, 0x81                ; u-umlaut -> U-umlaut
    jne .c3
    mov al, 0x9A
    retf
.c3:
    cmp al, 0x86                ; a-ring -> A-ring
    jne .c4
    mov al, 0x8F
    retf
.c4:
    cmp al, 0x91                ; ae -> AE
    jne .c5
    mov al, 0x92
    retf
.c5:
    cmp al, 0x9B                ; o-slash -> O-slash (CP437)
    jne .cm_ret
    mov al, 0x9D
.cm_ret:
    retf

; Guard: Low Stub code must never encroach on LS_BIOS_DAP (0x03C0..0x05DF)!
times (LS_BIOS_DAP - ($ - $$)) db 0

; Pad Low Stub to exact 1,520 bytes (0x05F0 = LOW_STUB_PARAS * 16)
times (LOW_STUB_PARAS * 16 - ($ - $$)) db 0
