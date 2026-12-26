; =============================================================================
; JLITDOS 6.22 SYS.COM - Standalone Boot Sector & System File Transfer Utility
; src/installer/sys.asm
;
; Usage:
;   SYS C:   (or SYS A:)
;
; Actions:
;   1. Reads target drive's existing FAT16/FAT12 Volume Boot Record (preserving
;      its exact BPB geometry, cluster size, FAT layout, and serial/label).
;   2. Overlays JLITDOS boot code from BOOT16.BIN (for C:) or BOOT12.BIN (for A:)
;      and writes the bootable VBR back to disk.
;   3. Transfers JLITKERN.SYS (+S +R attributes) and COMMAND.COM to target root!
; =============================================================================

[BITS 16]
[ORG 0x0100]

%include "dos_defs.inc"

start:
    cld
    mov ax, cs
    dec ax
    mov es, ax
    mov bx, sys_stack_top
    add bx, 15
    shr bx, 4
    cmp [es:MCB_SIZE], bx
    jae .mcb_ok
    mov ax, cs
    mov ds, ax
    mov dx, msg_err_oom
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C08
    int 0x21
.mcb_ok:
    mov ax, cs
    mov ds, ax
    mov es, ax
    mov sp, sys_stack_top

    ; Compute 512-byte physically-aligned DMA segment for BIOS INT 13h
    movzx eax, ax
    shl eax, 4
    add eax, dma_raw + 511
    and eax, 0xFFFFFE00
    shr eax, 4
    mov [dma_seg], ax

    ; Record current/boot drive letter
    mov ah, 0x19
    int 0x21
    add al, 'A'
    mov [src_drv], al

    ; Parse target drive from PSP command tail 0x0081
    mov si, 0x0081
    movzx cx, byte [0x0080]
    jcxz .usage
.skip_sp:
    mov al, [si]
    cmp al, ' '
    je .adv
    cmp al, 9
    je .adv
    jmp .chk_arg
.adv:
    inc si
    loop .skip_sp
    jmp .usage

.chk_arg:
    cmp al, '/'
    je .usage
    cmp cx, 2
    jb .usage
    cmp byte [si + 1], ':'
    jne .usage
    and al, 0xDF
    mov [dst_drv], al

    cmp al, 'C'
    je .do_sys_c
    cmp al, 'A'
    je .do_sys_a
    mov dx, msg_bad_drv
    jmp .print_err

.usage:
    mov dx, msg_usage
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C01
    int 0x21

; --- SYS A: (1.44 MB FAT12 Floppy at BIOS 0x00, LBA 0) ---
.do_sys_a:
    mov byte [bios_drv], 0x00
    mov byte [has_lba], 0
    mov word [spt], 18
    mov word [heads], 2
    mov dword [vbr_lba], 0

    ; Read existing VBR at LBA 0 into existing_vbr
    xor eax, eax
    call read_sec_dma
    jc near .err_io
    call copy_dma_to_existing
    cmp word [existing_vbr + 0x0B], 512
    jne near .err_unfmt

    ; Load BOOT12.BIN template into template_vbr
    mov bx, cand_boot12
    call load_template_candidates
    jc near .err_no_tpl

    mov byte [existing_vbr + 0x24], 0x00
    jmp .merge_and_write_vbr

; --- SYS C: (Fixed Disk 0x80 MBR -> Active FAT16 Partition VBR) ---
.do_sys_c:
    mov byte [bios_drv], 0x80
    call probe_hdd_80
    jc near .err_io

    ; Read MBR at LBA 0 and locate FAT16 partition entry
    xor eax, eax
    call read_sec_dma
    jc near .err_io
    mov es, [dma_seg]
    cmp word [es:510], 0xAA55
    jne near .err_unfmt

    mov si, 0x01BE
    xor di, di                  ; Fallback first FAT16 partition entry
    mov cx, 4
.pt_scan:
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
    loop .pt_scan
    test di, di
    jz .err_unfmt
    mov si, di

.pt_ok:
    mov eax, [es:si + 8]
    test eax, eax
    jz near .err_unfmt
    mov [vbr_lba], eax

    ; Read existing partition VBR into existing_vbr
    call read_sec_dma
    jc near .err_io
    call copy_dma_to_existing
    cmp word [existing_vbr + 0x0B], 512
    jne near .err_unfmt
    cmp byte [existing_vbr + 0x0D], 0
    je near .err_unfmt

    ; Load BOOT16.BIN template
    mov bx, cand_boot16
    call load_template_candidates
    jc near .err_no_tpl

    mov eax, [vbr_lba]
    mov [existing_vbr + 0x1C], eax
    mov byte [existing_vbr + 0x24], 0x80

.merge_and_write_vbr:
    ; Preserve existing BPB onto template_vbr!
    ; Copy full Extended BPB (0x0B..0x3D) only when EBPB signature 0x29 is present;
    ; otherwise copy standard DOS 3.x BPB (0x0B..0x23) so boot code isn't copied into EBPB!
    push cs
    pop es
    mov si, existing_vbr + 0x0B
    mov di, template_vbr + 0x0B
    mov cx, (0x24 - 0x0B)
    cmp byte [existing_vbr + 0x26], 0x29
    jne .cp_bpb
    mov cx, (0x3E - 0x0B)
.cp_bpb:
    rep movsb
    mov al, [bios_drv]
    mov [template_vbr + 0x24], al
    mov word [template_vbr + 510], 0xAA55

    ; Copy merged template_vbr into [dma_seg:0000] and write to [vbr_lba]
    mov es, [dma_seg]
    mov si, template_vbr
    xor di, di
    mov cx, 256
    rep movsw

    mov eax, [vbr_lba]
    call write_sec_dma
    jc .err_io

    ; Trigger Disk Reset so kernel mounts/refreshes target drive
    mov ah, 0x0D
    int 0x21

    ; Copy JLITKERN.SYS -> <dst>:\JLITKERN.SYS
    mov bx, cand_kern
    mov si, fn_kern
    call transfer_sys_file
    jc .err_copy

    ; Stamp +S +R attributes on <dst>:\JLITKERN.SYS
    mov dx, dst_file_buf
    mov ax, 0x4301
    mov cx, (ATTR_SYSTEM | ATTR_READONLY)
    int 0x21

    ; Copy COMMAND.COM -> <dst>:\COMMAND.COM
    mov bx, cand_cmd
    mov si, fn_cmd
    call transfer_sys_file
    jc .err_copy

    mov ah, 0x0D
    int 0x21

    mov dx, msg_ok
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C00
    int 0x21

.err_io:
    mov dx, msg_err_io
    jmp .print_err
.err_unfmt:
    mov dx, msg_err_unfmt
    jmp .print_err
.err_no_tpl:
    mov dx, msg_err_tpl
    jmp .print_err
.err_copy:
    mov dx, msg_err_cpy
.print_err:
    push cs
    pop ds
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C01
    int 0x21

; --- Helpers ---
copy_dma_to_existing:
    push ds
    push es
    mov ds, [dma_seg]
    xor si, si
    push cs
    pop es
    mov di, existing_vbr
    mov cx, 256
    rep movsw
    pop es
    pop ds
    ret

load_template_candidates:
    ; BX = array of candidate path pointers (0-terminated)
.lp:
    mov dx, [bx]
    test dx, dx
    jz .fail
    ; Patch leading '?' placeholder with [src_drv] if present
    mov si, dx
    cmp byte [si], '?'
    jne .try_open
    mov al, [src_drv]
    mov [si], al
.try_open:
    mov ax, 0x3D00
    int 0x21
    jnc .opened
    add bx, 2
    jmp .lp
.opened:
    mov bx, ax
    mov dx, template_vbr
    mov cx, 512
    mov ah, 0x3F
    int 0x21
    pushf
    push ax
    mov ah, 0x3E
    int 0x21
    pop ax
    popf
    jc .fail
    cmp ax, 512
    jne .fail
    clc
    ret
.fail:
    stc
    ret

transfer_sys_file:
    ; BX = source candidate list, SI = target root filename ("JLITKERN.SYS")
    mov [target_fn_ptr], si
    ; Build "<dst_drv>:\<SI>" in dst_file_buf
    push cs
    pop es
    mov di, dst_file_buf
    mov al, [dst_drv]
    mov [di], al
    mov word [di + 1], ':\'
    add di, 3
.cp_fn:
    lodsb
    stosb
    test al, al
    jnz .cp_fn

.find_src:
    mov dx, [bx]
    test dx, dx
    jz .fail
    mov si, dx
    cmp byte [si], '?'
    jne .open_s
    mov al, [src_drv]
    mov [si], al
.open_s:
    ; Never copy a file onto itself (e.g. SYS C: while src_drv=='C' -> C:\JLITKERN.SYS)!
    push si
    mov di, dst_file_buf
.cmp_self:
    mov al, [si]
    mov ah, [di]
    cmp al, 'a'
    jb .u1
    cmp al, 'z'
    ja .u1
    sub al, 32
.u1:
    cmp ah, 'a'
    jb .u2
    cmp ah, 'z'
    ja .u2
    sub ah, 32
.u2:
    cmp al, ah
    jne .not_self
    test al, al
    jz .is_self
    inc si
    inc di
    jmp .cmp_self
.is_self:
    pop si
    mov ax, 0x4300
    int 0x21
    jnc .self_ok
    add bx, 2
    jmp .find_src
.self_ok:
    clc
    ret
.not_self:
    pop si
    mov ax, 0x3D00
    int 0x21
    jnc .got_src
    add bx, 2
    jmp .find_src

.got_src:
    mov [in_h], ax
    ; Clear existing read-only/system attr on destination if already present
    mov dx, dst_file_buf
    mov ax, 0x4301
    xor cx, cx
    int 0x21

    mov dx, dst_file_buf
    xor cx, cx
    mov ah, 0x3C
    int 0x21
    jc .cls_in_fail
    mov [out_h], ax

.rd_lp:
    mov bx, [in_h]
    mov dx, copy_chunk
    mov cx, 4096
    mov ah, 0x3F
    int 0x21
    jc .cls_both_fail
    test ax, ax
    jz .done_ok
    mov cx, ax
    mov bx, [out_h]
    mov dx, copy_chunk
    mov ah, 0x40
    int 0x21
    jc .cls_both_fail
    cmp ax, cx
    jne .cls_both_fail
    jmp .rd_lp

.done_ok:
    mov bx, [out_h]
    mov ah, 0x3E
    int 0x21
    mov bx, [in_h]
    mov ah, 0x3E
    int 0x21
    clc
    ret

.cls_both_fail:
    mov bx, [out_h]
    mov ah, 0x3E
    int 0x21
.cls_in_fail:
    mov bx, [in_h]
    mov ah, 0x3E
    int 0x21
.fail:
    stc
    ret

probe_hdd_80:
    mov byte [has_lba], 0
    push es
    mov ah, 0x08
    mov dl, 0x80
    int 0x13
    pop es
    jc .err
    test dl, dl
    jz .err
    and cx, 0x003F
    jz .err
    mov [spt], cx
    movzx ax, dh
    inc ax
    mov [heads], ax

    mov ah, 0x41
    mov bx, 0x55AA
    mov dl, 0x80
    int 0x13
    jc .ok
    cmp bx, 0xAA55
    jne .ok
    test cx, 1
    jz .ok
    mov byte [has_lba], 1
.ok:
    clc
    ret
.err:
    stc
    ret

read_sec_dma:
    pushad
    push es
    mov bp, sp
    cmp byte [has_lba], 1
    jne .chs
    mov word [dap + 0], 0x0010
    mov word [dap + 2], 1
    mov word [dap + 4], 0
    mov cx, [dma_seg]
    mov [dap + 6], cx
    mov [dap + 8], eax
    mov dword [dap + 12], 0
    mov si, dap
    mov ah, 0x42
    mov dl, [bios_drv]
    int 0x13
    jnc .ok
    mov eax, [ss:bp + 30]
.chs:
    xor edx, edx
    movzx ecx, word [spt]
    div ecx
    inc dl
    mov cl, dl
    xor edx, edx
    movzx ebx, word [heads]
    div ebx
    cmp eax, 1024
    jae .err
    mov dh, dl
    mov ch, al
    shl ah, 6
    or cl, ah
    mov dl, [bios_drv]
    mov es, [dma_seg]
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

write_sec_dma:
    pushad
    push es
    mov bp, sp
    cmp byte [has_lba], 1
    jne .chs
    mov word [dap + 0], 0x0010
    mov word [dap + 2], 1
    mov word [dap + 4], 0
    mov cx, [dma_seg]
    mov [dap + 6], cx
    mov [dap + 8], eax
    mov dword [dap + 12], 0
    mov si, dap
    mov ah, 0x43
    xor al, al
    mov dl, [bios_drv]
    int 0x13
    jnc .ok
    mov eax, [ss:bp + 30]
.chs:
    xor edx, edx
    movzx ecx, word [spt]
    div ecx
    inc dl
    mov cl, dl
    xor edx, edx
    movzx ebx, word [heads]
    div ebx
    cmp eax, 1024
    jae .err
    mov dh, dl
    mov ch, al
    shl ah, 6
    or cl, ah
    mov dl, [bios_drv]
    mov es, [dma_seg]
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

; --- Strings & Candidate Paths ---
msg_usage       db 'Transfers JLITDOS 6.22 boot sector and system files to a formatted drive.', 13, 10
                db 'Usage: SYS C:  (or SYS A:)', 13, 10, '$'
msg_bad_drv     db 'Invalid target drive (specify A: or C:).', 13, 10, '$'
msg_err_io      db 'Disk I/O error reading or writing target boot sector.', 13, 10, '$'
msg_err_unfmt   db 'Target drive does not contain a formatted FAT16/FAT12 partition.', 13, 10, '$'
msg_err_tpl     db 'Cannot find BOOT16.BIN / BOOT12.BIN in \INSTALL\.', 13, 10, '$'
msg_err_cpy     db 'Unable to copy JLITKERN.SYS or COMMAND.COM to target drive.', 13, 10, '$'
msg_err_oom     db 'Insufficient memory to run SYS.', 13, 10, '$'
msg_ok          db 'System transferred', 13, 10, '$'

p_b16_1         db '?:\INSTALL\BOOT16.BIN', 0
p_b16_2         db 'A:\INSTALL\BOOT16.BIN', 0
p_b16_3         db 'C:\INSTALL\BOOT16.BIN', 0
cand_boot16     dw p_b16_1, p_b16_2, p_b16_3, 0

p_b12_1         db '?:\INSTALL\BOOT12.BIN', 0
p_b12_2         db 'A:\INSTALL\BOOT12.BIN', 0
p_b12_3         db 'C:\INSTALL\BOOT12.BIN', 0
cand_boot12     dw p_b12_1, p_b12_2, p_b12_3, 0

p_krn_1         db '?:\JLITKERN.SYS', 0
p_krn_2         db 'A:\JLITKERN.SYS', 0
p_krn_3         db 'C:\JLITKERN.SYS', 0
cand_kern       dw p_krn_1, p_krn_2, p_krn_3, 0

p_cmd_1         db '?:\COMMAND.COM', 0
p_cmd_2         db 'A:\COMMAND.COM', 0
p_cmd_3         db 'C:\COMMAND.COM', 0
cand_cmd        dw p_cmd_1, p_cmd_2, p_cmd_3, 0

fn_kern         db 'JLITKERN.SYS', 0
fn_cmd          db 'COMMAND.COM', 0

src_drv         db 'A'
dst_drv         db 'C'
bios_drv        db 0x80
has_lba         db 0
spt             dw 63
heads           dw 16
dma_seg         dw 0
in_h            dw 0
out_h           dw 0
target_fn_ptr   dw 0
vbr_lba         dd 0
dap             times 16 db 0
dst_file_buf    times 32 db 0

existing_vbr    times 512 db 0
template_vbr    times 512 db 0

section .bss
alignb 16
dma_raw         resb 1024
copy_chunk      resb 4096
sys_stack       resb 512
sys_stack_top:
