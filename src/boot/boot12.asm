; =============================================================================
; JLITDOS 1.44 MB 3.5" Floppy FAT12 Boot Sector (VBR) - 512 bytes
; src/boot/boot12.asm
;
; Boots from A: (DL=0x00, or El Torito CD-ROM 1.44 MB floppy emulation),
; loads all 9 FAT12 sectors into 0000:0800, scans the 224-entry Root Directory
; for JLITKERN.SYS, loads JLITKERN.SYS across 64 KB boundaries to 1000:0000,
; and jumps to 1000:0000 with DL = BIOS boot drive, EAX = 0 (hidden_secs).
; =============================================================================

[BITS 16]
[ORG 0x7C00]

%include "dos_defs.inc"

%define VAR_LOAD_SEG        0x7A00  ; word

jmp short boot_start
nop

oem_name            db 'MSDOS5.0'
bytes_per_sec       dw 512
sec_per_clus        db 1
reserved_secs       dw 1
num_fats            db 2
root_entries        dw 224          ; 14 sectors (19..32)
total_secs_16       dw 2880         ; 1.44 MB (80 * 2 * 18)
media_desc          db 0xF0
secs_per_fat        dw 9            ; 9 sectors/FAT (1..9, 10..18)
secs_per_track      dw 18
num_heads           dw 2
hidden_secs         dd 0
total_secs_32       dd 0
drive_num           db 0x00
reserved_nt         db 0
ext_boot_sig        db 0x29
vol_serial          dd 0x62201440
vol_label           db 'JLITSETUP  '
fs_type             db 'FAT12   '

; Fixed 1.44 MB layout constants computed from BPB:
; FAT1 LBA = 1 (9 sectors -> loaded at 0000:0800..19FF)
; Root Dir LBA = 1 + 2*9 = 19 (14 sectors)
; Data Area LBA = 19 + 14 = 33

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
    mov si, msg_boot
    call print_str

    ; 1. Load entire 9-sector FAT12 table (LBA 1..9) into 0000:0800
    mov ax, 1
    mov bx, 0x0800
    mov cx, [secs_per_fat]
.load_fat:
    push cx
    call read_sec_16
    add bx, 512
    inc ax
    pop cx
    loop .load_fat

    ; 2. Scan Root Directory (LBA 19..32, 14 sectors) at 0000:0500 for JLITKERNSYS
    mov ax, 19
    mov cx, 14
.root_lp:
    push cx
    mov bx, 0x0500
    call read_sec_16
    pop cx

    mov di, 0x0500
    mov dx, 16
.ent_lp:
    cmp byte [di], 0
    je boot_err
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
    jnz .ent_lp

    inc ax
    loop .root_lp
    jmp short boot_err

.found:
    mov bp, [di + 26]           ; Starting FAT12 cluster
    mov word [VAR_LOAD_SEG], KERNEL_LOAD_SEG

.clus_lp:
    cmp bp, 2
    jb boot_err
    cmp bp, 0x0FF8
    jae .launch

    ; LBA = 33 + (bp - 2) * 1
    mov ax, bp
    add ax, 31                  ; 33 - 2 = 31
    push es
    mov es, [VAR_LOAD_SEG]
    xor bx, bx
    call read_sec_16
    pop es
    add word [VAR_LOAD_SEG], 0x0020

    ; Decode next 12-bit FAT12 entry from 0000:0800
    mov bx, bp
    shr bx, 1
    add bx, bp                  ; bx = bp * 3 / 2
    mov ax, [0x0800 + bx]
    test bp, 1
    jz .even_c
    shr ax, 4
    jmp short .next_c
.even_c:
    and ax, 0x0FFF
.next_c:
    mov bp, ax
    jmp short .clus_lp

.launch:
    mov dl, [drive_num]
    xor eax, eax
    mov si, 0x7C00
    jmp KERNEL_LOAD_SEG:0x0000

boot_err:
    mov si, msg_err
    call print_str
    xor ax, ax
    int 0x16
    int 0x19

; read_sec_16: Reads 1 sector at LBA=AX into ES:BX (preserves AX, BX)
read_sec_16:
    push ax
    push bx
    push cx
    push dx
    xor dx, dx
    div word [secs_per_track]   ; AX = track, DX = sector - 1
    inc dl
    mov cl, dl                  ; CL = sector (1..18)
    xor dx, dx
    div word [num_heads]        ; AX = cylinder, DX = head
    mov dh, dl                  ; DH = head (0..1)
    mov ch, al                  ; CH = cylinder (0..79)
    mov di, 3                   ; 3 floppy retry attempts
.retry:
    mov ax, 0x0201
    mov dl, [drive_num]
    int 0x13
    jnc .ok
    xor ax, ax
    int 0x13
    dec di
    jnz .retry
    jmp short boot_err
.ok:
    pop dx
    pop cx
    pop bx
    pop ax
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
msg_boot        db 13, 10, 'JLITDOS 6.22 Setup', 13, 10, 0
msg_err         db 'Floppy Err', 0

times 510 - ($ - $$) db 0
dw 0xAA55
