; =============================================================================
; JLITDOS FAT16 Disk & Filesystem Engine (Runs in HMA at FFFF:xxxx)
; src/kernel/fat16.inc
;
; All sector buffers & System File Tables reside in UMB ([LS_DISK_BUF_SEG] and
; [LS_SFT_SEG]), consuming 0 bytes of Conventional RAM!
;
; Buffer layout in [LS_DISK_BUF_SEG] (4 KB = 256 paragraphs):
;   0x0000..0x03FF : Cached FAT12/FAT16 2-sector window (1 KB)
;   0x0400..0x05FF : Directory / Metadata sector buffer (512 B)
;   0x0600..0x07FF : File I/O bounce buffer (512 B)
;   0x0800..0x0AE0 : Dedicated <1 MB BIOS INT 13h stack (736 B)
;   0x0B00..0x0FE0 : Dedicated <1 MB INT 21h kernel stack (1,248 B)
; =============================================================================

%define DBUF_FAT_OFF          0x0000
%define DBUF_DIR_OFF          0x0400
%define DBUF_DATA_OFF         0x0600
%define DBUF_BIOS_STACK_TOP   0x0AE0
%define DBUF_INT21_STACK_TOP  0x0FE0

; Per-Volume 44-byte Descriptor Offsets (Matches active_vol_state layout 1:1!)
%define VD_MOUNTED          0   ; byte (0=unmounted, 1=mounted)
%define VD_IS_FAT12         1   ; byte (1=FAT12, 0=FAT16)
%define VD_BIOS_DRV         2   ; byte (0x00 or 0x80)
%define VD_HAS_LBA          3   ; byte (0 or 1)
%define VD_SEC_PER_CLUS     4   ; byte
%define VD_NUM_FATS         5   ; byte
%define VD_DOS_DRV          6   ; byte (0=A:, 2=C:)
%define VD_PAD              7   ; byte
%define VD_RESERVED         8   ; word
%define VD_ROOT_ENTRIES     10  ; word
%define VD_SECS_PER_FAT     12  ; word
%define VD_SPT              14  ; word
%define VD_HEADS            16  ; word
%define VD_ROOT_SECS        18  ; word
%define VD_TOT_CLUSTERS     20  ; word
%define VD_CWD_CLUSTER      22  ; word
%define VD_PART_LBA         24  ; dword
%define VD_TOTAL_SECS       28  ; dword
%define VD_FAT_LBA          32  ; dword
%define VD_ROOT_LBA         36  ; dword
%define VD_DATA_LBA         40  ; dword
%define VD_SIZE             44

; -----------------------------------------------------------------------------
; fat_init_from_bpb:
;   Initializes multi-drive FAT12/FAT16 filesystem state (A: + C:) & allocates
;   UMB buffers for disk sector I/O and System File Table (SFT).
; -----------------------------------------------------------------------------
fat_init_from_bpb:
    pushad
    push ds
    push es

    mov ax, LOW_STUB_SEG
    mov ds, ax

    ; Allocate 4 KB (256 paras) in UMB (or top fallback) for Disk Sector Buffers
    mov cx, 256
    mov dx, MCB_OWNER_DOS
    call alloc_sys_umb_or_low
    jc near .init_done
    mov [ds:LS_DISK_BUF_SEG], ax
    mov [cs:fat_buf_seg], ax
    dec ax
    mov es, ax
    mov dword [es:MCB_NAME], 'BUFF'
    mov dword [es:MCB_NAME + 4], 'ERS '

    ; Allocate SFT table (16-byte DOS SFT chain header + MAX_SFT_ENTRIES * 32) in UMB
    mov cx, (16 + MAX_SFT_ENTRIES * SFT_ENTRY_SIZE + 15) / 16
    mov dx, MCB_OWNER_DOS
    call alloc_sys_umb_or_low
    jc near .init_done
    mov [ds:LS_SYSVARS + 0x04], word 0
    mov [ds:LS_SYSVARS + 0x06], ax
    mov es, ax
    mov dword [es:0x0000], 0xFFFFFFFF   ; End of DOS SFT chain
    mov word  [es:0x0004], MAX_SFT_ENTRIES
    mov dword [es:0x0006], 0
    mov dword [es:0x000A], 0
    mov word  [es:0x000E], 0
    inc ax                              ; Internal 32-byte SFT array starts at +1 para
    mov [ds:LS_SFT_SEG], ax
    mov [cs:sft_seg], ax
    sub ax, 2
    mov es, ax
    mov dword [es:MCB_NAME], 'FILE'
    mov dword [es:MCB_NAME + 4], 'S   '

    ; Zero SFT table & pre-open standard character device entries 0..3:
    ;   SFT 0 = CON (STDIN/STDOUT/STDERR), SFT 1 = AUX, SFT 2 = PRN, SFT 3 = NUL
    mov es, [cs:sft_seg]
    xor di, di
    mov cx, (MAX_SFT_ENTRIES * SFT_ENTRY_SIZE) / 2
    xor ax, ax
    rep stosw

    ; SFT[0] = CON
    mov word [es:0*32 + SFT_REF_COUNT], 10
    mov word [es:0*32 + SFT_MODE], 0x8002
    mov byte [es:0*32 + SFT_DEV_ID], 0
    ; SFT[1] = AUX
    mov word [es:1*32 + SFT_REF_COUNT], 5
    mov word [es:1*32 + SFT_MODE], 0x8002
    mov byte [es:1*32 + SFT_DEV_ID], 1
    ; SFT[2] = PRN
    mov word [es:2*32 + SFT_REF_COUNT], 5
    mov word [es:2*32 + SFT_MODE], 0x8001
    mov byte [es:2*32 + SFT_DEV_ID], 2
    ; SFT[3] = NUL
    mov word [es:3*32 + SFT_REF_COUNT], 5
    mov word [es:3*32 + SFT_MODE], 0x8002
    mov byte [es:3*32 + SFT_DEV_ID], 3

    ; Zero volume descriptor tables (A: and C:) and CWD strings
    push cs
    pop es
    mov di, vol_slot_a
    mov cx, (VD_SIZE * 2) / 2
    xor ax, ax
    rep stosw
    mov byte [cs:vol_cwd_a], 0
    mov byte [cs:vol_cwd_c], 0
    mov byte [cs:vol_mounted], 0
    mov byte [cs:active_vol_idx], 0xFF
    mov word [cs:cached_fat_idx], 0xFFFF
    mov byte [cs:cached_fat_dirty], 0

    ; Mount the boot drive from CS:boot_vbr_copy
    mov dl, [cs:init_boot_bios_drv]
    mov eax, [cs:init_boot_part_lba]
    mov bx, boot_vbr_copy
    test dl, 0x80
    jnz .boot_is_hdd

    ; Booted from Floppy / El Torito A: (DL < 0x80)
    mov di, vol_slot_a
    xor dh, dh                  ; DOS drive 0 = A:
    call fat_mount_slot_from_vbr
    ; Also probe fixed disk 0x80 (C:) in case an already-formatted HDD is attached!
    call fat_probe_hdd_c
    mov al, 0
    call fat_select_volume
    jmp .init_done

.boot_is_hdd:
    ; Booted from Hard Disk C: (DL >= 0x80)
    mov di, vol_slot_c
    mov dh, 2                   ; DOS drive 2 = C:
    call fat_mount_slot_from_vbr
    mov al, 2
    call fat_select_volume

.init_done:
    pop es
    pop ds
    popad
    ret

; -----------------------------------------------------------------------------
; Multi-Drive Volume Mounting, Switching & Live Remount Helpers
; -----------------------------------------------------------------------------

; Probes HDD (DL >= 0x80) via BIOS INT 13h on a safe <1 MB UMB stack!
; In:  DL = BIOS drive (0x80)
; Out: CF=0 -> AL = has_lba (0/1), CX = spt, DX = heads
;      CF=1 -> Drive not present
bios_probe_hdd_params:
    push bx
    push si
    push di
    push ds
    push es

    ; First check BIOS Data Area fixed disk count at 0040:0075
    xor ax, ax
    mov ds, ax
    cmp byte [ds:0x0475], 0
    je .no_hdd

    cli
    mov [cs:saved_bios_ss], ss
    mov [cs:saved_bios_sp], sp
    mov ss, [cs:fat_buf_seg]
    mov sp, DBUF_BIOS_STACK_TOP
    sti

    mov byte [cs:probe_lba_flag], 0
    mov word [cs:probe_spt_val], 63
    mov word [cs:probe_heads_val], 16

    push dx
    mov ah, 0x41
    mov bx, 0x55AA
    call LOW_STUB_SEG:LS_CALL_INT13
    pop dx
    jc .get_chs
    cmp bx, 0xAA55
    jne .get_chs
    test cx, 1
    jz .get_chs
    mov byte [cs:probe_lba_flag], 1

.get_chs:
    mov ah, 0x08
    call LOW_STUB_SEG:LS_CALL_INT13
    jc .fail_stack
    test dl, dl
    jz .fail_stack
    and cx, 0x003F
    jz .chs_done
    mov [cs:probe_spt_val], cx
    movzx ax, dh
    inc ax
    mov [cs:probe_heads_val], ax

.chs_done:
    cli
    mov ss, [cs:saved_bios_ss]
    mov sp, [cs:saved_bios_sp]
    sti

    mov al, [cs:probe_lba_flag]
    mov cx, [cs:probe_spt_val]
    mov dx, [cs:probe_heads_val]
    pop es
    pop ds
    pop di
    pop si
    pop bx
    clc
    ret

.fail_stack:
    cli
    mov ss, [cs:saved_bios_ss]
    mov sp, [cs:saved_bios_sp]
    sti
.no_hdd:
    pop es
    pop ds
    pop di
    pop si
    pop bx
    stc
    ret

; Validates a 512-byte VBR at ES:BX and populates CS:DI (vol_slot_a or vol_slot_c)
; In: CS:DI = slot ptr, DL = BIOS drive, DH = DOS drive (0 or 2), EAX = part_lba, ES:BX = VBR
fat_mount_slot_from_vbr:
    pushad
    cmp word [es:bx + 510], 0xAA55
    jne near .bad
    cmp word [es:bx + 0x0B], 512
    jne near .bad
    cmp byte [es:bx + 0x0D], 0
    je near .bad
    cmp byte [es:bx + 0x10], 0
    je near .bad
    cmp word [es:bx + 0x16], 0
    je near .bad

    movzx ecx, word [es:bx + 0x13]
    test ecx, ecx
    jnz .got_tot
    mov ecx, [es:bx + 0x20]
.got_tot:
    cmp ecx, 36
    jb near .bad

    mov byte [cs:di + VD_MOUNTED], 0
    mov [cs:di + VD_BIOS_DRV], dl
    mov [cs:di + VD_DOS_DRV], dh
    mov byte [cs:di + VD_HAS_LBA], 0
    mov [cs:di + VD_PART_LBA], eax
    mov [cs:di + VD_TOTAL_SECS], ecx

    mov al, [es:bx + 0x0D]
    mov [cs:di + VD_SEC_PER_CLUS], al
    mov ax, [es:bx + 0x0E]
    mov [cs:di + VD_RESERVED], ax
    mov al, [es:bx + 0x10]
    mov [cs:di + VD_NUM_FATS], al
    mov ax, [es:bx + 0x11]
    mov [cs:di + VD_ROOT_ENTRIES], ax
    mov ax, [es:bx + 0x16]
    mov [cs:di + VD_SECS_PER_FAT], ax
    mov ax, [es:bx + 0x18]
    mov [cs:di + VD_SPT], ax
    mov ax, [es:bx + 0x1A]
    mov [cs:di + VD_HEADS], ax

    ; If Fixed Disk (DL >= 0x80), query BIOS LBA & CHS geometry
    test dl, 0x80
    jz .calc_layout
    push dx
    call bios_probe_hdd_params
    jc .pop_dx_calc
    mov [cs:di + VD_HAS_LBA], al
    mov [cs:di + VD_SPT], cx
    mov [cs:di + VD_HEADS], dx
.pop_dx_calc:
    pop dx

.calc_layout:
    mov eax, [cs:di + VD_PART_LBA]
    movzx ebx, word [cs:di + VD_RESERVED]
    add eax, ebx
    mov [cs:di + VD_FAT_LBA], eax

    movzx ebx, byte [cs:di + VD_NUM_FATS]
    movzx ecx, word [cs:di + VD_SECS_PER_FAT]
    imul ebx, ecx
    add eax, ebx
    mov [cs:di + VD_ROOT_LBA], eax

    movzx ebx, word [cs:di + VD_ROOT_ENTRIES]
    add bx, 15
    shr bx, 4
    mov [cs:di + VD_ROOT_SECS], bx
    add eax, ebx
    mov [cs:di + VD_DATA_LBA], eax

    mov eax, [cs:di + VD_TOTAL_SECS]
    mov ebx, [cs:di + VD_DATA_LBA]
    sub ebx, [cs:di + VD_PART_LBA]
    cmp eax, ebx
    jbe .bad
    sub eax, ebx
    xor edx, edx
    movzx ecx, byte [cs:di + VD_SEC_PER_CLUS]
    div ecx
    cmp eax, 2
    jb .bad
    cmp eax, 65524
    jbe .clus_cap_ok
    mov eax, 65524
.clus_cap_ok:
    mov byte [cs:di + VD_IS_FAT12], 0
    cmp eax, 4085
    jae .chk_fat16_cap
    mov byte [cs:di + VD_IS_FAT12], 1
    ; Max clusters addressable by FAT12 = (secs_per_fat * 1024) / 3 - 2
    push eax
    movzx eax, word [cs:di + VD_SECS_PER_FAT]
    shl eax, 10
    xor edx, edx
    mov ecx, 3
    div ecx
    cmp eax, 4
    jb .pop_bad
    sub eax, 2
    mov ecx, eax
    pop eax
    cmp eax, ecx
    jbe .store_tot_clus
    mov eax, ecx
    jmp .store_tot_clus

.chk_fat16_cap:
    ; Max clusters addressable by FAT16 = secs_per_fat * 256 - 2
    movzx ecx, word [cs:di + VD_SECS_PER_FAT]
    shl ecx, 8
    cmp ecx, 4
    jb .bad
    sub ecx, 2
    cmp eax, ecx
    jbe .store_tot_clus
    mov eax, ecx

.store_tot_clus:
    cmp eax, 2
    jb .bad
    mov [cs:di + VD_TOT_CLUSTERS], ax
    mov word [cs:di + VD_CWD_CLUSTER], 0
    mov byte [cs:di + VD_MOUNTED], 1
    cmp byte [cs:di + VD_DOS_DRV], 0
    jne .clr_c
    mov byte [cs:vol_cwd_a], 0
    jmp .ok
.clr_c:
    mov byte [cs:vol_cwd_c], 0
.ok:
    popad
    clc
    ret
.pop_bad:
    pop eax
.bad:
    popad
    stc
    ret

; Saves active_vol_state (including cur_dir_cluster) back into its slot
fat_sync_active_to_slot:
    cmp byte [cs:vol_mounted], 1
    jne .done
    push cx
    push si
    push di
    push ds
    push es
    push cs
    pop ds
    push cs
    pop es
    mov di, vol_slot_a
    cmp byte [cs:active_vol_idx], 0
    je .do_cp
    cmp byte [cs:active_vol_idx], 2
    jne .out
    mov di, vol_slot_c
.do_cp:
    mov si, active_vol_state
    mov cx, VD_SIZE / 4
    cld
    rep movsd
.out:
    pop es
    pop ds
    pop di
    pop si
    pop cx
.done:
    ret

; Selects logical DOS volume AL (0 = A:, 2 = C:, 3 = D: ISO-9660 CD-ROM)
; Out: CF=0 on success, CF=1 if unmounted or invalid drive
fat_select_volume:
    cmp al, 3
    je .switch                  ; Always verify CD media sequence for D:
    cmp al, [cs:active_vol_idx]
    jne .switch
    cmp byte [cs:vol_mounted], 1
    jne .switch
    clc
    ret

.switch:
    push ax
    push bx
    push cx
    push si
    push di
    push ds
    push es

    mov bl, al                  ; Target DOS drive (0=A:, 2=C:, 3=D:)
    cmp bl, 0
    je .target_a
    cmp bl, 2
    je .target_c
    cmp bl, 3
    je .target_d
    jmp .fail

.target_d:
    call iso_ensure_mounted
    jc .fail
    cmp byte [cs:vol_mounted], 1
    jne .set_d_active
    cmp byte [cs:active_vol_idx], 3
    je .set_d_active
    call fat_flush_cache
    call fat_sync_active_to_slot
.set_d_active:
    mov byte [cs:active_vol_idx], 3
    mov byte [cs:vol_mounted], 1
    mov word [cs:cached_fat_idx], 0xFFFF
    mov byte [cs:cached_fat_dirty], 0
    jmp .ok_out

.target_a:
    cmp byte [cs:vol_slot_a + VD_MOUNTED], 1
    je .have_a
    cmp byte [cs:in_vol_probe], 0
    jne .fail
    call fat_probe_floppy_a
    cmp byte [cs:vol_slot_a + VD_MOUNTED], 1
    jne .fail
.have_a:
    mov si, vol_slot_a
    jmp .activate_si

.target_c:
    cmp byte [cs:vol_slot_c + VD_MOUNTED], 1
    je .have_c
    cmp byte [cs:in_vol_probe], 0
    jne .fail
    call fat_probe_hdd_c
    cmp byte [cs:vol_slot_c + VD_MOUNTED], 1
    jne .fail
.have_c:
    mov si, vol_slot_c

.activate_si:
    ; Flush & save previous active volume first
    cmp byte [cs:vol_mounted], 1
    jne .load_new
    call fat_flush_cache
    call fat_sync_active_to_slot

.load_new:
    push cs
    pop ds
    push cs
    pop es
    mov di, active_vol_state
    mov cx, VD_SIZE / 4
    cld
    rep movsd
    mov [cs:active_vol_idx], bl
    mov word [cs:cached_fat_idx], 0xFFFF
    mov byte [cs:cached_fat_dirty], 0

.ok_out:
    pop es
    pop ds
    pop di
    pop si
    pop cx
    pop bx
    pop ax
    clc
    ret

.fail:
    pop es
    pop ds
    pop di
    pop si
    pop cx
    pop bx
    pop ax
    stc
    ret

; Returns CS offset of active drive's 66-byte CWD string in BX
fat_get_active_cwd_ptr:
    mov bx, vol_cwd_a
    cmp byte [cs:active_vol_idx], 0
    je .ret
    mov bx, vol_cwd_d
    cmp byte [cs:active_vol_idx], 3
    je .ret
    mov bx, vol_cwd_c
.ret:
    ret

; INT 21h AH=0Dh Disk Reset: flushes cache, refreshes CD-ROM state, AND live-probes A:/C:
fat_disk_reset:
    push ax
    cmp byte [cs:active_vol_idx], 3
    je .skip_fat_fl
    call fat_flush_cache
    call fat_sync_active_to_slot
.skip_fat_fl:
    mov word [cs:cached_fat_idx], 0xFFFF
    mov dword [cs:sec_cache_lba], 0xFFFFFFFF
    mov byte [cs:iso_mounted], 0
    test byte [cs:init_boot_bios_drv], 0x80
    jnz .booted_from_c
    ; Booted from A: -> re-probe 0x80 MBR + FAT16 VBR live!
    call fat_probe_hdd_c
    pop ax
    ret
.booted_from_c:
    ; Booted from C: -> allow floppy change re-probe on next A: access (even if A: was active)
    mov byte [cs:vol_slot_a + VD_MOUNTED], 0
    cmp byte [cs:active_vol_idx], 0
    jne .keep_a
    mov byte [cs:vol_mounted], 0
    mov byte [cs:active_vol_idx], 0xFF
.keep_a:
    pop ax
    ret

; Probes fixed disk 0x80 MBR (LBA 0) -> first FAT16/FAT12 partition -> mounts vol_slot_c
fat_probe_hdd_c:
    cmp byte [cs:in_vol_probe], 0
    jne .ret_now
    pushad
    push ds
    push es

    mov byte [cs:in_vol_probe], 1
    mov al, [cs:active_vol_idx]
    mov [cs:saved_probe_vol], al
    cmp byte [cs:vol_mounted], 1
    jne .do_probe
    call fat_flush_cache
    call fat_sync_active_to_slot

.do_probe:
    mov byte [cs:vol_slot_c + VD_MOUNTED], 0
    mov byte [cs:vol_mounted], 0
    mov byte [cs:active_vol_idx], 0xFF
    mov word [cs:cached_fat_idx], 0xFFFF
    mov byte [cs:cached_fat_dirty], 0

    mov dl, 0x80
    call bios_probe_hdd_params
    jc .restore

    ; Temporarily configure active I/O params for raw 0x80 sector reads
    mov byte [cs:boot_bios_drive], 0x80
    mov [cs:disk_has_lba], al
    mov [cs:bpb_spt], cx
    mov [cs:bpb_heads], dx

    mov es, [cs:fat_buf_seg]
    mov bx, DBUF_DIR_OFF
    xor eax, eax                ; Read LBA 0 (MBR)
    call disk_read_sector
    jc .restore
    cmp word [es:DBUF_DIR_OFF + 510], 0xAA55
    jne .restore

    ; Scan 4 MBR partition entries at 0x1BE..0x1FE for FAT16/FAT12 partition
    ; Prefer active (bootable, bit 7 set) FAT partition; fall back to first FAT partition.
    xor di, di                  ; DI = fallback first matching entry (0 = none)
    mov si, DBUF_DIR_OFF + 0x01BE
    mov cx, 4
.pt_lp:
    mov al, [es:si + 4]         ; Partition type
    cmp al, 0x06                ; FAT16B (>= 32 MB)
    je .pt_cand
    cmp al, 0x04                ; FAT16 (< 32 MB)
    je .pt_cand
    cmp al, 0x0E                ; FAT16B LBA
    je .pt_cand
    cmp al, 0x01                ; FAT12
    jne .pt_next
.pt_cand:
    cmp dword [es:si + 8], 0
    je .pt_next
    cmp dword [es:si + 12], 0
    je .pt_next
    test byte [es:si + 0], 0x80
    jnz .pt_found
    test di, di
    jnz .pt_next
    mov di, si
.pt_next:
    add si, 16
    loop .pt_lp
    test di, di
    jz .restore
    mov si, di

.pt_found:
    mov eax, [es:si + 8]        ; Partition start LBA

    mov bx, DBUF_DIR_OFF
    call disk_read_sector       ; Read Partition VBR into es:DBUF_DIR_OFF
    jc .restore
    mov di, vol_slot_c
    mov dl, 0x80
    mov dh, 2                   ; DOS drive 2 = C:
    call fat_mount_slot_from_vbr

.restore:
    mov byte [cs:in_vol_probe], 0
    mov al, [cs:saved_probe_vol]
    cmp al, 0xFF
    je .out
    call fat_select_volume
.out:
    pop es
    pop ds
    popad
.ret_now:
    ret

; Lazily probes floppy 0x00 (A:) VBR at LBA 0 when booted from C:
fat_probe_floppy_a:
    cmp byte [cs:in_vol_probe], 0
    jne .ret_now
    pushad
    push ds
    push es

    call LOW_STUB_SEG:LS_CALL_INT11 ; BIOS Equipment Word: bit 0 = floppy drive present
    test al, 1
    jz .out_early

    mov byte [cs:in_vol_probe], 1
    mov al, [cs:active_vol_idx]
    mov [cs:saved_probe_vol], al
    cmp byte [cs:vol_mounted], 1
    jne .do_probe
    call fat_flush_cache
    call fat_sync_active_to_slot

.do_probe:
    mov byte [cs:vol_slot_a + VD_MOUNTED], 0
    mov byte [cs:vol_mounted], 0
    mov byte [cs:active_vol_idx], 0xFF
    mov word [cs:cached_fat_idx], 0xFFFF
    mov byte [cs:cached_fat_dirty], 0

    mov byte [cs:boot_bios_drive], 0x00
    mov byte [cs:disk_has_lba], 0
    mov word [cs:bpb_spt], 18
    mov word [cs:bpb_heads], 2

    mov es, [cs:fat_buf_seg]
    mov bx, DBUF_DIR_OFF
    xor eax, eax
    call disk_read_sector
    jc .restore
    mov di, vol_slot_a
    xor dl, dl
    xor dh, dh
    xor eax, eax
    call fat_mount_slot_from_vbr

.restore:
    mov byte [cs:in_vol_probe], 0
    mov al, [cs:saved_probe_vol]
    cmp al, 0xFF
    je .out_early
    call fat_select_volume
.out_early:
    pop es
    pop ds
    popad
.ret_now:
    ret

; -----------------------------------------------------------------------------
; Low-level Sector Read / Write (LBA = EAX, Buffer = ES:BX, 1 sector = 512 B)
; Uses pre-allocated Low-Stub (<640 KB, 64KB-DMA-safe) bounce buffer at 0061:03E0,
; DAP at 0061:03C0, and <1 MB BIOS stack at [fat_buf_seg:0FE0] -> 100% BIOS-safe!
; -----------------------------------------------------------------------------
disk_read_sector:
    pushad
    push ds
    push es

    mov [cs:io_target_off], bx
    mov [cs:io_target_seg], es

    ; Fast 1-sector HDD read-hit cache (avoids repeated BIOS INT 13h on small reads!)
    mov dl, [cs:boot_bios_drive]
    cmp dl, 0x80
    jb .cache_miss
    cmp dl, [cs:sec_cache_drv]
    jne .cache_miss
    cmp eax, [cs:sec_cache_lba]
    jne .cache_miss
    cld
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov si, LS_BIOS_SEC_BUF
    mov es, [cs:io_target_seg]
    mov di, [cs:io_target_off]
    mov cx, 128
    rep movsd
    pop es
    pop ds
    popad
    clc
    ret

.cache_miss:
    mov [cs:sec_req_lba], eax
    ; Switch to 2.5 KB dedicated <1MB stack in [fat_buf_seg:0600..0FE0] for BIOS INT 13h!
    cli
    mov [cs:saved_bios_ss], ss
    mov [cs:saved_bios_sp], sp
    mov ss, [cs:fat_buf_seg]
    mov sp, DBUF_BIOS_STACK_TOP
    sti

    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov es, bx
    cmp byte [cs:disk_has_lba], 0
    je .chs
    mov word [ds:LS_BIOS_DAP + 0], 0x0010
    mov word [ds:LS_BIOS_DAP + 2], 1
    mov word [ds:LS_BIOS_DAP + 4], LS_BIOS_SEC_BUF
    mov word [ds:LS_BIOS_DAP + 6], LOW_STUB_SEG
    mov [ds:LS_BIOS_DAP + 8], eax
    mov dword [ds:LS_BIOS_DAP + 12], 0
    mov si, LS_BIOS_DAP
    mov ah, 0x42
    mov dl, [cs:boot_bios_drive]
    call LOW_STUB_SEG:LS_CALL_INT13
    jnc .copy_out
.chs:
    mov eax, [cs:sec_req_lba]
    movzx ecx, word [cs:bpb_spt]
    test ecx, ecx
    jz .chs_r_err
    movzx ebx, word [cs:bpb_heads]
    test ebx, ebx
    jz .chs_r_err
    xor edx, edx
    div ecx
    inc dl
    mov cl, dl
    xor edx, edx
    div ebx
    cmp eax, 1024
    jae .chs_r_err
    mov dh, dl
    mov ch, al
    shl ah, 6
    or cl, ah
    mov bx, LS_BIOS_SEC_BUF
    mov ax, 0x0201
    mov dl, [cs:boot_bios_drive]
    call LOW_STUB_SEG:LS_CALL_INT13
    jmp short .copy_out
.chs_r_err:
    stc

.copy_out:
    cli
    mov ss, [cs:saved_bios_ss]
    mov sp, [cs:saved_bios_sp]
    sti

    pushf
    jc .read_err_inv
    mov dl, [cs:boot_bios_drive]
    cmp dl, 0x80
    jb .read_err_inv
    mov [cs:sec_cache_drv], dl
    mov eax, [cs:sec_req_lba]
    mov [cs:sec_cache_lba], eax
    jmp .do_copy_out
.read_err_inv:
    mov dword [cs:sec_cache_lba], 0xFFFFFFFF
.do_copy_out:
    cld
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov si, LS_BIOS_SEC_BUF
    mov es, [cs:io_target_seg]
    mov di, [cs:io_target_off]
    mov cx, 128
    rep movsd
    popf

    pop es
    pop ds
    popad
    ret

sec_cache_lba   dd 0xFFFFFFFF
sec_req_lba     dd 0
sec_cache_drv   db 0xFF

disk_write_sector:
    pushad
    push ds
    push es
    mov [cs:sec_req_lba], eax
    mov dword [cs:sec_cache_lba], 0xFFFFFFFF

    cld
    push es
    pop ds
    mov si, bx
    mov cx, LOW_STUB_SEG
    mov es, cx
    mov di, LS_BIOS_SEC_BUF
    mov cx, 128
    rep movsd

    cli
    mov [cs:saved_bios_ss], ss
    mov [cs:saved_bios_sp], sp
    mov ss, [cs:fat_buf_seg]
    mov sp, DBUF_BIOS_STACK_TOP
    sti

    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov es, bx
    cmp byte [cs:disk_has_lba], 0
    je .chs
    mov word [ds:LS_BIOS_DAP + 0], 0x0010
    mov word [ds:LS_BIOS_DAP + 2], 1
    mov word [ds:LS_BIOS_DAP + 4], LS_BIOS_SEC_BUF
    mov word [ds:LS_BIOS_DAP + 6], LOW_STUB_SEG
    mov [ds:LS_BIOS_DAP + 8], eax
    mov dword [ds:LS_BIOS_DAP + 12], 0
    mov si, LS_BIOS_DAP
    mov ah, 0x43
    xor al, al
    mov dl, [cs:boot_bios_drive]
    call LOW_STUB_SEG:LS_CALL_INT13
    jnc .done
.chs:
    mov eax, [cs:sec_req_lba]
    movzx ecx, word [cs:bpb_spt]
    test ecx, ecx
    jz .chs_w_err
    movzx ebx, word [cs:bpb_heads]
    test ebx, ebx
    jz .chs_w_err
    xor edx, edx
    div ecx
    inc dl
    mov cl, dl
    xor edx, edx
    div ebx
    cmp eax, 1024
    jae .chs_w_err
    mov dh, dl
    mov ch, al
    shl ah, 6
    or cl, ah
    mov bx, LS_BIOS_SEC_BUF
    mov ax, 0x0301
    mov dl, [cs:boot_bios_drive]
    call LOW_STUB_SEG:LS_CALL_INT13
    jmp short .done
.chs_w_err:
    stc

.done:
    cli
    mov ss, [cs:saved_bios_ss]
    mov sp, [cs:saved_bios_sp]
    sti

    pushf
    jc .wr_no_cache
    mov dl, [cs:boot_bios_drive]
    cmp dl, 0x80
    jb .wr_no_cache
    mov [cs:sec_cache_drv], dl
    mov eax, [cs:sec_req_lba]
    mov [cs:sec_cache_lba], eax
.wr_no_cache:
    popf

    pop es
    pop ds
    popad
    ret

; -----------------------------------------------------------------------------
; FAT12 / FAT16 Table Cache Helpers (2-sector window handles FAT12 boundaries!)
; -----------------------------------------------------------------------------
fat_flush_cache:
    cmp byte [cs:cached_fat_dirty], 0
    je .done
    push eax
    push ebx
    push cx
    push es
    mov es, [cs:fat_buf_seg]
    mov bx, DBUF_FAT_OFF
    movzx eax, word [cs:cached_fat_idx]
    add eax, [cs:fat_start_lba]
    call disk_write_sector
    ; Mirror sector 0 of window to FAT #2
    cmp byte [cs:bpb_num_fats], 2
    jb .chk_f12_sec2
    push eax
    movzx ecx, word [cs:bpb_secs_per_fat]
    add eax, ecx
    call disk_write_sector
    pop eax

.chk_f12_sec2:
    cmp byte [cs:vol_is_fat12], 1
    jne .clean
    mov cx, [cs:cached_fat_idx]
    inc cx
    cmp cx, [cs:bpb_secs_per_fat]
    jae .clean
    inc eax
    mov bx, DBUF_FAT_OFF + 512
    call disk_write_sector
    cmp byte [cs:bpb_num_fats], 2
    jb .clean
    movzx ecx, word [cs:bpb_secs_per_fat]
    add eax, ecx
    call disk_write_sector

.clean:
    mov byte [cs:cached_fat_dirty], 0
    pop es
    pop cx
    pop ebx
    pop eax
.done:
    ret

fat_load_sec_idx:
    ; AX = FAT sector index
    cmp ax, [cs:cached_fat_idx]
    je .hit
    push eax
    push bx
    push cx
    push es
    call fat_flush_cache
    mov [cs:cached_fat_idx], ax
    mov cx, ax
    movzx eax, ax
    add eax, [cs:fat_start_lba]
    mov es, [cs:fat_buf_seg]
    mov bx, DBUF_FAT_OFF
    call disk_read_sector
    cmp byte [cs:vol_is_fat12], 1
    jne .loaded
    inc cx
    cmp cx, [cs:bpb_secs_per_fat]
    jae .loaded
    inc eax
    mov bx, DBUF_FAT_OFF + 512
    call disk_read_sector
.loaded:
    pop es
    pop cx
    pop bx
    pop eax
.hit:
    ret

fat_get_next_cluster:
    ; AX = cluster -> AX = next cluster (EOF normalized to >= 0xFFF8 for both FAT12 & FAT16!)
    push bx
    push cx
    push es
    cmp byte [cs:vol_is_fat12], 1
    je .f12

    mov bx, ax
    shr ax, 8
    call fat_load_sec_idx
    and bx, 0x00FF
    shl bx, 1
    mov es, [cs:fat_buf_seg]
    mov ax, [es:DBUF_FAT_OFF + bx]
    jmp .out

.f12:
    mov cx, ax                  ; Save parity in bit 0 of CX
    mov bx, ax
    shr bx, 1
    add bx, ax                  ; BX = cluster * 3 / 2
    mov ax, bx
    shr ax, 9
    call fat_load_sec_idx
    and bx, 0x01FF
    mov es, [cs:fat_buf_seg]
    mov ax, [es:DBUF_FAT_OFF + bx]
    test cx, 1
    jz .f12_even
    shr ax, 4
    jmp .f12_norm
.f12_even:
    and ax, 0x0FFF
.f12_norm:
    cmp ax, 0x0FF8
    jb .out
    or ax, 0xF000               ; Normalize FAT12 EOF 0x0FF8..0x0FFF -> 0xFFF8..0xFFFF!
.out:
    pop es
    pop cx
    pop bx
    ret

fat_set_cluster:
    ; AX = cluster, DX = new FAT value
    push ax
    push bx
    push cx
    push dx
    push es
    cmp byte [cs:vol_is_fat12], 1
    je .f12

    mov bx, ax
    shr ax, 8
    call fat_load_sec_idx
    and bx, 0x00FF
    shl bx, 1
    mov es, [cs:fat_buf_seg]
    mov [es:DBUF_FAT_OFF + bx], dx
    mov byte [cs:cached_fat_dirty], 1
    jmp .out

.f12:
    mov cx, ax
    mov bx, ax
    shr bx, 1
    add bx, ax
    mov ax, bx
    shr ax, 9
    call fat_load_sec_idx
    and bx, 0x01FF
    mov es, [cs:fat_buf_seg]
    and dx, 0x0FFF
    test cx, 1
    jz .f12_w_even
    shl dx, 4
    and word [es:DBUF_FAT_OFF + bx], 0x000F
    or [es:DBUF_FAT_OFF + bx], dx
    mov byte [cs:cached_fat_dirty], 1
    jmp .out
.f12_w_even:
    and word [es:DBUF_FAT_OFF + bx], 0xF000
    or [es:DBUF_FAT_OFF + bx], dx
    mov byte [cs:cached_fat_dirty], 1
.out:
    pop es
    pop dx
    pop cx
    pop bx
    pop ax
    ret

fat_alloc_cluster:
    ; Finds free cluster (==0x0000), marks 0xFFFF, returns AX = cluster (CF=1 if disk full)
    push bx
    push cx
    push dx
    mov cx, [cs:total_clusters]
    mov bx, 2
.lp:
    mov ax, bx
    call fat_get_next_cluster
    test ax, ax
    jz .found
    inc bx
    loop .lp
    pop dx
    pop cx
    pop bx
    stc
    ret
.found:
    mov ax, bx
    mov dx, 0xFFFF
    call fat_set_cluster
    call fat_flush_cache
    ; Zero-initialize newly allocated cluster sectors? Optional for files, required for MKDIR!
    pop dx
    pop cx
    pop bx
    clc
    ret

fat_free_chain:
    ; AX = starting cluster (0 = nothing to free)
    push ax
    push bx
    push dx
.lp:
    cmp ax, 2
    jb .done
    cmp ax, 0xFFF8
    jae .done
    mov bx, ax
    call fat_get_next_cluster   ; AX = next
    push ax
    mov ax, bx
    xor dx, dx
    call fat_set_cluster
    pop ax
    jmp .lp
.done:
    call fat_flush_cache
    pop dx
    pop bx
    pop ax
    ret

fat_cluster_to_lba:
    ; AX = cluster (>=2) -> EAX = starting sector LBA
    push ecx
    movzx eax, ax
    sub eax, 2
    movzx ecx, byte [cs:bpb_sec_per_clus]
    imul eax, ecx
    add eax, [cs:data_start_lba]
    pop ecx
    ret

; -----------------------------------------------------------------------------
; Path Parsing & Directory Lookup
;   fat_format_component: DS:SI -> path token (stops at '\', '/', or 0),
;   writes 11-byte uppercase FCB/wildcard name into CS:DI, advances SI!
; -----------------------------------------------------------------------------
fat_format_component:
    push ax
    push cx
    push di
    push es
    push cs
    pop es

    ; Handle "." and ".." specially
    cmp byte [ds:si], '.'
    jne .normal
    cmp byte [ds:si + 1], '.'
    je .chk_dotdot
    mov al, [ds:si + 1]
    cmp al, 0
    je .is_dot
    cmp al, '\'
    je .is_dot
    cmp al, '/'
    je .is_dot
    jmp .normal
.chk_dotdot:
    mov al, [ds:si + 2]
    cmp al, 0
    je .is_dotdot
    cmp al, '\'
    je .is_dotdot
    cmp al, '/'
    je .is_dotdot
    jmp .normal

.is_dot:
    inc si
    mov al, ' '
    mov cx, 11
    rep stosb
    mov byte [es:di - 11], '.'
    jmp .skip_sep

.is_dotdot:
    add si, 2
    mov al, ' '
    mov cx, 11
    rep stosb
    mov word [es:di - 11], '..'
    jmp .skip_sep

.normal:
    ; Fill 11 spaces
    push di
    mov al, ' '
    mov cx, 11
    rep stosb
    pop di

    ; Copy up to 8 stem chars
    mov cx, 8
.stem_lp:
    mov al, [ds:si]
    test al, al
    jz .skip_sep
    cmp al, '\'
    je .skip_sep
    cmp al, '/'
    je .skip_sep
    cmp al, '.'
    je .do_ext
    inc si
    cmp al, '*'
    je .star_stem
    call to_upper_al
    test cx, cx
    jz .stem_lp
    mov [es:di], al
    inc di
    dec cx
    jmp .stem_lp

.star_stem:
    mov al, '?'
.fill_q_stem:
    test cx, cx
    jz .stem_lp
    mov [es:di], al
    inc di
    dec cx
    jmp .fill_q_stem

.do_ext:
    inc si                      ; Skip '.'
    add di, cx                  ; Advance DI to extension slot (+8)
    mov cx, 3
.ext_lp:
    mov al, [ds:si]
    test al, al
    jz .skip_sep
    cmp al, '\'
    je .skip_sep
    cmp al, '/'
    je .skip_sep
    inc si
    cmp al, '*'
    je .star_ext
    call to_upper_al
    test cx, cx
    jz .ext_lp
    mov [es:di], al
    inc di
    dec cx
    jmp .ext_lp

.star_ext:
    mov al, '?'
.fill_q_ext:
    test cx, cx
    jz .ext_lp
    mov [es:di], al
    inc di
    dec cx
    jmp .fill_q_ext

.skip_sep:
    cmp byte [ds:si], '\'
    je .adv_s
    cmp byte [ds:si], '/'
    jne .out
.adv_s:
    inc si
    jmp .skip_sep
.out:
    pop es
    pop di
    pop cx
    pop ax
    ret

to_upper_al:
    cmp al, 'a'
    jb .r
    cmp al, 'z'
    ja .r
    sub al, 32
.r:
    ret

; -----------------------------------------------------------------------------
; fat_resolve_parent:
;   In:  DS:DX = ASCIIZ path
;   Out: CF=0 -> AX = parent directory cluster (0 = Root),
;                CS:fat_name11 = 11-byte final component name
;                ZF_ROOT flag in [cs:path_is_root] = 1 if path refers to root "\"
;        CF=1 -> AX = DOS error code (ERR_PATH_NOT_FOUND)
; -----------------------------------------------------------------------------
fat_resolve_parent:
    push bx
    push cx
    push si
    push di

    mov si, dx
    mov byte [cs:path_is_root], 0

    ; Select target drive from optional "X:" prefix or [LS_CUR_DRIVE]
    cmp byte [ds:si], 0
    je near .empty_err
    cmp byte [ds:si + 1], ':'
    jne .use_cur_drv
    mov al, [ds:si]
    call to_upper_al
    sub al, 'A'
    add si, 2
    jmp .sel_drv
.use_cur_drv:
    push ds
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov al, [ds:LS_CUR_DRIVE]
    pop ds
.sel_drv:
    call fat_select_volume
    jnc .vol_selected
    mov ax, ERR_INVALID_DRIVE
    stc
    jmp .ret

.vol_selected:
    cmp byte [cs:active_vol_idx], 3
    jne .chk_lead_slash
    call iso_resolve_parent_from_si
    jmp .ret

.chk_lead_slash:
    mov ax, [cs:cur_dir_cluster]
    cmp byte [ds:si], '\'
    je .from_root
    cmp byte [ds:si], '/'
    jne .check_empty_after
.from_root:
    xor ax, ax                  ; Start at Root Directory (cluster 0)
.skip_lead:
    cmp byte [ds:si], '\'
    je .inc_lead
    cmp byte [ds:si], '/'
    jne .after_lead
.inc_lead:
    inc si
    jmp .skip_lead
.after_lead:
    cmp byte [ds:si], 0
    jne .walk_components
    mov byte [cs:path_is_root], 1
    clc
    jmp .ret

.check_empty_after:
    cmp byte [ds:si], 0
    je .empty_err

.walk_components:
    ; Parse next component into CS:fat_name11
    mov di, fat_name11
    call fat_format_component
    ; Short-circuit "." so ".\PROG" and "CD ." work even in Root Directory (AX == 0)!
    cmp word [cs:fat_name11], '. '
    jne .not_dot_comp
    cmp byte [cs:fat_name11 + 2], ' '
    jne .not_dot_comp
    cmp byte [ds:si], 0
    jne .walk_components
    test ax, ax
    jnz .ok_parent
    mov byte [cs:path_is_root], 1
    jmp .ok_parent

.not_dot_comp:
    ; If [ds:si] == 0, this component is the final target!
    cmp byte [ds:si], 0
    je .ok_parent

    ; Otherwise, look up CS:fat_name11 as a SUBDIRECTORY inside dir cluster AX!
    push si
    mov word [cs:dir_start_idx], 0
    mov byte [cs:dir_want_vol], 0
    mov si, fat_name11
    call fat_find_in_dir        ; In: AX=dir_clus, CS:SI=name11 -> Out: CF=0, ES:BX=entry
    pop si
    jc .path_err
    test byte [es:bx + 11], ATTR_DIRECTORY
    jz .path_err
    mov ax, [es:bx + 26]        ; Next directory cluster (0 means Root!)
    jmp .walk_components

.ok_parent:
    clc
    jmp .ret
.empty_err:
.path_err:
    mov ax, ERR_PATH_NOT_FOUND
    stc
.ret:
    pop di
    pop si
    pop cx
    pop bx
    ret

; -----------------------------------------------------------------------------
; fat_find_in_dir:
;   Searches directory AX (0 = Root, >=2 = cluster chain) for 11-byte pattern CS:SI
;   (supports '?' wildcards!), starting from entry index [cs:dir_start_idx].
;   Out: CF=0 -> ES:BX points to 32-byte entry in [fat_buf_seg:DBUF_DIR_OFF + off],
;                [cs:found_dir_lba] = sector LBA, [cs:found_dir_off] = byte offset,
;                [cs:found_entry_idx] = matched entry index
;        CF=1 -> Not found
; -----------------------------------------------------------------------------
fat_find_in_dir:
    push eax
    push cx
    push dx
    push di
    push bp

    mov es, [cs:fat_buf_seg]
    xor dx, dx                  ; DX = current entry index across directory

    test ax, ax
    jnz .clus_dir

    ; --- Root Directory Scan ---
    mov eax, [cs:root_start_lba]
    mov cx, [cs:root_dir_secs]
.root_sec_lp:
    push cx
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    jc .pop_cx_miss
    call .scan_16_entries
    pop cx
    jnc .hit
    cmp byte [cs:dir_end_hit], 1
    je .miss
    inc eax
    loop .root_sec_lp
    jmp .miss

.clus_dir:
    ; --- Subdirectory Cluster Chain Scan ---
    mov bp, ax
.clus_lp:
    cmp bp, 2
    jb .miss
    cmp bp, 0xFFF8
    jae .miss
    mov ax, bp
    call fat_cluster_to_lba
    movzx cx, byte [cs:bpb_sec_per_clus]
.sub_sec_lp:
    push cx
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    jc .pop_cx_miss
    call .scan_16_entries
    pop cx
    jnc .hit
    cmp byte [cs:dir_end_hit], 1
    je .miss
    inc eax
    loop .sub_sec_lp

    mov ax, bp
    call fat_get_next_cluster
    mov bp, ax
    jmp .clus_lp

.pop_cx_miss:
    pop cx
    jmp .miss

.hit:
    pop bp
    pop di
    pop dx
    pop cx
    pop eax
    clc
    ret

.miss:
    pop bp
    pop di
    pop dx
    pop cx
    pop eax
    stc
    ret

; Internal helper: scans 16 entries in [es:DBUF_DIR_OFF], EAX = current sector LBA
.scan_16_entries:
    mov byte [cs:dir_end_hit], 0
    mov bx, DBUF_DIR_OFF
    mov cx, 16
.e16_lp:
    cmp byte [es:bx], 0x00
    je .end_of_dir
    cmp dx, [cs:dir_start_idx]
    jb .e16_next
    cmp byte [es:bx], 0xE5
    je .e16_next
    ; Skip VFAT Long Filename entries (attr & 0x0F == 0x0F) and check Volume ID
    push eax
    mov al, [es:bx + 11]
    mov ah, al
    and ah, 0x0F
    cmp ah, 0x0F
    je .pop_next
    test al, ATTR_VOLUME_ID
    jz .not_vol_ent
    test byte [cs:dir_want_vol], ATTR_VOLUME_ID
    jz .pop_next
    cmp byte [cs:dir_want_vol], ATTR_VOLUME_ID
    je .vol_hit                     ; Exclusive ATTR_VOLUME_ID (0x08): return label unconditionally!
    jmp short .match_name
.not_vol_ent:
    cmp byte [cs:dir_want_vol], ATTR_VOLUME_ID
    je .pop_next
.match_name:
    ; Match 11 chars with '?' wildcard support
    push cx
    push si
    push bx
    mov cx, 11
.cmp_ch:
    mov al, [cs:si]
    cmp al, '?'
    je .ch_ok
    cmp al, [es:bx]
    jne .ch_fail
.ch_ok:
    inc si
    inc bx
    loop .cmp_ch
    pop bx
    pop si
    pop cx
.vol_hit:
    pop eax
    ; Found match!
    mov [cs:found_dir_lba], eax
    mov ax, bx
    sub ax, DBUF_DIR_OFF
    mov [cs:found_dir_off], ax
    mov [cs:found_entry_idx], dx
    clc
    ret

.ch_fail:
    pop bx
    pop si
    pop cx
.pop_next:
    pop eax
.e16_next:
    add bx, 32
    inc dx
    loop .e16_lp
    stc
    ret

.end_of_dir:
    mov byte [cs:dir_end_hit], 1
    stc
    ret

; -----------------------------------------------------------------------------
; fat_alloc_dir_entry:
;   Finds a free (0x00 or 0xE5) 32-byte slot in directory AX (extending subdir
;   cluster chain if needed!). Returns CF=0 with ES:BX pointing to zeroed slot in
;   [fat_buf_seg:DBUF_DIR_OFF + off], [cs:found_dir_lba] = sector LBA.
; -----------------------------------------------------------------------------
fat_alloc_dir_entry:
    push eax
    push cx
    push dx
    push bp
    mov es, [cs:fat_buf_seg]

    test ax, ax
    jnz .sub

    mov eax, [cs:root_start_lba]
    mov cx, [cs:root_dir_secs]
.rt_lp:
    push cx
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    jc .alloc_pop_full
    call .find_free_slot
    pop cx
    jnc .got_slot
    inc eax
    loop .rt_lp
    jmp .full

.sub:
    mov bp, ax
.sb_lp:
    mov ax, bp
    call fat_cluster_to_lba
    movzx cx, byte [cs:bpb_sec_per_clus]
.sb_sec:
    push cx
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    jc .alloc_pop_full
    call .find_free_slot
    pop cx
    jnc .got_slot
    inc eax
    loop .sb_sec

    mov ax, bp
    call fat_get_next_cluster
    cmp ax, 0xFFF8
    jb .next_bp
    ; Allocate & zero a new directory cluster and link to BP!
    call fat_alloc_cluster
    jc .full
    mov dx, ax
    mov ax, bp
    call fat_set_cluster
    call fat_flush_cache
    ; Zero all sectors of new cluster DX
    push di
    mov di, DBUF_DIR_OFF
    mov cx, 256
    xor ax, ax
    rep stosw
    pop di
    mov ax, dx
    call fat_cluster_to_lba
    movzx cx, byte [cs:bpb_sec_per_clus]
    push eax
.z_lp:
    mov bx, DBUF_DIR_OFF
    call disk_write_sector
    jc .alloc_pop_eax_full
    inc eax
    loop .z_lp
    pop eax
    mov bx, DBUF_DIR_OFF
    jmp .got_slot

.alloc_pop_eax_full:
    pop eax
    jmp .full
.alloc_pop_full:
    pop cx
    jmp .full

.next_bp:
    mov bp, ax
    jmp .sb_lp

.got_slot:
    mov [cs:found_dir_lba], eax
    mov ax, bx
    sub ax, DBUF_DIR_OFF
    mov [cs:found_dir_off], ax
    ; Zero the 32-byte slot
    push di
    push cx
    mov di, bx
    mov cx, 16
    xor ax, ax
    rep stosw
    pop cx
    pop di
    pop bp
    pop dx
    pop cx
    pop eax
    clc
    ret

.full:
    pop bp
    pop dx
    pop cx
    pop eax
    stc
    ret

.find_free_slot:
    mov bx, DBUF_DIR_OFF
    mov cx, 16
.ff_lp:
    cmp byte [es:bx], 0x00
    je .ff_ok
    cmp byte [es:bx], 0xE5
    je .ff_ok
    add bx, 32
    loop .ff_lp
    stc
    ret
.ff_ok:
    clc
    ret

; -----------------------------------------------------------------------------
; fat_sft_read:
;   Reads CX bytes from open disk SFT entry [sft_seg:SI] into caller buffer DS:DX!
;   Supports arbitrary caller DS:DX (including across 64KB or in Extended Memory
;   via bounce buffer) and returns AX = actual bytes read!
; -----------------------------------------------------------------------------
fat_sft_read:
    push es
    mov es, [cs:sft_seg]
    cmp byte [es:si + SFT_DEV_ID], 0x83
    pop es
    je near iso_sft_read

    push ebx
    push ecx
    push edx
    push esi
    push edi
    push bp
    push es

    mov es, [cs:sft_seg]
    mov al, [es:si + SFT_DEV_ID]
    and al, 0x7F
    call fat_select_volume
    jc near .eof_zero
    mov eax, [es:si + SFT_FILE_SIZE]
    sub eax, [es:si + SFT_FILE_POS]
    jbe .eof_zero
    movzx ecx, cx
    cmp ecx, eax
    jbe .len_ok
    mov ecx, eax
.len_ok:
    test ecx, ecx
    jz .eof_zero

    mov [cs:io_rem_bytes], ecx
    mov word [cs:io_done_bytes], 0
    mov [cs:io_user_off], dx
    mov [cs:io_user_seg], ds

.read_chunk_lp:
    cmp dword [cs:io_rem_bytes], 0
    je .read_done

    ; Compute cluster index & byte offset within cluster for SFT_FILE_POS
    mov es, [cs:sft_seg]
    mov eax, [es:si + SFT_FILE_POS]
    movzx ebx, byte [cs:bpb_sec_per_clus]
    shl ebx, 9                  ; EBX = cluster_bytes (e.g. 2048)
    xor edx, edx
    div ebx                     ; EAX = target_clus_idx, EDX = offset_in_cluster

    ; Walk cluster chain from SFT_CUR_CLUSTER if target_clus_idx >= SFT_CUR_CLUSTER_IDX,
    ; otherwise rewind to SFT_START_CLUSTER!
    mov bp, [es:si + SFT_CUR_CLUSTER]
    mov cx, [es:si + SFT_CUR_CLUSTER_IDX]
    cmp bp, 2
    jb .rewind_c
    cmp ax, cx
    jae .walk_c
.rewind_c:
    mov bp, [es:si + SFT_START_CLUSTER]
    xor cx, cx
.walk_c:
    cmp cx, ax
    je .at_clus
    push ax
    push dx
    mov ax, bp
    call fat_get_next_cluster
    mov bp, ax
    pop dx
    pop ax
    cmp bp, 2
    jb .read_done
    cmp bp, 0xFFF8
    jae .read_done
    inc cx
    jmp .walk_c

.at_clus:
    mov [es:si + SFT_CUR_CLUSTER], bp
    mov [es:si + SFT_CUR_CLUSTER_IDX], cx

    ; Sector inside cluster = EDX >> 9; offset inside 512B sector = EDX & 511
    mov edi, edx
    shr edi, 9                  ; sector offset within cluster
    and edx, 511                ; byte offset within sector

    mov ax, bp
    call fat_cluster_to_lba
    add eax, edi                ; Exact sector LBA!

    ; Read sector into [fat_buf_seg:DBUF_DATA_OFF]
    push es
    mov es, [cs:fat_buf_seg]
    mov bx, DBUF_DATA_OFF
    call disk_read_sector
    jc .read_io_err

    ; Bytes to copy from this sector = min(512 - EDX, io_rem_bytes)
    mov ecx, 512
    sub ecx, edx
    cmp ecx, [cs:io_rem_bytes]
    jbe .cp_sz_ok
    mov ecx, [cs:io_rem_bytes]
.cp_sz_ok:
    ; Only normalize user pointer when < 0xF800 (never wrap HMA 0xFFFF!) and offset >= 0xFC00
    cmp word [cs:io_user_seg], 0xF800
    jae .no_norm_ptr
    cmp word [cs:io_user_off], 0xFC00
    jb .no_norm_ptr
    add word [cs:io_user_seg], 0x0800
    sub word [cs:io_user_off], 0x8000
.no_norm_ptr:

    ; Copy CX bytes from [fat_buf_seg : DBUF_DATA_OFF + DX] to [io_user_seg : io_user_off]
    push ds
    push si
    mov ax, [cs:fat_buf_seg]
    mov ds, ax
    mov si, DBUF_DATA_OFF
    add si, dx
    mov es, [cs:io_user_seg]
    mov di, [cs:io_user_off]
    push cx
    cld
    rep movsb
    pop cx
    mov [cs:io_user_off], di
    pop si
    pop ds
    pop es

    ; Update SFT position & counters
    add [es:si + SFT_FILE_POS], ecx
    sub [cs:io_rem_bytes], ecx
    add [cs:io_done_bytes], cx
    jmp .read_chunk_lp

.read_io_err:
    pop es
    cmp word [cs:io_done_bytes], 0
    jne .read_done
    mov ax, ERR_READ_FAULT
    pop es
    pop bp
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    stc
    ret

.eof_zero:
    xor ax, ax
    jmp .out
.read_done:
    mov ax, [cs:io_done_bytes]
.out:
    pop es
    pop bp
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    clc
    ret

; -----------------------------------------------------------------------------
; fat_sft_write:
;   Writes CX bytes from caller DS:DX into open disk SFT entry [sft_seg:SI]!
;   Automatically allocates & links clusters when growing past EOF and marks SFT dirty.
; -----------------------------------------------------------------------------
fat_sft_write:
    push ebx
    push ecx
    push edx
    push esi
    push edi
    push bp
    push es

    mov es, [cs:sft_seg]
    mov al, [es:si + SFT_DEV_ID]
    and al, 0x7F
    call fat_select_volume
    jnc .vol_ok_w
    mov word [cs:io_done_bytes], 0
    jmp .write_done_noflush
.vol_ok_w:
    test cx, cx
    jz near .truncate_at_pos

    movzx ecx, cx
    mov [cs:io_rem_bytes], ecx
    mov word [cs:io_done_bytes], 0
    mov [cs:io_user_off], dx
    mov [cs:io_user_seg], ds

.write_lp:
    cmp dword [cs:io_rem_bytes], 0
    je .write_done

    mov es, [cs:sft_seg]
    ; Ensure file has at least one starting cluster!
    cmp word [es:si + SFT_START_CLUSTER], 2
    jae .has_first
    call fat_alloc_cluster
    jc .write_done
    mov [es:si + SFT_START_CLUSTER], ax
    mov [es:si + SFT_CUR_CLUSTER], ax
    mov word [es:si + SFT_CUR_CLUSTER_IDX], 0
    or word [es:si + SFT_FLAGS], 1

.has_first:
    mov eax, [es:si + SFT_FILE_POS]
    movzx ebx, byte [cs:bpb_sec_per_clus]
    shl ebx, 9
    xor edx, edx
    div ebx                     ; EAX = target_clus_idx, EDX = offset_in_cluster

    ; Walk from cached SFT_CUR_CLUSTER when forward/same, else rewind to SFT_START_CLUSTER
    mov bp, [es:si + SFT_CUR_CLUSTER]
    mov cx, [es:si + SFT_CUR_CLUSTER_IDX]
    cmp bp, 2
    jb .w_rewind
    cmp ax, cx
    jae .w_walk
.w_rewind:
    mov bp, [es:si + SFT_START_CLUSTER]
    xor cx, cx
.w_walk:
    cmp cx, ax
    je .w_at_clus
    push ax
    push dx
    mov ax, bp
    call fat_get_next_cluster
    cmp ax, 0xFFF8
    jb .w_next_ok
    ; Need to allocate a new cluster and append to BP!
    call fat_alloc_cluster
    jc .w_disk_full
    mov dx, ax
    mov ax, bp
    call fat_set_cluster
    mov ax, dx
.w_next_ok:
    mov bp, ax
    pop dx
    pop ax
    inc cx
    jmp .w_walk

.w_disk_full:
    pop dx
    pop ax
    jmp .write_done

.w_at_clus:
    mov [es:si + SFT_CUR_CLUSTER], bp
    mov [es:si + SFT_CUR_CLUSTER_IDX], cx

    mov edi, edx
    shr edi, 9
    and edx, 511

    mov ax, bp
    call fat_cluster_to_lba
    add eax, edi                ; Sector LBA

    mov ecx, 512
    sub ecx, edx
    cmp ecx, [cs:io_rem_bytes]
    jbe .w_sz_ok
    mov ecx, [cs:io_rem_bytes]
.w_sz_ok:
    ; If partial sector write (EDX != 0 or ECX < 512), pre-read existing sector!
    push es
    mov es, [cs:fat_buf_seg]
    cmp ecx, 512
    je .skip_preread
    mov bx, DBUF_DATA_OFF
    call disk_read_sector
    jc .write_io_err
.skip_preread:
    ; Only normalize user pointer when < 0xF800 (never wrap HMA 0xFFFF!) and offset >= 0xFC00
    cmp word [cs:io_user_seg], 0xF800
    jae .no_norm_ptr
    cmp word [cs:io_user_off], 0xFC00
    jb .no_norm_ptr
    add word [cs:io_user_seg], 0x0800
    sub word [cs:io_user_off], 0x8000
.no_norm_ptr:

    ; Copy CX bytes from [io_user_seg:io_user_off] into [fat_buf_seg:DBUF_DATA_OFF + DX]
    push ds
    push si
    mov ds, [cs:io_user_seg]
    mov si, [cs:io_user_off]
    mov di, DBUF_DATA_OFF
    add di, dx
    push cx
    cld
    rep movsb
    pop cx
    mov [cs:io_user_off], si
    pop si
    pop ds

    ; Write updated sector to disk
    mov bx, DBUF_DATA_OFF
    call disk_write_sector
    jc .write_io_err
    pop es

    add [es:si + SFT_FILE_POS], ecx
    mov eax, [es:si + SFT_FILE_POS]
    cmp eax, [es:si + SFT_FILE_SIZE]
    jbe .no_grow
    mov [es:si + SFT_FILE_SIZE], eax
.no_grow:
    or word [es:si + SFT_FLAGS], 1
    sub [cs:io_rem_bytes], ecx
    add [cs:io_done_bytes], cx
    jmp .write_lp

.write_io_err:
    pop es
    call fat_flush_cache
    cmp word [cs:io_done_bytes], 0
    jne .write_done_noflush
    mov ax, ERR_GEN_FAILURE
    pop es
    pop bp
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    stc
    ret

.truncate_at_pos:
    ; DOS semantics: Write with CX=0 truncates/resizes file at current SFT_FILE_POS
    ; and frees any surplus FAT clusters past the new EOF!
    mov word [cs:io_done_bytes], 0
    mov eax, [es:si + SFT_FILE_POS]
    mov [es:si + SFT_FILE_SIZE], eax
    or word [es:si + SFT_FLAGS], 1
    test eax, eax
    jnz .trunc_nonempty
    ; Truncating to 0 bytes: free entire cluster chain!
    mov ax, [es:si + SFT_START_CLUSTER]
    mov word [es:si + SFT_START_CLUSTER], 0
    mov word [es:si + SFT_CUR_CLUSTER], 0
    mov word [es:si + SFT_CUR_CLUSTER_IDX], 0
    call fat_free_chain
    jmp .stamp_write_time

.trunc_nonempty:
    ; Compute 0-based index of last needed cluster = (pos - 1) / cluster_bytes
    dec eax
    movzx ebx, byte [cs:bpb_sec_per_clus]
    shl ebx, 9
    xor edx, edx
    div ebx                     ; AX = last needed cluster index
    cmp word [es:si + SFT_START_CLUSTER], 2
    jae .tr_have_first
    push ax
    call fat_alloc_cluster
    mov bp, ax
    pop ax
    jc .write_done
    mov [es:si + SFT_START_CLUSTER], bp
.tr_have_first:
    mov bp, [es:si + SFT_START_CLUSTER]
    xor cx, cx
.tr_walk:
    cmp cx, ax
    je .tr_cut_tail
    push ax
    mov ax, bp
    call fat_get_next_cluster
    cmp ax, 0xFFF8
    jb .tr_nx_ok
    call fat_alloc_cluster
    jc .tr_oom_pop
    mov dx, ax
    mov ax, bp
    call fat_set_cluster
    mov ax, dx
.tr_nx_ok:
    mov bp, ax
    pop ax
    inc cx
    jmp .tr_walk
.tr_oom_pop:
    pop ax
    jmp .write_done
.tr_cut_tail:
    mov [es:si + SFT_CUR_CLUSTER], bp
    mov [es:si + SFT_CUR_CLUSTER_IDX], cx
    mov ax, bp
    call fat_get_next_cluster
    mov cx, ax                  ; CX = first surplus cluster (if < 0xFFF8)
    mov ax, bp
    mov dx, 0xFFFF
    call fat_set_cluster        ; Mark BP as end-of-chain
    mov ax, cx
    call fat_free_chain         ; Free any tail clusters!
    jmp .stamp_write_time

.write_done:
    cmp word [cs:io_done_bytes], 0
    je .flush_w_out
.stamp_write_time:
    mov es, [cs:sft_seg]
    call dos_get_packed_datetime
    mov [es:si + SFT_TIME], cx
    mov [es:si + SFT_DATE], dx
.flush_w_out:
    call fat_flush_cache
.write_done_noflush:
    mov ax, [cs:io_done_bytes]
    pop es
    pop bp
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    clc
    ret

; -----------------------------------------------------------------------------
; fat_sft_commit_dir: Updates directory entry size & start cluster if SFT modified
; -----------------------------------------------------------------------------
fat_sft_commit_dir:
    pushad
    push es
    mov es, [cs:sft_seg]
    test word [es:si + SFT_MODE], 0x8000
    jnz .done                   ; Character device
    test word [es:si + SFT_FLAGS], 1
    jz .done
    mov al, [es:si + SFT_DEV_ID]
    and al, 0x7F
    call fat_select_volume
    jc .done

    call fat_flush_cache
    mov eax, [es:si + SFT_DIR_SECTOR]
    test eax, eax
    jz .done
    mov di, [es:si + SFT_DIR_OFFSET]
    mov cx, [es:si + SFT_START_CLUSTER]
    mov edx, [es:si + SFT_FILE_SIZE]
    mov bp, [es:si + SFT_TIME]
    push si
    mov si, [es:si + SFT_DATE]

    push es
    mov es, [cs:fat_buf_seg]
    mov bx, DBUF_DIR_OFF
    call disk_read_sector
    jc .commit_io_err
    mov [es:DBUF_DIR_OFF + di + 22], bp
    mov [es:DBUF_DIR_OFF + di + 24], si
    mov [es:DBUF_DIR_OFF + di + 26], cx
    mov [es:DBUF_DIR_OFF + di + 28], edx
    or byte [es:DBUF_DIR_OFF + di + 11], ATTR_ARCHIVE
    call disk_write_sector
    jc .commit_io_err
    pop es
    pop si
    ; Clear dirty flag only after directory entry is written cleanly
    and word [es:si + SFT_FLAGS], ~1
    jmp .done
.commit_io_err:
    pop es
    pop si
.done:
    pop es
    popad
    ret

; --- Multi-Drive FAT12/FAT16 Kernel State in HMA ---
init_boot_bios_drv  db 0x80
in_vol_probe        db 0
saved_probe_vol     db 0xFF
probe_lba_flag      db 0
probe_spt_val       dw 63
probe_heads_val     dw 16

align 4
init_boot_part_lba  dd 0

; Active working volume state (exact 44-byte 1:1 mirror of VOL_DESC!)
align 4
active_vol_state:
vol_mounted         db 0
vol_is_fat12        db 0
boot_bios_drive     db 0x80
disk_has_lba        db 0
bpb_sec_per_clus    db 4
bpb_num_fats        db 2
active_vol_idx      db 0xFF
active_vol_pad      db 0
bpb_reserved        dw 1
bpb_root_entries    dw 512
bpb_secs_per_fat    dw 64
bpb_spt             dw 63
bpb_heads           dw 16
root_dir_secs       dw 32
total_clusters      dw 0
cur_dir_cluster     dw 0
part_lba_start      dd 0
bpb_total_secs      dd 65536
fat_start_lba       dd 0
root_start_lba      dd 0
data_start_lba      dd 0

; Saved Volume Descriptor Table (A: = slot 0, C: = slot 1)
align 4
vol_slot_a          times VD_SIZE db 0
vol_slot_c          times VD_SIZE db 0

fat_buf_seg         dw 0
sft_seg             dw 0
cached_fat_idx      dw 0xFFFF
cached_fat_dirty    db 0
path_is_root        db 0
dir_end_hit         db 0
dir_want_vol        db 0
dir_start_idx       dw 0
found_dir_off       dw 0
found_entry_idx     dw 0
io_done_bytes       dw 0
io_user_off         dw 0
io_user_seg         dw 0
io_target_off       dw 0
io_target_seg       dw 0
saved_bios_ss       dw 0
saved_bios_sp       dw 0

align 4
found_dir_lba       dd 0
io_rem_bytes        dd 0

disk_dap            times 16 db 0
fat_name11          times 12 db 0
vol_cwd_a           times 66 db 0
vol_cwd_c           times 66 db 0
