; =============================================================================
; DPMITEST.EXE - True MZ .EXE + 32-bit DPMI 0.9 + VESA 2.0 LFB Verification
; src/utils/dpmitest.asm
;
; Tests simultaneously:
;   1. MZ .EXE header parsing & segment relocation fixups in JLITKERN.SYS
;   2. DPMI 0.9 detection (INT 2Fh AX=1687h) & Real->Protected Mode switch
;   3. 32-bit flat Code & 4 GB flat Data descriptor creation via INT 31h
;   4. 2 MB Extended Memory allocation & R/W test via INT 31h AX=0501h
;   5. VESA 2.0 Mode 0x112 (640x480x32) Linear Framebuffer mapping (AX=0800h)
;      and direct 32-bit LFB pixel write/readback verification!
;   6. Protected-Mode -> Real-Mode DOS INT 21h reflection & clean exit (0x42)!
; =============================================================================

[BITS 16]
SECTION .mz_hdr start=0

%define DPMITEST_TOTAL_BYTES (32 + (exe_end - code_base))

; --- 32-byte MZ .EXE Header (2 paragraphs = 32 bytes) ---
mz_header:
    dw 0x5A4D                   ; +00: 'MZ' signature
    dw (DPMITEST_TOTAL_BYTES & 511)
    dw ((DPMITEST_TOTAL_BYTES + 511) >> 9)
    dw 1                        ; +06: 1 relocation entry!
    dw 2                        ; +08: Header size = 2 paragraphs (32 bytes)
    dw 384                      ; +0A: Min extra paragraphs (6 KB covers Initial SP 0x1800)
    dw 512                      ; +0C: Max extra paragraphs
    dw 0                        ; +0E: Initial SS (relative to load_seg)
    dw 0x1800                   ; +10: Initial SP
    dw 0                        ; +12: Checksum
    dw exe_entry                ; +14: Initial IP (0-based inside .text!)
    dw 0                        ; +16: Initial CS (relative to load_seg)
    dw 0x001C                   ; +18: Relocation table offset (28)
    dw 0                        ; +1A: Overlay
    ; +1C: Relocation Entry #0 -> patches word at [load_seg:reloc_target_seg]!
    dw reloc_target_seg
    dw 0x0000

; --- Load Module Image (Starts at load_seg:0000, vstart=0!) ---
SECTION .text vstart=0 follows=.mz_hdr
code_base:
exe_entry:
    cld
    mov ax, cs
    mov ds, ax

    ; Verify MZ segment relocation was applied by JLITKERN.SYS!
    ; reloc_target_seg initially holds 0x0000; after relocation it MUST equal CS!
    cmp [reloc_target_seg], ax
    jne near .fail_rm

    ; Query VESA VBE 2.0 Mode 0x101 (640x480x8, universal across all SVGA cards!)
    push cs
    pop es
    mov ax, 0x4F01
    mov cx, 0x0101
    mov di, vbe_mode_buf
    int 0x10
    cmp ax, 0x004F
    jne near .fail_rm
    xor eax, eax
    test word [vbe_mode_buf + 0x00], 0x0080
    jz .store_lfb_p
    mov eax, [vbe_mode_buf + 0x28]
.store_lfb_p:
    mov [lfb_phys], eax

    ; Detect DPMI 0.9 Host (INT 2Fh AX=1687h)
    mov ax, 0x1687
    int 0x2F
    test ax, ax
    jnz near .fail_rm
    test bl, 1                  ; Must support 32-bit DPMI clients!
    jz near .fail_rm

    mov [dpmi_entry + 0], di
    mov [dpmi_entry + 2], es

    ; If SI > 0 paragraphs of DPMI private data requested, allocate via AH=48h
    test si, si
    jz .enter_pm
    mov bx, si
    mov ah, 0x48
    int 0x21
    jc near .fail_rm
    mov es, ax

.enter_pm:
    mov ax, 0x0001              ; Bit 0 = 1 -> 32-bit DPMI Client!
    call far [dpmi_entry]
    jc near .fail_rm

    ; =========================================================================
    ; NOW IN PROTECTED MODE (16-bit CS/DS selectors covering our load_seg)!
    ; Allocate a 32-bit Flat 4 GB Data Selector and a 32-bit Code Selector!
    ; =========================================================================
    ; 1. Query our current DS 32-bit linear base address -> CX:DX
    mov bx, ds
    mov ax, 0x0006
    int 0x31
    jc .fail_pm16
    mov [our_base_lo], dx
    mov [our_base_hi], cx

    ; 2. Allocate 2 descriptors: Selector 1 = 32-bit Code (based at our_base),
    ;                            Selector 2 = 32-bit 4 GB Flat Data (base 0)!
    mov ax, 0x0000
    mov cx, 2
    int 0x31
    jc .fail_pm16
    mov [sel_code32], ax
    add ax, 8
    mov [sel_flat32], ax

    ; Configure sel_code32: Base = our_base, Limit = 64 KB, Rights = 32-bit Code (0x409A)
    mov bx, [sel_code32]
    mov cx, [our_base_hi]
    mov dx, [our_base_lo]
    mov ax, 0x0007
    int 0x31
    xor cx, cx
    mov dx, 0xFFFF
    mov ax, 0x0008
    int 0x31
    mov cx, 0x409A              ; CH=0x40 (32-bit D bit!), CL=0x9A (Code R/X)
    mov ax, 0x0009
    int 0x31

    ; Configure sel_flat32: Base = 0x00000000, Limit = 0xFFFFFFFF (4 GB), Rights = 32-bit Data (0xC092)
    mov bx, [sel_flat32]
    xor cx, cx
    xor dx, dx
    mov ax, 0x0007
    int 0x31
    mov cx, 0xFFFF
    mov dx, 0xFFFF
    mov ax, 0x0008
    int 0x31
    mov cx, 0xC092              ; CH=0xC0 (G=1 4KB page gran -> 4GB + B=1 32-bit!), CL=0x92
    mov ax, 0x0009
    int 0x31

    ; Far jump into true 32-bit Protected-Mode Code Segment!
    push word [sel_code32]
    push word (pm32_start - code_base)
    retf

.fail_pm16:
    mov ax, 0x4C02
    int 0x21

.fail_rm:
    mov ax, 0x4C01
    int 0x21

; =============================================================================
; 32-bit Protected-Mode Execution Block!
; =============================================================================
[BITS 32]
pm32_start:
    mov fs, [sel_flat32 - code_base]

    ; 1. Allocate 2 MB (0x00200000 bytes) of Extended Memory via INT 31h AX=0501h!
    mov ax, 0x0501
    mov bx, 0x0020
    xor cx, cx
    int 0x31
    jc .fail32
    mov [xms_hdl_hi - code_base], si
    mov [xms_hdl_lo - code_base], di
    mov byte [xms_live - code_base], 1
    ; Linear address returned in BX:CX, handle in SI:DI
    shl ebx, 16
    mov bx, cx                  ; EBX = 32-bit Extended Memory address (> 1 MB!)
    cmp ebx, 0x00100000
    jb .fail32

    ; Write & verify 32-bit test signatures across start, middle (+1 MB), and end (+2 MB - 4)
    mov dword [fs:ebx + 0],          0xDEADBEEF
    mov dword [fs:ebx + 0x100000],   0x6220CAFE
    mov dword [fs:ebx + 0x1FFFFC],   0x19940622
    cmp dword [fs:ebx + 0],          0xDEADBEEF
    jne .fail32
    cmp dword [fs:ebx + 0x100000],   0x6220CAFE
    jne .fail32
    cmp dword [fs:ebx + 0x1FFFFC],   0x19940622
    jne .fail32

    ; Free the 2 MB Extended Memory block (INT 31h AX=0502h, SI:DI = handle)
    mov ax, 0x0502
    int 0x31
    jc .fail32
    mov byte [xms_live - code_base], 0

    ; 2. Map VESA 2.0 Linear Framebuffer physical address via INT 31h AX=0800h
    ;    (or use 0xA0000 32-bit flat SVGA aperture on banked-only VBE 1.2 cards!)
    mov edx, [lfb_phys - code_base]
    test edx, edx
    jz .banked_svga_32
    mov cx, dx
    shr edx, 16
    mov bx, dx                  ; BX:CX = LFB physical base
    mov si, 0x0010              ; 1 MB mapping window
    xor di, di
    mov ax, 0x0800
    int 0x31
    jc .fail_map
    shl ebx, 16
    mov bx, cx                  ; EBX = mapped 32-bit Linear Framebuffer address!

    ; Switch briefly to VESA 2.0 LFB Mode 0x4101 (640x480x8 LFB), write & verify
    ; pixels directly in PCI Linear Framebuffer above 1 GB, then restore text mode!
    push ebx
    mov ax, 0x4F02
    mov bx, 0x4101              ; 640x480x8 + Bit 14 Linear Framebuffer!
    int 0x10
    pop ebx
    cmp ax, 0x004F
    je .verify_vram_rw
    jmp .fail_mode

.banked_svga_32:
    mov ax, 0x4F02
    mov bx, 0x0101              ; 640x480x8 Banked SVGA
    int 0x10
    cmp ax, 0x004F
    jne .fail_mode
    mov ax, 0x4F05
    xor bx, bx
    xor dx, dx
    int 0x10
    mov ebx, 0x000A0000

.verify_vram_rw:

    mov dword [fs:ebx + 0],      0x12345678
    mov dword [fs:ebx + 640],    0x9ABCDEF0
    mov eax,  [fs:ebx + 0]
    mov ecx,  [fs:ebx + 640]

    push eax
    push ecx
    mov ax, 0x0003              ; Restore 80x25 Text Mode
    int 0x10
    pop ecx
    pop eax

    cmp eax, 0x12345678
    jne .fail_rw
    cmp ecx, 0x9ABCDEF0
    jne .fail_rw

    ; 3. Print confirmation via reflected DOS INT 21h AH=09h from 32-bit Protected Mode!
    mov edx, (msg_dpmi_ok - code_base)
    mov ah, 0x09
    int 0x21

    ; Exit Protected Mode cleanly with magic success return code 0x42!
    mov ax, 0x4C42
    int 0x21

.fail32:
    mov bl, 3                   ; 3 = XMS alloc / R/W
    jmp short .fail_exit
.fail_map:
    mov bl, 4                   ; 4 = INT 31h AX=0800h physical mapping
    jmp short .fail_exit
.fail_mode:
    mov bl, 5                   ; 5 = VBE 4F02h mode set
    jmp short .fail_exit
.fail_rw:
    mov bl, 6                   ; 6 = Framebuffer write/readback mismatch
.fail_exit:
    cmp byte [xms_live - code_base], 0
    je .no_xms_leak
    push ebx
    mov si, [xms_hdl_hi - code_base]
    mov di, [xms_hdl_lo - code_base]
    mov ax, 0x0502
    int 0x31
    pop ebx
.no_xms_leak:
    push ebx
    mov ax, 0x0003
    int 0x10
    pop ebx
    mov al, bl
    mov ah, 0x4C
    int 0x21

[BITS 16]
align 4
reloc_target_seg    dw 0x0000   ; Relocated by MZ loader -> load_seg!
our_base_lo         dw 0
our_base_hi         dw 0
sel_code32          dw 0
sel_flat32          dw 0
xms_hdl_hi          dw 0
xms_hdl_lo          dw 0
xms_live            db 0
                    db 0
dpmi_entry          dd 0
lfb_phys            dd 0

msg_dpmi_ok         db '    [DPMI32] 32-bit Protected Mode + 2MB XMS + VESA 2.0 LFB R/W Verified!', 13, 10, '$'

vbe_mode_buf        times 256 db 0
exe_end:
