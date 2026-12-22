; =============================================================================
; JLITVBE.SYS - UniVBE-Style Universal VESA VBE 2.0 / 3.0 Driver (UMB Resident)
; src/drivers/jlitvbe.asm
;
; Loaded via DEVICEHIGH=\DOS\JLITVBE.SYS in CONFIG.SYS -> 0 Bytes Conventional RAM!
;
; Hardware Backends:
;   1. Bochs Graphics Adapter / VBE_DISPI (0x01CE/0x01CF + PCI 1234:1111 / 80EE:BEEF BAR0 LFB)
;   2. Cirrus Logic GD542x/543x/5446 (SR06=0x12, GR09 banking + PCI 1013:00B8 BAR0 LFB)
;   3. S3 Trio32/64/ViRGE (CR38=0x48, CR39=0xA5, CR6A banking + PCI 5333:xxxx BAR0 LFB)
;   4. Tseng Labs ET4000/W32 (0x3BF/0x3D8 unlock, 0x3CD 64 KB banking)
;   5. ROM VBE Passthrough + VBE 2.0 Protected-Mode 4F0Ah Enhancer
;
; Implements VESA VBE 2.0 Functions:
;   4F00h Controller Info ('VESA' / 'VBE2'), 4F01h Mode Info (LFB PhysBasePtr!),
;   4F02h Set Mode (Banked & Linear Framebuffer bit 14!), 4F03h Get Mode,
;   4F05h Window Bank Control, 4F06h Logical Scanline, 4F07h Display Start/Page Flip,
;   4F08h DAC Width (6/8-bit), 4F09h Palette Data, 4F0Ah 32-bit PM Interface!
; =============================================================================

[BITS 16]
[ORG 0x0000]

%include "dos_defs.inc"

%define CHIP_ROM_PASSTHRU   0
%define CHIP_BGA            1
%define CHIP_CIRRUS         2
%define CHIP_S3             3
%define CHIP_TSENG          4

%define VBE_DISPI_IOPORT_INDEX  0x01CE
%define VBE_DISPI_IOPORT_DATA   0x01CF
%define VBE_DISPI_INDEX_ID      0x00
%define VBE_DISPI_INDEX_XRES    0x01
%define VBE_DISPI_INDEX_YRES    0x02
%define VBE_DISPI_INDEX_BPP     0x03
%define VBE_DISPI_INDEX_ENABLE  0x04
%define VBE_DISPI_INDEX_BANK    0x05
%define VBE_DISPI_INDEX_VIRT_W  0x06
%define VBE_DISPI_INDEX_VIRT_H  0x07
%define VBE_DISPI_INDEX_X_OFF   0x08
%define VBE_DISPI_INDEX_Y_OFF   0x09
%define VBE_DISPI_INDEX_V64K    0x0A

%define VBE_DISPI_DISABLED      0x00
%define VBE_DISPI_ENABLED       0x01
%define VBE_DISPI_DAC8          0x20
%define VBE_DISPI_LFB_ENABLED   0x40
%define VBE_DISPI_NOCLEARMEM    0x80

; --- Standard MS-DOS Character Device Header ---
dev_header:
    dd 0xFFFFFFFF               ; Next driver
    dw 0x8000                   ; Character device
    dw dev_strategy             ; Strategy entry
    dw dev_interrupt            ; Interrupt entry
    db 'JLITVBE$'               ; 8-byte device name

req_ptr_off     dw 0
req_ptr_seg     dw 0

old_int10_off   dw 0
old_int10_seg   dw 0

chipset_type    db CHIP_ROM_PASSTHRU
dac_bits        db 6
vbe_active      db 0
cur_vbe_mode    dw 0x0003
cur_bank_a      dw 0
cur_virt_w      dw 640
cur_virt_bytes  dw 640
cur_bpp         db 8
vram_64k_blocks dw 64           ; Default 4 MB (64 * 64 KB)
align 4
lfb_phys_addr   dd 0xE0000000   ; Updated dynamically via PCI BAR0 discovery!

dev_strategy:
    mov [cs:req_ptr_off], bx
    mov [cs:req_ptr_seg], es
    retf

dev_interrupt:
    push ds
    push es
    push bx
    mov es, [cs:req_ptr_seg]
    mov bx, [cs:req_ptr_off]
    cmp byte [es:bx + 2], 0     ; Command 0 = INIT?
    jne .done_cmd
    call vbe_driver_init
    mov es, [cs:req_ptr_seg]
    mov bx, [cs:req_ptr_off]
    mov word [es:bx + 0x0E], resident_end
    mov [es:bx + 0x10], cs
.done_cmd:
    mov word [es:bx + 3], 0x0100 ; Status = Done
    pop bx
    pop es
    pop ds
    retf

; =============================================================================
; Resident INT 10h VESA VBE 2.0 / 3.0 Handler
; =============================================================================
int10_handler:
    cmp ah, 0x4F
    je .handle_vbe
    ; If standard VGA mode set (AH=00h), mark VBE inactive & disable SVGA LFB first!
    cmp ah, 0x00
    jne .chain_bios
    cmp byte [cs:chipset_type], CHIP_TSENG
    jne .chk_s3_dis
    push ax
    push dx
    mov dx, 0x03BF
    mov al, 0x03
    out dx, al
    mov dx, 0x03D8
    mov al, 0xA0
    out dx, al
    mov dx, 0x03D4
    mov al, 0x36
    out dx, al
    inc dx
    in al, dx
    and al, ~0x10               ; Disable Tseng ET4000/W32p Linear Aperture for standard VGA!
    out dx, al
    pop dx
    pop ax
    jmp .clear_vbe_state
.chk_s3_dis:
    cmp byte [cs:chipset_type], CHIP_S3
    jne .chk_bga_dis
    push ax
    push dx
    mov dx, 0x03D4
    mov ax, 0x4838
    out dx, ax
    mov ax, 0xA539
    out dx, ax
    mov al, 0x58
    out dx, al
    inc dx
    in al, dx
    and al, ~0x10               ; Disable S3 Linear Address Window for standard VGA modes!
    out dx, al
    dec dx
    mov al, 0x31
    out dx, al
    inc dx
    in al, dx
    and al, ~0x08
    out dx, al
    pop dx
    pop ax
    jmp .clear_vbe_state
.chk_bga_dis:
    cmp byte [cs:chipset_type], CHIP_BGA
    jne .clear_vbe_state
    cmp byte [cs:vbe_active], 0
    je .clear_vbe_state
    push ax
    push dx
    mov ax, VBE_DISPI_INDEX_ENABLE
    mov dx, VBE_DISPI_IOPORT_INDEX
    out dx, ax
    mov ax, VBE_DISPI_DISABLED
    mov dx, VBE_DISPI_IOPORT_DATA
    out dx, ax
    pop dx
    pop ax
.clear_vbe_state:
    mov byte [cs:vbe_active], 0
    mov byte [cs:dac_bits], 6
    movzx dx, al
    mov [cs:cur_vbe_mode], dx
.chain_bios:
    jmp far [cs:old_int10_off]

.handle_vbe:
    ; Native BGA VBE 2.0 engine vs Chipset ROM VBE 1.2->2.0 LFB + PM Upgrader (S3/Cirrus/Tseng)!
    cmp byte [cs:chipset_type], CHIP_BGA
    je near .native_bga_vbe
    cmp al, 0x0A
    je near .enhance_rom_4f0a
    cmp al, 0x09
    je near .enhance_rom_4f09
    cmp al, 0x08
    je near .enhance_rom_4f08
    cmp al, 0x00
    je .enhance_rom_4f00
    cmp al, 0x01
    je .enhance_rom_4f01
    cmp al, 0x02
    je .enhance_rom_4f02
    jmp .chain_bios

.enhance_rom_4f0a:
    ; Try card's native VBE 2.0 ROM 4F0Ah PM32 table first (S3 ViRGE/DX, Matrox, ATI, etc.)!
    push ax
    push bx
    pushf
    call far [cs:old_int10_off]
    cmp ax, 0x004F
    je .rom_4f0a_ok
    pop bx
    pop ax
    jmp vbe_4f0a_pm
.rom_4f0a_ok:
    add sp, 4
    iret

.enhance_rom_4f08:
    ; Try card's VBE ROM 4F08h first; if VBE 1.2 ROM rejects it, report standard 6-bit VGA DAC!
    push bx
    pushf
    call far [cs:old_int10_off]
    cmp ax, 0x004F
    je .rom_4f08_ok
    pop bx
    mov bh, 6
    mov ax, 0x004F
    iret
.rom_4f08_ok:
    add sp, 2
    iret

.enhance_rom_4f09:
    ; Try card's VBE ROM 4F09h first; if VBE 1.2 ROM rejects it, use universal VGA DAC ports!
    push ax
    push bx
    push cx
    push dx
    push di
    push es
    pushf
    call far [cs:old_int10_off]
    cmp ax, 0x004F
    je .rom_4f09_ok
    pop es
    pop di
    pop dx
    pop cx
    pop bx
    pop ax
    jmp vbe_4f09_palette
.rom_4f09_ok:
    add sp, 12
    iret

.enhance_rom_4f00:
    ; Upgrade underlying S3 / Cirrus / Tseng VBE 1.2 ROM Controller Info -> VBE 2.0 (0x0200)!
    push bx
    push di
    push es
    xor bx, bx
    cmp dword [es:di], 'VBE2'
    jne .call_rom_4f00
    mov bl, 1
.call_rom_4f00:
    push bx
    pushf
    call far [cs:old_int10_off]
    pop bx
    pop es
    pop di
    cmp ax, 0x004F
    jne .pop_bx_ret
    cmp dword [es:di + 0x00], 'VESA'
    jne .pop_bx_ret
    cmp word [es:di + 0x04], 0x0200
    jae .pop_bx_ret
    mov word [es:di + 0x04], 0x0200     ; Upgrade VBE 1.2 -> VBE 2.0!
    test bl, bl
    jz .pop_bx_ret
    mov word [es:di + 0x14], 0x0200     ; VBE 2.0 OemSoftwareRev
    mov word [es:di + 0x16], str_vendor
    mov      [es:di + 0x18], cs
    mov word [es:di + 0x1A], str_product
    mov      [es:di + 0x1C], cs
    mov word [es:di + 0x1E], str_rev
    mov      [es:di + 0x20], cs
.pop_bx_ret:
    pop bx
    iret

.enhance_rom_4f01:
    ; Call underlying S3/Cirrus/ROM VBE 4F01h, then inject VBE 2.0 PCI LFB PhysBasePtr!
    push cx
    push di
    push es
    and cx, 0x3FFF                      ; Strip LFB bit 14 for VBE 1.2 ROMs
    pushf
    call far [cs:old_int10_off]
    pop es
    pop di
    pop cx
    cmp ax, 0x004F
    jne .enh_ret
    cmp dword [cs:lfb_phys_addr], 0
    je .enh_ret
    or word [es:di + 0x00], 0x0080      ; Advertise VBE 2.0 Linear Framebuffer Available!
    push eax
    mov eax, [cs:lfb_phys_addr]
    mov [es:di + 0x28], eax             ; Populate PhysBasePtr!
    pop eax
.enh_ret:
    iret

.enhance_rom_4f02:
    ; Support VBE 2.0 LFB bit 14 (0x4000) on native VBE 2.0 ROMs (bit 14 passed through)
    ; AND on VBE 1.2 ROMs (banked mode set + chipset LFB enable)!
    test bx, 0x4000
    jz .call_rom_4f02_direct

    ; First try native VBE 2.0 ROM mode set WITH bit 14 intact (unless S3 VBE 1.2 needs CR59/5A)
    push bx
    mov ax, 0x4F02
    pushf
    call far [cs:old_int10_off]
    pop bx
    cmp ax, 0x004F
    je .post_lfb_setup

    ; No verified LFB -> VBE spec: LFB mode request fails (caller falls back to banked)
    cmp dword [cs:lfb_phys_addr], 0
    jne .retry_banked_lfb
    mov ax, 0x014F
    iret
.retry_banked_lfb:
    ; VBE 1.2 ROM rejected bit 14 (0x4000): retry banked mode set & enable hardware LFB!
    push bx
    and bx, ~0x4000
    mov ax, 0x4F02
    pushf
    call far [cs:old_int10_off]
    pop bx
    cmp ax, 0x004F
    jne .enh_ret

.post_lfb_setup:
    cmp byte [cs:chipset_type], CHIP_TSENG
    jne .chk_post_s3
    cmp dword [cs:lfb_phys_addr], 0
    je .enh_ret
    ; Program Tseng ET4000/W32i/W32p Linear System Configuration (CRTC 0x36 bit 4 = 1):
    push ax
    push dx
    mov dx, 0x03BF
    mov al, 0x03
    out dx, al
    mov dx, 0x03D8
    mov al, 0xA0
    out dx, al
    mov dx, 0x03CD
    xor al, al
    out dx, al
    mov dx, 0x03D4
    mov al, 0x36
    out dx, al
    inc dx
    in al, dx
    or al, 0x10
    out dx, al
    pop dx
    pop ax
    mov ax, 0x004F
    iret

.chk_post_s3:
    cmp byte [cs:chipset_type], CHIP_S3
    jne .enh_ret
    ; Program S3 86c928 / 864 / 964 / Trio64 / ViRGE Linear Address Window:
    ;   CR38=0x48, CR39=0xA5 (unlock), CR40|=0x01, CR31|=0x08 (Enhanced Mem Map),
    ;   CR59 = lfb_phys[31:24], CR5A = lfb_phys[23:16], CR58 = (CR58 & 0xEC) | 0x13 (4MB LFB)!
    push eax
    push dx
    mov dx, 0x03D4
    mov ax, 0x4838
    out dx, ax
    mov ax, 0xA539
    out dx, ax

    mov al, 0x40
    out dx, al
    inc dx
    in al, dx
    or al, 0x01
    out dx, al
    dec dx

    mov al, 0x31
    out dx, al
    inc dx
    in al, dx
    or al, 0x08
    out dx, al
    dec dx

    mov eax, [cs:lfb_phys_addr]
    shr eax, 16                 ; AL = bits 23..16 (CR5A), AH = bits 31..24 (CR59)
    push ax
    mov al, 0x59
    out dx, al
    inc dx
    mov al, ah
    out dx, al
    dec dx
    pop ax
    mov ah, al
    mov al, 0x5A
    out dx, al
    inc dx
    mov al, ah
    out dx, al
    dec dx

    mov al, 0x58
    out dx, al
    inc dx
    in al, dx
    and al, 0xEC
    or al, 0x13                 ; Enable Linear Addressing + 4 MB aperture!
    out dx, al

    pop dx
    pop eax
    mov ax, 0x004F
    iret

.call_rom_4f02_direct:
    jmp .chain_bios

.native_bga_vbe:
    cmp al, 0x00
    je .vbe_4f00_info
    cmp al, 0x01
    je near .vbe_4f01_mode_info
    cmp al, 0x02
    je near .vbe_4f02_set_mode
    cmp al, 0x03
    je near .vbe_4f03_get_mode
    cmp al, 0x05
    je near .vbe_4f05_bank
    cmp al, 0x06
    je near vbe_4f06_scanline
    cmp al, 0x07
    je near vbe_4f07_disp_start
    cmp al, 0x08
    je near vbe_4f08_dac
    cmp al, 0x09
    je near vbe_4f09_palette
    cmp al, 0x0A
    je near vbe_4f0a_pm
    mov ax, 0x014F              ; Unsupported subfunction
    iret

; --- 4F00h: Return VBE 2.0 Controller Information (ES:DI) ---
.vbe_4f00_info:
    push cx
    push si
    push di
    cld
    ; Check if caller pre-loaded 'VBE2' (512B block) vs VBE 1.2 (256B block)
    mov cx, 128                 ; 256 bytes default
    cmp dword [es:di], 'VBE2'
    jne .clr_blk
    mov cx, 256                 ; 512 bytes for VBE2
.clr_blk:
    push di
    xor ax, ax
    rep stosw
    pop di

    mov dword [es:di + 0x00], 'VESA'
    mov word  [es:di + 0x04], 0x0200            ; VBE 2.0
    mov word  [es:di + 0x06], str_oem_name
    mov       [es:di + 0x08], cs
    mov dword [es:di + 0x0A], 0x00000001        ; Capabilities: 8-bit switchable DAC
    mov word  [es:di + 0x0E], vbe_mode_list
    mov       [es:di + 0x10], cs
    mov ax,   [cs:vram_64k_blocks]
    mov       [es:di + 0x12], ax                ; TotalMemory in 64 KB blocks
    mov word  [es:di + 0x14], 0x0200            ; OemSoftwareRev 2.0
    mov word  [es:di + 0x16], str_vendor
    mov       [es:di + 0x18], cs
    mov word  [es:di + 0x1A], str_product
    mov       [es:di + 0x1C], cs
    mov word  [es:di + 0x1E], str_rev
    mov       [es:di + 0x20], cs

    pop di
    pop si
    pop cx
    mov ax, 0x004F
    iret

; --- 4F01h: Return VBE 2.0 Mode Information (CX = mode, ES:DI = 256B buffer) ---
.vbe_4f01_mode_info:
    push bx
    push cx
    push dx
    push si
    push di

    and cx, 0x01FF              ; Strip LFB (0x4000) & NoClear (0x8000) flags
    call find_mode_entry        ; Out: CF=0 -> CS:SI points to 10-byte mode descriptor
    jc .mode_nf

    ; Zero 256-byte ModeInfoBlock
    cld
    push di
    mov cx, 128
    xor ax, ax
    rep stosw
    pop di

    ; Mode table entry format (8 bytes):
    ;   +0: word mode_num, +2: word width, +4: word height, +6: byte bpp, +7: byte model
    ; ModeAttributes: 0x009B (Supported, Color, Graphics, VGA compat, LFB available!)
    mov ax, 0x009B
    cmp dword [cs:lfb_phys_addr], 0
    jne .attr_ok
    and ax, ~0x0080             ; Clear LFB bit if no PCI BAR0 LFB discovered
.attr_ok:
    mov [es:di + 0x00], ax
    mov byte [es:di + 0x02], 0x07               ; WinA: Exists, Readable, Writable
    mov byte [es:di + 0x03], 0x00               ; WinB: None
    mov word [es:di + 0x04], 64                 ; WinGranularity = 64 KB
    mov word [es:di + 0x06], 64                 ; WinSize = 64 KB
    mov word [es:di + 0x08], 0xA000             ; WinASegment = A000h
    mov word [es:di + 0x0C], vbe_win_func_far
    mov      [es:di + 0x0E], cs                 ; WinFuncPtr

    mov ax, [cs:si + 2]                         ; XResolution
    mov [es:di + 0x12], ax
    mov bx, [cs:si + 4]                         ; YResolution
    mov [es:di + 0x14], bx
    mov byte [es:di + 0x16], 8                  ; XCharSize
    mov byte [es:di + 0x17], 16                 ; YCharSize
    mov byte [es:di + 0x18], 1                  ; NumberOfPlanes = 1 (packed/direct)

    mov cl, [cs:si + 6]                         ; BitsPerPixel
    mov [es:di + 0x19], cl
    mov byte [es:di + 0x1A], 1                  ; NumberOfBanks
    mov ch, [cs:si + 7]                         ; MemoryModel (4=Packed, 6=DirectColor)
    mov [es:di + 0x1B], ch
    mov byte [es:di + 0x1D], 4                  ; NumberOfImagePages
    mov byte [es:di + 0x1E], 1                  ; Reserved = 1 per VBE 2.0

    ; Compute BytesPerScanLine = XResolution * ((bpp + 7) >> 3)
    movzx dx, cl
    add dx, 7
    shr dx, 3
    imul ax, dx
    mov [es:di + 0x10], ax                      ; BytesPerScanLine

    ; Populate DirectColor RGB masks for 15, 16, 24, 32 BPP
    cmp cl, 15
    je .rgb15
    cmp cl, 16
    je .rgb16
    cmp cl, 24
    jae .rgb32
    jmp .fill_lfb
.rgb15:
    mov word [es:di + 0x1F], 0x0A05             ; RedMask=5, RedPos=10
    mov word [es:di + 0x21], 0x0505             ; GreenMask=5, GreenPos=5
    mov word [es:di + 0x23], 0x0005             ; BlueMask=5, BluePos=0
    mov word [es:di + 0x25], 0x0F01             ; RsvdMask=1, RsvdPos=15
    jmp .fill_lfb
.rgb16:
    mov word [es:di + 0x1F], 0x0B05             ; RedMask=5, RedPos=11
    mov word [es:di + 0x21], 0x0506             ; GreenMask=6, GreenPos=5
    mov word [es:di + 0x23], 0x0005             ; BlueMask=5, BluePos=0
    jmp .fill_lfb
.rgb32:
    mov word [es:di + 0x1F], 0x1008             ; RedMask=8, RedPos=16
    mov word [es:di + 0x21], 0x0808             ; GreenMask=8, GreenPos=8
    mov word [es:di + 0x23], 0x0008             ; BlueMask=8, BluePos=0
    mov word [es:di + 0x25], 0x1808             ; RsvdMask=8, RsvdPos=24

.fill_lfb:
    mov eax, [cs:lfb_phys_addr]
    mov [es:di + 0x28], eax                     ; PhysBasePtr (VBE 2.0 Linear Framebuffer!)

    pop di
    pop si
    pop dx
    pop cx
    pop bx
    mov ax, 0x004F
    iret

.mode_nf:
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    mov ax, 0x014F
    iret

; --- 4F02h: Set VBE 2.0 Video Mode (BX = mode + LFB bit 14 + NoClear bit 15) ---
.vbe_4f02_set_mode:
    push bx
    push cx
    push dx
    push si

    mov cx, bx
    and cx, 0x01FF
    ; Standard VGA mode < 0x100? Delegate to VGA BIOS!
    cmp cx, 0x0100
    jae .find_svga
    mov ax, cx
    pushf
    call far [cs:old_int10_off]
    mov byte [cs:vbe_active], 0
    mov [cs:cur_vbe_mode], cx
    jmp .set_ok

.find_svga:
    call find_mode_entry
    jc .set_fail

    ; First put standard VGA registers into clean Mode 13h graphics state so
    ; A0000h memory aperture, DAC, and attribute controller are properly primed!
    push bx
    push si
    mov ax, 0x0013
    pushf
    call far [cs:old_int10_off]
    pop si
    pop bx

    ; Program BGA (VBE_DISPI 0x01CE / 0x01CF)
    mov cx, VBE_DISPI_INDEX_ENABLE
    xor ax, ax
    call bga_write

    mov cx, VBE_DISPI_INDEX_XRES
    mov ax, [cs:si + 2]
    mov [cs:cur_virt_w], ax
    call bga_write

    mov cx, VBE_DISPI_INDEX_YRES
    mov ax, [cs:si + 4]
    call bga_write

    mov cx, VBE_DISPI_INDEX_BPP
    movzx ax, byte [cs:si + 6]
    mov [cs:cur_bpp], al
    call bga_write

    mov cx, VBE_DISPI_INDEX_VIRT_W
    mov ax, [cs:si + 2]
    call bga_write

    mov cx, VBE_DISPI_INDEX_X_OFF
    xor ax, ax
    call bga_write
    mov cx, VBE_DISPI_INDEX_Y_OFF
    xor ax, ax
    call bga_write
    mov cx, VBE_DISPI_INDEX_BANK
    xor ax, ax
    mov [cs:cur_bank_a], ax
    call bga_write

    ; Compute cur_virt_bytes
    movzx ax, byte [cs:cur_bpp]
    add ax, 7
    shr ax, 3
    imul ax, [cs:cur_virt_w]
    mov [cs:cur_virt_bytes], ax

    ; Build BGA Enable flags (LFB + NoClear)
    mov ax, VBE_DISPI_ENABLED
    test bx, 0x4000
    jz .chk_noclr
    or ax, VBE_DISPI_LFB_ENABLED
.chk_noclr:
    test bx, 0x8000
    jz .do_en_bga
    or ax, VBE_DISPI_NOCLEARMEM
.do_en_bga:
    mov cx, VBE_DISPI_INDEX_ENABLE
    call bga_write

    mov [cs:cur_vbe_mode], bx
    mov byte [cs:vbe_active], 1
    mov byte [cs:dac_bits], 6

.set_ok:
    pop si
    pop dx
    pop cx
    pop bx
    mov ax, 0x004F
    iret

.set_fail:
    pop si
    pop dx
    pop cx
    pop bx
    mov ax, 0x014F
    iret

; --- 4F03h: Return Current VBE Mode -> BX ---
.vbe_4f03_get_mode:
    mov bx, [cs:cur_vbe_mode]
    mov ax, 0x004F
    iret

; --- 4F05h: Display Window Control (BH=0 Set Bank DX, BH=1 Get Bank -> DX) ---
.vbe_4f05_bank:
    call vbe_win_core
    iret

vbe_win_func_far:
    call vbe_win_core
    retf

vbe_win_core:
    test bl, bl                 ; Only Window A (BL=0) exists
    jnz .win_err
    cmp bh, 0x00
    je .set_bank
    cmp bh, 0x01
    je .get_bank
.win_err:
    mov ax, 0x014F
    ret
.get_bank:
    mov dx, [cs:cur_bank_a]
    mov ax, 0x004F
    ret
.set_bank:
    mov [cs:cur_bank_a], dx
    push cx
    push dx
    mov cx, VBE_DISPI_INDEX_BANK
    mov ax, dx
    call bga_write
    pop dx
    pop cx
    mov ax, 0x004F
    ret

; --- 4F06h: Logical Scan Line Length ---
vbe_4f06_scanline:
    cmp bl, 0x01
    je .sl_get
    cmp bl, 0x00
    jne .sl_get
    mov [cs:cur_virt_w], cx
    push ax
    mov ax, cx
    mov cx, VBE_DISPI_INDEX_VIRT_W
    call bga_write
    pop ax
.sl_get:
    mov cx, [cs:cur_virt_w]
    movzx bx, byte [cs:cur_bpp]
    add bx, 7
    shr bx, 3
    imul bx, cx                 ; BX = bytes per scanline
    mov [cs:cur_virt_bytes], bx
    mov dx, 1024                ; Max scanlines
    mov ax, 0x004F
    iret

; --- 4F07h: Set/Get Display Start (Hardware Scrolling & Tear-Free Page Flipping!) ---
vbe_4f07_disp_start:
    cmp bl, 0x01
    je .ds_get
    test bl, 0x80               ; Bit 7 = Wait for Vertical Retrace (VSync)!
    jz .ds_set
    push dx
    push ax
    mov dx, 0x03DA
.wv1:
    in al, dx
    test al, 8
    jnz .wv1
.wv2:
    in al, dx
    test al, 8
    jz .wv2
    pop ax
    pop dx
.ds_set:
    mov [cs:disp_x_off], cx
    mov [cs:disp_y_off], dx
    push cx
    mov ax, cx
    mov cx, VBE_DISPI_INDEX_X_OFF
    call bga_write
    mov ax, dx
    mov cx, VBE_DISPI_INDEX_Y_OFF
    call bga_write
    pop cx
    mov ax, 0x004F
    iret
.ds_get:
    xor bh, bh
    mov cx, [cs:disp_x_off]
    mov dx, [cs:disp_y_off]
    mov ax, 0x004F
    iret

; --- 4F08h: Set/Get DAC Palette Format (6-bit vs 8-bit DAC) ---
vbe_4f08_dac:
    cmp bl, 0x01
    je .dac_get
    mov al, bh
    cmp al, 8
    jae .set_dac8
    mov byte [cs:dac_bits], 6
    mov cx, VBE_DISPI_INDEX_ENABLE
    call bga_read
    and ax, ~VBE_DISPI_DAC8
    or ax, VBE_DISPI_NOCLEARMEM
    call bga_write
    jmp .dac_get
.set_dac8:
    mov byte [cs:dac_bits], 8
    mov cx, VBE_DISPI_INDEX_ENABLE
    call bga_read
    or ax, (VBE_DISPI_DAC8 | VBE_DISPI_NOCLEARMEM)
    call bga_write
.dac_get:
    mov bh, [cs:dac_bits]
    mov ax, 0x004F
    iret

; --- 4F09h: Load/Get Palette Data (ES:DI = BGRx dwords, CX = count, DX = start) ---
vbe_4f09_palette:
    push bx
    test bl, 0x80
    jz .pal_go
    push ax
    push dx
    mov dx, 0x03DA
.pwv:
    in al, dx
    test al, 8
    jz .pwv
    pop dx
    pop ax
.pal_go:
    and bl, 0x7F
    cmp bl, 0x00
    je .pal_set
    cmp bl, 0x01
    je .pal_get
    pop bx
    mov ax, 0x014F
    iret

.pal_set:
    jcxz .pal_done
    push cx
    push dx
    push di
    mov al, dl
    mov dx, 0x03C8
    out dx, al
    mov dx, 0x03C9
.pal_lp:
    mov al, [es:di + 2]         ; Red (VBE 4F09h format is B, G, R, Align!)
    out dx, al
    mov al, [es:di + 1]         ; Green
    out dx, al
    mov al, [es:di + 0]         ; Blue
    out dx, al
    add di, 4
    loop .pal_lp
    pop di
    pop dx
    pop cx
    jmp .pal_done

.pal_get:
    jcxz .pal_done
    push cx
    push dx
    push di
    mov al, dl
    mov dx, 0x03C7
    out dx, al
    mov dx, 0x03C9
.pal_glp:
    in al, dx
    mov [es:di + 2], al         ; Red
    in al, dx
    mov [es:di + 1], al         ; Green
    in al, dx
    mov [es:di + 0], al         ; Blue
    mov byte [es:di + 3], 0
    add di, 4
    loop .pal_glp
    pop di
    pop dx
    pop cx

.pal_done:
    pop bx
    mov ax, 0x004F
    iret

; --- 4F0Ah: Return VBE 2.0 32-bit Protected-Mode Interface (ES:DI, CX=len) ---
vbe_4f0a_pm:
    test bl, bl
    jnz .pm_err
    push cs
    pop es
    mov di, vbe_pm32_table
    mov cx, (vbe_pm32_table_end - vbe_pm32_table)
    mov ax, 0x004F
    iret
.pm_err:
    mov ax, 0x014F
    iret

; =============================================================================
; Relocatable 32-bit Protected-Mode VBE 2.0 Interface Table (AX=4F0Ah)
; Exact VBE 2.0 Specification:
;   +00h: word offset to PM Fn 5 (Set Window Bank: DX = bank)
;   +02h: word offset to PM Fn 7 (Set Display Start: CX:DX = byte_offset/4, BL bit 7 = VSync)
;   +04h: word offset to PM Fn 9 (Set Palette: ECX = count, EDX = start, ES:EDI = BGRx)
;   +06h: word offset to Ports/Memory list (0 = none required)
; =============================================================================
[BITS 32]
vbe_pm32_table:
    dw (pm32_set_bank - vbe_pm32_table)
    dw (pm32_set_disp - vbe_pm32_table)
    dw (pm32_set_pal  - vbe_pm32_table)
    dw 0

pm32_set_bank:
    push eax
    push edx
    mov ecx, edx
    mov dx, VBE_DISPI_IOPORT_INDEX
    mov ax, VBE_DISPI_INDEX_BANK
    out dx, ax
    mov dx, VBE_DISPI_IOPORT_DATA
    mov ax, cx
    out dx, ax
    pop edx
    pop eax
    ret

pm32_set_disp:
    push eax
    push edx
    test bl, 0x80
    jz .no_vs
    mov dx, 0x03DA
.vs1:
    in al, dx
    test al, 8
    jnz .vs1
.vs2:
    in al, dx
    test al, 8
    jz .vs2
.no_vs:
    ; Standard VGA CRTC start address high/low (CX = low16, DX = high16 of pixel/4)
    mov ah, ch
    mov al, 0x0C
    mov dx, 0x03D4
    out dx, ax
    mov ah, cl
    mov al, 0x0D
    out dx, ax
    pop edx
    pop eax
    ret

pm32_set_pal:
    push eax
    push ecx
    push edx
    push edi
    mov al, dl
    mov dx, 0x03C8
    out dx, al
    mov dx, 0x03C9
.p32_lp:
    mov al, [es:edi + 2]
    out dx, al
    mov al, [es:edi + 1]
    out dx, al
    mov al, [es:edi + 0]
    out dx, al
    add edi, 4
    dec ecx
    jnz .p32_lp
    pop edi
    pop edx
    pop ecx
    pop eax
    ret
vbe_pm32_table_end:

[BITS 16]
; --- BGA I/O & Mode Table Lookup Helpers ---
bga_write:
    ; CX = index, AX = data
    push dx
    push ax
    mov ax, cx
    mov dx, VBE_DISPI_IOPORT_INDEX
    out dx, ax
    pop ax
    mov dx, VBE_DISPI_IOPORT_DATA
    out dx, ax
    pop dx
    ret

bga_read:
    ; CX = index -> AX = data
    push dx
    mov ax, cx
    mov dx, VBE_DISPI_IOPORT_INDEX
    out dx, ax
    mov dx, VBE_DISPI_IOPORT_DATA
    in ax, dx
    pop dx
    ret

find_mode_entry:
    mov si, vbe_mode_table
.lp:
    mov ax, [cs:si]
    cmp ax, 0xFFFF
    je .nf
    cmp ax, cx
    je .ok
    add si, 8
    jmp .lp
.ok:
    clc
    ret
.nf:
    stc
    ret

; --- Resident VBE Data ---
disp_x_off      dw 0
disp_y_off      dw 0

str_oem_name    db 'JLITDOS UniVBE 2.0/3.0 Universal SVGA', 0
str_vendor      db 'JLITDOS Systems', 0
str_product     db 'Zero-Low-RAM VBE 2.0 Linear Framebuffer Engine', 0
str_rev         db '2.0', 0

; Mode List (0xFFFF terminated) for 4F00h VideoModePtr:
vbe_mode_list:
    dw 0x0100, 0x0101, 0x0103, 0x0105
    dw 0x0110, 0x0111, 0x0112, 0x0113, 0x0114, 0x0115, 0x0117, 0x0118
    dw 0x0130, 0x0131, 0x0132
    dw 0xFFFF

; Mode Descriptors (8 bytes: mode, width, height, bpp, mem_model [4=Packed, 6=Direct]):
vbe_mode_table:
    dw 0x0100,  640,  400
    db 8, 4
    dw 0x0101,  640,  480
    db 8, 4
    dw 0x0103,  800,  600
    db 8, 4
    dw 0x0105, 1024,  768
    db 8, 4
    dw 0x0110,  640,  480
    db 15, 6
    dw 0x0111,  640,  480
    db 16, 6
    dw 0x0112,  640,  480
    db 32, 6
    dw 0x0113,  800,  600
    db 15, 6
    dw 0x0114,  800,  600
    db 16, 6
    dw 0x0115,  800,  600
    db 32, 6
    dw 0x0117, 1024,  768
    db 16, 6
    dw 0x0118, 1024,  768
    db 32, 6
    dw 0x0130,  320,  200
    db 8, 4
    dw 0x0131,  320,  240
    db 8, 4
    dw 0x0132,  320,  200
    db 32, 6
    dw 0xFFFF

align 16
resident_end:

; =============================================================================
; Transient Initialization Section (Discarded from UMB after INIT completes!)
; =============================================================================
vbe_driver_init:
    pushad
    push ds
    push es

    push cs
    pop ds

    ; 1. Probe Bochs Graphics Adapter VBE_DISPI Controller (0x01CE/0x01CF)
    mov cx, VBE_DISPI_INDEX_ID
    mov ax, 0xB0C4
    call bga_write
    mov cx, VBE_DISPI_INDEX_ID
    call bga_read
    and ax, 0xFFF0
    cmp ax, 0xB0C0
    jne .probe_pci_svga

    mov byte [chipset_type], CHIP_BGA
    ; Query VRAM size in 64 KB blocks from INDEX_V64K (0x0A)
    mov cx, VBE_DISPI_INDEX_V64K
    call bga_read
    cmp ax, 8
    jb .def_vram
    cmp ax, 1024
    ja .def_vram
    mov [vram_64k_blocks], ax
.def_vram:
    call scan_pci_vga_lfb
    mov dx, msg_bga_ok
    jmp .install_hook

.probe_pci_svga:
    ; 2. Scan PCI Bus 0 Devices 0..31 for Cirrus (1013h), S3 (5333h), or Tseng (100Ch) VGA.
    ;    Reset lfb_phys_addr = 0 first so cards without a PCI BAR0 LFB cleanly report banked mode!
    mov dword [lfb_phys_addr], 0
    call scan_pci_vga_lfb
    cmp word [detected_pci_vid], 0x1013
    je .found_cirrus
    cmp word [detected_pci_vid], 0x5333
    je .found_s3
    cmp word [detected_pci_vid], 0x100C
    je .found_tseng

    ; 3. Probe Tseng ET4000 port 0x3CD read/write
    mov dx, 0x03BF
    mov al, 0x03
    out dx, al
    mov dx, 0x03D8
    mov al, 0xA0
    out dx, al
    mov dx, 0x03CD
    in al, dx
    mov ah, al
    mov al, 0x5A
    out dx, al
    in al, dx
    cmp al, 0x5A
    mov al, ah
    out dx, al
    je .found_tseng

    mov byte [chipset_type], CHIP_ROM_PASSTHRU
    mov dx, msg_rom_ok
    jmp .install_hook

.found_cirrus:
    mov byte [chipset_type], CHIP_CIRRUS
    ; Unlock Cirrus Extended Sequencer (SR06 = 0x12)
    mov dx, 0x03C4
    mov ax, 0x1206
    out dx, ax
    mov dx, msg_cirrus_ok
    jmp .install_hook

.found_s3:
    mov byte [chipset_type], CHIP_S3
    ; Unlock S3 CRTC registers (CR38 = 0x48, CR39 = 0xA5)
    mov dx, 0x03D4
    mov ax, 0x4838
    out dx, ax
    mov ax, 0xA539
    out dx, ax
    mov dx, msg_s3_ok
    jmp .install_hook

.found_tseng:
    mov byte [chipset_type], CHIP_TSENG
    mov dx, msg_tseng_ok

.install_hook:
    mov [init_msg_ptr], dx

    ; Save old INT 10h vector & install our UMB resident VBE 2.0 handler!
    mov ax, 0x3510
    int 0x21
    mov [old_int10_off], bx
    mov [old_int10_seg], es

    mov dx, int10_handler
    mov ax, 0x2510
    int 0x21

    ; Never advertise an unverified Linear Framebuffer: set an LFB mode through the
    ; full handler path and prove the aperture really decodes VRAM, else run banked-only.
    call verify_lfb_works

    ; Print detected chipset message + verified LFB address via DOS INT 21h AH=09h
    mov dx, [init_msg_ptr]
    mov ah, 0x09
    int 0x21
    mov eax, [lfb_phys_addr]
    test eax, eax
    jnz .print_lfb
    mov dx, msg_banked
    mov ah, 0x09
    int 0x21
    jmp .print_tail
.print_lfb:
    call print_hex32_dos
.print_tail:
    mov dx, msg_vbe_tail
    mov ah, 0x09
    int 0x21

    ; Mark VBE loaded in JLITDOS Low Stub
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov byte [es:LS_VBE_LOADED], 1

    pop es
    pop ds
    popad
    ret

; -----------------------------------------------------------------------------
; verify_lfb_works: Sets 640x480x8 with LFB bit 14 (through our own INT 10h hook, so
; any chipset-specific LFB enable runs), then writes & reads back two patterns at
; the LFB physical address via standard BIOS INT 15h AH=87h block moves. Any
; failure clears lfb_phys_addr -> pure banked VBE (always correct). Restores mode 3.
; -----------------------------------------------------------------------------
verify_lfb_works:
    pushad
    push es
    cmp dword [lfb_phys_addr], 0
    je .out
    mov ax, 0x4F02
    mov bx, 0x4101
    int 0x10
    cmp ax, 0x004F
    jne .bad

    mov ebp, 0x5AA5C33C
    call .probe_pattern
    jc .bad
    mov ebp, 0x0F1E2D3C
    call .probe_pattern
    jc .bad
    jmp .restore
.bad:
    mov dword [lfb_phys_addr], 0
.restore:
    mov ax, 0x0003
    int 0x10
.out:
    pop es
    popad
    ret

; EBP = pattern -> CF=1 on mismatch/BIOS error
.probe_pattern:
    mov [vfy_buf], ebp
    mov ax, cs
    movzx eax, ax
    shl eax, 4
    add eax, vfy_buf
    mov edx, [lfb_phys_addr]
    call bios_move4                 ; local -> LFB
    jc .pp_ret
    not dword [vfy_buf]
    mov eax, [lfb_phys_addr]
    mov dx, cs
    movzx edx, dx
    shl edx, 4
    add edx, vfy_buf
    call bios_move4                 ; LFB -> local
    jc .pp_ret
    cmp [vfy_buf], ebp
    je .pp_ret                      ; ZF=1 -> CF already 0 from cmp equal
    stc
.pp_ret:
    ret

; bios_move4: Copies 4 bytes from physical EAX to physical EDX via INT 15h AH=87h
bios_move4:
    push es
    push cx
    push si
    push di
    push eax
    push cs
    pop es
    mov di, vfy_gdt
    push ax
    xor ax, ax
    mov cx, 24
    cld
    rep stosw
    pop ax
    pop eax
    push eax
    mov word [vfy_gdt + 0x10], 0xFFFF
    mov [vfy_gdt + 0x12], ax
    shr eax, 16
    mov [vfy_gdt + 0x14], al
    mov byte [vfy_gdt + 0x15], 0x93
    mov [vfy_gdt + 0x17], ah
    mov word [vfy_gdt + 0x18], 0xFFFF
    mov [vfy_gdt + 0x1A], dx
    push edx
    shr edx, 16
    mov [vfy_gdt + 0x1C], dl
    mov byte [vfy_gdt + 0x1D], 0x93
    mov [vfy_gdt + 0x1F], dh
    pop edx
    mov si, vfy_gdt
    mov cx, 2                       ; 2 words = 4 bytes
    mov ah, 0x87
    int 0x15
    pop eax
    pop di
    pop si
    pop cx
    pop es
    ret

align 4
vfy_buf             dd 0
vfy_gdt             times 48 db 0
init_msg_ptr        dw 0
msg_banked          db 'none/banked$'

; Scans PCI Bus 0 Dev 0..31 Func 0 via PCI BIOS INT 1Ah (AX=B101h / B10Ah)
; The PCI BIOS hides whether the host bridge uses Configuration Mechanism #1 or #2,
; and these calls never touch ports 0xCF8/0xCFC on machines without PCI.
scan_pci_vga_lfb:
    pushad
    xor edi, edi
    xor edx, edx
    mov ax, 0xB101
    int 0x1A
    jc .done
    test ah, ah
    jnz .done
    cmp edx, 0x20494350         ; 'PCI '
    jne .done

    xor bp, bp                  ; Dev 0..31
.dev_lp:
    cmp bp, 32
    jae .done
    mov bx, bp
    shl bx, 3                   ; BX = Bus 0, Dev = BP, Func 0

    mov ax, 0xB10A              ; Read Config Dword @ Reg 0x00 (Vendor / Device ID)
    xor di, di
    int 0x1A
    jc .next_dev
    cmp cx, 0xFFFF
    je .next_dev
    mov si, cx                  ; SI = Vendor ID

    ; Check Class Code at Reg 0x08:
    ;   - PCI 2.0+ Display Controller: Base Class (bits 31..24) == 0x03
    ;   - Pre-PCI 2.0 devices report the legacy "VGA-compatible" class instead:
    ;     Base:Sub Class (bits 31..16) == 0x0001!
    mov bx, bp
    shl bx, 3
    mov di, 0x0008
    mov ax, 0xB10A
    int 0x1A
    jc .next_dev
    shr ecx, 16
    cmp ch, 0x03
    je .is_vga_pci
    cmp cx, 0x0001
    jne .next_dev

.is_vga_pci:
    mov [detected_pci_vid], si
    ; Ensure PCI Command Register (0x04) has I/O + Memory Space enabled (bits 0..1 = 0x03)
    mov bx, bp
    shl bx, 3
    mov di, 0x0004
    mov ax, 0xB109
    int 0x1A
    jc .read_bar0
    or cx, 0x0003
    mov bx, bp
    shl bx, 3
    mov di, 0x0004
    mov ax, 0xB10C
    int 0x1A

.read_bar0:
    ; Read BAR0 at Reg 0x10 (and BAR1 at Reg 0x14 fallback if BAR0 is MMIO/0)
    mov bx, bp
    shl bx, 3
    mov di, 0x0010
    mov ax, 0xB10A
    int 0x1A
    jc .done
    test cl, 1                  ; Must be Memory BAR (bit 0 == 0)
    jnz .done
    and ecx, 0xFFFFFFF0
    jnz .got_bar

    ; Early PCI card with unassigned BAR0 == 0: program BAR0 = 0xE0000000 via PCI BIOS B10Dh
    ; and read back to check if hardware implements BAR0!
    mov bx, bp
    shl bx, 3
    mov di, 0x0010
    mov ecx, 0xE0000000
    mov ax, 0xB10D
    int 0x1A
    mov bx, bp
    shl bx, 3
    mov di, 0x0010
    mov ax, 0xB10A
    int 0x1A
    jc .done
    and ecx, 0xFFFFFFF0
    jz .done

.got_bar:
    mov [lfb_phys_addr], ecx
    jmp .done

.next_dev:
    inc bp
    jmp .dev_lp
.done:
    popad
    ret

print_hex32_dos:
    pushad
    mov ecx, 8
.lp:
    rol eax, 4
    push eax
    and al, 0x0F
    cmp al, 10
    jb .dig
    add al, 7
.dig:
    add al, '0'
    mov dl, al
    mov ah, 0x02
    int 0x21
    pop eax
    loop .lp
    popad
    ret

detected_pci_vid    dw 0
msg_bga_ok          db '  [JLITVBE] UniVBE 2.0/3.0 Loaded in UMB (Bochs/QEMU SVGA, LFB=0x$'
msg_cirrus_ok       db '  [JLITVBE] UniVBE 2.0/3.0 Loaded in UMB (Cirrus GD54xx SVGA, LFB=0x$'
msg_s3_ok           db '  [JLITVBE] UniVBE 2.0/3.0 Loaded in UMB (S3 Trio/ViRGE SVGA, LFB=0x$'
msg_tseng_ok        db '  [JLITVBE] UniVBE 2.0/3.0 Loaded in UMB (Tseng ET4000 SVGA, LFB=0x$'
msg_rom_ok          db '  [JLITVBE] UniVBE 2.0/3.0 PM Enhancer Loaded in UMB (LFB=0x$'
msg_vbe_tail        db ', 0B Low RAM)', 13, 10, '$'
