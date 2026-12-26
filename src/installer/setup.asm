; =============================================================================
; JLITDOS 6.22 Setup Wizard - Authentic MS-DOS 6.22 Blue-Screen TUI Installer
; src/installer/setup.asm (Builds to SETUP.EXE)
;
; Features:
;   - Classic 1994 MS-DOS 6.22 Royal-Blue 80x25 Text UI (B800:0000) with
;     double-line CP437 dialog frames, drop shadows, live hardware telemetry,
;     interactive component checkboxes, and animated block progress bar.
;   - Partitions any blank/raw or existing IDE/BIOS Hard Disk 0x80 (4 MB..2 GB)
;     with MBR + Active FAT16B Partition at LBA 63.
;   - Computes optimal FAT16 cluster size (1 KB..32 KB) & formats FAT1, FAT2,
;     and Root Directory ('JLITDOS622' volume label) + patched BOOT16.BIN VBR.
;   - Live-mounts newly formatted C: via JLITDOS INT 21h AH=0Dh (no reboot
;     required between partitioning and file installation!).
;   - Installs JLITKERN.SYS, COMMAND.COM, CONFIG.SYS, AUTOEXEC.BAT, README.TXT,
;     \DOS\* drivers/utilities, and \GAMES\STARBLIT.EXE.
;   - Supports interactive keyboard control AND '/AUTO' unattended mode.
; =============================================================================

[BITS 16]
%include "dos_defs.inc"

; Color attributes (VGA Mode 03h with blink disabled)
%define ATTR_BLUE_BG        0x1F    ; Bright White on Royal Blue
%define ATTR_BLUE_DIM       0x17    ; Light Gray on Royal Blue
%define ATTR_BLUE_CYAN      0x1B    ; Bright Cyan on Royal Blue
%define ATTR_BLUE_YELLOW    0x1E    ; Bright Yellow on Royal Blue
%define ATTR_BLUE_GREEN     0x1A    ; Bright Green on Royal Blue
%define ATTR_PANEL          0x70    ; Black on Light Gray dialog box
%define ATTR_PANEL_HI       0x7F    ; Bright White on Light Gray border
%define ATTR_PANEL_RED      0x74    ; Dark Red on Light Gray
%define ATTR_SEL_BAR        0x30    ; Black on Cyan selection bar
%define ATTR_SEL_BLUE       0x70    ; Black on Light Gray selection bar (on blue)
%define ATTR_STATUS         0x70    ; Bottom status bar (Black on Light Gray)
%define ATTR_SHADOW         0x08    ; Dark Gray on Black drop shadow
%define ATTR_ERR_BOX        0x4F    ; Bright White on Red error dialog
%define ATTR_PROG_FILL      0x1E    ; Yellow block on Blue
%define ATTR_PROG_EMPTY     0x13    ; Cyan shaded track on Blue

SECTION .mz_hdr start=0
%define SETUP_FILE_BYTES    (32 + (setup_code_end - setup_code_base))
%define SETUP_BSS_PARAS     ((setup_bss_end - setup_bss_start + 15) >> 4)

mz_header:
    dw 0x5A4D                       ; 'MZ'
    dw (SETUP_FILE_BYTES & 511)
    dw ((SETUP_FILE_BYTES + 511) >> 9)
    dw 0                            ; 0 relocations (single 64 KB CS=DS=SS segment!)
    dw 2                            ; 2 paragraphs (32-byte header)
    dw SETUP_BSS_PARAS              ; Exact min extra paragraphs for BSS + 2 KB stack
    dw 4096                         ; Max extra paragraphs
    dw 0                            ; Initial SS (relative to load_seg -> SS == CS)
    dw setup_stack_top              ; Initial SP inside guaranteed BSS stack
    dw 0                            ; Checksum
    dw setup_entry                  ; Initial IP
    dw 0                            ; Initial CS (relative to load_seg)
    dw 0x001C                       ; Reloc offset
    dw 0                            ; Overlay
    times 32 - ($ - $$) db 0        ; Pad MZ header to exact 32 bytes (2 paragraphs)!

SECTION .text vstart=0 follows=.mz_hdr
setup_code_base:

setup_entry:
    cld
    ; Parse PSP command tail (DS currently points to PSP!) before switching DS=CS
    mov byte [cs:auto_mode], 0
    mov si, 0x0081
    movzx cx, byte [ds:0x0080]
    jcxz .tail_done
.scan_tail:
    mov al, [ds:si]
    inc si
    cmp al, '/'
    je .chk_flag
    cmp al, '-'
    je .chk_flag
    loop .scan_tail
    jmp .tail_done
.chk_flag:
    dec cx
    jz .tail_done
    mov al, [ds:si]
    and al, 0xDF
    cmp al, 'A'                     ; /AUTO or /A
    jne .nx_t
    mov byte [cs:auto_mode], 1
.nx_t:
    inc si
    loop .scan_tail
.tail_done:

    mov ax, cs
    mov ds, ax
    mov es, ax

    ; Compute a 512-byte physically-aligned DMA segment inside our scratch region
    ; so BIOS INT 13h CHS/DMA transfers NEVER cross a 64 KB physical boundary!
    movzx eax, ax
    shl eax, 4
    add eax, raw_dma_area + 511
    and eax, 0xFFFFFE00
    shr eax, 4
    mov [dma_buf_seg], ax

    ; Auto-detect source install media (<cur>:, A:, D:) containing \INSTALL\MBR.BIN
    ; while never selecting target hard disk C: as source!
    mov ah, 0x19
    int 0x21
    add al, 'A'
    cmp al, 'C'
    je .try_src_a
    call probe_install_src_drv
    jnc .got_src_drv
.try_src_a:
    mov al, 'A'
    call probe_install_src_drv
    jnc .got_src_drv
    mov al, 'D'
    call probe_install_src_drv
    jnc .got_src_drv
    mov al, 'A'
.got_src_drv:
    mov [src_drive_char], al

    ; Initialize VGA 80x25 Color Text Mode (03h), disable blink, hide cursor
    call tui_init_video

    ; Probe JLITDOS Low-Stub hardware telemetry & Target Fixed Disk 0x80
    call probe_system_and_hdd

    mov si, ser_msg_start
    call ser_print_str

    ; =========================================================================
    ; SCREEN 1: Welcome to JLITDOS 6.22 Setup & Hardware Telemetry
    ; =========================================================================
.screen_welcome:
    call draw_welcome_screen
    cmp byte [auto_mode], 1
    jne .welcome_keys
    mov cx, 10
    call wait_bios_ticks
    jmp .check_hdd_present

.welcome_keys:
    call tui_get_key                ; AL = ASCII, AH = Scan code
    cmp ah, 0x3D                    ; F3 = Exit Setup
    je near exit_setup_prompt
    cmp al, 27                      ; ESC
    je near exit_setup_prompt
    cmp ah, 0x48                    ; Up arrow
    je .w_up
    cmp ah, 0x50                    ; Down arrow
    je .w_dn
    cmp al, 13                      ; ENTER
    je .w_enter
    jmp .welcome_keys
.w_up:
    mov byte [welcome_sel], 0
    jmp .screen_welcome
.w_dn:
    mov byte [welcome_sel], 1
    jmp .screen_welcome
.w_enter:
    cmp byte [welcome_sel], 1
    je near exit_setup_prompt

.check_hdd_present:
    cmp byte [hdd_present], 1
    je .screen_config
    mov si, err_no_hdd1
    mov di, err_no_hdd2
    call show_error_modal
    jmp exit_setup_clean

    ; =========================================================================
    ; SCREEN 2: Target Disk Partition/Format Plan & Component Checkboxes
    ; =========================================================================
.screen_config:
    call draw_config_screen
    cmp byte [auto_mode], 1
    jne .cfg_keys
    mov cx, 10
    call wait_bios_ticks
    jmp .screen_install

.cfg_keys:
    call tui_get_key
    cmp ah, 0x3D                    ; F3 = Exit
    je near exit_setup_prompt
    cmp al, 27                      ; ESC = Back to Welcome
    je .screen_welcome
    cmp ah, 0x48                    ; Up
    je .c_up
    cmp ah, 0x50                    ; Down
    je .c_dn
    cmp al, ' '                     ; SPACE = Toggle checkbox / cycle keyboard
    je .c_toggle
    cmp ah, 0x4B                    ; Left arrow = previous keyboard layout
    je .c_kb_prev
    cmp ah, 0x4D                    ; Right arrow = next keyboard layout
    je .c_kb_next
    cmp al, 13                      ; ENTER
    je .c_enter
    jmp .cfg_keys

.c_up:
    cmp byte [cfg_sel], 0
    je .screen_config
    dec byte [cfg_sel]
    jmp .screen_config
.c_dn:
    cmp byte [cfg_sel], 5
    jae .screen_config
    inc byte [cfg_sel]
    jmp .screen_config
.c_kb_prev:
    cmp byte [cfg_sel], 4
    jne .cfg_keys
    cmp byte [opt_keyb_idx], 0
    jne .kp_dec
    mov byte [opt_keyb_idx], 7
.kp_dec:
    dec byte [opt_keyb_idx]
    call apply_selected_keyb_live
    jmp .screen_config
.c_kb_next:
    cmp byte [cfg_sel], 4
    jne .cfg_keys
    inc byte [opt_keyb_idx]
    cmp byte [opt_keyb_idx], 7
    jb .kn_ok
    mov byte [opt_keyb_idx], 0
.kn_ok:
    call apply_selected_keyb_live
    jmp .screen_config
.c_toggle:
    movzx bx, byte [cfg_sel]
    cmp bx, 0                       ; Row 0 (Core Kernel/Shell) is required
    je .screen_config
    cmp bx, 4                       ; Row 4 is Keyboard Layout selector
    je .c_kb_next
    cmp bx, 5                       ; Row 5 is "Begin Installation" button
    jae .screen_config
    xor byte [opt_core + bx], 1
    jmp .screen_config
.c_enter:
    cmp byte [cfg_sel], 5
    je .screen_install
    ; Pressing ENTER on an option row advances to "Begin Installation" (row 5)
    mov byte [cfg_sel], 5
    jmp .screen_config

    ; =========================================================================
    ; SCREEN 3: Execute Partitioning, FAT16 Formatting & OS File Installation
    ; =========================================================================
.screen_install:
    call run_full_installation
    jc .install_failed

    ; =========================================================================
    ; SCREEN 4: Setup Complete! (Reboot or Return to DOS)
    ; =========================================================================
    call draw_complete_screen
    mov si, ser_msg_done
    call ser_print_str

    cmp byte [auto_mode], 1
    jne .done_keys
    mov cx, 12
    call wait_bios_ticks
    ; In /AUTO mode, leave the Blue-Screen Completion TUI visible and exit 0!
    mov ax, 0x4C00
    int 0x21

.done_keys:
    call tui_get_key
    cmp ah, 0x3D                    ; F3 = Exit to DOS prompt
    je exit_setup_clean
    cmp al, 27                      ; ESC = Exit to DOS prompt
    je exit_setup_clean
    cmp al, 13                      ; ENTER = Reboot machine!
    je reboot_computer
    jmp .done_keys

.install_failed:
    mov si, ser_msg_fail
    call ser_print_str
    mov si, err_inst_msg1
    mov di, [last_err_detail]
    call show_error_modal
    cmp byte [auto_mode], 1
    jne exit_setup_clean
    mov ax, 0x4C01
    int 0x21

exit_setup_prompt:
    cmp byte [auto_mode], 1
    je exit_setup_clean
    call confirm_exit_modal
    jc .back_to_welcome
    jmp exit_setup_clean
.back_to_welcome:
    jmp setup_entry.screen_welcome

exit_setup_clean:
    mov ax, 0x0003                  ; Restore clean 80x25 text screen & cursor
    int 0x10
    mov dx, msg_exited_dos
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C00
    int 0x21

reboot_computer:
    ; Flush DOS buffers first
    mov ah, 0x0D
    int 0x21
    mov ax, 0x0003
    int 0x10
    ; Pulse 8042 Keyboard Controller CPU Reset line (0xFE -> Port 0x64)
    cli
    mov cx, 4000
.w_kbc:
    in al, 0x64
    test al, 2
    loopnz .w_kbc
    mov al, 0xFE
    out 0x64, al
    ; Fallback warm BIOS reboot via BDA 0040:0072 = 1234h -> JMP FFFF:0000
    xor ax, ax
    mov ds, ax
    mov word [ds:0x0472], 0x1234
    jmp 0xFFFF:0x0000

; =============================================================================
; Hardware Telemetry & Fixed Disk 0x80 Geometry / FAT16 Parameter Calculator
; =============================================================================
probe_system_and_hdd:
    pushad
    push es

    ; 1. Read JLITDOS Low-Stub Telemetry at 0061:0000
    mov ax, LOW_STUB_SEG
    mov es, ax
    cmp dword [es:LS_MAGIC], 'JLIT'
    jne .probe_disk
    mov eax, [es:LS_XMS_TOTAL_KB]
    mov [sys_xms_kb], eax
    movzx eax, word [es:LS_UMB_TOTAL_PARAS]
    shr eax, 6                      ; paras -> KB
    mov [sys_umb_kb], ax
    mov al, [es:LS_VBE_LOADED]
    mov [sys_has_vbe], al
    mov al, [es:LS_MOUSE_LOADED]
    mov [sys_has_mouse], al
    mov ax, [es:LS_SB_PORT]
    mov [sys_sb_port], ax
    mov al, [es:LS_OPL_DETECTED]
    mov [sys_opl_ver], al
    mov al, [es:LS_COM1_IS_MOUSE]
    mov [sys_com1_mouse], al

.probe_disk:
    mov byte [hdd_present], 0
    mov byte [hdd_has_lba], 0
    mov byte [hdd_had_mbr], 0

    ; Check BIOS Data Area fixed disk count at 0040:0075
    xor ax, ax
    mov es, ax
    cmp byte [es:0x0475], 0
    je near .done

    ; Query CHS Geometry via INT 13h AH=08h DL=0x80
    push ds
    mov ah, 0x08
    mov dl, 0x80
    int 0x13
    pop ds
    jc near .done
    test dl, dl
    jz near .done

    mov ax, cx
    and ax, 0x003F
    jz near .done
    mov [hdd_spt], ax

    movzx bx, dh
    inc bx
    mov [hdd_heads], bx

    mov al, ch
    mov ah, cl
    shr ah, 6
    inc ax
    mov [hdd_cyls], ax

    ; Compute CHS sector total = cyls * heads * spt
    movzx eax, word [hdd_cyls]
    movzx ebx, word [hdd_heads]
    imul eax, ebx
    movzx ebx, word [hdd_spt]
    imul eax, ebx
    mov [hdd_total_secs], eax

    ; Check INT 13h Extensions (AH=41h) + Extended Drive Params (AH=48h)
    mov ah, 0x41
    mov bx, 0x55AA
    mov dl, 0x80
    int 0x13
    jc .got_geom
    cmp bx, 0xAA55
    jne .got_geom
    test cx, 1
    jz .got_geom
    mov byte [hdd_has_lba], 1

    ; Query exact LBA sector count via INT 13h AH=48h
    mov word [edd_params + 0], 0x001A
    mov dword [edd_params + 16], 0
    mov dword [edd_params + 20], 0
    mov si, edd_params
    mov ah, 0x48
    mov dl, 0x80
    int 0x13
    jc .got_geom
    cmp dword [edd_params + 20], 0
    jne .clamp_2gb                  ; > 2 TB -> clamp to 2 GB FAT16B max
    mov eax, [edd_params + 16]
    cmp eax, [hdd_total_secs]
    jbe .got_geom
    mov [hdd_total_secs], eax
    jmp .got_geom

.clamp_2gb:
    mov dword [hdd_total_secs], 4192256

.got_geom:
    ; Require at least 8,192 sectors (4 MB), clamp FAT16B partition to 2,047 MB
    mov eax, [hdd_total_secs]
    cmp eax, 8192
    jb near .done
    cmp eax, 4192256
    jbe .sz_ok
    mov eax, 4192256
    mov [hdd_total_secs], eax
.sz_ok:
    ; Verify last sector (hdd_total_secs - 1) is physically readable via INT 13h!
    ; Protects manual CMOS "User Type" configs where CMOS reports a larger disk
    ; than the physically attached drive: binary-search the real last sector.
    mov eax, [hdd_total_secs]
    dec eax
    call hdd_read_dma_sec
    jnc .phys_sz_verified

    xor ax, ax
    mov dl, 0x80
    int 0x13
    mov eax, 8191
    call hdd_read_dma_sec
    jc near .done
    mov esi, 8191                   ; ESI = highest verified readable LBA
    mov edi, [hdd_total_secs]
    dec edi                         ; EDI = known unreadable upper LBA
.bsearch_lba:
    mov eax, edi
    sub eax, esi
    cmp eax, 63
    jbe .bsearch_done
    shr eax, 1
    add eax, esi
    call hdd_read_dma_sec
    jc .bsearch_hi
    mov esi, eax
    jmp .bsearch_lba
.bsearch_hi:
    mov edi, eax
    push ax
    push dx
    xor ax, ax
    mov dl, 0x80
    int 0x13
    pop dx
    pop ax
    jmp .bsearch_lba
.bsearch_done:
    inc esi
    mov [hdd_total_secs], esi

.phys_sz_verified:
    ; Align disk limit down to an exact BIOS cylinder boundary (hdd_heads * hdd_spt)
    ; just like MS-DOS FDISK so MBR end_head == (hdd_heads - 1) (0xFE = 254 under LBA,
    ; 0x7F = 127 under LARGE, 0x0F = 15 under CHS) and end_sec == hdd_spt (63).
    ; BIOSes with AUTO translation derive their geometry from the partition table,
    ; so this keeps the same translation (e.g. 255-head LBA) after a reboot!
    movzx ebx, word [hdd_heads]
    movzx ecx, word [hdd_spt]
    imul ebx, ecx                   ; EBX = sectors per translated cylinder
    cmp ebx, 63
    jb .skip_cyl_align
    mov eax, [hdd_total_secs]
    xor edx, edx
    div ebx                         ; EAX = full cylinders
    cmp eax, 2
    jb .skip_cyl_align
    imul eax, ebx
    mov [hdd_total_secs], eax
.skip_cyl_align:
    mov byte [hdd_present], 1

    ; Compute MB = total_secs >> 11 (sectors / 2048)
    mov eax, [hdd_total_secs]
    shr eax, 11
    mov [hdd_size_mb], ax

    ; Compute Partition Start (LBA 63) & Total Partition Sectors
    mov dword [part_lba], 63
    mov eax, [hdd_total_secs]
    sub eax, 63
    mov [part_secs], eax

    ; Select optimal MS-DOS 6.22 FAT16 cluster size (guarantees 4,096..65,500 clusters!)
    mov bl, 1
    cmp eax, 16384                  ; < 8 MB -> 1 sec/clus (512 B)
    jb .got_spc
    mov bl, 2
    cmp eax, 32768                  ; 8..15 MB -> 2 sec/clus (1 KB)
    jb .got_spc
    mov bl, 4
    cmp eax, 260000                 ; 16..126 MB -> 4 sec/clus (2 KB)
    jb .got_spc
    mov bl, 8
    cmp eax, 520000                 ; 127..253 MB -> 8 sec/clus (4 KB)
    jb .got_spc
    mov bl, 16
    cmp eax, 1040000                ; 254..507 MB -> 16 sec/clus (8 KB)
    jb .got_spc
    mov bl, 32
    cmp eax, 2080000                ; 508..1015 MB -> 32 sec/clus (16 KB)
    jb .got_spc
    mov bl, 64                      ; 1016..2047 MB -> 64 sec/clus (32 KB)
.got_spc:
    mov [fmt_sec_per_clus], bl

    ; Compute secs_per_fat = ceil(((part_secs - 33) / spc + 2) * 2 / 512)
    mov eax, [part_secs]
    sub eax, 33
    xor edx, edx
    movzx ecx, byte [fmt_sec_per_clus]
    div ecx
    add eax, 2                      ; Total FAT entries
    shl eax, 1                      ; * 2 bytes per FAT16 entry
    add eax, 511
    shr eax, 9                      ; / 512 bytes per sector
    mov [fmt_secs_per_fat], ax

    ; Check if LBA 0 already has an 0xAA55 MBR signature
    xor eax, eax
    call hdd_read_dma_sec
    jc .done
    mov es, [dma_buf_seg]
    cmp word [es:510], 0xAA55
    jne .done
    mov byte [hdd_had_mbr], 1

.done:
    pop es
    popad
    ret

; =============================================================================
; Full Installation Engine (MBR -> VBR -> FAT1/2 -> Root -> Mount -> Copy Files)
; =============================================================================
run_full_installation:
    mov word [last_err_detail], err_detail_io
    call draw_install_frame

    ; --- Step 1 (8%): Load A:\INSTALL\MBR.BIN & Write Partitioned MBR to LBA 0 ---
    mov ax, 8
    mov si, st_step_mbr
    mov di, st_file_mbr
    call update_progress_ui

    mov si, ser_msg_mbr
    call ser_print_str

    mov si, rel_mbr_bin
    call build_src_path             ; -> src_path_buf ("A:\INSTALL\MBR.BIN")
    mov word [last_err_detail], err_detail_src
    mov dx, src_path_buf
    mov ax, 0x3D00
    int 0x21
    jc near .fail
    mov bx, ax

    ; Zero 512-byte DMA sector buffer, then read 446-byte MBR bootstrap code
    call zero_dma_sec
    push ds
    mov ds, [dma_buf_seg]
    xor dx, dx
    mov cx, 446
    mov ah, 0x3F
    int 0x21
    pop ds
    pushf
    push ax
    mov ah, 0x3E
    int 0x21
    pop ax
    popf
    jc near .fail
    cmp ax, 400
    jb near .fail

    ; Populate Partition Entry #1 at [dma_buf_seg : 0x01BE]
    mov es, [dma_buf_seg]
    mov byte [es:0x01BE + 0], 0x80          ; Active / Bootable

    mov eax, [part_lba]
    call encode_mbr_chs                     ; -> BL=head, CL=sec|cyl_hi, CH=cyl_lo
    mov [es:0x01BE + 1], bl
    mov [es:0x01BE + 2], cl
    mov [es:0x01BE + 3], ch

    mov byte [es:0x01BE + 4], 0x06          ; FAT16B (>= 32 MB)
    cmp dword [part_secs], 65536
    jae .pt_type_ok
    mov byte [es:0x01BE + 4], 0x04          ; FAT16 (< 32 MB)
.pt_type_ok:
    mov eax, [part_lba]
    add eax, [part_secs]
    dec eax
    call encode_mbr_chs
    mov [es:0x01BE + 5], bl
    mov [es:0x01BE + 6], cl
    mov [es:0x01BE + 7], ch

    mov eax, [part_lba]
    mov [es:0x01BE + 8], eax
    mov eax, [part_secs]
    mov [es:0x01BE + 12], eax
    mov word [es:510], 0xAA55

    mov word [last_err_detail], err_detail_io
    xor eax, eax                            ; LBA 0
    call hdd_write_dma_sec
    jc near .fail

    ; --- Step 2 (16%): Load A:\INSTALL\BOOT16.BIN, Patch BPB & Write to LBA 63 ---
    mov ax, 16
    mov si, st_step_vbr
    mov di, st_file_vbr
    call update_progress_ui

    mov si, rel_boot16_bin
    call build_src_path
    mov word [last_err_detail], err_detail_src
    mov dx, src_path_buf
    mov ax, 0x3D00
    int 0x21
    jc near .fail
    mov bx, ax

    call zero_dma_sec
    push ds
    mov ds, [dma_buf_seg]
    xor dx, dx
    mov cx, 512
    mov ah, 0x3F
    int 0x21
    pop ds
    pushf
    push ax
    mov ah, 0x3E
    int 0x21
    pop ax
    popf
    jc near .fail
    cmp ax, 512
    jne near .fail

    ; Patch FAT16 BPB fields in [dma_buf_seg : 0x0000] for target hard disk!
    mov es, [dma_buf_seg]
    mov word [es:0x0B], 512                 ; bytes_per_sec
    mov al, [fmt_sec_per_clus]
    mov [es:0x0D], al                       ; sec_per_clus
    mov word [es:0x0E], 1                   ; reserved_secs
    mov byte [es:0x10], 2                   ; num_fats
    mov word [es:0x11], 512                 ; root_entries (32 sectors)
    mov byte [es:0x15], 0xF8                ; fixed disk media descriptor
    mov ax, [fmt_secs_per_fat]
    mov [es:0x16], ax                       ; secs_per_fat
    mov ax, [hdd_spt]
    mov [es:0x18], ax                       ; secs_per_track
    mov ax, [hdd_heads]
    mov [es:0x1A], ax                       ; num_heads
    mov eax, [part_lba]
    mov [es:0x1C], eax                      ; hidden_secs (63)
    mov eax, [part_secs]
    cmp eax, 65536
    jae .bpb_32
    mov [es:0x13], ax
    mov dword [es:0x20], 0
    jmp .bpb_drv
.bpb_32:
    mov word [es:0x13], 0
    mov [es:0x20], eax
.bpb_drv:
    mov byte [es:0x24], 0x80                ; BIOS drive_num
    mov byte [es:0x26], 0x29                ; Extended boot sig
    mov dword [es:0x27], 0x62201994         ; Volume serial
    mov dword [es:0x2B], 'JLIT'
    mov dword [es:0x2F], 'DOS6'
    mov word  [es:0x33], '22'
    mov byte  [es:0x35], ' '
    mov word [es:510], 0xAA55

    mov word [last_err_detail], err_detail_io
    mov eax, [part_lba]                     ; LBA 63
    call hdd_write_dma_sec
    jc near .fail

    ; --- Step 3 (20%..34%): Format FAT #1, FAT #2, and 32-sector Root Directory ---
    mov ax, 22
    mov si, st_step_fat
    mov di, st_file_fat1
    call update_progress_ui

    mov si, ser_msg_fmt
    call ser_print_str

    ; FAT #1 starts at part_lba + 1 (LBA 64)
    mov eax, [part_lba]
    inc eax
    mov [cur_fmt_lba], eax
    call write_one_fat_table
    jc near .fail

    mov ax, 28
    mov si, st_step_fat
    mov di, st_file_fat2
    call update_progress_ui

    call write_one_fat_table
    jc near .fail

    ; Root Directory (32 sectors = 512 entries) starts at cur_fmt_lba:
    ; Entry 0 = Volume Label 'JLITDOS622 ' (ATTR_VOLUME_ID = 0x08)
    mov ax, 33
    mov si, st_step_fat
    mov di, st_file_root
    call update_progress_ui

    call zero_dma_sec
    mov es, [dma_buf_seg]
    mov dword [es:0],  'JLIT'
    mov dword [es:4],  'DOS6'
    mov word  [es:8],  '22'
    mov byte  [es:10], ' '
    mov byte  [es:11], ATTR_VOLUME_ID
    mov word  [es:22], 0x6000
    mov word  [es:24], 0x1D95
    mov eax, [cur_fmt_lba]
    call hdd_write_dma_sec
    jc near .fail
    inc dword [cur_fmt_lba]

    call zero_dma_sec
    mov cx, 31
.zero_root_lp:
    mov eax, [cur_fmt_lba]
    call hdd_write_dma_sec
    jc near .fail
    inc dword [cur_fmt_lba]
    loop .zero_root_lp

    ; --- Step 4 (38%): Live-Mount Newly Formatted C: via INT 21h AH=0Dh! ---
    mov ax, 38
    mov si, st_step_mount
    mov di, st_file_mount
    call update_progress_ui

    mov ah, 0x0D                            ; JLITDOS Disk Reset + Live C: Mount!
    int 0x21

    ; Verify C: is live-mounted by querying Free Disk Space on C: (DL=3)!
    mov word [last_err_detail], err_detail_mnt
    mov ah, 0x36
    mov dl, 3                               ; 3 = C:
    int 0x21
    cmp ax, 0xFFFF
    je near .fail

    mov si, ser_msg_mounted
    call ser_print_str

    ; --- Step 5 (44%..52%): Transfer Core HMA Kernel & UMB Shell ---
    mov word [last_err_detail], err_detail_cpy

    mov ax, 44
    mov si, st_step_sys
    mov bx, rel_jlitkern
    call copy_rel_file_to_c
    jc near .fail

    ; Mark C:\JLITKERN.SYS as SYSTEM + READONLY
    mov dx, dst_jlitkern
    mov ax, 0x4301
    mov cx, (ATTR_SYSTEM | ATTR_READONLY)
    int 0x21

    mov ax, 50
    mov si, st_step_sys
    mov bx, rel_command
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 54
    mov si, st_step_cfg
    mov bx, rel_readme
    call copy_rel_file_to_c
    jc near .fail

    ; --- Step 6 (58%): Generate C:\CONFIG.SYS and C:\AUTOEXEC.BAT ---
    mov ax, 58
    mov si, st_step_cfg
    mov di, dst_config_sys
    call update_progress_ui

    ; Patch selected 2-letter keyboard layout into generated CONFIG.SYS!
    movzx bx, byte [opt_keyb_idx]
    shl bx, 1
    mov ax, [kb_id_table + bx]
    mov [cfg_kb_full_id], ax
    mov [cfg_kb_min_id], ax

    mov dx, dst_config_sys
    cmp byte [opt_drivers], 1
    jne .cfg_minimal
    mov si, gen_config_full
    mov cx, gen_config_full_len
    jmp .write_cfg
.cfg_minimal:
    mov si, gen_config_min
    mov cx, gen_config_min_len
.write_cfg:
    call write_mem_file
    jc near .fail

    mov dx, dst_autoexec_bat
    mov si, gen_autoexec
    mov cx, gen_autoexec_len
    call write_mem_file
    jc near .fail

    ; --- Step 7 (64%..92%): Create C:\DOS & Copy Drivers + Utilities ---
    mov dx, dir_c_dos
    mov ah, 0x39
    int 0x21                                ; MKDIR C:\DOS (ignore if exists)

    mov ax, 64
    mov si, st_step_dos
    mov bx, rel_sys_com
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 66
    mov si, st_step_dos
    mov bx, rel_jlitkeyb
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 68
    mov si, st_step_dos
    mov bx, rel_keyb_com
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 69
    mov si, st_step_dos
    mov bx, rel_xcopy_com
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 70
    mov si, st_step_dos
    mov bx, rel_deltree_com
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 71
    mov si, st_step_dos
    mov bx, rel_chkdsk_com
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 72
    mov si, st_step_dos
    mov bx, rel_edit_com
    call copy_rel_file_to_c
    jc near .fail

    cmp byte [opt_drivers], 1
    jne .chk_utils

    mov ax, 74
    mov si, st_step_drv
    mov bx, rel_jlitvbe
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 77
    mov si, st_step_drv
    mov bx, rel_jlitmous
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 80
    mov si, st_step_drv
    mov bx, rel_jlitsb
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 82
    mov si, st_step_drv
    mov bx, rel_jlitcd
    call copy_rel_file_to_c
    jc near .fail

.chk_utils:
    cmp byte [opt_utils], 1
    jne .chk_games

    mov ax, 85
    mov si, st_step_util
    mov bx, rel_selftest
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 88
    mov si, st_step_util
    mov bx, rel_vbetest
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 91
    mov si, st_step_util
    mov bx, rel_sbtest
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 93
    mov si, st_step_util
    mov bx, rel_cdtest
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 94
    mov si, st_step_util
    mov bx, rel_dpmitest
    call copy_rel_file_to_c
    jc near .fail

.chk_games:
    cmp byte [opt_games], 1
    jne .finish_flush

    mov dx, dir_c_games
    mov ah, 0x39
    int 0x21                                ; MKDIR C:\GAMES

    mov ax, 96
    mov si, st_step_game
    mov bx, rel_starblit
    call copy_rel_file_to_c
    jc near .fail

    mov ax, 98
    mov si, st_step_game
    mov bx, rel_starbl32
    call copy_rel_file_to_c
    jc near .fail

.finish_flush:
    mov ah, 0x0D                            ; Final FAT & directory flush!
    int 0x21

    mov ax, 100
    mov si, st_step_done
    mov di, st_file_done
    call update_progress_ui

    mov cx, 6
    call wait_bios_ticks
    clc
    ret

.fail:
    stc
    ret

; Writes 1 complete FAT16 table ([fmt_secs_per_fat] sectors) starting at [cur_fmt_lba]
; Sector 0 gets F8 FF FF FF at bytes 0..3; remaining sectors are zeroed.
write_one_fat_table:
    call zero_dma_sec
    mov es, [dma_buf_seg]
    mov dword [es:0], 0xFFFFFFF8
    mov eax, [cur_fmt_lba]
    call hdd_write_dma_sec
    jc .err
    inc dword [cur_fmt_lba]

    call zero_dma_sec
    mov cx, [fmt_secs_per_fat]
    dec cx
    jz .ok
.z_lp:
    mov eax, [cur_fmt_lba]
    call hdd_write_dma_sec
    jc .err
    inc dword [cur_fmt_lba]
    loop .z_lp
.ok:
    clc
    ret
.err:
    stc
    ret

; Copies "<src_drive>:\<CS:BX>" -> "C:\<CS:BX>" in 16 KB chunks & updates progress bar!
; In: AX = progress %, SI = stage title str, BX = relative path ("DOS\JLITVBE.SYS")
copy_rel_file_to_c:
    pushad
    mov [tmp_prog_pct], ax
    mov [tmp_stage_str], si

    mov si, bx
    call build_src_path                     ; -> src_path_buf ("A:\...")
    mov si, bx
    call build_dst_path                     ; -> dst_path_buf ("C:\...")

    mov ax, [tmp_prog_pct]
    mov si, [tmp_stage_str]
    mov di, dst_path_buf
    call update_progress_ui

    ; Open source file on A:
    mov dx, src_path_buf
    mov ax, 0x3D00
    int 0x21
    jc .err
    mov [cp_in_h], ax

    ; Create destination file on C:
    mov dx, dst_path_buf
    xor cx, cx
    mov ah, 0x3C
    int 0x21
    jc .err_close_in
    mov [cp_out_h], ax

.chunk_lp:
    mov bx, [cp_in_h]
    mov dx, file_copy_buf
    mov cx, 8192
    mov ah, 0x3F
    int 0x21
    jc .err_close_both
    test ax, ax
    jz .copy_ok

    mov cx, ax
    mov bx, [cp_out_h]
    mov dx, file_copy_buf
    mov ah, 0x40
    int 0x21
    jc .err_close_both
    cmp ax, cx
    jne .err_close_both
    jmp .chunk_lp

.copy_ok:
    mov bx, [cp_out_h]
    mov ah, 0x3E
    int 0x21
    mov bx, [cp_in_h]
    mov ah, 0x3E
    int 0x21
    ; Tiny 1-tick visual beat so each copied file flashes smoothly in the TUI
    mov cx, 1
    call wait_bios_ticks
    popad
    clc
    ret

.err_close_both:
    mov bx, [cp_out_h]
    mov ah, 0x3E
    int 0x21
.err_close_in:
    mov bx, [cp_in_h]
    mov ah, 0x3E
    int 0x21
.err:
    popad
    stc
    ret

; Creates file DS:DX and writes CX bytes from DS:SI
write_mem_file:
    push bx
    push cx
    push dx
    push si
    xor cx, cx
    mov ah, 0x3C
    int 0x21
    pop si
    pop dx
    pop cx
    jc .err
    mov bx, ax
    mov dx, si
    mov ah, 0x40
    int 0x21
    jc .cls_err
    cmp ax, cx
    jne .cls_err
    mov ah, 0x3E
    int 0x21
    pop bx
    clc
    ret
.cls_err:
    mov ah, 0x3E
    int 0x21
.err:
    pop bx
    stc
    ret

probe_install_src_drv:
    ; Tests if "<AL>:\INSTALL\MBR.BIN" exists (CF=0 if present)
    push ax
    push cx
    push dx
    mov [src_drive_char], al
    mov si, rel_mbr_bin
    call build_src_path
    mov dx, src_path_buf
    mov ax, 0x4300
    int 0x21
    pop dx
    pop cx
    pop ax
    ret

build_src_path:
    ; DS:SI = relative path -> writes "<src_drive_char>:\<rel>" to src_path_buf
    push ax
    push si
    push di
    mov di, src_path_buf
    mov al, [src_drive_char]
    mov [di], al
    mov word [di + 1], ':\'
    add di, 3
.lp:
    lodsb
    mov [di], al
    inc di
    test al, al
    jnz .lp
    pop di
    pop si
    pop ax
    ret

build_dst_path:
    ; DS:SI = relative path -> writes "C:\<rel>" to dst_path_buf
    push ax
    push si
    push di
    mov di, dst_path_buf
    mov byte [di + 0], 'C'
    mov word [di + 1], ':\'
    add di, 3
.lp:
    lodsb
    mov [di], al
    inc di
    test al, al
    jnz .lp
    pop di
    pop si
    pop ax
    ret

; =============================================================================
; Low-Level Fixed Disk 0x80 BIOS INT 13h Sector I/O (LBA + CHS Fallback)
; =============================================================================
zero_dma_sec:
    push ax
    push cx
    push di
    push es
    mov es, [dma_buf_seg]
    xor di, di
    mov cx, 256
    xor ax, ax
    rep stosw
    pop es
    pop di
    pop cx
    pop ax
    ret

encode_mbr_chs:
    ; EAX = LBA -> BL = head, CL = sec | ((cyl >> 2) & 0xC0), CH = cyl & 0xFF
    push eax
    push edx
    xor edx, edx
    movzx ecx, word [hdd_spt]
    div ecx                         ; EAX = track, EDX = sec - 1
    inc dl
    mov cl, dl                      ; CL = sector (1..63)
    xor edx, edx
    movzx ebx, word [hdd_heads]
    div ebx                         ; EAX = cylinder, EDX = head
    mov bl, dl                      ; BL = head
    cmp eax, 1023
    jbe .cyl_ok
    ; Beyond CHS range: write FDISK-standard (max_head, max_sec, 1023) = FE FF FF
    ; so BIOS AUTO translation heuristics keep the same geometry on reboot!
    mov eax, 1023
    mov bl, [hdd_heads]
    dec bl
    mov cl, [hdd_spt]
.cyl_ok:
    mov ch, al
    shl ah, 6
    or cl, ah
    pop edx
    pop eax
    ret

; Strict LBA -> BIOS CHS translator for live disk I/O (NEVER clamps cylinder > 1023!)
; In: EAX = LBA -> Out: CF=0 with BL=head, CL=sec|cyl_hi, CH=cyl_lo; CF=1 if >= 1024 cyls
lba_to_chs_strict:
    push eax
    push edx
    movzx ecx, word [hdd_spt]
    test ecx, ecx
    jz .bad
    xor edx, edx
    div ecx                         ; EAX = track, EDX = sec - 1
    inc dl
    mov cl, dl
    movzx ebx, word [hdd_heads]
    test ebx, ebx
    jz .bad
    xor edx, edx
    div ebx                         ; EAX = cylinder, EDX = head
    cmp eax, 1024
    jae .bad
    mov bl, dl
    mov ch, al
    shl ah, 6
    or cl, ah
    pop edx
    pop eax
    clc
    ret
.bad:
    pop edx
    pop eax
    stc
    ret

hdd_read_dma_sec:
    ; Reads 1 sector at LBA=EAX from drive 0x80 into [dma_buf_seg:0000]
    pushad
    push es
    mov bp, sp
    cmp byte [hdd_has_lba], 1
    jne .chs
    mov word [hdd_dap + 0], 0x0010
    mov word [hdd_dap + 2], 1
    mov word [hdd_dap + 4], 0
    mov cx, [dma_buf_seg]
    mov [hdd_dap + 6], cx
    mov [hdd_dap + 8], eax
    mov dword [hdd_dap + 12], 0
    mov si, hdd_dap
    mov ah, 0x42
    mov dl, 0x80
    int 0x13
    jnc .ok
    mov eax, [ss:bp + 30]           ; Reload clean EAX after failed AH=42h
.chs:
    call lba_to_chs_strict          ; BL=head, CL=sec|cyl_hi, CH=cyl_lo
    jc .err
    mov dh, bl
    mov dl, 0x80
    mov es, [dma_buf_seg]
    xor bx, bx
    mov ax, 0x0201
    int 0x13
    jc .err
.ok:
    pop es
    popad
    clc
    ret
.err:
    pop es
    popad
    stc
    ret

hdd_write_dma_sec:
    ; Writes 1 sector at LBA=EAX from [dma_buf_seg:0000] to drive 0x80
    pushad
    push es
    mov bp, sp
    cmp byte [hdd_has_lba], 1
    jne .chs
    mov word [hdd_dap + 0], 0x0010
    mov word [hdd_dap + 2], 1
    mov word [hdd_dap + 4], 0
    mov cx, [dma_buf_seg]
    mov [hdd_dap + 6], cx
    mov [hdd_dap + 8], eax
    mov dword [hdd_dap + 12], 0
    mov si, hdd_dap
    mov ah, 0x43
    xor al, al
    mov dl, 0x80
    int 0x13
    jnc .ok
    mov eax, [ss:bp + 30]           ; Reload clean EAX after failed AH=43h
.chs:
    call lba_to_chs_strict
    jc .err
    mov dh, bl
    mov dl, 0x80
    mov es, [dma_buf_seg]
    xor bx, bx
    mov ax, 0x0301
    int 0x13
    jc .err
.ok:
    pop es
    popad
    clc
    ret
.err:
    pop es
    popad
    stc
    ret

; =============================================================================
; MS-DOS 6.22 Blue-Screen TUI Screens & Direct B800:0000 Renderer
; =============================================================================
tui_init_video:
    mov ax, 0x0003                  ; 80x25 16-color VGA text
    int 0x10
    mov ax, 0x1003                  ; Disable blink -> enable 16 background colors
    xor bx, bx
    int 0x10
    mov ah, 0x01                    ; Hide hardware text cursor
    mov cx, 0x2000
    int 0x10
    ret

draw_base_backdrop:
    ; Fills rows 0..23 with Royal Blue (0x1F), top header rule, and row 24 status bar
    mov ax, 0xB800
    mov es, ax
    xor di, di
    mov cx, 80 * 24
    mov ax, (ATTR_BLUE_BG << 8) | ' '
    rep stosw

    ; Row 24 status bar (Light Gray 0x70)
    mov cx, 80
    mov ax, (ATTR_STATUS << 8) | ' '
    rep stosw

    ; Top MS-DOS 6.22 Setup Title & Double Horizontal Rule
    mov dh, 1
    mov dl, 3
    mov ah, ATTR_BLUE_BG
    mov si, ui_top_title
    call tui_puts

    mov dh, 1
    mov dl, 51
    mov ah, ATTR_BLUE_CYAN
    mov si, ui_top_right
    call tui_puts

    ; Draw double horizontal line (CP437 205 '═') across row 2, cols 3..76
    mov di, (2 * 80 + 3) * 2
    mov cx, 74
    mov ax, (ATTR_BLUE_CYAN << 8) | 205
    rep stosw
    ret

draw_welcome_screen:
    call draw_base_backdrop

    ; Intro paragraphs
    mov dh, 4
    mov dl, 4
    mov ah, ATTR_BLUE_YELLOW
    mov si, w_hdr1
    call tui_puts

    mov dh, 6
    mov dl, 4
    mov ah, ATTR_BLUE_BG
    mov si, w_line1
    call tui_puts
    mov dh, 7
    mov dl, 4
    mov si, w_line2
    call tui_puts

    ; Hardware Telemetry Box (Rows 9..16, Cols 4..75)
    mov bh, 9
    mov bl, 4
    mov ch, 16
    mov cl, 75
    mov ah, ATTR_BLUE_CYAN
    call tui_draw_box

    mov dh, 9
    mov dl, 7
    mov ah, ATTR_BLUE_YELLOW
    mov si, w_box_title
    call tui_puts

    ; Row 11: Target Hard Disk 0x80
    mov dh, 11
    mov dl, 7
    mov ah, ATTR_BLUE_BG
    mov si, w_hw_disk
    call tui_puts

    cmp byte [hdd_present], 1
    jne .no_disk_lbl
    mov dh, 11
    mov dl, 28
    mov bl, ATTR_BLUE_GREEN
    movzx eax, word [hdd_size_mb]
    call tui_put_u32
    mov si, w_hw_mb_ide
    call tui_puts_cur
    cmp byte [hdd_had_mbr], 1
    je .had_mbr_lbl
    mov si, w_hw_blank
    call tui_puts_cur
    jmp .row_mem
.had_mbr_lbl:
    mov si, w_hw_parted
    call tui_puts_cur
    jmp .row_mem
.no_disk_lbl:
    mov dh, 11
    mov dl, 28
    mov ah, 0x1C
    mov si, w_hw_nodisk
    call tui_puts

.row_mem:
    ; Row 12: Memory Architecture
    mov dh, 12
    mov dl, 7
    mov ah, ATTR_BLUE_BG
    mov si, w_hw_mem
    call tui_puts
    mov dh, 12
    mov dl, 28
    mov ah, ATTR_BLUE_CYAN
    mov si, w_hw_mem_v1
    call tui_puts
    movzx eax, word [sys_umb_kb]
    call tui_put_u32_cur
    mov si, w_hw_mem_v2
    call tui_puts_cur
    mov eax, [sys_xms_kb]
    call tui_put_u32_cur
    mov si, w_hw_mem_v3
    call tui_puts_cur

    ; Row 13: SVGA & DPMI
    mov dh, 13
    mov dl, 7
    mov ah, ATTR_BLUE_BG
    mov si, w_hw_vga
    call tui_puts
    mov dh, 13
    mov dl, 28
    mov ah, ATTR_BLUE_CYAN
    mov si, w_hw_vga_val
    call tui_puts

    ; Row 14: Audio & Input
    mov dh, 14
    mov dl, 7
    mov ah, ATTR_BLUE_BG
    mov si, w_hw_snd
    call tui_puts
    mov dh, 14
    mov dl, 28
    mov ah, ATTR_BLUE_CYAN
    cmp word [sys_sb_port], 0
    je .no_sb
    mov si, w_hw_snd_sb
    jmp .p_sb
.no_sb:
    mov si, w_hw_snd_nosb
.p_sb:
    call tui_puts

    ; Interactive Action Menu (Rows 18..21)
    mov dh, 18
    mov dl, 4
    mov ah, ATTR_BLUE_YELLOW
    mov si, w_choose_lbl
    call tui_puts

    ; Option 0
    mov ah, ATTR_BLUE_BG
    cmp byte [welcome_sel], 0
    jne .w_opt0
    mov ah, ATTR_SEL_BLUE
.w_opt0:
    mov dh, 20
    mov dl, 6
    mov cx, 68
    mov si, w_opt_install
    call tui_put_padded_bar

    ; Option 1
    mov ah, ATTR_BLUE_BG
    cmp byte [welcome_sel], 1
    jne .w_opt1
    mov ah, ATTR_SEL_BLUE
.w_opt1:
    mov dh, 21
    mov dl, 6
    mov cx, 68
    mov si, w_opt_exit
    call tui_put_padded_bar

    ; Status bar
    mov dh, 24
    mov dl, 2
    mov ah, ATTR_STATUS
    mov si, st_bar_welcome
    call tui_puts
    ret

draw_config_screen:
    call draw_base_backdrop

    mov dh, 4
    mov dl, 4
    mov ah, ATTR_BLUE_YELLOW
    mov si, c_hdr
    call tui_puts

    ; Target Partition & Format Summary Box (Rows 6..10, Cols 4..75)
    mov bh, 6
    mov bl, 4
    mov ch, 10
    mov cl, 75
    mov ah, ATTR_BLUE_CYAN
    call tui_draw_box

    mov dh, 6
    mov dl, 7
    mov ah, ATTR_BLUE_YELLOW
    mov si, c_disk_box
    call tui_puts

    mov dh, 7
    mov dl, 7
    mov ah, ATTR_BLUE_BG
    mov si, c_plan_l1
    call tui_puts
    mov dh, 7
    mov dl, 31
    mov bl, ATTR_BLUE_GREEN
    movzx eax, word [hdd_size_mb]
    call tui_put_u32
    mov si, c_plan_l1b
    call tui_puts_cur

    mov dh, 8
    mov dl, 7
    mov ah, ATTR_BLUE_BG
    mov si, c_plan_l2
    call tui_puts
    mov dh, 8
    mov dl, 31
    mov bl, ATTR_BLUE_CYAN
    movzx eax, byte [fmt_sec_per_clus]
    shl eax, 9                      ; cluster size in bytes
    call tui_put_u32
    mov si, c_plan_l2b
    call tui_puts_cur

    mov dh, 9
    mov dl, 7
    mov ah, ATTR_BLUE_YELLOW
    mov si, c_plan_warn
    call tui_puts

    ; Component Selection Box (Rows 12..22, Cols 4..75)
    mov bh, 12
    mov bl, 4
    mov ch, 22
    mov cl, 75
    mov ah, ATTR_BLUE_CYAN
    call tui_draw_box

    mov dh, 12
    mov dl, 7
    mov ah, ATTR_BLUE_YELLOW
    mov si, c_comp_box
    call tui_puts

    ; Render 4 component rows (14..17) + Begin button (19)
    mov bp, 0
.comp_lp:
    mov ax, bp
    mov dh, 14
    add dh, al
    mov dl, 7
    mov ah, ATTR_BLUE_BG
    cmp [cfg_sel], al
    jne .c_attr_ok
    mov ah, ATTR_SEL_BLUE
.c_attr_ok:
    ; Build "[X] <label>" into line_scratch
    mov di, line_scratch
    mov byte [di + 0], ' '
    mov byte [di + 1], '['
    mov byte [di + 2], ' '
    cmp byte [opt_core + bp], 0
    je .unchk
    mov byte [di + 2], 'X'
.unchk:
    mov byte [di + 3], ']'
    mov byte [di + 4], ' '
    add di, 5
    mov bx, bp
    shl bx, 1
    mov si, [comp_labels + bx]
.cp_lbl:
    lodsb
    mov [di], al
    inc di
    test al, al
    jnz .cp_lbl

    mov cx, 66
    mov si, line_scratch
    call tui_put_padded_bar
    inc bp
    cmp bp, 4
    jb .comp_lp

    ; Row 18 (cfg_sel = 4): Keyboard Layout Selector
    mov dh, 18
    mov dl, 7
    mov ah, ATTR_BLUE_CYAN
    cmp byte [cfg_sel], 4
    jne .kb_attr_ok
    mov ah, ATTR_SEL_BLUE
.kb_attr_ok:
    mov di, line_scratch
    mov si, c_kb_prefix
.cp_kbp:
    lodsb
    test al, al
    jz .cp_kbn
    mov [di], al
    inc di
    jmp .cp_kbp
.cp_kbn:
    movzx bx, byte [opt_keyb_idx]
    shl bx, 1
    mov si, [kb_name_ptrs + bx]
.cp_kbl:
    lodsb
    mov [di], al
    inc di
    test al, al
    jnz .cp_kbl
    mov cx, 66
    mov si, line_scratch
    call tui_put_padded_bar

    ; Row 20 (cfg_sel = 5): "[ >>> Begin Partition, Format & OS Installation <<< ]"
    mov dh, 20
    mov dl, 7
    mov ah, ATTR_BLUE_YELLOW
    cmp byte [cfg_sel], 5
    jne .btn_go
    mov ah, ATTR_SEL_BAR
.btn_go:
    mov cx, 66
    mov si, c_btn_start
    call tui_put_padded_bar

    mov dh, 24
    mov dl, 2
    mov ah, ATTR_STATUS
    mov si, st_bar_config
    call tui_puts
    ret

; Live-switches JLITKEYB.SYS layout while browsing the Setup Configuration screen!
apply_selected_keyb_live:
    pushad
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov bx, [es:LS_KEYB_SEG]
    test bx, bx
    jz .out
    mov dx, [es:LS_KEYB_SET_OFF]
    mov [kb_live_ptr + 0], dx
    mov [kb_live_ptr + 2], bx
    movzx bx, byte [opt_keyb_idx]
    shl bx, 1
    mov ax, [kb_id_table + bx]
    call far [kb_live_ptr]
.out:
    pop es
    popad
    ret

draw_install_frame:
    call draw_base_backdrop

    mov dh, 5
    mov dl, 4
    mov ah, ATTR_BLUE_YELLOW
    mov si, p_hdr
    call tui_puts

    mov dh, 7
    mov dl, 4
    mov ah, ATTR_BLUE_BG
    mov si, p_sub
    call tui_puts

    ; Raised Progress Dialog Panel with Drop Shadow (Rows 10..19, Cols 8..71)
    mov bh, 10
    mov bl, 8
    mov ch, 19
    mov cl, 71
    call tui_draw_raised_panel

    mov dh, 11
    mov dl, 12
    mov ah, ATTR_PANEL
    mov si, p_panel_title
    call tui_puts

    mov dh, 24
    mov dl, 2
    mov ah, ATTR_STATUS
    mov si, st_bar_working
    call tui_puts
    ret

; Updates progress stage text, current file text, % readout, and 50-cell block bar!
; In: AX = percent (0..100), SI = stage string, DI = detail/file string
update_progress_ui:
    pushad
    mov [cur_pct_val], ax
    mov bp, di

    ; Clear & draw stage line at row 13, col 12..67 (on Light Gray panel)
    mov dh, 13
    mov dl, 12
    mov ah, ATTR_PANEL
    mov cx, 56
    call tui_put_padded_bar

    ; Clear & draw target file line at row 14, col 12..67
    mov dh, 14
    mov dl, 12
    mov ah, ATTR_PANEL_RED
    mov cx, 56
    mov si, bp
    call tui_put_padded_bar

    ; Draw percentage label at row 16, col 37 ("58% ")
    mov dh, 16
    mov dl, 37
    mov bl, ATTR_PANEL
    movzx eax, word [cur_pct_val]
    call tui_put_u32
    mov si, str_pct_pad
    call tui_puts_cur

    ; Draw 50-character Progress Bar at row 17, col 15..64 inside blue trough!
    ; filled_cells = (percent * 50) / 100 = percent / 2
    mov ax, [cur_pct_val]
    shr ax, 1
    cmp ax, 50
    jbe .bar_ok
    mov ax, 50
.bar_ok:
    mov bx, ax                      ; BX = filled cells (0..50)
    mov ax, 0xB800
    mov es, ax
    mov di, (17 * 80 + 15) * 2
    xor cx, cx
.bar_lp:
    cmp cx, bx
    jae .bar_empty
    mov word [es:di], (ATTR_PROG_FILL << 8) | 219   ; '█'
    jmp .bar_nx
.bar_empty:
    mov word [es:di], (ATTR_PROG_EMPTY << 8) | 176  ; '░'
.bar_nx:
    add di, 2
    inc cx
    cmp cx, 50
    jb .bar_lp

    popad
    ret

draw_complete_screen:
    call draw_base_backdrop

    ; Raised Celebration Dialog Panel (Rows 6..19, Cols 4..75)
    mov bh, 6
    mov bl, 4
    mov ch, 19
    mov cl, 75
    call tui_draw_raised_panel

    mov dh, 8
    mov dl, 7
    mov ah, ATTR_PANEL_RED
    mov si, d_title
    call tui_puts

    mov dh, 10
    mov dl, 7
    mov ah, ATTR_PANEL
    mov si, d_line1
    call tui_puts
    mov dh, 11
    mov dl, 7
    mov si, d_line2
    call tui_puts
    mov dh, 12
    mov dl, 7
    mov si, d_line3
    call tui_puts

    mov dh, 14
    mov dl, 7
    mov si, d_rem1
    call tui_puts
    mov dh, 15
    mov dl, 7
    mov si, d_rem2
    call tui_puts

    mov dh, 17
    mov dl, 18
    mov ah, ATTR_SEL_BAR
    mov cx, 44
    mov si, d_btn_reboot
    call tui_put_padded_bar

    mov dh, 24
    mov dl, 2
    mov ah, ATTR_STATUS
    mov si, st_bar_done
    call tui_puts
    ret

show_error_modal:
    ; SI = line 1, DI = line 2
    pushad
    mov bp, di
    mov bh, 9
    mov bl, 10
    mov ch, 16
    mov cl, 69
    mov ah, ATTR_ERR_BOX
    call tui_fill_box_solid
    call tui_draw_box

    mov dh, 11
    mov dl, 14
    mov ah, ATTR_ERR_BOX
    call tui_puts

    mov dh, 12
    mov dl, 14
    mov ah, ATTR_ERR_BOX
    mov si, bp
    call tui_puts

    mov dh, 14
    mov dl, 24
    mov ah, ATTR_PANEL
    mov si, err_press_key
    call tui_puts

    cmp byte [auto_mode], 1
    je .out
    call tui_get_key
.out:
    popad
    ret

confirm_exit_modal:
    ; Returns CF=0 to exit Setup, CF=1 to stay in Setup
    mov bh, 9
    mov bl, 12
    mov ch, 15
    mov cl, 67
    call tui_draw_raised_panel

    mov dh, 11
    mov dl, 16
    mov ah, ATTR_PANEL
    mov si, q_exit1
    call tui_puts
    mov dh, 13
    mov dl, 16
    mov ah, ATTR_PANEL_RED
    mov si, q_exit2
    call tui_puts
.k_lp:
    call tui_get_key
    cmp ah, 0x3D                    ; F3 = confirm exit
    je .yes
    cmp al, 'y'
    je .yes
    cmp al, 'Y'
    je .yes
    cmp al, 13                      ; ENTER = stay in Setup
    je .no
    cmp al, 27                      ; ESC = stay in Setup
    je .no
    jmp .k_lp
.yes:
    clc
    ret
.no:
    stc
    ret

; =============================================================================
; Low-Level B800:0000 Primitives, Keyboard Input, Timer & Serial Telemetry
; =============================================================================
tui_puts:
    ; DH = row, DL = col, AH = attr, DS:SI = ASCIIZ string
    mov [cur_row], dh
    mov [cur_col], dl
    mov [cur_attr], ah
tui_puts_cur:
    push ax
    push bx
    push di
    push es
    mov bx, 0xB800
    mov es, bx
    movzx ax, byte [cur_row]
    imul ax, 80
    movzx bx, byte [cur_col]
    add ax, bx
    shl ax, 1
    mov di, ax
    mov ah, [cur_attr]
.lp:
    lodsb
    test al, al
    jz .done
    mov [es:di], ax
    add di, 2
    inc byte [cur_col]
    jmp .lp
.done:
    pop es
    pop di
    pop bx
    pop ax
    ret

tui_put_padded_bar:
    ; DH = row, DL = col, AH = attr, CX = fixed width, DS:SI = ASCIIZ string
    push ax
    push bx
    push cx
    push si
    push di
    push es
    mov bx, 0xB800
    mov es, bx
    movzx bx, dh
    imul bx, 80
    movzx di, dl
    add di, bx
    shl di, 1
.lp:
    jcxz .done
    mov al, [si]
    test al, al
    jz .pad
    inc si
    mov [es:di], ax
    add di, 2
    dec cx
    jmp .lp
.pad:
    mov al, ' '
    rep stosw
.done:
    pop es
    pop di
    pop si
    pop cx
    pop bx
    pop ax
    ret

tui_put_u32:
    ; EAX = number, DH = row, DL = col, BL = attr
    mov [cur_row], dh
    mov [cur_col], dl
    mov [cur_attr], bl
tui_put_u32_cur:
    pushad
    mov di, num_scratch + 15
    mov byte [di], 0
    mov ecx, 10
.div_lp:
    dec di
    xor edx, edx
    div ecx
    add dl, '0'
    mov [di], dl
    test eax, eax
    jnz .div_lp
    mov si, di
    call tui_puts_cur
    popad
    ret

tui_fill_box_solid:
    ; BH=top, BL=left, CH=bottom, CL=right, AH=attr
    pushad
    push es
    mov dx, 0xB800
    mov es, dx
    mov dh, bh
.r_lp:
    cmp dh, ch
    ja .done
    movzx di, dh
    imul di, 80
    movzx si, bl
    add di, si
    shl di, 1
    mov al, ' '
    push cx
    movzx cx, cl
    sub cl, bl
    inc cl
    rep stosw
    pop cx
    inc dh
    jmp .r_lp
.done:
    pop es
    popad
    ret

tui_draw_raised_panel:
    ; BH=top, BL=left, CH=bottom, CL=right -> Light Gray panel + shadow + double border
    pushad
    push es
    mov ah, ATTR_PANEL
    call tui_fill_box_solid
    mov ah, ATTR_PANEL_HI
    call tui_draw_box

    ; Drop shadow along right edge (col CL+1..CL+2, rows BH+1..CH+1) & bottom (row CH+1)
    mov ax, 0xB800
    mov es, ax
    mov dh, bh
    inc dh
.sh_r:
    cmp dh, ch
    ja .sh_bot
    movzx di, dh
    imul di, 80
    movzx si, cl
    inc si
    add di, si
    shl di, 1
    mov byte [es:di + 1], ATTR_SHADOW
    mov byte [es:di + 3], ATTR_SHADOW
    inc dh
    jmp .sh_r
.sh_bot:
    movzx di, dh
    imul di, 80
    movzx si, bl
    add si, 2
    add di, si
    shl di, 1
    movzx cx, cl
    sub cl, bl
    inc cx
.sh_b_lp:
    mov byte [es:di + 1], ATTR_SHADOW
    add di, 2
    loop .sh_b_lp

    pop es
    popad
    ret

tui_draw_box:
    ; Double-line CP437 box: BH=top, BL=left, CH=bottom, CL=right, AH=attr
    pushad
    push es
    mov dx, 0xB800
    mov es, dx

    ; Top edge
    movzx di, bh
    imul di, 80
    movzx si, bl
    add di, si
    shl di, 1
    mov al, 201                     ; '╔'
    stosw
    movzx dx, cl
    sub dl, bl
    dec dl
    push cx
    movzx cx, dl
    mov al, 205                     ; '═'
    rep stosw
    pop cx
    mov al, 187                     ; '╗'
    stosw

    ; Bottom edge
    movzx di, ch
    imul di, 80
    movzx si, bl
    add di, si
    shl di, 1
    mov al, 200                     ; '╚'
    stosw
    push cx
    movzx cx, dl
    mov al, 205                     ; '═'
    rep stosw
    pop cx
    mov al, 188                     ; '╝'
    stosw

    ; Left & Right vertical sides
    mov dh, bh
    inc dh
.v_lp:
    cmp dh, ch
    jae .done
    movzx di, dh
    imul di, 80
    movzx si, bl
    add di, si
    shl di, 1
    mov al, 186                     ; '║'
    mov [es:di], ax
    movzx di, dh
    imul di, 80
    movzx si, cl
    add di, si
    shl di, 1
    mov [es:di], ax
    inc dh
    jmp .v_lp
.done:
    pop es
    popad
    ret

tui_get_key:
    ; Polls BIOS keyboard (INT 16h) AND COM1 serial (unless COM1 is a Serial Mouse!)
.poll:
    mov ah, 0x01
    int 0x16
    jnz .bios_k
    cmp byte [sys_com1_mouse], 0
    jne .idle
    mov dx, 0x3FD
    in al, dx
    cmp al, 0xFF
    je .idle
    test al, 0x01
    jnz .ser_k
.idle:
    int 0x28
    jmp .poll
.bios_k:
    xor ah, ah
    int 0x16
    ret
.ser_k:
    mov dx, 0x3F8
    in al, dx
    xor ah, ah
    cmp al, 10
    jne .s_ret
    mov al, 13
.s_ret:
    ret

wait_bios_ticks:
    ; Waits CX BIOS 18.2 Hz ticks (~55 ms per tick)
    push ax
    push bx
    push cx
    push es
    xor ax, ax
    mov es, ax
    mov bx, [es:0x046C]
.w_lp:
    mov ax, [es:0x046C]
    sub ax, bx
    cmp ax, cx
    jb .w_lp
    pop es
    pop cx
    pop bx
    pop ax
    ret

ser_print_str:
    ; Mirrors NUL-terminated status string DS:SI to COM1 (unless COM1 is a Serial Mouse!)
    cmp byte [sys_com1_mouse], 0
    jne .no_ser_early
    push ax
    push cx
    push dx
    push si
    mov dx, 0x3FD
    in al, dx
    cmp al, 0xFF
    je .out
.lp:
    lodsb
    test al, al
    jz .out
    mov ah, al
    mov cx, 2000
    mov dx, 0x3FD
.wt:
    in al, dx
    test al, 0x20
    jnz .tx
    loop .wt
    jmp .out
.tx:
    mov dx, 0x3F8
    mov al, ah
    out dx, al
    jmp .lp
.out:
    pop si
    pop dx
    pop cx
    pop ax
.no_ser_early:
    ret

; =============================================================================
; UI Copy, Generated Config Templates, File Lists & Installer State
; =============================================================================
ui_top_title    db 'JLITDOS Version 6.22 Setup', 0
ui_top_right    db 'Zero-Low-RAM DOS Gaming OS', 0

w_hdr1          db 'Welcome to JLITDOS 6.22 Setup', 0
w_line1         db 'Setup prepares your hard disk and installs JLITDOS 6.22 with its resident', 0
w_line2         db 'HMA Kernel & Hardware UMB Gaming Stack (636 KB Free Conventional RAM!).', 0
w_box_title     db ' Detected System & Gaming Hardware ', 0
w_hw_disk       db 'Target Hard Disk  :', 0
w_hw_mb_ide     db ' MB Fixed Disk 80h ', 0
w_hw_blank      db '[Blank / Unformatted]', 0
w_hw_parted     db '[Existing MBR Partition]', 0
w_hw_nodisk     db 'No Fixed Disk (BIOS 80h) Detected!', 0
w_hw_mem        db 'Memory Subsystem  :', 0
w_hw_mem_v1     db '636 KB Free Low + ', 0
w_hw_mem_v2     db ' KB UMB + ', 0
w_hw_mem_v3     db ' KB XMS + HMA', 0
w_hw_vga        db 'Graphics & DPMI   :', 0
w_hw_vga_val    db 'UniVBE VESA 2.0/3.0 LFB + 32-bit DPMI 0.9 + EMS 4.0', 0
w_hw_snd        db 'Audio & Input     :', 0
w_hw_snd_sb     db 'Sound Blaster 16 DSP + Yamaha OPL3 FM + INT 33h Mouse', 0
w_hw_snd_nosb   db 'INT 33h Mouse (PS/2 & Serial) + PC Speaker Audio', 0
w_choose_lbl    db 'Select an action using UP/DOWN and press ENTER:', 0
w_opt_install   db '  *  Configure & Install JLITDOS 6.22 onto Hard Disk C: (Recommended)', 0
w_opt_exit      db '     Exit Setup to JLITDOS Live Command Prompt (F3)', 0

c_hdr           db 'Hard Disk Partitioning, FAT16 Formatting & Components', 0
c_disk_box      db ' Target Drive C: (BIOS Fixed Disk 80h) Layout ', 0
c_plan_l1       db 'Partition Plan       : ', 0
c_plan_l1b      db ' MB Active Primary FAT16B Partition (LBA 63)', 0
c_plan_l2       db 'Filesystem & Cluster : ', 0
c_plan_l2b      db '-Byte Clusters, Volume Label: JLITDOS622', 0
c_plan_warn     db 'NOTE: Formatting Drive C: will overwrite any existing data on Disk 80h.', 0
c_comp_box      db ' Select Components to Install (SPACE = Toggle, ENTER = Install) ', 0

comp_lbl0       db 'JLITDOS 6.22 HMA Kernel & UMB Shell (Kernel + Shell) [Req]', 0
comp_lbl1       db 'Zero-Low-RAM Drivers (UniVBE, Mouse, SB16/OPL3, ATAPI CD)', 0
comp_lbl2       db 'Hardware Diagnostic Suite (SELFTEST, VBETEST, SBTEST, CD)', 0
comp_lbl3       db 'StarBlitz 622 Games (STARBLIT.EXE + STARBL32.EXE)', 0
comp_labels     dw comp_lbl0, comp_lbl1, comp_lbl2, comp_lbl3

c_kb_prefix     db ' Keyboard Layout : < ', 0
kb_nm_us        db 'US - United States (CP437) >', 0
kb_nm_no        db 'NO - Norwegian (CP865 Nordic) >', 0
kb_nm_dk        db 'DK - Danish (CP865 Nordic) >', 0
kb_nm_se        db 'SE - Swedish (CP865 Nordic) >', 0
kb_nm_de        db 'DE - German (QWERTZ / CP437) >', 0
kb_nm_uk        db 'UK - United Kingdom (CP437) >', 0
kb_nm_fr        db 'FR - French (AZERTY / CP437) >', 0
kb_name_ptrs    dw kb_nm_us, kb_nm_no, kb_nm_dk, kb_nm_se, kb_nm_de, kb_nm_uk, kb_nm_fr
kb_id_table     dw 'US', 'NO', 'DK', 'SE', 'DE', 'UK', 'FR'

c_btn_start     db '        >>>  Begin Partition, Format & OS Installation  <<<', 0

p_hdr           db 'Installing JLITDOS 6.22 onto Hard Disk C:', 0
p_sub           db 'Please wait while Setup partitions, formats, and transfers system files...', 0
p_panel_title   db 'JLITDOS 6.22 Installation Progress:', 0
str_pct_pad     db '%  ', 0

st_step_mbr     db 'Writing Master Boot Record & Active FAT16B Partition Table...', 0
st_file_mbr     db 'BIOS Fixed Disk 80h -> LBA 0 (MBR + Partition #1 @ LBA 63)', 0
st_step_vbr     db 'Installing FAT16 Volume Boot Record (BOOT16.BIN)...', 0
st_file_vbr     db 'Drive C: -> LBA 63 (FAT16B VBR + Optimal Cluster BPB)', 0
st_step_fat     db 'Formatting Drive C: FAT16 Allocation Tables & Root Directory...', 0
st_file_fat1    db 'Initializing Primary File Allocation Table (FAT #1)...', 0
st_file_fat2    db 'Initializing Mirror File Allocation Table (FAT #2)...', 0
st_file_root    db 'Creating Root Directory & Volume Label [JLITDOS622]...', 0
st_step_mount   db 'Mounting Newly Formatted Drive C: in HMA Kernel...', 0
st_file_mount   db 'INT 21h AH=0Dh Live Volume Mount -> C:\ Ready!', 0
st_step_sys     db 'Transferring Core HMA Kernel & UMB Command Shell...', 0
st_step_cfg     db 'Generating Zero-Low-RAM Gaming CONFIG.SYS & AUTOEXEC.BAT...', 0
st_step_dos     db 'Installing System Utilities into C:\DOS...', 0
st_step_drv     db 'Installing Zero-Low-RAM UMB Gaming Drivers into C:\DOS...', 0
st_step_util    db 'Installing Hardware Diagnostic & Test Suite into C:\DOS...', 0
st_step_game    db 'Installing 32-Bit Protected-Mode SVGA Game into C:\GAMES...', 0
st_step_done    db 'Flushing Disk Buffers & Finalizing Installation...', 0
st_file_done    db 'C:\ Installation Verified 100% Complete!', 0

d_title         db 'JLITDOS 6.22 Setup Completed Successfully!', 0
d_line1         db 'JLITDOS Version 6.22 has been partitioned, formatted, and installed', 0
d_line2         db 'onto Hard Disk C: with the Zero-Low-RAM Gaming Configuration', 0
d_line3         db '(636 KB Free Conventional RAM + UniVBE + Mouse + SB16/OPL3 + DPMI).', 0
d_rem1          db 'Before restarting, remove the Setup Floppy Disk or Boot CD-ROM', 0
d_rem2          db 'from Drive A: / CD-ROM so your PC boots directly from Hard Disk C:.', 0
d_btn_reboot    db '   [ Press ENTER to Restart Computer ]      ', 0

st_bar_welcome  db ' ENTER=Continue   UP/DOWN=Select   F3=Exit Setup                         ', 0
st_bar_config   db ' ENTER=Continue/Install   UP/DOWN=Move   SPACE=Toggle   ESC=Back   F3=Exit', 0
st_bar_working  db ' Formatting & Installing JLITDOS 6.22... Do not power off your computer.  ', 0
st_bar_done     db ' ENTER=Restart Computer   F3=Exit to Live DOS Prompt (Inspect C:\)        ', 0

q_exit1         db 'Are you sure you want to exit JLITDOS 6.22 Setup?', 0
q_exit2         db 'Press F3 or Y to Exit to DOS, or ENTER to return to Setup.', 0

err_no_hdd1     db 'Setup did not detect a Hard Disk (BIOS Drive 80h >= 4 MB).', 0
err_no_hdd2     db 'Attach a virtual or physical IDE Hard Disk and run SETUP again.', 0
err_inst_msg1   db 'An error occurred while installing JLITDOS 6.22 onto Drive C:', 0
err_detail_io   db 'BIOS INT 13h Disk Write Error on Fixed Disk 80h.', 0
err_detail_src  db 'Missing required installation file on Setup Boot Media (A:\).', 0
err_detail_mnt  db 'Kernel live-mount of newly formatted Drive C: failed.', 0
err_detail_cpy  db 'Error writing system or driver file onto Drive C:.', 0
err_press_key   db '  [ Press any key to exit ]  ', 0

msg_exited_dos  db 'Exited JLITDOS 6.22 Setup. Type SETUP to launch the installer again.', 13, 10, '$'

ser_msg_start   db '[SETUP] JLITDOS 6.22 Blue-Screen TUI Installer Started', 13, 10, 0
ser_msg_mbr     db '[SETUP] Writing MBR & Active FAT16B Partition Table to Disk 80h...', 13, 10, 0
ser_msg_fmt     db '[SETUP] Formatting C: FAT16 Tables & Root Directory...', 13, 10, 0
ser_msg_mounted db '[SETUP] Live-Mounted Newly Formatted C: Drive! Copying OS Files...', 13, 10, 0
ser_msg_done    db '[SETUP] INSTALLATION COMPLETE (100%)', 13, 10, 0
ser_msg_fail    db '[SETUP] ERROR: Installation Failed!', 13, 10, 0

; Relative file paths copied from source boot media to target Drive C:
rel_mbr_bin     db 'INSTALL\MBR.BIN', 0
rel_boot16_bin  db 'INSTALL\BOOT16.BIN', 0
rel_jlitkern    db 'JLITKERN.SYS', 0
rel_command     db 'COMMAND.COM', 0
rel_readme      db 'README.TXT', 0
rel_sys_com     db 'DOS\SYS.COM', 0
rel_jlitkeyb    db 'DOS\JLITKEYB.SYS', 0
rel_keyb_com    db 'DOS\KEYB.COM', 0
rel_xcopy_com   db 'DOS\XCOPY.COM', 0
rel_deltree_com db 'DOS\DELTREE.COM', 0
rel_chkdsk_com  db 'DOS\CHKDSK.COM', 0
rel_edit_com    db 'DOS\EDIT.COM', 0
rel_jlitvbe     db 'DOS\JLITVBE.SYS', 0
rel_jlitmous    db 'DOS\JLITMOUS.SYS', 0
rel_jlitsb      db 'DOS\JLITSB.SYS', 0
rel_jlitcd      db 'DOS\JLITCD.SYS', 0
rel_selftest    db 'DOS\SELFTEST.COM', 0
rel_vbetest     db 'DOS\VBETEST.COM', 0
rel_sbtest      db 'DOS\SBTEST.COM', 0
rel_cdtest      db 'DOS\CDTEST.COM', 0
rel_dpmitest    db 'DOS\DPMITEST.EXE', 0
rel_starblit    db 'GAMES\STARBLIT.EXE', 0
rel_starbl32    db 'GAMES\STARBL32.EXE', 0

dst_jlitkern     db 'C:\JLITKERN.SYS', 0
dst_config_sys   db 'C:\CONFIG.SYS', 0
dst_autoexec_bat db 'C:\AUTOEXEC.BAT', 0
dir_c_dos        db 'C:\DOS', 0
dir_c_games      db 'C:\GAMES', 0

gen_config_full:
    db '; JLITDOS 6.22 Ultra-Low-Conventional-RAM Gaming Configuration', 13, 10
    db '; Generated by JLITDOS 6.22 Setup', 13, 10
    db 'DOS=HIGH,UMB', 13, 10
    db 'FILES=48', 13, 10
    db 'BUFFERS=20', 13, 10
    db 'DEVICEHIGH=C:\DOS\JLITVBE.SYS', 13, 10
    db 'DEVICEHIGH=C:\DOS\JLITMOUS.SYS', 13, 10
    db 'DEVICEHIGH=C:\DOS\JLITSB.SYS', 13, 10
    db 'DEVICEHIGH=C:\DOS\JLITCD.SYS /D:JLITCD01', 13, 10
    db 'DEVICEHIGH=C:\DOS\JLITKEYB.SYS '
cfg_kb_full_id:
    db 'US', 13, 10
gen_config_full_len equ ($ - gen_config_full)

gen_config_min:
    db '; JLITDOS 6.22 Minimal Configuration', 13, 10
    db 'DOS=HIGH,UMB', 13, 10
    db 'FILES=48', 13, 10
    db 'BUFFERS=20', 13, 10
    db 'DEVICEHIGH=C:\DOS\JLITKEYB.SYS '
cfg_kb_min_id:
    db 'US', 13, 10
gen_config_min_len equ ($ - gen_config_min)

gen_autoexec:
    db '@ECHO OFF', 13, 10
    db 'PATH=C:\;C:\DOS;C:\GAMES', 13, 10
    db 'PROMPT=$P$G', 13, 10
gen_autoexec_len equ ($ - gen_autoexec)

; --- Runtime Variables ---
auto_mode       db 0
src_drive_char  db 'A'
welcome_sel     db 0
cfg_sel         db 5            ; Default highlight on "Begin Installation" for 1-Enter install!
opt_keyb_idx    db 0            ; 0=US, 1=NO, 2=DK, 3=SE, 4=DE, 5=UK, 6=FR
kb_live_ptr     dd 0

opt_core        db 1
opt_drivers     db 1
opt_utils       db 1
opt_games       db 1

cur_row         db 0
cur_col         db 0
cur_attr        db 0x1F
ah_save_tmp     db 0

hdd_present     db 0
hdd_has_lba     db 0
hdd_had_mbr     db 0
fmt_sec_per_clus db 4

align 2
dma_buf_seg     dw 0
hdd_spt         dw 63
hdd_heads       dw 16
hdd_cyls        dw 0
hdd_size_mb     dw 0
fmt_secs_per_fat dw 64
sys_umb_kb      dw 32
sys_sb_port     dw 0x220
sys_has_vbe     db 1
sys_has_mouse   db 1
sys_opl_ver     db 3
sys_com1_mouse  db 0

cur_pct_val     dw 0
tmp_prog_pct    dw 0
tmp_stage_str   dw 0
cp_in_h         dw 0
cp_out_h        dw 0
last_err_detail dw err_detail_io

align 4
sys_xms_kb      dd 15360
hdd_total_secs  dd 0
part_lba        dd 63
part_secs       dd 0
cur_fmt_lba     dd 0

hdd_dap         times 16 db 0
edd_params      times 30 db 0
num_scratch     times 20 db 0
line_scratch    times 96 db 0
src_path_buf    times 80 db 0
dst_path_buf    times 80 db 0

setup_code_end:

; --- Uninitialized BSS inside the 64 KB MZ segment (0 bytes on disk!) ---
SECTION .bss vfollows=.text nobits
setup_bss_start:
raw_dma_area    resb 1024
file_copy_buf   resb 8192
setup_stack     resb 2048
setup_stack_top:
setup_bss_end:
