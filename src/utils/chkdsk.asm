; =============================================================================
; JLITDOS 6.22 CHKDSK.COM - FAT16 / FAT12 Filesystem Checker & Repair Utility
; src/utils/chkdsk.asm
;
; Usage:
;   CHKDSK [drive:] [/F]
;
; Features:
;   - Verifies FAT1 vs FAT2 consistency
;   - Walks entire directory tree (root + all subdirectories)
;   - Checks every file & directory cluster chain for cross-links, loops,
;     out-of-range links, and premature free entries
;   - Detects lost allocation units (orphaned clusters) and bad sectors
;   - /F : Frees lost clusters, repairs broken EOF links, syncs FAT1 -> FAT2
;   - Prints classic MS-DOS 6.22 disk & memory summary
; =============================================================================

[BITS 16]
[ORG 0x0100]

%include "dos_defs.inc"

MAX_DIR_STACK   equ 256

start:
    cld
    mov ax, cs
    dec ax
    mov es, ax
    mov bx, chkdsk_stack_top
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

    ; Move stack inside our own BSS BEFORE shrinking the .COM MCB,
    ; so large FAT16 tables (up to 128 KB on 512MB-2GB disks) never overwrite SP!
    mov sp, chkdsk_stack_top
    mov bx, chkdsk_stack_top + 15
    shr bx, 4
    mov ah, 0x4A
    int 0x21

    ; Compute 512-byte physically-aligned DMA segment for BIOS INT 13h
    mov ax, cs
    movzx eax, ax
    shl eax, 4
    add eax, dma_raw + 511
    and eax, 0xFFFFFE00
    shr eax, 4
    mov [dma_seg], ax

    ; Default target drive = current drive
    mov ah, 0x19
    int 0x21
    add al, 'A'
    mov [drv_letter], al

    ; Parse PSP command tail at 0x0080
    mov si, 0x0081
    movzx cx, byte [0x0080]
    mov bx, si
    add bx, cx
    mov byte [bx], 0

.parse_lp:
    call skip_ws
    mov al, [si]
    test al, al
    jz .parse_done
    cmp al, '/'
    je .parse_sw
    cmp byte [si + 1], ':'
    jne .skip_arg
    call to_upper
    mov [drv_letter], al
    add si, 2
    jmp .parse_lp
.skip_arg:
    inc si
    mov al, [si]
    test al, al
    jz .parse_done
    cmp al, ' '
    jne .skip_arg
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
    cmp al, 'F'
    jne .parse_lp
    mov byte [opt_fix], 1
    jmp .parse_lp

.show_help:
    mov dx, msg_usage
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C00
    int 0x21

.parse_done:
    ; Flush any pending DOS FAT cache buffers before raw disk inspection!
    mov ah, 0x0D
    int 0x21

    mov al, [drv_letter]
    cmp al, 'A'
    je .setup_a
    cmp al, 'C'
    je .setup_c
    mov dx, msg_bad_drv
    jmp .err_exit

.setup_a:
    mov byte [bios_drv], 0x00
    mov byte [has_lba], 0
    mov word [spt], 18
    mov word [heads], 2
    mov dword [vbr_lba], 0
    mov byte [is_fat12], 1
    jmp .read_vbr

.setup_c:
    mov byte [bios_drv], 0x80
    mov byte [is_fat12], 0
    call probe_hdd_80
    jc near .err_io

    ; Read MBR (LBA 0) and locate FAT16 partition
    xor eax, eax
    call read_sec_dma
    jc near .err_io
    mov es, [dma_seg]
    cmp word [es:510], 0xAA55
    jne near .err_unfmt
    mov si, 0x01BE
    xor di, di
    mov cx, 4
.pt_lp:
    mov al, [es:si + 4]
    cmp al, 0x06
    je .pt_cand
    cmp al, 0x04
    je .pt_cand
    cmp al, 0x0E
    jne .pt_nx
.pt_cand:
    cmp dword [es:si + 8], 0
    je .pt_nx
    cmp byte [es:si], 0x80
    je .pt_ok
    test di, di
    jnz .pt_nx
    mov di, si
.pt_nx:
    add si, 16
    loop .pt_lp
    test di, di
    jz .err_unfmt
    mov si, di
.pt_ok:
    mov eax, [es:si + 8]
    test eax, eax
    jz near .err_unfmt
    mov [vbr_lba], eax

.read_vbr:
    mov eax, [vbr_lba]
    call read_sec_dma
    jc near .err_io
    ; Copy VBR into vbr_buf
    push ds
    push cs
    pop es
    mov ds, [dma_seg]
    xor si, si
    mov di, vbr_buf
    mov cx, 256
    rep movsw
    pop ds

    cmp word [vbr_buf + 0x0B], 512
    jne near .err_unfmt
    movzx eax, byte [vbr_buf + 0x0D]    ; sec_per_clus
    test eax, eax
    jz near .err_unfmt
    mov [sec_per_clus], eax
    shl eax, 9
    mov [bytes_per_clus], eax

    movzx eax, word [vbr_buf + 0x0E]    ; reserved_secs
    test eax, eax
    jz near .err_unfmt
    mov [reserved_secs], eax
    movzx eax, byte [vbr_buf + 0x10]    ; num_fats
    test eax, eax
    jz near .err_unfmt
    mov [num_fats], al
    movzx eax, word [vbr_buf + 0x11]    ; root_entries
    mov [root_entries], eax
    movzx eax, word [vbr_buf + 0x16]    ; secs_per_fat
    test eax, eax
    jz near .err_unfmt
    cmp eax, 256
    ja near .err_unfmt
    mov [secs_per_fat], eax

    movzx eax, word [vbr_buf + 0x13]    ; total_secs16
    test eax, eax
    jnz .got_tot
    mov eax, [vbr_buf + 0x20]           ; total_secs32
.got_tot:
    mov [total_secs], eax

    ; Compute FAT1, FAT2, Root, Data LBAs (absolute disk LBAs)
    mov eax, [vbr_lba]
    add eax, [reserved_secs]
    mov [fat1_lba], eax
    add eax, [secs_per_fat]
    mov [fat2_lba], eax

    mov eax, [fat1_lba]
    movzx ecx, byte [num_fats]
    imul ecx, [secs_per_fat]
    add eax, ecx
    mov [root_lba], eax

    mov eax, [root_entries]
    shl eax, 5                          ; * 32 bytes
    add eax, 511
    shr eax, 9
    mov [root_secs], eax
    add eax, [root_lba]
    mov [data_lba], eax

    ; total_clusters = (total_secs - (data_lba - vbr_lba)) / sec_per_clus
    mov eax, [data_lba]
    sub eax, [vbr_lba]
    mov ebx, [total_secs]
    cmp ebx, eax
    jbe near .err_unfmt
    sub ebx, eax
    xor edx, edx
    mov eax, ebx
    div dword [sec_per_clus]
    cmp eax, 65524
    jbe .tc_ok
    mov eax, 65524
.tc_ok:
    mov [total_clusters], eax
    add eax, 1                          ; max_cluster = total_clusters + 1
    mov [max_cluster], eax

    ; Auto-detect FAT12 vs FAT16 from cluster count (< 4085 -> FAT12)
    cmp dword [total_clusters], 4085
    jb .mark_f12
    mov byte [is_fat12], 0
    jmp .alloc_fat
.mark_f12:
    mov byte [is_fat12], 1

.alloc_fat:
    ; Allocate DOS memory for full FAT1 table: secs_per_fat * 32 paragraphs
    mov eax, [secs_per_fat]
    shl eax, 5
    mov bx, ax
    mov ah, 0x48
    int 0x21
    jc near .err_oom
    mov [fat_seg], ax

    ; Zero visited cluster bitmap (8,192 bytes)
    push cs
    pop es
    mov di, bitmap_buf
    mov cx, 4096
    xor ax, ax
    rep stosw

    ; Read FAT1 into fat_seg
    mov ecx, [secs_per_fat]
    mov eax, [fat1_lba]
    mov bx, [fat_seg]
.rd_f1:
    push eax
    push bx
    push ecx
    call read_sec_dma
    jc near .err_io_pop3
    push ds
    mov es, bx
    mov ds, [dma_seg]
    xor si, si
    xor di, di
    mov cx, 256
    rep movsw
    pop ds
    pop ecx
    pop bx
    pop eax
    inc eax
    add bx, 0x20                        ; +512 bytes (32 paragraphs)
    dec ecx
    jnz .rd_f1

    ; Compare FAT2 against FAT1 if num_fats >= 2
    cmp byte [num_fats], 2
    jb .walk_fs
    mov ecx, [secs_per_fat]
    mov eax, [fat2_lba]
    mov bx, [fat_seg]
.cmp_f2:
    push eax
    push bx
    push ecx
    call read_sec_dma
    jc near .err_io_pop3
    push ds
    mov es, bx
    mov ds, [dma_seg]
    xor si, si
    xor di, di
    mov cx, 256
    repe cmpsw
    pop ds
    je .f2_eq
    inc dword [err_fat_mismatch]
.f2_eq:
    pop ecx
    pop bx
    pop eax
    inc eax
    add bx, 0x20
    dec ecx
    jnz .cmp_f2

.walk_fs:
    ; Clear volume label buffer
    push cs
    pop es
    mov di, vol_label
    mov cx, 11
    mov al, ' '
    rep stosb
    mov byte [vol_label + 11], 0

    ; Scan Root Directory sectors
    mov word [dir_sp], 0
    mov byte [scanning_root], 1
    mov byte [dir_end_flag], 0
    mov ecx, [root_secs]
    mov eax, [root_lba]
.root_lp:
    push eax
    push ecx
    call read_sec_dma
    jc near .err_io_pop2
    call scan_dir_sector
    pop ecx
    pop eax
    cmp byte [dir_end_flag], 1
    je .start_sub_scan
    inc eax
    dec ecx
    jnz .root_lp

.start_sub_scan:
    mov byte [scanning_root], 0
    ; Iteratively scan all queued subdirectories (zero-extend cluster into EAX!)
.sub_lp:
    cmp word [dir_sp], 0
    je .scan_lost
    dec word [dir_sp]
    mov bx, [dir_sp]
    shl bx, 1
    movzx eax, word [dir_stack + bx]    ; Subdir start cluster (zero-extended!)
    mov byte [dir_end_flag], 0
.sub_clus_lp:
    cmp ax, 2
    jb .sub_lp
    cmp eax, [max_cluster]
    ja .sub_lp
    push ax
    ; Compute LBA of cluster AX: data_lba + (AX - 2) * sec_per_clus
    movzx eax, ax
    sub eax, 2
    imul eax, [sec_per_clus]
    add eax, [data_lba]
    mov ecx, [sec_per_clus]
.sub_sec_lp:
    push eax
    push ecx
    call read_sec_dma
    jc near .err_io_pop3
    call scan_dir_sector
    pop ecx
    pop eax
    cmp byte [dir_end_flag], 1
    je .sub_dir_ended
    inc eax
    dec ecx
    jnz .sub_sec_lp
    pop ax
    call fat_get                        ; AX = next cluster
    movzx eax, ax
    call is_eof_cluster
    jnc .sub_clus_lp
    jmp .sub_lp
.sub_dir_ended:
    pop ax
    jmp .sub_lp

.scan_lost:
    ; If directory traversal queue overflowed, never free unvisited clusters!
    cmp byte [dir_stack_ovf], 0
    je .lost_init
    mov byte [opt_fix], 0
.lost_init:
    ; Walk FAT1 entries 2..max_cluster for free, bad, and lost (orphaned) clusters
    mov ecx, 2
.lost_lp:
    cmp ecx, [max_cluster]
    ja .apply_fixes
    mov ax, cx
    call fat_get                        ; AX = FAT[cx]
    test ax, ax
    jz .is_free
    call is_bad_cluster
    jc .is_bad
    ; Allocated cluster: check if visited in bitmap_buf!
    push cx
    mov ax, cx
    call bitmap_test
    pop cx
    jnz .next_c
    inc dword [lost_clusters]
    cmp byte [opt_fix], 1
    jne .next_c
    mov ax, cx
    xor dx, dx                          ; Free orphaned cluster!
    call fat_set
    mov byte [fat_dirty], 1
    inc dword [free_clusters]
    jmp .next_c
.is_free:
    inc dword [free_clusters]
    jmp .next_c
.is_bad:
    inc dword [bad_clusters]
.next_c:
    inc ecx
    jmp .lost_lp

.apply_fixes:
    ; If /F specified and FAT modified or FAT2 mismatched, flush FAT1 (and FAT2) to disk!
    cmp byte [opt_fix], 1
    jne .print_report
    cmp byte [fat_dirty], 1
    je .do_flush
    cmp dword [err_fat_mismatch], 0
    je .print_report
.do_flush:
    mov eax, [fat1_lba]
    call write_fat_copy
    cmp byte [num_fats], 2
    jb .flushed
    mov eax, [fat2_lba]
    call write_fat_copy
.flushed:
    mov byte [did_repair], 1
    ; Tell DOS kernel to invalidate cached FAT sectors after direct repair
    mov ah, 0x0D
    int 0x21

.print_report:
    ; Print Volume header
    mov dx, msg_vol_hdr
    mov ah, 0x09
    int 0x21
    mov si, vol_label
    call print_asciiz
    call print_crlf
    call print_crlf

    ; Report any errors found
    cmp dword [err_fat_mismatch], 0
    je .chk_xl
    mov eax, [err_fat_mismatch]
    call print_u32
    mov dx, msg_err_f2
    mov ah, 0x09
    int 0x21
.chk_xl:
    cmp dword [err_crosslink], 0
    je .chk_brk
    mov eax, [err_crosslink]
    call print_u32
    mov dx, msg_err_xl
    mov ah, 0x09
    int 0x21
.chk_brk:
    cmp dword [err_broken], 0
    je .chk_lost
    mov eax, [err_broken]
    call print_u32
    mov dx, msg_err_brk
    mov ah, 0x09
    int 0x21
.chk_lost:
    cmp dword [lost_clusters], 0
    je .chk_repaired
    mov eax, [lost_clusters]
    call print_u32
    mov dx, msg_err_lost
    mov ah, 0x09
    int 0x21
.chk_repaired:
    cmp byte [did_repair], 1
    jne .chk_clean
    mov dx, msg_repaired
    mov ah, 0x09
    int 0x21
    jmp .print_stats
.chk_clean:
    mov eax, [err_fat_mismatch]
    or eax, [err_crosslink]
    or eax, [err_broken]
    or eax, [lost_clusters]
    jnz .print_nofix
    mov dx, msg_no_errors
    mov ah, 0x09
    int 0x21
    jmp .print_stats
.print_nofix:
    mov dx, msg_hint_f
    mov ah, 0x09
    int 0x21

.print_stats:
    ; Total disk space = total_clusters * bytes_per_clus
    mov eax, [total_clusters]
    imul eax, [bytes_per_clus]
    call print_u32_r12
    mov dx, msg_tot_disk
    mov ah, 0x09
    int 0x21

    ; Hidden files
    mov eax, [bytes_hidden]
    call print_u32_r12
    mov dx, msg_in
    mov ah, 0x09
    int 0x21
    mov eax, [cnt_hidden]
    call print_u32
    mov dx, msg_hidden
    mov ah, 0x09
    int 0x21

    ; Directories
    mov eax, [cnt_dirs]
    imul eax, [bytes_per_clus]
    call print_u32_r12
    mov dx, msg_in
    mov ah, 0x09
    int 0x21
    mov eax, [cnt_dirs]
    call print_u32
    mov dx, msg_dirs
    mov ah, 0x09
    int 0x21

    ; User files
    mov eax, [bytes_files]
    call print_u32_r12
    mov dx, msg_in
    mov ah, 0x09
    int 0x21
    mov eax, [cnt_files]
    call print_u32
    mov dx, msg_files
    mov ah, 0x09
    int 0x21

    ; Bad sectors (if any)
    cmp dword [bad_clusters], 0
    je .pr_avail
    mov eax, [bad_clusters]
    imul eax, [bytes_per_clus]
    call print_u32_r12
    mov dx, msg_bad_sec
    mov ah, 0x09
    int 0x21

.pr_avail:
    mov eax, [free_clusters]
    imul eax, [bytes_per_clus]
    call print_u32_r12
    mov dx, msg_avail_disk
    mov ah, 0x09
    int 0x21
    call print_crlf

    ; Allocation unit stats
    mov eax, [bytes_per_clus]
    call print_u32_r12
    mov dx, msg_bpu
    mov ah, 0x09
    int 0x21

    mov eax, [total_clusters]
    call print_u32_r12
    mov dx, msg_tot_au
    mov ah, 0x09
    int 0x21

    mov eax, [free_clusters]
    call print_u32_r12
    mov dx, msg_avail_au
    mov ah, 0x09
    int 0x21
    call print_crlf

    ; Free FAT buffer first so conventional memory free count is accurate!
    mov es, [fat_seg]
    mov ah, 0x49
    int 0x21

    ; Total conventional memory (INT 12h * 1024)
    int 0x12
    movzx eax, ax
    shl eax, 10
    call print_u32_r12
    mov dx, msg_tot_mem
    mov ah, 0x09
    int 0x21

    ; Largest free conventional memory block (INT 21h AH=48h BX=0xFFFF)
    mov bx, 0xFFFF
    mov ah, 0x48
    int 0x21
    movzx eax, bx
    shl eax, 4
    call print_u32_r12
    mov dx, msg_free_mem
    mov ah, 0x09
    int 0x21

    mov ax, 0x4C00
    int 0x21

.err_io_pop3:
.err_io_pop2:
.err_io:
    mov sp, chkdsk_stack_top
    cmp word [fat_seg], 0
    je .no_fseg_free
    mov es, [fat_seg]
    mov ah, 0x49
    int 0x21
.no_fseg_free:
    mov dx, msg_err_io
    jmp .err_exit
.err_unfmt:
    mov dx, msg_unfmt
    jmp .err_exit
.err_oom:
    mov dx, msg_oom
.err_exit:
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C01
    int 0x21

; =============================================================================
; scan_dir_sector: Inspects 16 directory entries in [dma_seg:0000]
; =============================================================================
scan_dir_sector:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    push es

    ; Copy sector into local dir_sec_buf so trace_chain / I/O won't clobber it
    push ds
    push cs
    pop es
    mov ds, [dma_seg]
    xor si, si
    mov di, dir_sec_buf
    mov cx, 256
    rep movsw
    pop ds

    mov si, dir_sec_buf
    mov cx, 16
.e_lp:
    mov al, [si]
    test al, al
    jz .end_marker                      ; 0x00 = end of directory
    cmp al, 0xE5
    je .next                            ; Deleted entry
    mov bl, [si + 11]                   ; Attributes
    cmp bl, 0x0F                        ; VFAT LFN entry -> skip
    je .next
    test bl, ATTR_VOLUME_ID
    jz .not_vol
    cmp byte [scanning_root], 1
    jne .next
    ; Capture root volume label
    push si
    push cx
    mov di, vol_label
    mov cx, 11
    rep movsb
    pop cx
    pop si
    jmp .next

.not_vol:
    ; Skip "." and ".."
    cmp byte [si], '.'
    jne .valid_entry
    cmp byte [si + 1], ' '
    je .next
    cmp byte [si + 1], '.'
    je .next

.valid_entry:
    mov ax, [si + 26]                   ; Start cluster
    test bl, ATTR_DIRECTORY
    jz .is_file

    ; Subdirectory
    inc dword [cnt_dirs]
    cmp ax, 2
    jb .next
    push ax
    call trace_chain
    pop ax
    ; Queue subdir cluster for traversal if space remains
    mov bx, [dir_sp]
    cmp bx, MAX_DIR_STACK
    jb .push_dir
    mov byte [dir_stack_ovf], 1
    jmp .next
.push_dir:
    shl bx, 1
    mov [dir_stack + bx], ax
    inc word [dir_sp]
    jmp .next

.is_file:
    mov edx, [si + 28]                  ; File size
    test bl, (ATTR_HIDDEN | ATTR_SYSTEM)
    jz .usr_f
    inc dword [cnt_hidden]
    add [bytes_hidden], edx
    jmp .tr_f
.usr_f:
    inc dword [cnt_files]
    add [bytes_files], edx
.tr_f:
    cmp ax, 2
    jb .next
    call trace_chain

.next:
    add si, 32
    dec cx
    jnz .e_lp
    jmp .done
.end_marker:
    mov byte [dir_end_flag], 1
.done:
    pop es
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; =============================================================================
; trace_chain: Walks FAT chain starting at AX, marks bitmap, detects errors
; =============================================================================
trace_chain:
    push ax
    push bx
    push cx
    push dx
    mov cx, 0                           ; Step guard against infinite loop
.lp:
    cmp ax, 2
    jb .out
    movzx edx, ax
    cmp edx, [max_cluster]
    ja .broken
    ; Check if already visited (cross-link or cycle!)
    push ax
    call bitmap_test
    pop ax
    jz .mark_ok
    inc dword [err_crosslink]
    jmp .out
.mark_ok:
    push ax
    call bitmap_set
    pop ax
    mov bx, ax                          ; Save previous cluster in BX
    call fat_get                        ; AX = FAT[bx]
    call is_eof_cluster
    jc .out
    test ax, ax
    jz .broken_fix
    movzx edx, ax
    cmp edx, [max_cluster]
    ja .broken_fix
    inc cx
    cmp cx, 65524
    jae .out
    jmp .lp

.broken_fix:
    inc dword [err_broken]
    cmp byte [opt_fix], 1
    jne .out
    mov ax, bx
    mov dx, 0xFFFF
    call fat_set
    mov byte [fat_dirty], 1
    jmp .out
.broken:
    inc dword [err_broken]
.out:
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; =============================================================================
; FAT16 / FAT12 Table Access & Bitmap Helpers
; =============================================================================
fat_get:
    ; In: AX = cluster -> Out: AX = entry value
    push bx
    push dx
    push es
    cmp byte [is_fat12], 1
    je .g12
    mov bx, [fat_seg]
    test ax, 0x8000
    jz .g16_lo
    add bx, 0x1000
.g16_lo:
    shl ax, 1
    mov es, bx
    mov bx, ax
    mov ax, [es:bx]
    pop es
    pop dx
    pop bx
    ret
.g12:
    mov dx, ax
    shr dx, 1
    mov bx, ax
    add bx, dx                          ; offset = c + c/2
    mov es, [fat_seg]
    mov dx, [es:bx]
    test ax, 1
    jz .g12_ev
    shr dx, 4
.g12_ev:
    and dx, 0x0FFF
    mov ax, dx
    pop es
    pop dx
    pop bx
    ret

fat_set:
    ; In: AX = cluster, DX = value
    push ax
    push bx
    push cx
    push es
    cmp byte [is_fat12], 1
    je .s12
    mov bx, [fat_seg]
    test ax, 0x8000
    jz .s16_lo
    add bx, 0x1000
.s16_lo:
    shl ax, 1
    mov es, bx
    mov bx, ax
    mov [es:bx], dx
    pop es
    pop cx
    pop bx
    pop ax
    ret
.s12:
    mov cx, ax
    mov bx, ax
    shr bx, 1
    add bx, ax
    mov es, [fat_seg]
    and dx, 0x0FFF
    test cx, 1
    jz .s12_ev
    shl dx, 4
    and word [es:bx], 0x000F
    or [es:bx], dx
    jmp .s12_out
.s12_ev:
    and word [es:bx], 0xF000
    or [es:bx], dx
.s12_out:
    pop es
    pop cx
    pop bx
    pop ax
    ret

is_eof_cluster:
    ; CF=1 if AX is EOF marker
    cmp byte [is_fat12], 1
    je .e12
    cmp ax, 0xFFF8
    jae .yes
    clc
    ret
.e12:
    cmp ax, 0x0FF8
    jae .yes
    clc
    ret
.yes:
    stc
    ret

is_bad_cluster:
    ; CF=1 if AX is BAD cluster marker
    cmp byte [is_fat12], 1
    je .b12
    cmp ax, 0xFFF7
    je .yes
    clc
    ret
.b12:
    cmp ax, 0x0FF7
    je .yes
    clc
    ret
.yes:
    stc
    ret

bitmap_test:
    ; In: AX = cluster -> ZF=1 if clear, ZF=0 if set
    push bx
    push cx
    mov cl, al
    and cl, 7
    mov bx, ax
    shr bx, 3
    mov al, 1
    shl al, cl
    test [bitmap_buf + bx], al
    pop cx
    pop bx
    ret

bitmap_set:
    push ax
    push bx
    push cx
    mov cl, al
    and cl, 7
    mov bx, ax
    shr bx, 3
    mov al, 1
    shl al, cl
    or [bitmap_buf + bx], al
    pop cx
    pop bx
    pop ax
    ret

write_fat_copy:
    ; Writes fat_seg (secs_per_fat sectors) starting at disk LBA EAX
    push eax
    push bx
    push ecx
    mov ecx, [secs_per_fat]
    mov bx, [fat_seg]
.wf_lp:
    push eax
    push bx
    push ecx
    push ds
    mov es, [dma_seg]
    mov ds, bx
    xor si, si
    xor di, di
    mov cx, 256
    rep movsw
    pop ds
    call write_sec_dma
    pop ecx
    pop bx
    pop eax
    inc eax
    add bx, 0x20
    dec ecx
    jnz .wf_lp
    pop ecx
    pop bx
    pop eax
    ret

; =============================================================================
; BIOS INT 13h Disk I/O (LBA Extensions with CHS Fallback)
; =============================================================================
probe_hdd_80:
    mov byte [has_lba], 0
    mov ah, 0x41
    mov bx, 0x55AA
    mov dl, [bios_drv]
    int 0x13
    jc .chs
    cmp bx, 0xAA55
    jne .chs
    test cx, 1
    jz .chs
    mov byte [has_lba], 1
.chs:
    mov ah, 0x08
    mov dl, [bios_drv]
    push es
    xor di, di
    mov es, di
    int 0x13
    pop es
    jc .def_g
    and cx, 0x003F
    jnz .s_ok
    mov cx, 63
.s_ok:
    mov [spt], cx
    movzx dx, dh
    inc dx
    mov [heads], dx
    clc
    ret
.def_g:
    mov word [spt], 63
    mov word [heads], 16
    clc
    ret

read_sec_dma:
    ; In: EAX = LBA -> reads 1 sector into [dma_seg:0000]
    mov byte [io_is_write], 0
    jmp do_sec_io
write_sec_dma:
    ; In: EAX = LBA -> writes 1 sector from [dma_seg:0000]
    mov byte [io_is_write], 1
do_sec_io:
    pushad
    push es
    mov bp, sp
    cmp byte [has_lba], 1
    jne .chs_io
    mov byte [dap + 0], 16
    mov byte [dap + 1], 0
    mov word [dap + 2], 1
    mov word [dap + 4], 0
    mov bx, [dma_seg]
    mov [dap + 6], bx
    mov [dap + 8], eax
    mov dword [dap + 12], 0
    mov si, dap
    mov dl, [bios_drv]
    mov ah, 0x42
    cmp byte [io_is_write], 0
    je .lba_go
    mov ah, 0x43
    xor al, al
.lba_go:
    int 0x13
    jnc .ok
    mov eax, [ss:bp + 30]
.chs_io:
    ; Convert LBA EAX -> CHS
    xor edx, edx
    movzx ebx, word [spt]
    div ebx
    inc dx
    mov cl, dl                          ; Sector (1..63)
    xor edx, edx
    movzx ebx, word [heads]
    div ebx
    cmp eax, 1024
    jae .fail
    mov dh, dl                          ; Head
    mov ch, al                          ; Cylinder low 8
    shl ah, 6
    or cl, ah                           ; Cylinder high 2
    mov es, [dma_seg]
    xor bx, bx
    mov dl, [bios_drv]
    mov ax, 0x0201
    cmp byte [io_is_write], 0
    je .chs_go
    mov ax, 0x0301
.chs_go:
    int 0x13
    jc .fail
.ok:
    pop es
    popad
    clc
    ret
.fail:
    pop es
    popad
    stc
    ret

; =============================================================================
; Formatting & Output Helpers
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

to_upper:
    cmp al, 'a'
    jb .u_r
    cmp al, 'z'
    ja .u_r
    sub al, 32
.u_r:
    ret

print_asciiz:
    push ax
    push dx
    push si
.lp:
    lodsb
    test al, al
    jz .r
    mov dl, al
    mov ah, 0x02
    int 0x21
    jmp .lp
.r:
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
.d:
    xor edx, edx
    div ebx
    add dl, '0'
    push dx
    inc cx
    test eax, eax
    jnz .d
.p:
    pop dx
    mov ah, 0x02
    int 0x21
    loop .p
    popad
    ret

print_u32_r12:
    ; Right-aligned 12-column decimal number
    pushad
    mov ebx, 10
    xor cx, cx
.d:
    xor edx, edx
    div ebx
    add dl, '0'
    push dx
    inc cx
    test eax, eax
    jnz .d
    mov ax, 12
    sub ax, cx
    jbe .p
    push cx
    mov cx, ax
.sp:
    mov dl, ' '
    mov ah, 0x02
    int 0x21
    loop .sp
    pop cx
.p:
    pop dx
    mov ah, 0x02
    int 0x21
    loop .p
    popad
    ret

; =============================================================================
; Data & BSS
; =============================================================================
msg_usage       db 'Checks a disk and displays a status report.', 13, 10, 13, 10
                db 'CHKDSK [drive:] [/F]', 13, 10, 13, 10
                db '  /F  Fixes errors on the disk (frees lost chains, syncs FATs).', 13, 10, '$'
msg_vol_hdr     db 'Volume $'
msg_no_errors   db 'CHKDSK found no filesystem errors.', 13, 10, 13, 10, '$'
msg_repaired    db 'CHKDSK repaired errors and updated FAT tables on disk.', 13, 10, 13, 10, '$'
msg_hint_f      db 'Errors found, F parameter not specified.', 13, 10
                db 'Run CHKDSK /F to fix filesystem errors.', 13, 10, 13, 10, '$'
msg_err_f2      db ' FAT2 sector mismatch(es) detected.', 13, 10, '$'
msg_err_xl      db ' cross-linked cluster(s) detected.', 13, 10, '$'
msg_err_brk     db ' broken cluster chain(s) detected.', 13, 10, '$'
msg_err_lost    db ' lost allocation unit(s) found.', 13, 10, '$'
msg_tot_disk    db ' bytes total disk space', 13, 10, '$'
msg_in          db ' bytes in $'
msg_hidden      db ' hidden files', 13, 10, '$'
msg_dirs        db ' directories', 13, 10, '$'
msg_files       db ' user files', 13, 10, '$'
msg_bad_sec     db ' bytes in bad sectors', 13, 10, '$'
msg_avail_disk  db ' bytes available on disk', 13, 10, '$'
msg_bpu         db ' bytes in each allocation unit', 13, 10, '$'
msg_tot_au      db ' total allocation units on disk', 13, 10, '$'
msg_avail_au    db ' available allocation units on disk', 13, 10, '$'
msg_tot_mem     db ' total bytes memory', 13, 10, '$'
msg_free_mem    db ' bytes free', 13, 10, '$'
msg_bad_drv     db 'CHKDSK: Unsupported drive (supports A: and C:).', 13, 10, '$'
msg_err_io      db 'CHKDSK: Disk read/write error.', 13, 10, '$'
msg_unfmt       db 'CHKDSK: Drive is not a valid FAT12/FAT16 volume.', 13, 10, '$'
msg_oom         db 'CHKDSK: Insufficient memory to load FAT table.', 13, 10, '$'

drv_letter      db 'C'
bios_drv        db 0x80
has_lba         db 0
is_fat12        db 0
opt_fix         db 0
fat_dirty       db 0
did_repair      db 0
dir_stack_ovf   db 0
scanning_root   db 0
dir_end_flag    db 0
io_is_write     db 0
num_fats        db 2
spt             dw 63
heads           dw 16
dma_seg         dw 0
fat_seg         dw 0
dir_sp          dw 0

vbr_lba         dd 0
sec_per_clus    dd 0
bytes_per_clus  dd 0
reserved_secs   dd 0
root_entries    dd 0
secs_per_fat    dd 0
total_secs      dd 0
fat1_lba        dd 0
fat2_lba        dd 0
root_lba        dd 0
root_secs       dd 0
data_lba        dd 0
total_clusters  dd 0
max_cluster     dd 0

cnt_dirs        dd 0
cnt_files       dd 0
cnt_hidden      dd 0
bytes_files     dd 0
bytes_hidden    dd 0
free_clusters   dd 0
bad_clusters    dd 0
lost_clusters   dd 0
err_fat_mismatch dd 0
err_crosslink   dd 0
err_broken      dd 0

vol_label       times 12 db 0
dap             times 16 db 0

section .bss
vbr_buf         resb 512
dir_sec_buf     resb 512
dir_stack       resw MAX_DIR_STACK
bitmap_buf      resb 8192
dma_raw         resb 1024
chkdsk_stack    resb 1024
chkdsk_stack_top:
