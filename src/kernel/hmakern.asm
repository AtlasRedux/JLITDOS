; =============================================================================
; JLITDOS HMA Resident MS-DOS 6.22 Gaming Kernel (Loaded at FFFF:0010)
; src/kernel/hmakern.asm
; =============================================================================

[BITS 16]
[ORG 0x0010]

%include "dos_defs.inc"

; --- Fixed HMA Entry Jump Table (Must match lowstub.asm HMA_VEC_* offsets!) ---
jmp near hma_kernel_init        ; 0x0010: HMA_VEC_INIT
jmp near hma_int20_handler      ; 0x0013: HMA_VEC_INT20
jmp near hma_int21_handler      ; 0x0016: HMA_VEC_INT21
jmp near hma_int27_handler      ; 0x0019: HMA_VEC_INT27
jmp near hma_int28_handler      ; 0x001C: HMA_VEC_INT28
jmp near hma_int29_handler      ; 0x001F: HMA_VEC_INT29
jmp near hma_int2f_handler      ; 0x0022: HMA_VEC_INT2F
jmp near hma_xms_dispatcher     ; 0x0025: HMA_VEC_XMS
jmp near hma_ems_int67          ; 0x0028: HMA_VEC_EMS
jmp near hma_dpmi_switch        ; 0x002B: HMA_VEC_DPMI
jmp near hma_int23_default      ; 0x002E: HMA_VEC_INT23
jmp near hma_int24_default      ; 0x0031: HMA_VEC_INT24

; --- Core Subsystems (All executing natively from HMA FFFF:xxxx!) ---
%include "umb_xms_ems.inc"
%include "dpmi.inc"
%include "fat16.inc"
%include "iso9660.inc"
%include "int21.inc"

; =============================================================================
; hma_kernel_init: Entry after jlitkern.asm copies lowstub->0061:0000 & hmakern->FFFF:0010
;   In: DL = BIOS boot drive (0x80 or 0x00), EAX = Partition start LBA
; =============================================================================
hma_kernel_init:
    ; Use a clean <640 KB Real-Mode stack (7000:FFF0 = 512 KB, well above low DOS
    ; allocations and well below 9FC00h EBDA) during kernel init so BIOS
    ; interrupts never see SS=0xFFFF!
    cli
    mov bx, 0x7000
    mov ss, bx
    mov sp, 0xFFF0
    sti
    cld

    mov [cs:init_boot_bios_drv], dl
    mov [cs:init_boot_part_lba], eax

    ; Copy 512-byte boot VBR from 0000:7C00 into HMA CS:boot_vbr_copy
    push es
    xor bx, bx
    mov ds, bx
    mov si, 0x7C00
    push cs
    pop es
    mov di, boot_vbr_copy
    mov cx, 128
    rep movsd
    pop es

    ; Record drive info in Low Stub
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov [ds:LS_BOOT_DRIVE_BIOS], dl
    mov eax, [cs:init_boot_part_lba]
    mov [ds:LS_PART_LBA_BASE], eax
    mov byte [ds:LS_CUR_DRIVE], 2       ; C:
    mov byte [ds:LS_SYSVARS + 0x43], 3  ; Boot drive = C: (3)
    test dl, 0x80
    jnz .drive_set
    mov byte [ds:LS_CUR_DRIVE], 0       ; A:
    mov byte [ds:LS_SYSVARS + 0x43], 1
.drive_set:

    ; Initialize COM1 serial & print startup banner
    call con_init_serial
    mov si, msg_kern_banner
    call con_print_cstr_cs

    ; Initialize HMA suballocator free pointer
    mov word [cs:hma_free_ptr], hma_end_of_kernel

    ; 1. Initialize Conventional MCB chain (0060h lowstub = 1.5 KB; 00C0h+ = ~636 KB FREE!)
    call mcb_init_chains

    ; 2. Unlock Chipset Hardware Shadow-RAM UMBs (C800h..EFFFh)
    call init_hardware_umbs

    ; 3. Initialize XMS 3.0 Manager (> 1 MB Extended Memory)
    call init_xms_manager

    ; 4. Initialize LIM EMS 4.0 Manager (E000h Page Frame + UMB EMMXXXX0 header)
    call init_ems_manager

    ; 5. Initialize 32-bit DPMI 0.9 Host (GDT, 256-entry IDT, flat 4 GB VESA LFB support)
    call init_dpmi_host

    ; 6. Install DOS Interrupt Vectors in IVT -> Low Stub A20-safe trampolines (0061:xxxx)
    xor ax, ax
    mov es, ax
    cli
    mov word [es:0x20*4 + 0], 0x0140
    mov word [es:0x20*4 + 2], LOW_STUB_SEG
    mov word [es:0x21*4 + 0], 0x0158
    mov word [es:0x21*4 + 2], LOW_STUB_SEG
    mov word [es:0x22*4 + 0], 0x0140
    mov word [es:0x22*4 + 2], LOW_STUB_SEG
    mov word [es:0x23*4 + 0], 0x0170
    mov word [es:0x23*4 + 2], LOW_STUB_SEG
    mov word [es:0x24*4 + 0], 0x0188
    mov word [es:0x24*4 + 2], LOW_STUB_SEG
    mov word [es:0x27*4 + 0], 0x01A0
    mov word [es:0x27*4 + 2], LOW_STUB_SEG
    mov word [es:0x28*4 + 0], 0x01B8
    mov word [es:0x28*4 + 2], LOW_STUB_SEG
    mov word [es:0x29*4 + 0], 0x01D0
    mov word [es:0x29*4 + 2], LOW_STUB_SEG
    mov word [es:0x2F*4 + 0], 0x01E8
    mov word [es:0x2F*4 + 2], LOW_STUB_SEG
    sti

    ; 7. Initialize FAT16 Filesystem (SFT & 4 KB Sector Cache in UMB -> 0 B low RAM!)
    call fat_init_from_bpb

    ; 8. Build Initial Master Environment & Bootstrap Kernel PSP in UMB!
    call init_master_env_and_boot_psp

    ; 9. Process CONFIG.SYS (DEVICEHIGH= drivers loaded straight into UMB!)
    call process_config_sys

    ; 10. Launch COMMAND.COM (into UMB when available, or Low RAM fallback without UMBs)
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov si, msg_launching_shell
    cmp word [ds:LS_FIRST_UMB_SEG], 0
    jne .print_sh_msg
    mov si, msg_launching_low
.print_sh_msg:
    call con_print_cstr_cs

    mov al, 1
    call mcb_set_umb_link               ; Link UMBs for shell LOADHIGH (no-op if 0 UMBs)
    mov byte [ds:LS_ALLOC_STRAT], ALLOC_HIGH_FIRST

    push cs
    pop ds
    push cs
    pop es
    mov ax, [cs:boot_init_env_seg]
    mov [cs:shell_param_blk + 0], ax
    mov word [cs:shell_param_blk + 2], shell_cmd_tail
    mov [cs:shell_param_blk + 4], cs
    mov word [cs:shell_param_blk + 6], 0
    mov word [cs:shell_param_blk + 8], 0
    mov word [cs:shell_param_blk + 10], 0
    mov word [cs:shell_param_blk + 12], 0

    mov ax, 0x4B00
    mov dx, shell_path_str
    mov bx, shell_param_blk
    int 0x21

    ; If COMMAND.COM missing or ever returns:
    mov si, msg_no_shell
    call con_print_cstr_cs
.halt:
    hlt
    jmp .halt

; -----------------------------------------------------------------------------
; init_master_env_and_boot_psp:
;   Allocates Master Environment (32 paras = 512 B) and Bootstrap PSP (16 paras)
;   in UMB so file handles & EXEC work identically during CONFIG.SYS & shell launch!
; -----------------------------------------------------------------------------
init_master_env_and_boot_psp:
    pushad
    push ds
    push es

    ; Allocate 32 paragraphs in UMB for Master Environment
    mov cx, 32
    mov dx, MCB_OWNER_DOS
    call alloc_sys_umb_or_low
    mov [cs:boot_init_env_seg], ax
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov [ds:LS_MASTER_ENV_SEG], ax
    dec ax
    mov es, ax
    mov dword [es:MCB_NAME], 'ENV '
    mov dword [es:MCB_NAME + 4], '    '

    ; Patch boot drive letter ('A' or 'C') into initial COMSPEC and PATH
    mov al, [ds:LS_CUR_DRIVE]
    add al, 'A'
    mov [cs:env_comspec_drv], al
    mov [cs:env_path_drv1], al
    mov [cs:env_path_drv2], al
    mov [cs:env_path_drv3], al

    ; Copy initial environment strings
    mov es, [cs:boot_init_env_seg]
    xor di, di
    mov si, default_env_blob
    mov cx, default_env_blob_end - default_env_blob
.cp_e:
    mov al, [cs:si]
    mov [es:di], al
    inc si
    inc di
    loop .cp_e

    ; Allocate 16 paragraphs in UMB for Kernel Bootstrap PSP
    mov cx, 16
    mov dx, MCB_OWNER_DOS
    call alloc_sys_umb_or_low
    mov [cs:boot_psp_seg], ax
    mov [ds:LS_CUR_PSP], ax
    mov [ds:LS_CUR_DTA_SEG], ax
    mov word [ds:LS_CUR_DTA_OFF], 0x0080
    dec ax
    mov es, ax
    mov dword [es:MCB_NAME], 'SYSP'
    mov dword [es:MCB_NAME + 4], 'SP  '

    mov es, [cs:boot_psp_seg]
    xor di, di
    mov cx, 128
    xor ax, ax
    rep stosw
    mov word [es:0x0000], 0x20CD
    mov ax, [cs:boot_psp_seg]
    mov [es:0x0016], ax
    mov ax, [cs:boot_init_env_seg]
    mov [es:0x002C], ax
    call psp_init_jft

    pop es
    pop ds
    popad
    ret

; -----------------------------------------------------------------------------
; env_set_master_var: Appends or updates "KEY=VAL" (ASCIIZ at CS:SI) in Master Env
; -----------------------------------------------------------------------------
env_set_master_var:
    pushad
    push es
    mov es, [cs:boot_init_env_seg]
    ; Find '=' length in CS:SI
    mov bx, si
    xor cx, cx
.f_eq:
    mov al, [cs:bx]
    test al, al
    jz .done
    inc cx
    inc bx
    cmp al, '='
    jne .f_eq                    ; CX = length including '='

    ; Scan existing env in ES:0000 for matching prefix (case-insensitive)
    xor di, di
.scan_env:
    cmp byte [es:di], 0
    je .append_here
    push cx
    push si
    push di
.cmp_k:
    mov al, [cs:si]
    call to_upper_al
    mov ah, al
    mov al, [es:di]
    call to_upper_al
    cmp al, ah
    jne .no_match
    inc si
    inc di
    loop .cmp_k
    ; Match found! Delete old entry by shifting subsequent env entries down
    pop bx                      ; BX = start of matched entry
    pop si
    pop cx
    mov di, bx
.skip_old:
    inc di
    cmp byte [es:di - 1], 0
    jne .skip_old
    ; Copy from DI down to BX until double NUL
.shift_dn:
    mov al, [es:di]
    mov [es:bx], al
    inc di
    inc bx
    test al, al
    jnz .shift_dn
    cmp byte [es:di], 0
    jne .shift_dn
    mov byte [es:bx], 0
    dec bx
    mov di, bx
    jmp .append_here

.no_match:
    pop di
    pop si
    pop cx
.next_e:
    inc di
    cmp byte [es:di - 1], 0
    jne .next_e
    jmp .scan_env

.append_here:
    cmp di, 460
    jae .done
.cp_new:
    mov al, [cs:si]
    mov [es:di], al
    inc si
    inc di
    test al, al
    jnz .cp_new
    mov byte [es:di], 0         ; Double NUL terminator
.done:
    pop es
    popad
    ret

; -----------------------------------------------------------------------------
; process_config_sys: Parses C:\CONFIG.SYS and loads DEVICEHIGH= .SYS drivers!
; -----------------------------------------------------------------------------
process_config_sys:
    pushad
    push ds
    push es

    ; Open \CONFIG.SYS using INT 21h AH=3Dh
    push cs
    pop ds
    mov ax, 0x3D00
    mov dx, config_sys_path
    int 0x21
    jc near .done

    mov bx, ax                  ; BX = file handle
    ; Allocate temporary 2 KB buffer in UMB to read CONFIG.SYS
    push bx
    mov cx, 128                 ; 2 KB
    mov dx, MCB_OWNER_DOS
    call alloc_sys_umb_or_low
    mov [cs:cfg_buf_seg], ax
    pop bx

    mov ds, [cs:cfg_buf_seg]
    xor dx, dx
    mov cx, 2000
    mov ah, 0x3F
    int 0x21                    ; AX = bytes read
    mov di, ax
    mov byte [ds:di], 0         ; NUL-terminate

    mov ah, 0x3E
    int 0x21                    ; Close CONFIG.SYS

    ; Parse line by line
    xor si, si
.line_lp:
    mov ds, [cs:cfg_buf_seg]
.skip_ws:
    mov al, [ds:si]
    test al, al
    jz near .free_cfg
    cmp al, ' '
    je .adv_ws
    cmp al, 9
    je .adv_ws
    cmp al, 13
    je .adv_ws
    cmp al, 10
    je .adv_ws
    jmp .got_line
.adv_ws:
    inc si
    jmp .skip_ws

.got_line:
    ; Copy single line into CS:cfg_line_buf (up to 120 chars)
    mov di, cfg_line_buf
    mov cx, 120
.cp_ln:
    mov al, [ds:si]
    test al, al
    jz .end_ln
    cmp al, 13
    je .end_ln
    cmp al, 10
    je .end_ln
    inc si
    mov [cs:di], al
    inc di
    loop .cp_ln
.end_ln:
    mov byte [cs:di], 0
    ; Skip to end of physical line if truncated
.sk_eol:
    mov al, [ds:si]
    test al, al
    jz .exec_cfg_line
    cmp al, 10
    je .inc_eol
    inc si
    jmp .sk_eol
.inc_eol:
    inc si

.exec_cfg_line:
    push si
    call handle_config_directive
    pop si
    jmp .line_lp

.free_cfg:
    mov es, [cs:cfg_buf_seg]
    mov ah, 0x49
    int 0x21

.done:
    pop es
    pop ds
    popad
    ret

handle_config_directive:
    ; Ignore ';' or 'REM ' comments
    cmp byte [cs:cfg_line_buf], ';'
    je .ret
    mov si, cfg_line_buf
    mov di, kw_rem
    call cs_starts_with_ci
    jnc .ret

    ; Check DEVICEHIGH=
    mov si, cfg_line_buf
    mov di, kw_devicehigh
    call cs_starts_with_ci
    jc .chk_device
    mov byte [cs:drv_load_high], 1
    call load_sys_driver        ; CS:SI points right after "DEVICEHIGH="
    jmp .ret

.chk_device:
    mov si, cfg_line_buf
    mov di, kw_device
    call cs_starts_with_ci
    jc .chk_set
    mov byte [cs:drv_load_high], 0
    call load_sys_driver
    jmp .ret

.chk_set:
    mov si, cfg_line_buf
    mov di, kw_set
    call cs_starts_with_ci
    jc .chk_ems_off
    call env_set_master_var
    jmp .ret

.chk_ems_off:
    mov si, cfg_line_buf
    mov di, kw_ems_off
    call cs_starts_with_ci
    jc .chk_dpmi_off
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov byte [ds:LS_EMS_ENABLED], 0
    pop ds
    jmp .ret

.chk_dpmi_off:
    mov si, cfg_line_buf
    mov di, kw_dpmi_off
    call cs_starts_with_ci
    jc .ret
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov byte [ds:LS_DPMI_ENABLED], 0
    pop ds
.ret:
    ret

; Compares prefix CS:DI (ASCIIZ uppercase) against CS:SI (case-insensitive).
; If match: advances SI past prefix and returns CF=0; else CF=1.
cs_starts_with_ci:
    push ax
    push di
    push si
.lp:
    mov ah, [cs:di]
    test ah, ah
    jz .matched
    mov al, [cs:si]
    call to_upper_al
    cmp al, ah
    jne .no
    inc si
    inc di
    jmp .lp
.matched:
    add sp, 2                   ; Discard old SI, keep advanced SI!
    pop di
    pop ax
    clc
    ret
.no:
    pop si
    pop di
    pop ax
    stc
    ret

; -----------------------------------------------------------------------------
; load_sys_driver:
;   Standard MS-DOS 6.22 .SYS Character Device Driver Loader!
;   CS:SI = "C:\DOS\JLITVBE.SYS [args]"
;   Loads driver directly into UMB (when DEVICEHIGH=), invokes Strategy + Interrupt
;   with Command 0 (INIT), and shrinks UMB MCB to exact resident Break Address
;   (or frees entire UMB block to 0 bytes if driver returns break offset 0!).
; -----------------------------------------------------------------------------
load_sys_driver:
    pushad
    push ds
    push es

    ; Skip leading spaces
.sk:
    cmp byte [cs:si], ' '
    jne .cp_path
    inc si
    jmp .sk

.cp_path:
    mov [cs:drv_cmdline_off], si
    mov di, drv_path_buf
    mov cx, 63
.cp_p:
    mov al, [cs:si]
    test al, al
    jz .p_end
    cmp al, ' '
    je .p_end
    cmp al, 9
    je .p_end
    mov [cs:di], al
    inc si
    inc di
    loop .cp_p
.p_end:
    mov byte [cs:di], 0

    ; Open .SYS file
    push cs
    pop ds
    mov ax, 0x3D00
    mov dx, drv_path_buf
    int 0x21
    jc near .done
    mov [cs:drv_handle], ax

    ; Get file size via LSEEK END then rewind to 0
    mov bx, ax
    mov ax, 0x4202
    xor cx, cx
    xor dx, dx
    int 0x21                    ; DX:AX = size
    mov [cs:drv_size_lo], ax
    mov bx, [cs:drv_handle]
    mov ax, 0x4200
    xor cx, cx
    xor dx, dx
    int 0x21

    ; Allocate UMB block (file_size + 2 KB scratch space for driver init stack/BSS)
    mov cx, [cs:drv_size_lo]
    add cx, 2063
    shr cx, 4                   ; Paragraphs
    mov dx, MCB_OWNER_DOS
    cmp byte [cs:drv_load_high], 0
    je .alloc_low_drv
    call umb_raw_alloc
    jnc .got_drv_seg
.alloc_low_drv:
    call alloc_sys_umb_or_low
.got_drv_seg:
    mov [cs:drv_seg], ax

    ; Stamp 8-char driver stem onto MCB_NAME!
    push si
    mov si, drv_path_buf
    mov di, exec_path_buf
.cp_nm:
    mov al, [cs:si]
    call to_upper_al
    mov [cs:di], al
    inc si
    inc di
    test al, al
    jnz .cp_nm
    pop si
    call extract_exec_mcb_name
    mov ax, [cs:drv_seg]
    dec ax
    mov es, ax
    mov eax, [cs:exec_mcb_name + 0]
    mov [es:MCB_NAME + 0], eax
    mov eax, [cs:exec_mcb_name + 4]
    mov [es:MCB_NAME + 4], eax

    ; Read .SYS binary into [drv_seg : 0x0000]
    mov bx, [cs:drv_handle]
    mov ds, [cs:drv_seg]
    xor dx, dx
    mov cx, [cs:drv_size_lo]
    mov ah, 0x3F
    int 0x21
    mov ah, 0x3E
    int 0x21

    ; Verify standard DOS device header ([0x0006]=Strategy, [0x0008]=Interrupt)
    mov es, [cs:drv_seg]
    mov ax, [es:0x0006]
    mov [cs:drv_call_ptr + 0], ax
    mov ax, [cs:drv_seg]
    mov [cs:drv_call_ptr + 2], ax

    ; Build 26-byte INIT Request Packet in Low Stub scratch or driver tail!
    ; (Put packet at end of allocated driver block [drv_seg : drv_size_aligned] so
    ;  even drivers that don't enable A20 see a normal <1MB ES:BX pointer!)
    mov di, [cs:drv_size_lo]
    add di, 31
    and di, 0xFFF0              ; Paragraph-aligned offset right after binary
    mov [cs:drv_req_off], di

    ; Copy command line right after the 32-byte request packet ([drv_seg : di + 32])
    push di
    add di, 32
    mov bx, di
    mov si, [cs:drv_cmdline_off]
.cp_cl:
    mov al, [cs:si]
    test al, al
    jz .cl_end
    mov [es:di], al
    inc si
    inc di
    jmp .cp_cl
.cl_end:
    mov byte [es:di], 0x0D
    mov byte [es:di + 1], 0x0A
    mov byte [es:di + 2], 0
    pop di

    ; Populate INIT Request Header at ES:DI
    mov byte [es:di + 0x00], 26         ; Packet length
    mov byte [es:di + 0x01], 0          ; Unit
    mov byte [es:di + 0x02], 0          ; Command 0 = INIT
    mov word [es:di + 0x03], 0          ; Status
    mov word [es:di + 0x0E], 0          ; Default break offset = 0
    mov ax, [cs:drv_seg]
    mov [es:di + 0x10], ax              ; Default break segment = drv_seg
    mov [es:di + 0x12], bx              ; Command line offset
    mov [es:di + 0x14], ax              ; Command line segment

    ; Call Strategy & Interrupt via Low Stub A20-safe far wrapper in case a
    ; .SYS driver calls BIOS INT 13h/15h (disabling A20) during INIT!
    push es
    mov bx, LOW_STUB_SEG
    mov es, bx
    mov eax, [cs:drv_call_ptr]
    mov [es:LS_DRV_CALL_PTR], eax
    pop es

    mov bx, di
    push ds
    mov ds, ax
    call LOW_STUB_SEG:LS_CALL_FAR_DRV

    ; Call Interrupt routine
    mov es, [cs:drv_seg]
    mov ax, [es:0x0008]
    mov [cs:drv_call_ptr + 0], ax
    push es
    mov bx, LOW_STUB_SEG
    mov es, bx
    mov eax, [cs:drv_call_ptr]
    mov [es:LS_DRV_CALL_PTR], eax
    pop es
    mov bx, [cs:drv_req_off]
    call LOW_STUB_SEG:LS_CALL_FAR_DRV
    pop ds

    ; Inspect returned Break Address at [drv_seg : drv_req_off + 0x0E]!
    mov es, [cs:drv_seg]
    mov di, [cs:drv_req_off]
    mov bx, [es:di + 0x0E]              ; Break offset (bytes to keep resident)
    test bx, bx
    jz .free_nonresident_drv

    ; Shrink driver's UMB MCB down to exact (bx + 15) >> 4 paragraphs!
    add bx, 15
    shr bx, 4
    mov es, [cs:drv_seg]
    mov ah, 0x4A
    int 0x21
    jmp .done

.free_nonresident_drv:
    ; Driver chose 0 bytes resident (e.g. hardware-init-only driver like JLITSB.SYS!):
    ; Free its UMB block completely!
    mov es, [cs:drv_seg]
    mov ah, 0x49
    int 0x21

.done:
    pop es
    pop ds
    popad
    ret

; --- Kernel Init Data & Strings in HMA ---
msg_kern_banner     db 13, 10
                    db 'JLITDOS 6.22 [HMA Kernel + Hardware UMB + XMS 3.0 + EMS 4.0 + DPMI 0.9]', 13, 10, 0
msg_launching_shell db 'Loading COMMAND.COM into Upper Memory (0 KB Conventional RAM)...', 13, 10, 0
msg_launching_low   db 'Loading COMMAND.COM (Conventional RAM Fallback Mode)...', 13, 10, 0
msg_no_shell        db 'FATAL: Missing COMMAND.COM!', 13, 10, 0

config_sys_path     db '\CONFIG.SYS', 0
shell_path_str      db '\COMMAND.COM', 0
shell_cmd_tail      db 3, ' /P', 13

kw_rem              db 'REM ', 0
kw_devicehigh       db 'DEVICEHIGH=', 0
kw_device           db 'DEVICE=', 0
kw_set              db 'SET ', 0
kw_ems_off          db 'EMS=OFF', 0
kw_dpmi_off         db 'DPMI=OFF', 0

default_env_blob:
    db 'COMSPEC='
env_comspec_drv:
    db 'C:\COMMAND.COM', 0
    db 'PATH='
env_path_drv1:
    db 'C:\;'
env_path_drv2:
    db 'C:\DOS;'
env_path_drv3:
    db 'C:\GAMES', 0
    db 'PROMPT=$P$G', 0
    db 'OS=JLITDOS', 0
    db 'DOSVER=6.22', 0
    db 0                        ; Double-NUL terminated
default_env_blob_end:

hma_free_ptr        dw 0
boot_init_env_seg   dw 0
boot_psp_seg        dw 0
cfg_buf_seg         dw 0
drv_load_high       db 1
drv_handle          dw 0
drv_size_lo         dw 0
drv_seg             dw 0
drv_req_off         dw 0
drv_cmdline_off     dw 0
drv_call_ptr        dd 0

shell_param_blk     times 14 db 0
cfg_line_buf        times 128 db 0
drv_path_buf        times 68 db 0

align 4
boot_vbr_copy       times 512 db 0

align 16
hma_boot_stack      times 2048 db 0
hma_boot_stack_top:

align 16
hma_end_of_kernel:
