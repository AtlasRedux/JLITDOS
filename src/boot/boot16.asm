; =============================================================================
; JLITDOS Compact FAT16 Boot Sector (VBR) - 512 bytes
; src/boot/boot16.asm
; Works on both Partitioned Hard Disks (DL=80h, LBA + CHS fallback) and Floppies,
; loading JLITKERN.SYS across arbitrary 64 KB segment boundaries to 1000:0000.
; =============================================================================

[BITS 16]
[ORG 0x7C00]

%include "dos_defs.inc"

%define VAR_FAT_LBA         bp - 16 ; dword (0x7BF0)
%define VAR_DATA_LBA        bp - 12 ; dword (0x7BF4)
%define VAR_LOAD_SEG        bp - 8  ; word  (0x7BF8)
%define VAR_CACHED_FAT      bp - 6  ; word  (0x7BFA)
%define B(sym)              bp + ((sym) - $$)

jmp short boot_start
nop

oem_name            db 'MSDOS5.0'
bytes_per_sec       dw 512
sec_per_clus        db 4
reserved_secs       dw 1
num_fats            db 2
root_entries        dw 512
total_secs_16       dw 0
media_desc          db 0xF8
secs_per_fat        dw 64
secs_per_track      dw 63
num_heads           dw 16
hidden_secs         dd 0
total_secs_32       dd 65536
drive_num           db 0x80
reserved_nt         db 0
ext_boot_sig        db 0x29
vol_serial          dd 0x19940622
vol_label           db 'JLITDOS622 '
fs_type             db 'FAT16   '

boot_start:
    cli
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov sp, 0x7A00
    mov bp, 0x7C00
    sti
    cld

    mov [B(drive_num)], dl
    mov [B(reserved_nt)], al    ; Reuse BPB reserved_nt byte as has_lba flag (0/1)
    test dl, 0x80
    jz .geom_ok
    mov ah, 0x41
    mov bx, 0x55AA
    int 0x13
    jc .chk_chs_geom
    cmp bx, 0xAA55
    jne .chk_chs_geom
    and cl, 1
    mov [B(reserved_nt)], cl
.chk_chs_geom:
    mov dl, [B(drive_num)]
    mov ah, 0x08
    int 0x13
    jc .geom_ok
    and cx, 0x003F
    jz .geom_ok
    mov [B(secs_per_track)], cx
    movzx ax, dh
    inc ax
    mov [B(num_heads)], ax

.geom_ok:
    mov si, msg_boot
    call print_str

    ; fat_lba = hidden_secs + reserved_secs; root_lba = fat_lba + num_fats * secs_per_fat
    movzx eax, word [B(reserved_secs)]
    add eax, [B(hidden_secs)]
    mov [VAR_FAT_LBA], eax

    mov al, [B(num_fats)]
    cbw
    mul word [B(secs_per_fat)]
    push dx
    push ax
    pop eax
    add eax, [VAR_FAT_LBA]

    mov cx, [B(root_entries)]
    add cx, 15
    shr cx, 4                   ; CX = root dir sectors
    movzx edx, cx
    add edx, eax
    mov [VAR_DATA_LBA], edx

.root_loop:
    call read_sec_0500

    mov di, 0x0500
    mov dx, 16
.ent_loop:
    cmp byte [di], 0
    je .boot_err
    cmp byte [di], 0xE5
    je .ent_next
    test byte [di + 11], 0x18   ; Skip directories & volume labels
    jnz .ent_next
    push di
    push cx
    mov si, kern_filename
    mov cx, 11
    repe cmpsb
    pop cx
    pop di
    je .found
.ent_next:
    add di, 32
    dec dx
    jnz .ent_loop

    inc eax
    loop .root_loop

.boot_err:
    mov si, msg_err
    call print_str
    xor ax, ax
    int 0x16
    int 0x19

.found:
    mov si, [di + 26]           ; SI = current FAT16 cluster
    mov word [VAR_LOAD_SEG], KERNEL_LOAD_SEG
    mov word [VAR_CACHED_FAT], 0xFFFF

.clus_loop:
    cmp si, 2
    jb .boot_err
    cmp si, 0xFFF8
    jae .launch

    lea ax, [si - 2]
    movzx cx, byte [B(sec_per_clus)]
    mul cx
    push dx
    push ax
    pop eax
    add eax, [VAR_DATA_LBA]

.sec_loop:
    mov es, [VAR_LOAD_SEG]
    xor bx, bx
    call read_sec
    add word [VAR_LOAD_SEG], 0x0020
    inc eax
    loop .sec_loop

    ; Read FAT16 entry for cluster SI
    mov ax, si
    shr ax, 8
    cmp ax, [VAR_CACHED_FAT]
    je .fat_hit
    mov [VAR_CACHED_FAT], ax
    movzx eax, ax
    add eax, [VAR_FAT_LBA]
    call read_sec_0500
.fat_hit:
    mov bx, si
    and bx, 0x00FF
    shl bx, 1
    mov si, [0x0500 + bx]
    jmp short .clus_loop

.launch:
    mov dl, [B(drive_num)]
    mov eax, [B(hidden_secs)]
    mov si, bp
    jmp KERNEL_LOAD_SEG:0x0000

read_sec_0500:
    xor bx, bx
    mov es, bx
    mov bh, 0x05

; read_sec: Reads 1 sector at LBA=EAX into ES:BX (preserves all regs)
read_sec:
    pushad
    cmp byte [B(reserved_nt)], 0
    je .chs
    push dword 0
    push eax
    push es
    push bx
    push word 1
    push word 0x0010
    mov si, sp
    mov ah, 0x42
    mov dl, [B(drive_num)]
    int 0x13
    add sp, 16
    jnc .ok
.chs:
    mov di, sp
    mov ax, [di + 28]
    mov dx, [di + 30]
    cmp dx, [B(secs_per_track)]
    jae boot_start.boot_err
    div word [B(secs_per_track)]
    inc dx
    mov cx, dx
    xor dx, dx
    div word [B(num_heads)]
    test ah, 0xFC               ; Cylinder >= 1024 cannot use CHS
    jnz boot_start.boot_err
    mov dh, dl
    mov ch, al
    shl ah, 6
    or cl, ah
    mov bx, [di + 16]
    mov ax, 0x0201
    mov dl, [B(drive_num)]
    int 0x13
    jc boot_start.boot_err
.ok:
    popad
    ret

print_str:
    lodsb
    or al, al
    jz .ret
    mov ah, 0x0E
    mov bx, 7
    int 0x10
    jmp short print_str
.ret:
    ret

kern_filename   db 'JLITKERNSYS'
msg_boot        db 13, 10, 'JLITDOS 6.22', 13, 10, 0
msg_err         db 'Disk Err', 0

times 510 - ($ - $$) db 0
dw 0xAA55
