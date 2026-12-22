; =============================================================================
; JLITDOS Compact FAT16 Boot Sector (VBR) - 512 bytes
; src/boot/boot16.asm
; Works on both Partitioned Hard Disks (DL=80h, HiddenSectors>0) and Floppies,
; loading JLITKERN.SYS across arbitrary 64 KB segment boundaries to 0700:0000.
; =============================================================================

[BITS 16]
[ORG 0x7C00]

%include "dos_defs.inc"

%define VAR_ROOT_LBA        0x7A00  ; dword
%define VAR_DATA_LBA        0x7A04  ; dword
%define VAR_LOAD_SEG        0x7A08  ; word
%define VAR_CACHED_FAT      0x7A0A  ; word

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
    sti
    cld

    mov [drive_num], dl
    test dl, 0x80
    jz .geom_ok
    mov ah, 0x08
    int 0x13
    jc .geom_ok
    push ds
    pop es
    and cx, 0x003F
    jz .geom_ok
    mov [secs_per_track], cx
    movzx ax, dh
    inc ax
    mov [num_heads], ax

.geom_ok:
    mov si, msg_boot
    call print_str

    ; root_lba = hidden_secs + reserved_secs + num_fats * secs_per_fat
    movzx eax, word [secs_per_fat]
    movzx ecx, byte [num_fats]
    mul ecx
    movzx ecx, word [reserved_secs]
    add eax, ecx
    add eax, [hidden_secs]
    mov [VAR_ROOT_LBA], eax

    mov cx, [root_entries]
    add cx, 15
    shr cx, 4                   ; CX = root dir sectors
    movzx edx, cx
    add edx, eax
    mov [VAR_DATA_LBA], edx

.root_loop:
    push cx
    xor bx, bx
    mov es, bx
    mov bx, 0x0500
    call read_sec
    pop cx

    mov di, 0x0500
    mov dx, 16
.ent_loop:
    cmp byte [di], 0
    jne .chk_name
    jmp boot_err
.chk_name:
    push di
    push cx
    mov si, kern_filename
    mov cx, 11
    repe cmpsb
    pop cx
    pop di
    je .found
    add di, 32
    dec dx
    jnz .ent_loop

    inc eax
    loop .root_loop
    jmp boot_err

.found:
    mov bp, [di + 26]           ; BP = current FAT16 cluster
    mov word [VAR_LOAD_SEG], KERNEL_LOAD_SEG
    mov word [VAR_CACHED_FAT], 0xFFFF

.clus_loop:
    cmp bp, 2
    jb boot_err
    cmp bp, 0xFFF8
    jae .launch

    movzx eax, bp
    sub ax, 2
    movzx ecx, byte [sec_per_clus]
    mul ecx
    add eax, [VAR_DATA_LBA]

    movzx cx, byte [sec_per_clus]
.sec_loop:
    push cx
    mov es, [VAR_LOAD_SEG]
    xor bx, bx
    call read_sec
    add word [VAR_LOAD_SEG], 0x0020
    inc eax
    pop cx
    loop .sec_loop

    ; Read FAT16 entry for cluster BP
    mov ax, bp
    shr ax, 8
    cmp ax, [VAR_CACHED_FAT]
    je .fat_hit
    mov [VAR_CACHED_FAT], ax
    movzx eax, ax
    movzx edx, word [reserved_secs]
    add eax, edx
    add eax, [hidden_secs]
    xor bx, bx
    mov es, bx
    mov bx, 0x0500
    call read_sec
.fat_hit:
    mov bx, bp
    and bx, 0x00FF
    shl bx, 1
    mov bp, [0x0500 + bx]
    jmp short .clus_loop

.launch:
    mov dl, [drive_num]
    mov eax, [hidden_secs]
    mov si, 0x7C00
    jmp KERNEL_LOAD_SEG:0x0000

boot_err:
    mov si, msg_err
    call print_str
    xor ax, ax
    int 0x16
    int 0x19

; read_sec: Reads 1 sector at LBA=EAX into ES:BX (preserves EAX)
read_sec:
    push eax
    push bx
    xor edx, edx
    movzx ecx, word [secs_per_track]
    div ecx
    inc dl
    mov cl, dl
    xor edx, edx
    movzx ebx, word [num_heads]
    div ebx
    mov dh, dl
    mov ch, al
    shl ah, 6
    or cl, ah
    pop bx
    mov ax, 0x0201
    mov dl, [drive_num]
    int 0x13
    jc boot_err
    pop eax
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
