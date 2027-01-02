; =============================================================================
; JLITDOS ISO-9660 (ECMA-119) / High Sierra Filesystem & CD-ROM API
; src/kernel/iso9660.inc (Runs in HMA at FFFF:xxxx -> 0 B Conventional RAM!)
;
; Implements the ECMA-119 (ISO-9660) / High Sierra filesystem and standard
; DOS INT 2Fh AH=15h CD-ROM Extension (MSCDEX v2.23) interface.
; Pairs with UMB-resident JLITCD.SYS ([0061:LS_CD_*]) to provide Drive D:
; with zero Conventional RAM overhead.
; =============================================================================

; -----------------------------------------------------------------------------
; iso_read_sector_2048:
;   In:  EAX = 32-bit 2048-byte CD-ROM Logical Block Address (LBA)
;   Out: CF=0 -> ES:BX points to 2048-byte cached sector in UMB (JLITCD.SYS)
;        CF=1 -> CD-ROM driver not loaded or disc read error
; -----------------------------------------------------------------------------
iso_read_sector_2048:
    push ds
    push cx
    mov cx, LOW_STUB_SEG
    mov ds, cx
    cmp byte [ds:LS_CD_LOADED], 1
    jne .no_cd
    mov cx, [ds:LS_CD_READ_OFF]
    mov [cs:iso_drv_vec + 0], cx
    mov cx, [ds:LS_CD_READ_SEG]
    mov [cs:iso_drv_vec + 2], cx
    pop cx
    pop ds
    call far [cs:iso_drv_vec]       ; Out: CF=0, ES:BX -> 2048 B sector in UMB
    ret
.no_cd:
    pop cx
    pop ds
    stc
    ret

; -----------------------------------------------------------------------------
; iso_ensure_mounted:
;   Verifies JLITCD.SYS is active and mounts (or hot-swap remounts!) the
;   ISO-9660 / High Sierra Primary Volume Descriptor starting at LBA 16.
; -----------------------------------------------------------------------------
iso_ensure_mounted:
    pushad
    push ds
    push es

    mov ax, LOW_STUB_SEG
    mov ds, ax
    cmp byte [ds:LS_CD_LOADED], 1
    jne near .fail

    ; Probe ATAPI drive (TEST UNIT READY) to detect tray ejects & hot disc swaps!
    mov eax, 0xFFFFFFFF
    call iso_read_sector_2048
    jnc .media_ready
    mov byte [cs:iso_mounted], 0
    jmp .fail

.media_ready:
    mov al, [ds:LS_CD_MEDIA_SEQ]
    cmp byte [cs:iso_mounted], 1
    jne .scan_pvd
    cmp al, [cs:iso_mounted_seq]
    je near .ok

.scan_pvd:
    mov [cs:iso_pending_seq], al
    mov byte [cs:iso_mounted], 0
    mov byte [cs:iso_is_hsg], 0

    mov eax, 16                     ; Volume Descriptors start at CD LBA 16
    mov cx, 16                      ; Scan LBAs 16..31
.vd_lp:
    push eax
    push cx
    call iso_read_sector_2048
    pop cx
    pop eax
    jc near .fail

    ; Check standard ECMA-119 / ISO-9660 signature: [1..5] == 'CD001'
    cmp dword [es:bx + 1], 'CD00'
    jne .chk_hsg
    cmp byte [es:bx + 5], '1'
    jne .chk_hsg

    mov dl, [es:bx + 0]             ; Volume Descriptor Type
    cmp dl, 0xFF                    ; Terminator
    je near .fail
    cmp dl, 0x01                    ; 0x01 = Primary Volume Descriptor!
    jne .next_vd

    ; Found ISO-9660 Primary Volume Descriptor!
    mov [cs:iso_pvd_lba], eax
    mov edx, [es:bx + 80]           ; Volume Space Size (LE 32-bit blocks)
    mov [cs:iso_total_blocks], edx
    mov edx, [es:bx + 156 + 2]      ; Root Dir Record +2: Extent LBA (LE)
    mov [cs:iso_root_lba], edx
    mov edx, [es:bx + 156 + 10]     ; Root Dir Record +10: Data Length (LE)
    mov [cs:iso_root_len], edx

    ; Copy first 11 chars of Volume Identifier (PVD +40)
    push si
    push di
    mov si, 40
    mov di, iso_vol_label11
    mov cx, 11
.cp_lbl:
    mov al, [es:bx + si]
    mov [cs:di], al
    inc si
    inc di
    loop .cp_lbl
    pop di
    pop si
    jmp .activate_mount

.chk_hsg:
    ; Check High Sierra (1988 CDROM standard): [9..13] == 'CDROM', [8] == 0x01
    cmp dword [es:bx + 9], 'CDRO'
    jne .next_vd
    cmp byte [es:bx + 13], 'M'
    jne .next_vd
    cmp byte [es:bx + 8], 0x01
    jne .next_vd

    mov byte [cs:iso_is_hsg], 1
    mov [cs:iso_pvd_lba], eax
    mov edx, [es:bx + 88]
    mov [cs:iso_total_blocks], edx
    mov edx, [es:bx + 180 + 2]
    mov [cs:iso_root_lba], edx
    mov edx, [es:bx + 180 + 10]
    mov [cs:iso_root_len], edx
    ; Copy High Sierra 11-char Volume Identifier (HSG PVD +48)
    push si
    push di
    mov si, 48
    mov di, iso_vol_label11
    mov cx, 11
.cp_hsg_lbl:
    mov al, [es:bx + si]
    mov [cs:di], al
    inc si
    inc di
    loop .cp_hsg_lbl
    pop di
    pop si
    jmp .activate_mount

.next_vd:
    inc eax
    dec cx
    jnz .vd_lp
    jmp .fail

.activate_mount:
    mov eax, [cs:iso_root_lba]
    mov [cs:iso_cwd_lba], eax
    mov eax, [cs:iso_root_len]
    mov [cs:iso_cwd_len], eax
    mov byte [cs:vol_cwd_d], 0
    mov al, [cs:iso_pending_seq]
    mov [cs:iso_mounted_seq], al
    mov byte [cs:iso_mounted], 1

.ok:
    pop es
    pop ds
    popad
    clc
    ret

.fail:
    pop es
    pop ds
    popad
    stc
    ret

; -----------------------------------------------------------------------------
; iso_resolve_parent_from_si:
;   Called from fat_resolve_parent when active_vol_idx == 3 (Drive D:).
;   In:  DS:SI = path after optional "D:" prefix
;   Out: CF=0 -> [cs:iso_cur_dir_lba], [cs:iso_cur_dir_len] = parent directory,
;                CS:fat_name11 = 11-byte final component, [cs:path_is_root] = 0/1
;        CF=1 -> AX = ERR_PATH_NOT_FOUND
; -----------------------------------------------------------------------------
iso_resolve_parent_from_si:
    push eax
    push bx
    push es

    mov eax, [cs:iso_cwd_lba]
    mov [cs:iso_cur_dir_lba], eax
    mov eax, [cs:iso_cwd_len]
    mov [cs:iso_cur_dir_len], eax

    cmp byte [ds:si], '\'
    je .from_root
    cmp byte [ds:si], '/'
    jne .chk_empty

.from_root:
    mov eax, [cs:iso_root_lba]
    mov [cs:iso_cur_dir_lba], eax
    mov eax, [cs:iso_root_len]
    mov [cs:iso_cur_dir_len], eax
.sk_lead:
    cmp byte [ds:si], '\'
    je .adv_lead
    cmp byte [ds:si], '/'
    jne .after_lead
.adv_lead:
    inc si
    jmp .sk_lead
.after_lead:
    cmp byte [ds:si], 0
    jne .walk
    mov byte [cs:path_is_root], 1
    pop es
    pop bx
    pop eax
    clc
    ret

.chk_empty:
    cmp byte [ds:si], 0
    je .err

.walk:
    mov di, fat_name11
    call fat_format_component
    ; Short-circuit "." so "D:\.\FILE" and ".\SETUP.EXE" from D:\ work
    cmp word [cs:fat_name11], '. '
    jne .not_iso_dot
    cmp byte [cs:fat_name11 + 2], ' '
    jne .not_iso_dot
    cmp byte [ds:si], 0
    jne .walk
    mov eax, [cs:iso_cur_dir_lba]
    cmp eax, [cs:iso_root_lba]
    jne .ok
    mov byte [cs:path_is_root], 1
    jmp .ok

.not_iso_dot:
    cmp byte [ds:si], 0
    je .ok

    ; Intermediate component must be a directory inside (iso_cur_dir_lba, iso_cur_dir_len)!
    push si
    mov dword [cs:iso_scan_off], 0
    mov byte [cs:dir_want_vol], 0
    mov si, fat_name11
    call iso_find_in_dir
    pop si
    jc .err
    test byte [cs:iso_found_attr], ATTR_DIRECTORY
    jz .err
    mov eax, [cs:iso_found_lba]
    mov [cs:iso_cur_dir_lba], eax
    mov eax, [cs:iso_found_size]
    mov [cs:iso_cur_dir_len], eax
    jmp .walk

.ok:
    pop es
    pop bx
    pop eax
    clc
    ret

.err:
    pop es
    pop bx
    pop eax
    mov ax, ERR_PATH_NOT_FOUND
    stc
    ret

; -----------------------------------------------------------------------------
; iso_find_in_dir:
;   Scans ISO-9660 directory ([cs:iso_cur_dir_lba], [cs:iso_cur_dir_len])
;   from byte offset [cs:iso_scan_off] for 11-byte wildcard pattern CS:SI.
;   Out: CF=0 -> ES:BX points to CS:iso_synth_dirent (32-byte DOS dir entry!),
;                [cs:iso_found_lba], [cs:iso_found_size], [cs:iso_next_off] set
;        CF=1 -> No match
; -----------------------------------------------------------------------------
iso_find_in_dir:
    push eax
    push ecx
    push edx
    push di
    push bp

    ; Check Volume ID query sentinel (iso_scan_off == 0xFFFFFFFF or exclusive ATTR_VOLUME_ID at 0)
    mov edx, [cs:iso_scan_off]
    test byte [cs:dir_want_vol], ATTR_VOLUME_ID
    jz .start_scan
    mov eax, [cs:iso_cur_dir_lba]
    cmp eax, [cs:iso_root_lba]
    jne .no_vol_here
    cmp edx, 0xFFFFFFFF
    je .try_vol_lbl
    cmp byte [cs:dir_want_vol], ATTR_VOLUME_ID
    jne .start_scan
    test edx, edx
    jnz .miss

.try_vol_lbl:
    ; Set next offset: 0x7FFFFFFF if exclusive Volume ID search, else 0 (continue dir records)
    mov dword [cs:iso_next_off], 0
    cmp byte [cs:dir_want_vol], ATTR_VOLUME_ID
    jne .vol_match_chk
    mov dword [cs:iso_next_off], 0x7FFFFFFF
    jmp short .vol_matched          ; Exclusive ATTR_VOLUME_ID (0x08): return CD label unconditionally!
.vol_match_chk:
    ; Wildcard-match CS:SI against CS:iso_vol_label11
    push si
    mov di, iso_vol_label11
    mov cx, 11
.vol_cmp_lp:
    mov al, [cs:si]
    cmp al, '?'
    je .vol_ch_ok
    cmp al, [cs:di]
    jne .vol_no_match
.vol_ch_ok:
    inc si
    inc di
    loop .vol_cmp_lp
    pop si
.vol_matched:
    ; Matched volume label!
    push cs
    pop es
    mov di, iso_synth_dirent
    mov cx, 16
    xor ax, ax
    cld
    rep stosw
    push si
    mov si, iso_vol_label11
    mov di, iso_synth_dirent
    mov cx, 11
.cp_vl:
    mov al, [cs:si]
    mov [cs:di], al
    inc si
    inc di
    loop .cp_vl
    pop si
    mov byte [cs:iso_synth_dirent + 11], ATTR_VOLUME_ID
    mov bx, iso_synth_dirent
    jmp .hit

.vol_no_match:
    pop si
    cmp byte [cs:dir_want_vol], ATTR_VOLUME_ID
    je near .miss
    xor edx, edx
    jmp .rec_lp

.no_vol_here:
    cmp byte [cs:dir_want_vol], ATTR_VOLUME_ID
    je near .miss
    cmp edx, 0xFFFFFFFF
    jne .rec_lp
    xor edx, edx
    jmp .rec_lp

.start_scan:
    cmp edx, 0xFFFFFFFF
    jne .rec_lp
    xor edx, edx

.rec_lp:
    cmp edx, [cs:iso_cur_dir_len]
    jae near .miss

    ; Read 2048-byte sector: iso_cur_dir_lba + (EDX >> 11)
    mov eax, edx
    shr eax, 11
    add eax, [cs:iso_cur_dir_lba]
    call iso_read_sector_2048       ; Out: ES:BX -> 2048 B sector in UMB
    jc near .miss

    mov di, dx
    and di, 0x07FF
    add di, bx                      ; ES:DI -> ISO Directory Record!

    movzx ecx, byte [es:di + 0]     ; Record Length
    test ecx, ecx
    jnz .have_rec
    ; Zero padding at end of 2048-byte sector -> advance EDX to next 2048-byte boundary!
    add edx, 2048
    and edx, 0xFFFFF800
    jmp .rec_lp

.have_rec:
    ; Save next record byte offset in [cs:iso_next_off]
    mov eax, edx
    add eax, ecx
    mov [cs:iso_next_off], eax

    ; Directory Record File Flags offset: +25 in ISO-9660, +24 in High Sierra
    mov bp, 25
    cmp byte [cs:iso_is_hsg], 0
    je .got_fl_off
    dec bp
.got_fl_off:
    ; Skip ISO Associated Files (flag bit 2 = 0x04)
    test byte [es:di + bp], 0x04
    jnz .advance_rec

    ; Skip "." and ".." when scanning Root Directory (just like FAT16 Root Dir!)
    mov eax, [cs:iso_cur_dir_lba]
    cmp eax, [cs:iso_root_lba]
    jne .convert_name
    cmp byte [es:di + 32], 1
    jne .convert_name
    cmp byte [es:di + 33], 1
    jbe .advance_rec

.convert_name:
    call iso_extract_fcb11          ; ES:DI -> writes CS:iso_rec_name11

    ; Match CS:SI (11-byte wildcard pattern) against CS:iso_rec_name11
    push si
    push di
    mov di, iso_rec_name11
    mov cx, 11
.cmp_lp:
    mov al, [cs:si]
    cmp al, '?'
    je .ch_ok
    cmp al, [cs:di]
    jne .no_match
.ch_ok:
    inc si
    inc di
    loop .cmp_lp
    pop di
    pop si

    ; Matched! Extract extent LBA, file size, attributes, and DOS date/time!
    mov eax, [es:di + 2]            ; Extent LBA (LE dword)
    mov [cs:iso_found_lba], eax
    mov eax, [es:di + 10]           ; Data Length (LE dword)
    mov [cs:iso_found_size], eax

    mov al, ATTR_READONLY
    test byte [es:di + bp], 0x02    ; Directory flag?
    jz .chk_hid
    or al, ATTR_DIRECTORY
.chk_hid:
    test byte [es:di + bp], 0x01    ; Existence/Hidden flag?
    jz .attr_done
    or al, ATTR_HIDDEN
.attr_done:
    mov [cs:iso_found_attr], al

    ; Convert ISO 7-byte timestamp [es:di + 18..23] -> DOS Date & Time
    ; +18: years since 1900, +19: month (1..12), +20: day (1..31)
    ; +21: hour (0..23), +22: min (0..59), +23: sec (0..59)
    movzx ax, byte [es:di + 18]
    cmp ax, 80
    jae .yr_ok
    mov ax, 94
.yr_ok:
    sub ax, 80
    shl ax, 9
    movzx cx, byte [es:di + 19]
    and cx, 0x0F
    shl cx, 5
    or ax, cx
    movzx cx, byte [es:di + 20]
    and cx, 0x1F
    or ax, cx
    mov [cs:iso_found_date], ax

    movzx ax, byte [es:di + 21]
    and ax, 0x1F
    shl ax, 11
    movzx cx, byte [es:di + 22]
    and cx, 0x3F
    shl cx, 5
    or ax, cx
    movzx cx, byte [es:di + 23]
    shr cx, 1
    and cx, 0x1F
    or ax, cx
    mov [cs:iso_found_time], ax

    ; Populate 32-byte synthetic DOS directory entry in CS:iso_synth_dirent
    push cs
    pop es
    push si
    mov di, iso_synth_dirent
    mov cx, 16
    xor ax, ax
    cld
    rep stosw

    mov si, iso_rec_name11
    mov di, iso_synth_dirent
    mov cx, 11
.cp_n11:
    mov al, [cs:si]
    mov [cs:di], al
    inc si
    inc di
    loop .cp_n11
    pop si

    mov al, [cs:iso_found_attr]
    mov [cs:iso_synth_dirent + 11], al
    mov ax, [cs:iso_found_time]
    mov [cs:iso_synth_dirent + 22], ax
    mov ax, [cs:iso_found_date]
    mov [cs:iso_synth_dirent + 24], ax
    mov eax, [cs:iso_found_size]
    mov [cs:iso_synth_dirent + 28], eax

    mov bx, iso_synth_dirent
.hit:
    pop bp
    pop di
    pop edx
    pop ecx
    pop eax
    clc
    ret

.no_match:
    pop di
    pop si
.advance_rec:
    mov edx, [cs:iso_next_off]
    jmp .rec_lp

.miss:
    pop bp
    pop di
    pop edx
    pop ecx
    pop eax
    stc
    ret

; Converts ISO File Identifier at ES:DI (+32=len, +33=chars) into CS:iso_rec_name11
iso_extract_fcb11:
    push ax
    push bx
    push cx
    push si
    push di

    ; Pre-fill CS:iso_rec_name11 with 11 spaces
    mov bx, iso_rec_name11
    mov cx, 11
.sp_lp:
    mov byte [cs:bx], ' '
    inc bx
    loop .sp_lp

    movzx cx, byte [es:di + 32]     ; Identifier length
    test cx, cx
    jz .done

    cmp cx, 1
    jne .std_name
    mov al, [es:di + 33]
    cmp al, 0x00
    je .is_dot
    cmp al, 0x01
    je .is_dotdot
    jmp .std_name

.is_dot:
    mov byte [cs:iso_rec_name11 + 0], '.'
    jmp .done
.is_dotdot:
    mov word [cs:iso_rec_name11 + 0], '..'
    jmp .done

.std_name:
    lea si, [di + 33]               ; ES:SI -> ISO name bytes
    mov bx, iso_rec_name11          ; Stem target (up to 8 chars)
    mov ah, 8                       ; Remaining stem slots
.stem_lp:
    test cx, cx
    jz .done
    mov al, [es:si]
    inc si
    dec cx
    cmp al, ';'                     ; Strip ';1' ISO version number!
    je .done
    cmp al, '.'
    je .ext_start
    cmp ah, 0
    je .stem_lp
    call to_upper_al
    mov [cs:bx], al
    inc bx
    dec ah
    jmp .stem_lp

.ext_start:
    mov bx, iso_rec_name11 + 8      ; Extension target (up to 3 chars)
    mov ah, 3
.ext_lp:
    test cx, cx
    jz .done
    mov al, [es:si]
    inc si
    dec cx
    cmp al, ';'
    je .done
    cmp ah, 0
    je .ext_lp
    call to_upper_al
    mov [cs:bx], al
    inc bx
    dec ah
    jmp .ext_lp

.done:
    pop di
    pop si
    pop cx
    pop bx
    pop ax
    ret

; -----------------------------------------------------------------------------
; iso_sft_read:
;   O(1) Contiguous Extent Stream Reader for Open CD-ROM Files (SFT_DEV_ID=0x83)!
;   In:  [sft_seg:SI] = SFT entry (SFT_DIR_SECTOR = 32-bit file start LBA,
;        SFT_FILE_SIZE = size, SFT_FILE_POS = cur offset), DS:DX = buf, CX = len
;   Out: CF=0, AX = actual bytes read
; -----------------------------------------------------------------------------
iso_sft_read:
    push ebx
    push ecx
    push edx
    push esi
    push edi
    push bp
    push es

    mov es, [cs:sft_seg]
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

.chunk_lp:
    cmp dword [cs:io_rem_bytes], 0
    je .read_done

    mov es, [cs:sft_seg]
    mov eax, [es:si + SFT_FILE_POS]
    mov edx, eax
    shr eax, 11                     ; EAX = pos / 2048 (sector offset inside file)
    and edx, 0x07FF                 ; EDX = pos % 2048 (byte offset inside sector)
    add eax, [es:si + SFT_DIR_SECTOR]   ; Exact 32-bit CD-ROM LBA!

    push es
    call iso_read_sector_2048       ; Out: ES:BX -> 2048 B cached sector in UMB!
    jc .pop_es_done

    ; Bytes to copy from this 2048-byte sector = min(2048 - EDX, io_rem_bytes)
    mov ecx, 2048
    sub ecx, edx
    cmp ecx, [cs:io_rem_bytes]
    jbe .sz_ok
    mov ecx, [cs:io_rem_bytes]
.sz_ok:
    ; Normalize user pointer when < 0xF800 (never wrap HMA!) and offset >= 0xF000
    cmp word [cs:io_user_seg], 0xF800
    jae .no_norm
    cmp word [cs:io_user_off], 0xF000
    jb .no_norm
    add word [cs:io_user_seg], 0x0800
    sub word [cs:io_user_off], 0x8000
.no_norm:
    push ds
    push si
    push es
    pop ds                          ; DS = JLITCD UMB cache segment
    mov si, bx
    add si, dx                      ; DS:SI -> cached sector + EDX
    mov es, [cs:io_user_seg]
    mov di, [cs:io_user_off]
    push cx
    cld
    rep movsb
    pop cx
    mov [cs:io_user_off], di
    pop si
    pop ds
    pop es                          ; Restore ES = sft_seg

    add [es:si + SFT_FILE_POS], ecx
    sub [cs:io_rem_bytes], ecx
    add [cs:io_done_bytes], cx
    jmp .chunk_lp

.pop_es_done:
    pop es
    cmp word [cs:io_done_bytes], 0
    jne .read_done
    mov ax, ERR_NOT_READY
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

; =============================================================================
; INT 2Fh AH=15h CD-ROM Extension Multiplex Handler (MSCDEX v2.23 API)
; =============================================================================
iso_int2f_15_handler:
    push ds
    push ax
    mov ax, LOW_STUB_SEG
    mov ds, ax
    cmp byte [ds:LS_CD_LOADED], 1
    pop ax
    pop ds
    jne .not_installed

    cld
    cmp al, 0x00
    je .fn_00_inst_chk
    cmp al, 0x01
    je .fn_01_dev_list
    cmp al, 0x02
    je .fn_02_copy_fn
    cmp al, 0x03
    je .fn_03_abst_fn
    cmp al, 0x04
    je .fn_04_bibl_fn
    cmp al, 0x05
    je .fn_05_read_vtoc
    cmp al, 0x08
    je near .fn_08_abs_read
    cmp al, 0x0B
    je near .fn_0b_drv_chk
    cmp al, 0x0C
    je near .fn_0c_ver
    cmp al, 0x0D
    je near .fn_0d_letters
    cmp al, 0x10
    je near .fn_10_dev_req
    iret

.not_installed:
    cmp al, 0x00
    jne .ni_ret
    xor bx, bx                      ; BX = 0 CD-ROM drives installed
.ni_ret:
    iret

.fn_00_inst_chk:
    mov bx, 1                       ; 1 CD-ROM drive installed
    mov cx, 3                       ; Starting drive = 3 (D:)
    iret

.fn_01_dev_list:
    ; Write { byte subunit=0, far ptr dev_header } to ES:BX
    push ds
    push ax
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ax, [ds:LS_CD_DEV_SEG]
    mov byte [es:bx + 0], 0
    mov word [es:bx + 1], 0x0000
    mov [es:bx + 3], ax
    pop ax
    pop ds
    iret

.fn_02_copy_fn:
    cmp cx, 3
    jne near .abs_bad_drv
    pushad
    mov bp, 702
    jmp .read_pvd_37
.fn_03_abst_fn:
    cmp cx, 3
    jne near .abs_bad_drv
    pushad
    mov bp, 739
    jmp .read_pvd_37
.fn_04_bibl_fn:
    cmp cx, 3
    jne near .abs_bad_drv
    pushad
    mov bp, 776
.read_pvd_37:
    push ds
    call iso_ensure_mounted
    jc .pvd_err
    mov di, bx                      ; Caller ES:DI
    push es
    mov eax, [cs:iso_pvd_lba]
    call iso_read_sector_2048       ; ES:BX -> PVD in UMB
    push es
    pop ds                          ; DS:BX -> PVD
    pop es                          ; ES:DI -> Caller buffer
    jc .pvd_err
    mov si, bx
    add si, bp
    mov cx, 37
.p37_lp:
    lodsb
    cmp al, ' '
    je .p37_end
    cmp al, ';'
    je .p37_end
    stosb
    loop .p37_lp
.p37_end:
    xor al, al
    stosb
    pop ds
    popad
    jmp .iret_clc
.pvd_err:
    pop ds
    popad
    mov ax, ERR_NOT_READY
    jmp .iret_stc

.fn_05_read_vtoc:
    ; CX = drive (3=D:), DX = VTOC sector index (0 -> LBA 16), ES:BX = 2048B buffer
    ; Out: CF=0, AX=1 (PVD), AX=0xFF (Terminator), AX=0 (other)
    cmp cx, 3
    jne .abs_bad_drv
    pushad
    push ds
    push es
    mov di, bx                      ; Save caller ES:DI
    mov bp, es
    movzx eax, dx
    add eax, 16
    call iso_read_sector_2048       ; ES:BX -> 2048B sector in UMB
    jc .vtoc_err
    push es
    pop ds
    mov si, bx
    mov es, bp
    ; Classify Volume Descriptor type before movsd advances SI
    xor dx, dx
    mov al, [ds:si + 0]
    cmp dword [ds:si + 1], 'CD00'
    je .vtoc_got_type
    cmp dword [ds:si + 9], 'CDRO'
    jne .vtoc_copy
    mov al, [ds:si + 8]
.vtoc_got_type:
    cmp al, 0x01
    jne .vtoc_chk_term
    mov dx, 1
    jmp .vtoc_copy
.vtoc_chk_term:
    cmp al, 0xFF
    jne .vtoc_copy
    mov dx, 0x00FF
.vtoc_copy:
    mov cx, 512
    rep movsd
    mov bp, sp
    mov [ss:bp + 4 + 28], dx        ; Set return AX in pushad frame (16-bit SP safe!)
    pop es
    pop ds
    popad
    jmp .iret_clc
.vtoc_err:
    pop es
    pop ds
    popad
    mov ax, ERR_NOT_READY
    jmp .iret_stc

.fn_08_abs_read:
    ; CX = drive (3=D:), SI:DI = 32-bit starting LBA, DX = sector count, ES:BX = buffer
    cmp cx, 3
    jne .abs_bad_drv
    pushad
    push ds
    push es
    mov ax, si
    shl eax, 16
    mov ax, di                      ; EAX = 32-bit LBA
    mov cx, dx                      ; CX = count of 2048-byte sectors
    jcxz .abs_ok
    mov dx, es                      ; DX:DI = caller destination
    mov di, bx
.abs_lp:
    push eax
    push cx
    push dx
    push di
    call iso_read_sector_2048       ; Out: ES:BX -> 2048 B sector in UMB
    jc .abs_io_err
    push es
    pop ds
    mov si, bx
    mov ax, di
    shr ax, 4
    add dx, ax
    and di, 0x000F
    mov es, dx
    mov cx, 512
    cld
    rep movsd
    pop di
    pop dx
    pop cx
    pop eax
    add dx, 0x0080                  ; +2048 bytes (128 paras)
    inc eax
    loop .abs_lp
.abs_ok:
    pop es
    pop ds
    popad
    jmp .iret_clc
.abs_io_err:
    add sp, 10
    pop es
    pop ds
    popad
    mov ax, 0x0015                  ; Drive not ready
    jmp .iret_stc
.abs_bad_drv:
    mov ax, ERR_INVALID_DRIVE
    jmp .iret_stc

.fn_0b_drv_chk:
    mov bx, 0xADAD                  ; MSCDEX presence signature
    xor ax, ax
    cmp cx, 3
    jne .iret_clc
    mov ax, 1                       ; Drive D: is a CD-ROM drive!
    jmp .iret_clc

.fn_0c_ver:
    mov bx, 0x0217                  ; CD-ROM Extensions v2.23
    jmp .iret_clc

.fn_0d_letters:
    mov byte [es:bx], 3             ; Drive 3 = D:
    jmp .iret_clc

.fn_10_dev_req:
    ; CX = drive (3=D:), ES:BX = Device Driver Request Header
    cmp cx, 3
    jne .abs_bad_drv
    push ax
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ax, [ds:LS_CD_DEV_SEG]
    mov [cs:iso_dev_call + 2], ax
    mov ds, ax
    mov ax, [ds:0x0006]             ; Strategy offset
    mov [cs:iso_dev_call + 0], ax
    call far [cs:iso_dev_call]
    mov ax, [ds:0x0008]             ; Interrupt offset
    mov [cs:iso_dev_call + 0], ax
    call far [cs:iso_dev_call]
    pop ds
    pop ax
    jmp .iret_clc

.iret_clc:
    push bp
    mov bp, sp
    and byte [ss:bp + 6], 0xFE      ; Clear caller CF
    pop bp
    iret

.iret_stc:
    push bp
    mov bp, sp
    or byte [ss:bp + 6], 0x01       ; Set caller CF
    pop bp
    iret

; --- HMA Resident ISO-9660 State ---
iso_mounted         db 0
iso_is_hsg          db 0
iso_mounted_seq     db 0
iso_pending_seq     db 0
iso_found_attr      db 0
iso_found_time      dw 0
iso_found_date      dw 0

align 4
iso_drv_vec         dd 0
iso_dev_call        dd 0
iso_pvd_lba         dd 16
iso_total_blocks    dd 0
iso_root_lba        dd 0
iso_root_len        dd 0
iso_cwd_lba         dd 0
iso_cwd_len         dd 0
iso_cur_dir_lba     dd 0
iso_cur_dir_len     dd 0
iso_scan_off        dd 0
iso_next_off        dd 0
iso_found_lba       dd 0
iso_found_size      dd 0

iso_vol_label11     db 'CDROM      ', 0
iso_rec_name11      times 12 db 0
iso_synth_dirent    times 32 db 0
vol_cwd_d           times 66 db 0
