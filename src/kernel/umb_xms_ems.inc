; =============================================================================
; JLITDOS Memory Subsystem: Hardware UMB Unlocker, XMS 3.0, and LIM EMS 4.0
; src/kernel/umb_xms_ems.inc (Runs inside HMA at FFFF:xxxx, zero low RAM!)
; =============================================================================

%define MAX_XMS_HANDLES     64
%define MAX_EMS_HANDLES     32

; XMS Handle Entry (16 bytes):
;   +0: byte flags (0=free, 1=allocated, 2=free_pool_block)
;   +1: byte lock_count
;   +2: word reserved
;   +4: dword base_kb  (physical address in KB, e.g. 1088 = 0x110000)
;   +8: dword size_kb
;  +12: dword reserved

; -----------------------------------------------------------------------------
; enable_a20_full: Enables A20 via Fast Port 0x92 + BIOS INT 15h + 8042 KBC
; -----------------------------------------------------------------------------
enable_a20_full:
    push ax
    ; 1. Try BIOS INT 15h AX=2401h (via <640 KB A20-safe wrapper)
    mov ax, 0x2401
    call LOW_STUB_SEG:LS_CALL_INT15
    ; 2. Fast A20 (Port 0x92, guarding floating 0xFF and bit 0 reset)
    in al, 0x92
    cmp al, 0xFF
    jne .p92_ok
    xor al, al
.p92_ok:
    or al, 0x02
    and al, 0xFE                ; Never pulse bit 0 (fast reset!)
    out 0x92, al
    mov byte [cs:xms_a20_state], 1
    pop ax
    ret

; -----------------------------------------------------------------------------
; check_a20_enabled: Returns AX=1 if A20 enabled, AX=0 if disabled (wrapped)
; -----------------------------------------------------------------------------
check_a20_enabled:
    push ds
    push es
    push si
    push di
    xor ax, ax
    mov ds, ax
    mov ax, 0xFFFF
    mov es, ax
    mov si, 0x0500
    mov di, 0x0510
    mov al, [ds:si]
    push ax
    mov ah, [es:di]
    push ax
    mov byte [ds:si], 0x00
    mov byte [es:di], 0xFF
    cmp byte [ds:si], 0xFF
    pop ax
    mov [es:di], ah
    pop ax
    mov [ds:si], al
    mov ax, 0
    je .wrapped
    mov ax, 1
.wrapped:
    pop di
    pop si
    pop es
    pop ds
    ret

; -----------------------------------------------------------------------------
; PCI BIOS v2.0+ Config Helpers (INT 1Ah AX=B1xxh via A20-safe Low Stub!)
; The PCI BIOS hides whether the host bridge uses Configuration Mechanism #1 or #2,
; and these calls never touch ports 0xCF8/0xCFC on machines without PCI.
; -----------------------------------------------------------------------------
pci_bios_check:
    ; Out: CF=0 if PCI BIOS present, CF=1 if absent
    pushad
    xor edi, edi
    xor edx, edx
    mov ax, 0xB101
    call LOW_STUB_SEG:LS_CALL_INT1A
    jc .no
    test ah, ah
    jnz .no
    cmp edx, 0x20494350         ; 'PCI '
    jne .no
    popad
    clc
    ret
.no:
    popad
    stc
    ret

pci_bios_read_dword_00:
    ; In: DI = register offset (dword-aligned) on Bus 0, Dev 0, Func 0
    ; Out: CF=0 -> EAX = 32-bit config value; CF=1 on error
    push ebx
    push ecx
    push edx
    push esi
    push edi
    mov ax, 0xB10A
    xor bx, bx
    call LOW_STUB_SEG:LS_CALL_INT1A
    jc .err
    test ah, ah
    jnz .err
    mov eax, ecx
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    clc
    ret
.err:
    mov eax, 0xFFFFFFFF
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    stc
    ret

pci_bios_read_byte_00:
    ; In: BX = register offset on Bus 0, Dev 0, Func 0 -> Out: AL = byte value (CF=0), CF=1 on err
    push ebx
    push ecx
    push edx
    push esi
    push edi
    mov di, bx
    xor bx, bx
    mov ax, 0xB108
    call LOW_STUB_SEG:LS_CALL_INT1A
    jc .err_b
    test ah, ah
    jnz .err_b
    mov al, cl
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    clc
    ret
.err_b:
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    stc
    ret

pci_bios_write_byte_00:
    ; In: BX = register offset, CL = byte value on Bus 0, Dev 0, Func 0
    push eax
    push ebx
    push ecx
    push edx
    push esi
    push edi
    mov di, bx
    xor bx, bx
    mov ax, 0xB10B
    call LOW_STUB_SEG:LS_CALL_INT1A
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    pop eax
    ret

; Checks if a 16 KB window (index BP = 0..7 -> segment 0xC800 + BP*0x0400) is blank
; (all words == 0xFFFF or all words == 0x0000). Protects shadowed/128KB BIOS code!
; Out: CF=0 if blank (safe to unlock as RAM), CF=1 if non-blank code/data present!
check_win_16k_blank:
    push ax
    push cx
    push di
    push es
    mov ax, bp
    shl ax, 10                  ; * 0x0400
    add ax, 0xC800
    mov es, ax
    xor di, di
    mov ax, [es:di]
    cmp ax, 0xFFFF
    je .scan_same
    test ax, ax
    jnz .not_blank
.scan_same:
    mov cx, 8192                ; 8192 words = 16 KB
    cld
    repe scasw
    jne .not_blank
    pop es
    pop di
    pop cx
    pop ax
    clc
    ret
.not_blank:
    pop es
    pop di
    pop cx
    pop ax
    stc
    ret

; -----------------------------------------------------------------------------
; init_hardware_umbs:
;   1. Considers the ten 16 KB windows C800h..EFFFh. A window is rejected if it
;      overlaps an Option ROM (0x55AA header + [seg:2]*512 byte span), or if it
;      lies in the E-segment (possible System BIOS code/data) and is not blank.
;   2. On chipsets with known PAM shadow registers, never touches a window the
;      BIOS already mapped R/W (BIOS runtime RAM), and unlocks the rest as RAM.
;   3. Keeps only windows that pass a non-destructive RAM test, places the 64 KB
;      LIM EMS 4.0 page frame on the highest 4 consecutive usable windows, and
;      chains every remaining run of usable windows into the UMB MCB chain
;      (separate runs are joined by 'SC' system MCBs spanning the gaps).
; -----------------------------------------------------------------------------
init_hardware_umbs:
    pushad
    push ds
    push es

    ; Build 16 KB window state map in CS:umb_win_safe[0..9] covering C800h..EFFFh
    ; Index i (0..9) corresponds to segment (0xC800 + i * 0x0400) .. +0x03FF.
    ; States: 0 = unusable, 1 = usable UMB, 2 = reserved for EMS page frame.
    push cs
    pop es
    mov di, umb_win_safe
    mov cx, UMB_WIN_COUNT
    mov al, 1                   ; Default candidate = 1
    rep stosb

    ; Scan C000h..EFFFh every 2 KB (0x80 paras) for 0x55AA Option ROM headers
    ; and mark every 16 KB window overlapped by [rom_seg .. rom_seg + [2]*32] unusable.
    mov bx, 0xC000
.rom_scan:
    cmp bx, UMB_SCAN_END_SEG
    jae .check_pci_pam
    mov es, bx
    cmp word [es:0x0000], 0xAA55
    jne .rom_next_2k
    movzx ax, byte [es:0x0002]  ; Size in 512-byte blocks
    test ax, ax
    jnz .rom_sz_ok
    mov ax, 16                  ; Fallback 8 KB if length byte 0
.rom_sz_ok:
    shl ax, 5                   ; Convert 512B blocks -> paragraphs (* 32)
    mov cx, bx                  ; CX = rom_start_seg
    mov dx, bx
    add dx, ax                  ; DX = rom_end_seg (clamp on 16-bit overflow!)
    jnc .rom_end_ok
    mov dx, UMB_SCAN_END_SEG
.rom_end_ok:

    ; Mark any overlapped 16 KB window i (0..9: C800h..EFFFh) as unusable (0)
    xor si, si
.mark_win:
    cmp si, UMB_WIN_COUNT
    jae .adv_past_rom
    mov di, si
    shl di, 10                  ; * 0x0400
    add di, 0xC800              ; win_start = DI, win_end = DI + 0x0400
    mov ax, di
    add ax, 0x0400
    ; Overlaps if (rom_start < win_end) && (rom_end > win_start)
    cmp cx, ax
    jae .mark_nx
    cmp dx, di
    jbe .mark_nx
    mov byte [cs:umb_win_safe + si], 0
.mark_nx:
    inc si
    jmp .mark_win

.adv_past_rom:
    ; Align DX up to next 2 KB boundary (0x80 paras)
    add dx, 0x007F
    and dx, 0xFF80
    cmp dx, bx
    ja .set_bx_dx
    add bx, 0x0080
    jmp .rom_scan
.set_bx_dx:
    mov bx, dx
    jmp .rom_scan

.rom_next_2k:
    add bx, 0x0080
    jmp .rom_scan

.check_pci_pam:
    mov ax, LOW_STUB_SEG
    mov ds, ax

    ; The E-segment (E000h..EFFFh) may hold System BIOS code (128 KB BIOS ROMs) or
    ; BIOS runtime data: only consider those windows when they read back blank.
    mov bp, 6
.eseg_lp:
    cmp byte [cs:umb_win_safe + bp], 0
    je .eseg_nx
    call check_win_16k_blank
    jnc .eseg_nx
    mov byte [cs:umb_win_safe + bp], 0
.eseg_nx:
    inc bp
    cmp bp, UMB_WIN_COUNT
    jb .eseg_lp

    ; Verify PCI BIOS exists before querying Host Bridge 00:00.0
    call pci_bios_check
    jc near .scan_ram

    xor di, di
    call pci_bios_read_dword_00
    jc near .scan_ram
    cmp ax, 0x8086              ; Intel Northbridge?
    jne near .scan_ram

    shr eax, 16                 ; AX = Intel Northbridge Device ID
    cmp ax, 0x29C0              ; Intel Q35 (PAM0 = 0x90)
    je .is_q35

    ; Intel host bridges with PAM0..PAM6 shadow registers at 0x59..0x5F:
    ;   0x0483 = 82424TX/ZX Saturn / Saturn II
    ;   0x04A3 = 82434LX/NX Mercury / Neptune
    ;   0x122D = 82437FX (430FX), 0x1237 = 82441FX (440FX), 0x1250 = 82439HX (430HX)
    ;   0x7030 = 82437VX (430VX), 0x7100 = 82439TX (430TX), 0x7180 = 82443LX (440LX)
    ;   0x7190/0x7192 = 82443BX/ZX (440BX/ZX), 0x71A0 = 82443GX (440GX)
    mov si, intel_pam59_ids
.chk_id_lp:
    mov bx, [cs:si]
    test bx, bx
    jz near .scan_ram
    cmp ax, bx
    je .is_pam59
    add si, 2
    jmp .chk_id_lp

.is_q35:
    mov si, 0x0090
    jmp .unlock_pam
.is_pam59:
    mov si, 0x0059              ; PAM0 = 0x59 (PAM2..PAM5 = 0x5B..0x5E)

.unlock_pam:
    ; Unlock PAM2..PAM6 (indices di = 2..6 -> win_idx = (di-2)*2 and (di-2)*2 + 1)
    ; Never overwrite BIOS R/W windows (WE=1) or non-blank shadowed BIOS ROM!
    mov di, 2
.pam_loop:
    cmp di, 6
    ja .scan_ram

    mov bx, si
    add bx, di
    call pci_bios_read_byte_00  ; AL = current PAM byte!
    jc .next_pam
    mov cl, al

    mov bp, di
    sub bp, 2
    shl bp, 1                   ; BP = win_idx (0..7)

    ; Check low nibble (win_idx = BP)
    test al, 0x02               ; Already BIOS R/W RAM (ZoneLow)?
    jnz .mark_lo_unsafe
    cmp byte [cs:umb_win_safe + bp], 0
    je .chk_hi_nib
    test al, 0x01               ; Already BIOS Read-Shadowed (RE=1)?
    jnz .verify_lo_blank
    cmp bp, 6                   ; E-segment (possible System BIOS) -> must be blank
    jb .unlock_lo
.verify_lo_blank:
    call check_win_16k_blank
    jc .mark_lo_unsafe
.unlock_lo:
    and cl, 0xF0
    or cl, 0x03                 ; Unlock R/W Shadow RAM!
    jmp .chk_hi_nib
.mark_lo_unsafe:
    mov byte [cs:umb_win_safe + bp], 0

.chk_hi_nib:
    inc bp                      ; BP = odd win_idx
    test al, 0x20               ; Already BIOS R/W RAM?
    jnz .mark_hi_unsafe
    cmp byte [cs:umb_win_safe + bp], 0
    je .write_pam_reg
    test al, 0x10               ; Already BIOS Read-Shadowed (RE=1)?
    jnz .verify_hi_blank
    cmp bp, 6                   ; E-segment (possible System BIOS) -> must be blank
    jb .unlock_hi
.verify_hi_blank:
    call check_win_16k_blank
    jc .mark_hi_unsafe
.unlock_hi:
    and cl, 0x0F
    or cl, 0x30                 ; Unlock R/W Shadow RAM!
    jmp .write_pam_reg
.mark_hi_unsafe:
    mov byte [cs:umb_win_safe + bp], 0

.write_pam_reg:
    cmp cl, al
    je .next_pam
    mov bx, si
    add bx, di
    call pci_bios_write_byte_00
.next_pam:
    inc di
    jmp .pam_loop

.scan_ram:
    ; 1. Every remaining candidate window must hold real, writable RAM.
    xor bp, bp
.ram_lp:
    cmp byte [cs:umb_win_safe + bp], 1
    jne .ram_nx
    mov ax, bp
    shl ax, 10
    add ax, UMB_SCAN_START_SEG
    call verify_16k_ram
    jnc .ram_nx
    mov byte [cs:umb_win_safe + bp], 0
.ram_nx:
    inc bp
    cmp bp, UMB_WIN_COUNT
    jb .ram_lp

    ; 2. LIM EMS 4.0 64 KB page frame = highest run of 4 consecutive usable windows
    ;    (keeps the UMB area below it as large and contiguous as possible).
    mov byte [ds:LS_EMS_ENABLED], 0
    mov word [cs:ems_cur_frame_seg], EMS_FRAME_SEG
    mov bp, UMB_WIN_COUNT - 4
.ems_lp:
    mov si, bp
    mov cx, 4
.ems_chk:
    cmp byte [cs:umb_win_safe + si], 1
    jne .ems_next
    inc si
    loop .ems_chk
    mov ax, bp
    shl ax, 10
    add ax, UMB_SCAN_START_SEG
    mov [cs:ems_cur_frame_seg], ax
    mov byte [ds:LS_EMS_ENABLED], 1
    mov si, bp
    mov cx, 4
.mark_frame:
    mov byte [cs:umb_win_safe + si], 2
    inc si
    loop .mark_frame
    jmp .build_umbs
.ems_next:
    dec bp
    jns .ems_lp

.build_umbs:
    ; 3. Chain every run of usable windows into the UMB MCB chain.
    mov word [ds:LS_FIRST_UMB_SEG], 0
    mov word [ds:LS_UMB_TOTAL_PARAS], 0
    mov word [cs:umb_prev_mcb], 0
    xor bp, bp
.run_scan:
    cmp bp, UMB_WIN_COUNT
    jae .runs_done
    cmp byte [cs:umb_win_safe + bp], 1
    je .run_start
    inc bp
    jmp .run_scan
.run_start:
    mov si, bp
.run_ext:
    inc bp
    cmp bp, UMB_WIN_COUNT
    jae .run_end
    cmp byte [cs:umb_win_safe + bp], 1
    je .run_ext
.run_end:
    mov ax, si
    shl ax, 10
    add ax, UMB_SCAN_START_SEG      ; AX = region start segment
    mov dx, bp
    shl dx, 10
    add dx, UMB_SCAN_START_SEG      ; DX = region end segment (exclusive)
    call umb_link_region
    jmp .run_scan

.runs_done:
    mov si, [ds:LS_FIRST_UMB_SEG]
    test si, si
    jz .no_umbs
    mov [ds:LS_SYSVARS + 0x64], si

    ; Build the MS-DOS 6.22 'SC' Bridge MCB at [LS_BRIDGE_MCB_SEG] (top of conv RAM - 1)
    ; Spanning from LS_BRIDGE_MCB_SEG + 1 up to SI (first UMB MCB)!
    mov bx, [ds:LS_BRIDGE_MCB_SEG]
    mov es, bx
    mov byte [es:MCB_TYPE], MCB_SIG_CONT
    mov word [es:MCB_OWNER], MCB_OWNER_DOS
    mov ax, si
    sub ax, bx
    dec ax
    mov word [es:MCB_SIZE], ax
    mov dword [es:MCB_NAME], 'SC  '
    mov dword [es:MCB_NAME + 4], '    '
    jmp .done

.no_umbs:
    mov word [ds:LS_FIRST_UMB_SEG], 0
    mov word [ds:LS_UMB_TOTAL_PARAS], 0
    mov word [ds:LS_SYSVARS + 0x64], 0xFFFF

.done:
    pop es
    pop ds
    popad
    ret

; -----------------------------------------------------------------------------
; umb_link_region: Appends UMB region [AX .. DX) (segments) to the UMB MCB chain.
;   A new region gets a free 'Z' MCB. If a previous region exists, it is shrunk by
;   one paragraph and an 'SC' system MCB (owner 0008h) is placed in that paragraph,
;   spanning the gap (ROM / EMS page frame) up to the new region -- exactly the
;   MS-DOS 6.22 layout, so chain walkers and MEM see one continuous UMB chain.
;   DS = LOW_STUB_SEG.
; -----------------------------------------------------------------------------
umb_link_region:
    push ax
    push bx
    push cx
    push es
    mov es, ax
    mov byte [es:MCB_TYPE], MCB_SIG_END
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    mov cx, dx
    sub cx, ax
    dec cx
    mov [es:MCB_SIZE], cx
    mov dword [es:MCB_NAME], 0
    mov dword [es:MCB_NAME + 4], 0
    add [ds:LS_UMB_TOTAL_PARAS], cx

    mov bx, [cs:umb_prev_mcb]
    test bx, bx
    jnz .chain_prev
    mov [ds:LS_FIRST_UMB_SEG], ax
    jmp .save
.chain_prev:
    mov es, bx
    mov byte [es:MCB_TYPE], MCB_SIG_CONT
    dec word [es:MCB_SIZE]
    dec word [ds:LS_UMB_TOTAL_PARAS]
    mov cx, [cs:umb_prev_end]
    dec cx                      ; CX = gap MCB segment (last para of previous region)
    mov es, cx
    mov byte [es:MCB_TYPE], MCB_SIG_CONT
    mov word [es:MCB_OWNER], MCB_OWNER_DOS
    mov bx, ax
    sub bx, cx
    dec bx
    mov [es:MCB_SIZE], bx       ; Next MCB = gap + 1 + size = new region start
    mov dword [es:MCB_NAME], 'SC  '
    mov dword [es:MCB_NAME + 4], '    '
.save:
    mov [cs:umb_prev_mcb], ax
    mov [cs:umb_prev_end], dx
    pop es
    pop cx
    pop bx
    pop ax
    ret

; Checks if 16 KB window at segment AX contains any 0x55AA Option ROM signature
; Returns ZF=1 if NO ROM found, ZF=0 if ROM found
check_window_has_rom:
    push es
    push bx
    push cx
    mov bx, ax
    mov cx, 8                   ; Check every 2 KB boundary (8 * 2 KB = 16 KB)
.lp:
    mov es, bx
    cmp word [es:0x0000], 0xAA55
    je .found_rom
    add bx, 0x0080
    loop .lp
    xor ax, ax                  ; ZF = 1 (safe, no ROM)
    jmp .out
.found_rom:
    or ax, 1                    ; ZF = 0 (ROM present!)
.out:
    pop cx
    pop bx
    pop es
    ret

; Non-destructive RAM probe for 4 KB at segment AX (CF=0 if writable RAM, CF=1 if not)
verify_4k_ram:
    push es
    push bx
    push dx
    mov es, ax
    cmp word [es:0x0000], 0xAA55
    je .fail
    mov dx, [es:0x0010]
    mov word [es:0x0010], 0x55AA
    out 0xEB, al                ; Tiny I/O delay to flush bus capacitance
    cmp word [es:0x0010], 0x55AA
    jne .fail_restore
    mov word [es:0x0010], 0xAA55
    out 0xEB, al
    cmp word [es:0x0010], 0xAA55
    jne .fail_restore
    mov [es:0x0010], dx
    ; Also verify end of 4 KB block
    mov dx, [es:0x0FF0]
    mov word [es:0x0FF0], 0x1234
    out 0xEB, al
    cmp word [es:0x0FF0], 0x1234
    mov [es:0x0FF0], dx
    jne .fail
    clc
    jmp .ret
.fail_restore:
    mov [es:0x0010], dx
.fail:
    stc
.ret:
    pop dx
    pop bx
    pop es
    ret

verify_16k_ram:
    push ax
    push cx
    mov cx, 4
.lp:
    call verify_4k_ram
    jc .out
    add ax, 0x0100
    loop .lp
    clc
.out:
    pop cx
    pop ax
    ret

; =============================================================================
; XMS 3.0 Extended Memory Manager (HIMEM.SYS Compatible, Zero Conventional RAM)
; =============================================================================
init_xms_manager:
    pushad
    push ds
    push es

    mov ax, LOW_STUB_SEG
    mov ds, ax

    ; Detect Extended Memory (> 1 MB) via INT 15h E820h ('SMAP'), E801h, fallback AH=88h!
    ; Some BIOSes implement E820h + 88h but not E801h, and AH=88h caps at 64 MB,
    ; so querying E820h first reports the full extended memory pool.
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    xor ebx, ebx
    mov word [cs:e820_iter_guard], 32
    mov dword [cs:e820_best_kb], 0
.e820_lp:
    mov di, 0x03E0              ; Scratch 24-byte E820 buffer in LOW_STUB_SEG (<640 KB)
    mov eax, 0x0000E820
    mov edx, 0x534D4150         ; 'SMAP'
    mov ecx, 20
    call LOW_STUB_SEG:LS_CALL_INT15
    jc .e820_done
    cmp eax, 0x534D4150
    jne .e820_done
    cmp dword [es:0x03E0 + 16], 1       ; Type 1 = Usable RAM?
    jne .e820_next
    cmp dword [es:0x03E0 + 4], 0        ; Base < 4 GB?
    jne .e820_next
    cmp dword [es:0x03E0 + 0], 0x00100000 ; Starts at 1 MB (0x100000)?
    jne .e820_next
    mov eax, [es:0x03E0 + 8]            ; Length low 32 bits
    mov edx, [es:0x03E0 + 12]           ; Length high 32 bits
    shrd eax, edx, 10                   ; Bytes -> KB
    cmp eax, [cs:e820_best_kb]
    jbe .e820_next
    mov [cs:e820_best_kb], eax
.e820_next:
    test ebx, ebx
    jz .e820_done
    dec word [cs:e820_iter_guard]
    jnz .e820_lp
.e820_done:
    pop es
    mov eax, [cs:e820_best_kb]
    cmp eax, 256
    jae .got_ext_kb

    xor eax, eax
    xor ebx, ebx
    xor ecx, ecx
    xor edx, edx
    mov ax, 0xE801
    call LOW_STUB_SEG:LS_CALL_INT15
    jc .fallback_88
    test ax, ax
    jnz .use_ax_bx
    mov ax, cx
    mov bx, dx
.use_ax_bx:
    ; AX = KB between 1M..16M (max 15360), BX = 64KB blocks above 16M
    movzx eax, ax
    movzx ebx, bx
    shl ebx, 6                  ; Convert 64 KB blocks to KB
    add eax, ebx
    cmp eax, 256
    jae .got_ext_kb

.fallback_88:
    mov ah, 0x88
    call LOW_STUB_SEG:LS_CALL_INT15
    movzx eax, ax
    cmp eax, 256
    jae .got_ext_kb
    mov eax, 15360              ; Default 15 MB if BIOS underreports

.got_ext_kb:
    ; Subtract 64 KB for HMA (0x100000..0x10FFFF) -> pool starts at 0x110000 (1088 KB)
    cmp eax, 64
    jbe .tiny_ext
    sub eax, 64
    jmp .init_pool
.tiny_ext:
    xor eax, eax

.init_pool:
    ; Reserve EMS backing pool (4096 KB) if EMS 4.0 enabled and >= 6144 KB available
    mov ebx, 1088               ; Start physical KB = 1088 KB (0x110000)
    cmp byte [ds:LS_EMS_ENABLED], 0
    je .check_dpmi_res
    cmp eax, (EMS_POOL_SIZE_KB + 1024)
    jb .disable_ems
    mov [cs:ems_backing_phys_kb], ebx
    add ebx, EMS_POOL_SIZE_KB
    sub eax, EMS_POOL_SIZE_KB
    jmp .check_dpmi_res
.disable_ems:
    mov byte [ds:LS_EMS_ENABLED], 0

.check_dpmi_res:
    ; Reserve 256 KB for DPMI 0.9 host tables/stacks above EMS pool
    mov dword [cs:dpmi_host_phys_kb], 0
    cmp eax, 512
    jb .store_xms
    mov [cs:dpmi_host_phys_kb], ebx
    add ebx, 256
    sub eax, 256

.store_xms:
    mov [ds:LS_XMS_TOTAL_KB], eax
    mov ecx, eax
    cmp ecx, 0xFFFF
    jbe .sv45_ok
    mov ecx, 0xFFFF
.sv45_ok:
    mov [ds:LS_SYSVARS + 0x45], cx

    ; Clear XMS handle table in HMA (preserve EAX = total free XMS KB!)
    push eax
    push cs
    pop es
    mov di, xms_handles
    mov cx, (MAX_XMS_HANDLES * 16) / 2
    xor ax, ax
    rep stosw
    pop eax

    ; Handle slot 0 = initial free pool block spanning [EBX .. EBX + EAX]
    test eax, eax
    jz .done
    mov byte [cs:xms_handles + 0], 2        ; 2 = free pool block
    mov byte [cs:xms_handles + 1], 0
    mov [cs:xms_handles + 4], ebx           ; base_kb
    mov [cs:xms_handles + 8], eax           ; size_kb

.done:
    pop es
    pop ds
    popad
    ret

; -----------------------------------------------------------------------------
; hma_xms_dispatcher: Full XMS 3.0 Far Call Handler
; -----------------------------------------------------------------------------
hma_xms_dispatcher:
    cmp ah, 0x00
    je .ver
    cmp ah, 0x01
    je .req_hma
    cmp ah, 0x02
    je .rel_hma
    cmp ah, 0x03
    je .en_a20
    cmp ah, 0x04
    je .dis_a20
    cmp ah, 0x05
    je .en_a20
    cmp ah, 0x06
    je .dis_a20
    cmp ah, 0x07
    je .qry_a20
    cmp ah, 0x08
    je .qry_emb
    cmp ah, 0x88
    je .qry_emb32
    cmp ah, 0x09
    je .alloc_emb
    cmp ah, 0x89
    je .alloc_emb32
    cmp ah, 0x0A
    je .free_emb
    cmp ah, 0x0B
    je .move_emb
    cmp ah, 0x0C
    je .lock_emb
    cmp ah, 0x0D
    je .unlock_emb
    cmp ah, 0x0E
    je near .info_emb
    cmp ah, 0x8E
    je near .info_emb32
    cmp ah, 0x0F
    je near .realloc_emb
    cmp ah, 0x8F
    je near .realloc_emb32
    cmp ah, 0x10
    je near .req_umb
    cmp ah, 0x11
    je near .rel_umb
    xor ax, ax
    mov bl, 0x80                ; Function not implemented
    retf

.ver:
    mov ax, 0x0300              ; XMS v3.00
    mov bx, 0x0301              ; Driver internal revision 3.01
    mov dx, 0x0001              ; HMA exists
    retf

.req_hma:
    ; HMA is owned by JLITDOS kernel (DOS=HIGH)
    xor ax, ax
    mov bl, 0x91                ; HMA already in use
    retf

.rel_hma:
    xor ax, ax
    mov bl, 0x93                ; HMA not allocated to caller
    retf

.en_a20:
    call enable_a20_full
    mov ax, 0x0001
    xor bl, bl
    retf

.dis_a20:
    ; Because DOS runs in HMA (DOS=HIGH), keep physical A20 enabled just like MS HIMEM!
    mov ax, 0x0001
    xor bl, bl
    retf

.qry_a20:
    call check_a20_enabled
    xor bl, bl
    retf

.qry_emb:
    ; 16-bit XMS Query: preserve upper 16 bits of EAX & EDX!
    push ecx
    mov [cs:xms_tmp_eax], eax
    mov [cs:xms_tmp_edx], edx
    call xms_calc_free_kb       ; EAX = largest free KB, EDX = total free KB
    cmp eax, 0xFFFF
    jbe .q16_max
    mov eax, 0xFFFF
.q16_max:
    cmp edx, 0xFFFF
    jbe .q16_tot
    mov edx, 0xFFFF
.q16_tot:
    mov cx, ax
    mov eax, [cs:xms_tmp_eax]
    mov ax, cx
    mov cx, dx
    mov edx, [cs:xms_tmp_edx]
    mov dx, cx
    pop ecx
    xor bl, bl
    test dx, dx
    jnz .q16_ret
    mov bl, 0xA0
.q16_ret:
    retf

.qry_emb32:
    call xms_calc_free_kb       ; EAX = largest, EDX = total
    xor bl, bl
    mov ecx, [cs:xms_highest_phys]
    test edx, edx
    jnz .q32_ret
    mov bl, 0xA0
.q32_ret:
    retf

.alloc_emb:
    mov [cs:xms_tmp_edx], edx
    movzx edx, dx
    call .do_xms_alloc
    push ax
    mov ax, dx
    mov edx, [cs:xms_tmp_edx]
    mov dx, ax
    pop ax
    retf

.alloc_emb32:
    call .do_xms_alloc
    retf

.do_xms_alloc:
    ; Allocate EDX KB from XMS pool; return handle in DX (1..MAX_XMS_HANDLES), AX=1/0, BL=err
    push si
    push di
    push ecx
    push ebx
    mov [cs:xms_tmp_eax], eax
    call xms_alloc_block        ; In: EDX=size_kb -> Out: CF=0, DX=handle; CF=1, BL=err
    jc .alloc_fail
    mov eax, [cs:xms_tmp_eax]
    pop ebx
    xor bl, bl
    pop ecx
    pop di
    pop si
    mov ax, 1
    ret
.alloc_fail:
    mov al, bl
    pop ebx
    mov bl, al
    mov eax, [cs:xms_tmp_eax]
    pop ecx
    pop di
    pop si
    xor ax, ax
    ret

.free_emb:
    push si
    call xms_get_handle_ptr     ; DX = handle -> CS:SI
    jc .bad_handle_si
    cmp byte [cs:si + 1], 0
    jne .locked_err_si
    mov byte [cs:si + 0], 2     ; Convert back to free pool block
    call xms_coalesce_free
    pop si
    mov ax, 1
    xor bl, bl
    retf

.lock_emb:
    push si
    call xms_get_handle_ptr
    jc near .bad_handle_si
    cmp byte [cs:si + 1], 0xFF
    je .lock_ovf_si
    inc byte [cs:si + 1]
    mov [cs:xms_tmp_eax], eax
    mov eax, [cs:si + 4]
    shl eax, 10                 ; Convert KB -> 32-bit physical byte address
    mov bx, ax
    shr eax, 16
    mov dx, ax                  ; DX:BX = 32-bit linear/physical locked address
    mov eax, [cs:xms_tmp_eax]
    pop si
    mov ax, 1
    retf
.lock_ovf_si:
    pop si
    xor ax, ax
    mov bl, 0xAC                ; Lock count overflow
    retf

.unlock_emb:
    push si
    call xms_get_handle_ptr
    jc near .bad_handle_si
    cmp byte [cs:si + 1], 0
    je .not_locked_si
    dec byte [cs:si + 1]
    pop si
    mov ax, 1
    xor bl, bl
    retf
.not_locked_si:
    pop si
    xor ax, ax
    mov bl, 0xAA
    retf

.info_emb:
    push si
    call xms_get_handle_ptr
    jc near .bad_handle_si
    mov [cs:xms_tmp_edx], edx
    mov bh, [cs:si + 1]         ; Lock count
    call xms_count_free_handles ; BL = free handles
    mov edx, [cs:si + 8]
    cmp edx, 0xFFFF
    jbe .info_ok
    mov edx, 0xFFFF
.info_ok:
    mov ax, dx
    mov edx, [cs:xms_tmp_edx]
    mov dx, ax
    pop si
    mov ax, 1
    retf

.info_emb32:
    ; XMS 3.0 AH=8Eh: BH = lock count, CX = free handles, EDX = 32-bit size_kb
    push si
    call xms_get_handle_ptr
    jc near .bad_handle_si
    push bx
    call xms_count_free_handles ; BL = free handles
    movzx cx, bl
    pop bx
    mov bh, [cs:si + 1]
    xor bl, bl
    mov edx, [cs:si + 8]
    pop si
    mov ax, 1
    retf

.realloc_emb:
    mov [cs:xms_tmp_ebx], ebx
    movzx ebx, bx
    call .do_xms_realloc
    push ax
    mov al, bl
    mov ebx, [cs:xms_tmp_ebx]
    mov bl, al
    pop ax
    retf

.realloc_emb32:
    call .do_xms_realloc
    retf

.do_xms_realloc:
    ; DX = handle, EBX = new size in KB -> AX = 1 (BL=0) or AX = 0 (BL=error)
    push si
    push di
    push ecx
    push edx
    mov [cs:xms_tmp_eax], eax
    call xms_coalesce_free
    call xms_get_handle_ptr
    jc .realloc_bad
    cmp byte [cs:si + 1], 0
    jne .realloc_locked
    cmp ebx, [cs:si + 8]
    ja .realloc_grow
    ; Shrinking in place: split remainder into free block if surplus > 0
    mov ecx, [cs:si + 8]
    sub ecx, ebx
    jz .realloc_done
    push si
    call xms_find_empty_slot    ; Returns CS:DI
    jc .no_split
    mov eax, [cs:si + 4]
    add eax, ebx
    mov byte [cs:di + 0], 2
    mov byte [cs:di + 1], 0
    mov word [cs:di + 2], 0
    mov [cs:di + 4], eax
    mov [cs:di + 8], ecx
    mov [cs:si + 8], ebx
.no_split:
    pop si
    call xms_coalesce_free
.realloc_done:
    mov eax, [cs:xms_tmp_eax]
    pop edx
    pop ecx
    pop di
    pop si
    mov ax, 1
    xor bl, bl
    ret

.realloc_grow:
    ; 1. Check if immediately adjacent physical block is free and large enough to grow in-place!
    mov ecx, ebx
    sub ecx, [cs:si + 8]        ; ECX = additional KB needed
    mov eax, [cs:si + 4]
    add eax, [cs:si + 8]        ; EAX = current end_kb
    mov di, xms_handles
    mov dx, MAX_XMS_HANDLES
.rg_adj_lp:
    cmp byte [cs:di], 2
    jne .rg_adj_nx
    cmp [cs:di + 4], eax
    jne .rg_adj_nx
    cmp [cs:di + 8], ecx
    jb .rg_move_alloc
    ; Grow in-place from adjacent free block DI!
    mov [cs:si + 8], ebx
    add [cs:di + 4], ecx
    sub [cs:di + 8], ecx
    jnz .realloc_done
    mov byte [cs:di + 0], 0     ; Exact fit consumed entire neighbor block
    jmp short .realloc_done
.rg_adj_nx:
    add di, 16
    dec dx
    jnz .rg_adj_lp

.rg_move_alloc:
    ; 2. Allocate a new block of EBX KB, copy old data via copy_phys_32, swap into handle SI!
    push si
    push ebx
    mov edx, ebx
    call xms_alloc_block        ; Out: CF=0, DX = temp_handle (1-based), CS:SI = temp slot
    mov di, si                  ; CS:DI = newly allocated slot
    pop ebx
    pop si                      ; CS:SI = caller's original handle slot
    jc .realloc_oom

    ; Copy old_size_kb * 1024 bytes from old base [si+4] to new base [di+4]
    push esi
    push edi
    mov ecx, [cs:si + 8]
    shl ecx, 10
    jz .rg_after_copy
    mov eax, [cs:si + 4]
    shl eax, 10
    mov edx, [cs:di + 4]
    shl edx, 10
    mov esi, eax
    mov edi, edx
    call copy_phys_32
.rg_after_copy:
    pop edi
    pop esi

    ; Swap bases/sizes so caller's handle ID (CS:SI) stays unchanged, and free temp slot DI!
    mov eax, [cs:si + 4]
    mov ecx, [cs:si + 8]
    mov edx, [cs:di + 4]
    mov [cs:si + 4], edx
    mov [cs:si + 8], ebx
    mov byte [cs:di + 0], 2     ; Old region becomes free pool block
    mov byte [cs:di + 1], 0
    mov word [cs:di + 2], 0
    mov [cs:di + 4], eax
    mov [cs:di + 8], ecx
    call xms_coalesce_free
    jmp .realloc_done

.realloc_oom:
    mov al, bl
    mov eax, [cs:xms_tmp_eax]
    mov bl, al
    pop edx
    pop ecx
    pop di
    pop si
    xor ax, ax
    ret
.realloc_bad:
    mov eax, [cs:xms_tmp_eax]
    pop edx
    pop ecx
    pop di
    pop si
    xor ax, ax
    mov bl, 0xA2
    ret
.realloc_locked:
    mov eax, [cs:xms_tmp_eax]
    pop edx
    pop ecx
    pop di
    pop si
    xor ax, ax
    mov bl, 0xAB
    ret
.bad_handle_si:
    pop si
    jmp .bad_handle
.locked_err_si:
    pop si
    jmp .locked_err

.move_emb:
    ; DS:SI -> XMS Move Structure:
    ;   +00: dword length (bytes)
    ;   +04: word  src_handle (0 = real-mode seg:off in +06)
    ;   +06: dword src_offset (or off:seg if src_handle==0)
    ;   +0A: word  dst_handle (0 = real-mode seg:off in +0C)
    ;   +0C: dword dst_offset (or off:seg if dst_handle==0)
    call xms_move_memory
    jc .move_err
    mov ax, 1
    xor bl, bl
    retf
.move_err:
    xor ax, ax
    retf

.req_umb:
    ; Allocate DX paragraphs from our DOS UMB pool!
    push ds
    mov ax, LOW_STUB_SEG
    mov ds, ax
    cmp word [ds:LS_FIRST_UMB_SEG], 0
    je .no_umb_avail
    push cx
    mov cx, dx
    mov dx, MCB_OWNER_DOS
    call umb_raw_alloc          ; Out: CF=0 -> AX=segment, CF=1 -> DX=largest free
    pop cx
    pop ds
    jc .umb_too_small
    mov bx, ax                  ; BX = UMB segment, DX = size
    mov ax, 1
    retf
.umb_too_small:
    xor ax, ax
    mov bl, 0xB0                ; Smaller UMB available (size in DX)
    test dx, dx
    jnz .umb_ret
    mov bl, 0xB1                ; No UMBs available
.umb_ret:
    retf
.no_umb_avail:
    pop ds
    xor ax, ax
    xor dx, dx
    mov bl, 0xB1
    retf

.rel_umb:
    ; DX = segment of UMB to free (must belong to UMB MCB chain!)
    push ds
    push es
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov ax, [ds:LS_FIRST_UMB_SEG]
    test ax, ax
    jz .rel_bad
    cmp dx, ax
    jbe .rel_bad
    cmp dx, 0xF000
    jae .rel_bad
    mov ax, dx
    dec ax
    call mcb_validate_seg
    jc .rel_bad
    mov es, ax
    mov word [es:MCB_OWNER], MCB_OWNER_FREE
    mov dword [es:MCB_NAME], 0
    mov dword [es:MCB_NAME + 4], 0
    call mcb_coalesce_umbs
    pop es
    pop ds
    mov ax, 1
    xor bl, bl
    retf
.rel_bad:
    pop es
    pop ds
    xor ax, ax
    mov bl, 0xB2
    retf

.bad_handle:
    xor ax, ax
    mov bl, 0xA2
    retf
.locked_err:
    xor ax, ax
    mov bl, 0xAB
    retf

; --- XMS Helper Routines ---
xms_calc_free_kb:
    push si
    push cx
    xor eax, eax                ; largest
    xor edx, edx                ; total
    mov dword [cs:xms_highest_phys], 0x10FFFF
    mov si, xms_handles
    mov cx, MAX_XMS_HANDLES
.lp:
    cmp byte [cs:si], 0
    je .nxt
    push eax
    mov eax, [cs:si + 4]
    add eax, [cs:si + 8]
    shl eax, 10
    dec eax
    cmp eax, [cs:xms_highest_phys]
    jbe .not_hi
    mov [cs:xms_highest_phys], eax
.not_hi:
    pop eax
    cmp byte [cs:si], 2
    jne .nxt
    add edx, [cs:si + 8]
    cmp [cs:si + 8], eax
    jbe .nxt
    mov eax, [cs:si + 8]
.nxt:
    add si, 16
    loop .lp
    pop cx
    pop si
    ret

xms_alloc_block:
    ; EDX = requested KB -> CF=0, DX=handle (1..64); CF=1, BL=error
    mov si, xms_handles
    mov cx, MAX_XMS_HANDLES
    mov bx, 1
.find_free_blk:
    cmp byte [cs:si], 2
    jne .next_blk
    cmp [cs:si + 8], edx
    jae .found_blk
.next_blk:
    add si, 16
    inc bx
    loop .find_free_blk
    mov bl, 0xA0                ; Out of XMS memory
    stc
    ret

.found_blk:
    ; If exact match or zero-size request, convert directly
    mov eax, [cs:si + 8]
    cmp eax, edx
    je .exact
    ; Split free block: need an empty slot for the remainder
    call xms_find_empty_slot    ; Returns CS:DI
    jc .no_handles
    sub eax, edx                ; Remainder KB
    mov ecx, [cs:si + 4]
    add ecx, edx                ; Remainder base KB
    mov byte [cs:di + 0], 2
    mov byte [cs:di + 1], 0
    mov word [cs:di + 2], 0
    mov [cs:di + 4], ecx
    mov [cs:di + 8], eax
    mov [cs:si + 8], edx
.exact:
    mov byte [cs:si + 0], 1     ; 1 = allocated
    mov byte [cs:si + 1], 0     ; lock_count = 0
    mov word [cs:si + 2], 0     ; clear DPMI tag
    mov dx, bx                  ; Handle ID (1-based)
    clc
    ret
.no_handles:
    mov bl, 0xA1                ; All XMS handles exhausted
    stc
    ret

xms_find_empty_slot:
    push cx
    mov di, xms_handles
    mov cx, MAX_XMS_HANDLES
.lp:
    cmp byte [cs:di], 0
    je .ok
    add di, 16
    loop .lp
    pop cx
    stc
    ret
.ok:
    pop cx
    clc
    ret

xms_count_free_handles:
    push si
    push cx
    xor bl, bl
    mov si, xms_handles
    mov cx, MAX_XMS_HANDLES
.lp:
    cmp byte [cs:si], 0
    jne .nx
    cmp bl, 0xFF
    je .nx
    inc bl
.nx:
    add si, 16
    loop .lp
    pop cx
    pop si
    ret

xms_get_handle_ptr:
    ; DX = 1..MAX_XMS_HANDLES -> CS:SI, CF=0 if valid allocated handle
    cmp dx, 1
    jb .bad
    cmp dx, MAX_XMS_HANDLES
    ja .bad
    mov si, dx
    dec si
    shl si, 4
    add si, xms_handles
    cmp byte [cs:si], 1
    jne .bad
    clc
    ret
.bad:
    stc
    ret

xms_coalesce_free:
    ; Merge adjacent free pool blocks (state == 2)
    pushad
    mov si, xms_handles
    mov cx, MAX_XMS_HANDLES
.outer:
    cmp byte [cs:si], 2
    jne .next_outer
    mov eax, [cs:si + 4]
    add eax, [cs:si + 8]        ; End of block SI
    mov di, xms_handles
    mov dx, MAX_XMS_HANDLES
.inner:
    cmp di, si
    je .next_inner
    cmp byte [cs:di], 2
    jne .next_inner
    cmp [cs:di + 4], eax
    jne .next_inner
    ; Merge DI into SI and restart scan
    mov ebx, [cs:di + 8]
    add [cs:si + 8], ebx
    mov byte [cs:di], 0
    mov si, xms_handles
    mov cx, MAX_XMS_HANDLES
    jmp .outer
.next_inner:
    add di, 16
    dec dx
    jnz .inner
.next_outer:
    add si, 16
    loop .outer
    popad
    ret

; -----------------------------------------------------------------------------
; xms_move_memory & copy_phys_32:
;   32-bit Flat Physical Block Copy (switches briefly into 32-bit flat data limit
;   with interrupts masked, copies with 32-bit address override, restores 64 KB
;   real-mode limits cleanly so strict real-mode & DPMI callers stay happy!).
; -----------------------------------------------------------------------------
xms_move_memory:
    pushad
    mov bp, sp
    mov ecx, [ds:si + 0]        ; Byte length (XMS spec: must be even!)
    test cl, 1
    jnz .bad_len
    jecxz .ok

    ; Resolve Source 32-bit physical address -> EBX (validating offset + ECX <= block size!)
    mov dx, [ds:si + 4]
    mov eax, [ds:si + 6]
    call xms_resolve_addr       ; Out: CF=0 -> EAX = 32-bit phys addr; CF=1 -> AL = err (0xA3/0xA4)
    jc .bad_src
    mov ebx, eax

    ; Resolve Destination 32-bit physical address -> EDI
    mov dx, [ds:si + 10]
    mov eax, [ds:si + 12]
    call xms_resolve_addr       ; Out: CF=0 -> EAX = 32-bit phys addr; CF=1 -> AL = 0xA3/0xA4
    jc .bad_dst
    mov edi, eax
    mov esi, ebx

    call copy_phys_32
.ok:
    popad
    clc
    ret
.bad_len:
    mov byte [ss:bp + 16], 0xA7 ; BL in pushad frame = 0xA7 (invalid length)
    popad
    stc
    ret
.bad_src:
    mov [ss:bp + 16], al        ; BL = 0xA3 (bad src handle) or 0xA4 (bad src offset)
    popad
    stc
    ret
.bad_dst:
    add al, 2                   ; Map 0xA3/0xA4 -> 0xA5 (bad dst handle) / 0xA6 (bad dst offset)
    mov [ss:bp + 16], al
    popad
    stc
    ret

xms_resolve_addr:
    ; DX = handle (0 = EAX holds seg:off), EAX = offset or seg:off, ECX = byte length
    push ebx
    test dx, dx
    jnz .from_handle
    mov ebx, eax
    shr ebx, 16                 ; Segment
    shl ebx, 4
    movzx eax, ax               ; Offset
    add eax, ebx
    pop ebx
    clc
    ret
.from_handle:
    push si
    call xms_get_handle_ptr
    jc .err_h
    mov ebx, [cs:si + 8]
    shl ebx, 10                 ; Block size in bytes
    cmp eax, ebx
    ja .err_off
    sub ebx, eax
    cmp ecx, ebx
    ja .err_off
    mov ebx, [cs:si + 4]
    shl ebx, 10
    add eax, ebx
    pop si
    pop ebx
    clc
    ret
.err_off:
    mov al, 0xA4
    pop si
    pop ebx
    stc
    ret
.err_h:
    mov al, 0xA3
    pop si
    pop ebx
    stc
    ret

; copy_phys_32: Copies ECX bytes from physical ESI to physical EDI
copy_phys_32:
    push ds
    push es
    pushad
    pushfd
    cli

    ; Ensure A20 enabled (guarding a floating 0xFF Port 0x92 on boards without Fast A20)
    in al, 0x92
    cmp al, 0xFF
    jne .cp_p92
    xor al, al
.cp_p92:
    or al, 2
    and al, 0xFE
    out 0x92, al

    ; Compute linear address of temporary GDT descriptor in HMA (0xFFFF0 + copy_gdtr)
    lgdt [cs:copy_gdtr]
    mov eax, cr0
    or al, 1
    mov cr0, eax
    jmp short $+2
    mov bx, 0x0008              ; 4 GB Flat Data Descriptor
    mov ds, bx
    mov es, bx
    and al, 0xFE
    mov cr0, eax
    jmp short $+2

    xor bx, bx
    mov ds, bx
    mov es, bx

    ; Check overlap direction
    cld
    cmp edi, esi
    jbe .forward
    mov eax, esi
    add eax, ecx
    cmp edi, eax
    jae .forward

    ; Backward copy for overlapping upward move
    std
    lea esi, [esi + ecx - 1]
    lea edi, [edi + ecx - 1]
    db 0x67
    rep movsb
    cld
    jmp .done

.forward:
    push ecx
    shr ecx, 2
    jz .tail
    db 0x67
    rep movsd
.tail:
    pop ecx
    and ecx, 3
    jz .done
    db 0x67
    rep movsb

.done:
    popfd
    popad
    pop es
    pop ds
    ret

align 8
copy_gdt:
    dq 0x0000000000000000       ; 0x00: Null
    dq 0x00CF92000000FFFF       ; 0x08: 32-bit 4 GB Flat R/W Data
    dq 0x000092000000FFFF       ; 0x10: 16-bit 64 KB Data
copy_gdtr:
    dw 23
    dd (0x000FFFF0 + copy_gdt)

; =============================================================================
; LIM EMS 4.0 Expanded Memory Manager (INT 67h, EMMXXXX0 in UMB, 0 B Low RAM!)
; =============================================================================
init_ems_manager:
    pushad
    push ds
    push es

    mov ax, LOW_STUB_SEG
    mov ds, ax
    cmp byte [ds:LS_EMS_ENABLED], 0
    je .done

    ; Allocate a tiny 2-paragraph (32-byte) block in UMB so INT 67h's segment
    ; has the exact character device header 'EMMXXXX0' at offset 0x000A!
    ; (Every DOS game — Wing Commander, X-Wing, Dune II, Monkey Island — checks
    ;  ES = [0000:67h*4 + 2], ES:000Ah == 'EMMXXXX0'!)
    mov cx, 2
    mov dx, MCB_OWNER_DOS
    call umb_raw_alloc
    jc .disable

    mov [ds:LS_EMS_DEV_SEG], ax
    ; Set MCB name to 'EMS40   '
    mov bx, ax
    dec bx
    mov es, bx
    mov dword [es:MCB_NAME], 'EMS4'
    mov dword [es:MCB_NAME + 4], '0   '

    mov es, ax
    ; Populate device header & link into SYSVARS NUL character device chain!
    mov bx, [ds:LS_SYSVARS + 0x22]
    mov cx, [ds:LS_SYSVARS + 0x24]
    mov [es:0x0000], bx
    mov [es:0x0002], cx
    mov word [ds:LS_SYSVARS + 0x22], 0x0000
    mov [ds:LS_SYSVARS + 0x24], ax
    mov word  [es:0x0004], 0xC000
    mov word  [es:0x0006], 0x0012
    mov word  [es:0x0008], 0x0012
    mov dword [es:0x000A], 'EMMX'
    mov dword [es:0x000E], 'XXX0'
    mov byte  [es:0x0012], 0xCB         ; retf
    ; At offset 0x0014: INT 67h entry -> Low Stub A20-safe trampoline -> HMA_VEC_EMS
    mov byte  [es:0x0014], 0xEA         ; jmp far LOW_STUB_SEG:LS_EMS_TRAMP_OFF
    mov word  [es:0x0015], LS_EMS_TRAMP_OFF
    mov word  [es:0x0017], LOW_STUB_SEG

    ; Hook INT 67h in IVT to ES:0014!
    xor bx, bx
    mov ds, bx
    mov word [ds:0x67 * 4 + 0], 0x0014
    mov word [ds:0x67 * 4 + 2], ax

    ; Initialize EMS handle & page allocation tables (256 pages * 16 KB = 4 MB)
    push cs
    pop es
    cld
    mov di, ems_page_owner
    mov cx, 256
    mov ax, 0xFFFF              ; 0xFFFF = free page
    rep stosw

    mov di, ems_handle_used
    mov cx, MAX_EMS_HANDLES
    xor al, al
    rep stosb

    mov di, ems_map_is_saved
    mov cx, MAX_EMS_HANDLES
    rep stosb

    mov di, ems_handle_names
    mov cx, (MAX_EMS_HANDLES * 8) / 2
    xor ax, ax
    rep stosw

    ; Handle 0 (OS handle) always exists per LIM EMS 4.0 spec
    mov byte [cs:ems_handle_used + 0], 1

    ; Mark all 4 physical slots unmapped (0xFFFF)
    mov cx, 4
    mov di, ems_slot_page
    mov ax, 0xFFFF
    rep stosw
    jmp .done

.disable:
    mov byte [ds:LS_EMS_ENABLED], 0
.done:
    pop es
    pop ds
    popad
    ret

; -----------------------------------------------------------------------------
; hma_ems_int67: LIM EMS 4.0 Interrupt 67h Handler
; -----------------------------------------------------------------------------
hma_ems_int67:
    sti
    cld
    cmp ah, 0x40
    je .status
    cmp ah, 0x41
    je .frame
    cmp ah, 0x42
    je .counts
    cmp ah, 0x43
    je .alloc
    cmp ah, 0x44
    je near .map
    cmp ah, 0x45
    je near .free
    cmp ah, 0x46
    je near .ver
    cmp ah, 0x47
    je near .save_map
    cmp ah, 0x48
    je near .rest_map
    cmp ah, 0x4B
    je near .num_handles
    cmp ah, 0x4C
    je near .handle_pages
    cmp ah, 0x4D
    je near .all_handle_pages
    cmp ah, 0x4E
    je near .get_set_page_map
    cmp ah, 0x50
    je near .map_multi
    cmp ah, 0x53
    je near .handle_name
    cmp ah, 0x58
    je near .mappable_array
    mov ah, 0x84                ; Undefined function
    iret

.status:
    xor ah, ah
    iret

.frame:
    mov bx, [cs:ems_cur_frame_seg] ; 64 KB Page Frame (D800h or D000h)
    xor ah, ah
    iret

.counts:
    push cx
    push si
    xor bx, bx
    mov si, ems_page_owner
    mov cx, 256
.cnt_lp:
    cmp word [cs:si], 0xFFFF
    jne .cnt_nx
    inc bx
.cnt_nx:
    add si, 2
    loop .cnt_lp
    mov dx, 256                 ; Total 16 KB pages (4 MB)
    pop si
    pop cx
    xor ah, ah
    iret

.alloc:
    ; BX = number of 16 KB pages -> DX = handle
    test bx, bx
    jz .zero_pages_err
    push cx
    push si
    push di
    ; Check enough free pages (preserving caller AL!)
    push ax
    xor ax, ax
    mov si, ems_page_owner
    mov cx, 256
.chk_p:
    cmp word [cs:si], 0xFFFF
    jne .chk_n
    inc ax
.chk_n:
    add si, 2
    loop .chk_p
    cmp ax, bx
    pop ax
    jb .no_ems_pages

    ; Find free EMS handle (1..MAX_EMS_HANDLES-1)
    mov di, 1
.find_h:
    cmp di, MAX_EMS_HANDLES
    jae .no_ems_handles
    cmp byte [cs:ems_handle_used + di], 0
    je .got_h
    inc di
    jmp .find_h

.got_h:
    mov byte [cs:ems_handle_used + di], 1
    mov byte [cs:ems_map_is_saved + di], 0
    ; Zero 8-byte handle name
    push di
    shl di, 3
    mov dword [cs:ems_handle_names + di + 0], 0
    mov dword [cs:ems_handle_names + di + 4], 0
    pop di
    ; Assign BX pages to handle DI with sequential logical indices 0..BX-1
    xor dx, dx                  ; DX = logical page index
    xor si, si                  ; SI = byte offset (page * 2)
.assign_lp:
    cmp dx, bx
    jae .alloc_ok
    cmp word [cs:ems_page_owner + si], 0xFFFF
    jne .assign_nx
    mov [cs:ems_page_owner + si], di
    mov [cs:ems_page_logidx + si], dx
    inc dx
.assign_nx:
    add si, 2
    cmp si, 512
    jb .assign_lp

.alloc_ok:
    mov dx, di
    pop di
    pop si
    pop cx
    xor ah, ah
    iret
.no_ems_pages:
    pop di
    pop si
    pop cx
    mov ah, 0x88
    iret
.no_ems_handles:
    pop di
    pop si
    pop cx
    mov ah, 0x85
    iret
.zero_pages_err:
    mov ah, 0x89
    iret

.map:
    ; AL = physical page (0..3), BX = logical page (0xFFFF = unmap), DX = handle
    call ems_map_one
    iret

.free:
    cmp dx, MAX_EMS_HANDLES
    jae .bad_ems_h
    push bx
    mov bx, dx
    cmp byte [cs:ems_handle_used + bx], 0
    pop bx
    je .bad_ems_h
    push bx
    push cx
    push si
    push di
    ; Unmap any slots belonging to DX and free pages
    xor si, si                  ; Page index 0..255
.fr_lp:
    mov bx, si
    shl bx, 1
    cmp [cs:ems_page_owner + bx], dx
    jne .fr_nx
    mov word [cs:ems_page_owner + bx], 0xFFFF
    ; Also invalidate slot if currently mapped
    xor di, di
.inv_s:
    cmp [cs:ems_slot_page + di], si
    jne .inv_nx
    mov word [cs:ems_slot_page + di], 0xFFFF
.inv_nx:
    add di, 2
    cmp di, 8
    jb .inv_s
.fr_nx:
    inc si
    cmp si, 256
    jb .fr_lp
    mov bx, dx
    mov byte [cs:ems_map_is_saved + bx], 0
    test dx, dx
    jz .keep_h0
    mov byte [cs:ems_handle_used + bx], 0
    shl bx, 3
    mov dword [cs:ems_handle_names + bx + 0], 0
    mov dword [cs:ems_handle_names + bx + 4], 0
.keep_h0:
    pop di
    pop si
    pop cx
    pop bx
    xor ah, ah
    iret

.ver:
    mov al, 0x40                ; LIM EMS 4.0
    xor ah, ah
    iret

.save_map:
    ; DX = handle -> save 4-slot map into per-handle save slot without clobbering AL!
    cmp dx, MAX_EMS_HANDLES
    jae near .bad_ems_h
    push bx
    push cx
    push si
    push di
    mov bx, dx
    cmp byte [cs:ems_handle_used + bx], 0
    je .sv_bad_h
    cmp byte [cs:ems_map_is_saved + bx], 0
    jne .sv_dup_err
    mov byte [cs:ems_map_is_saved + bx], 1
    mov di, bx
    shl di, 3                   ; 8 bytes per handle
    xor si, si
.sv_lp:
    mov cx, [cs:ems_slot_page + si]
    mov [cs:ems_saved_map + di], cx
    add si, 2
    add di, 2
    cmp si, 8
    jb .sv_lp
    pop di
    pop si
    pop cx
    pop bx
    xor ah, ah
    iret
.sv_dup_err:
    pop di
    pop si
    pop cx
    pop bx
    mov ah, 0x8D                ; Save area already in use for this handle
    iret
.sv_bad_h:
    pop di
    pop si
    pop cx
    pop bx
    jmp .bad_ems_h

.rest_map:
    ; DX = handle -> restore 4-slot map from per-handle save slot, preserving AL!
    cmp dx, MAX_EMS_HANDLES
    jae near .bad_ems_h
    push bx
    push cx
    push si
    push di
    mov bx, dx
    cmp byte [cs:ems_handle_used + bx], 0
    je .sv_bad_h
    cmp byte [cs:ems_map_is_saved + bx], 0
    je .rs_none_err
    mov byte [cs:ems_map_is_saved + bx], 0
    mov di, bx
    shl di, 3
    push ax
    xor cx, cx
.rs_lp:
    mov bx, [cs:ems_saved_map + di]
    mov al, cl
    call ems_swap_slot_raw      ; AL = slot 0..3, BX = global page 0..255 or FFFF
    inc cl
    add di, 2
    cmp cl, 4
    jb .rs_lp
    pop ax
    pop di
    pop si
    pop cx
    pop bx
    xor ah, ah
    iret
.rs_none_err:
    pop di
    pop si
    pop cx
    pop bx
    mov ah, 0x8E                ; No saved page map for this handle
    iret

.num_handles:
    push cx
    push si
    xor bx, bx
    xor si, si
    mov cx, MAX_EMS_HANDLES
.nh_lp:
    cmp byte [cs:ems_handle_used + si], 0
    je .nh_nx
    inc bx
.nh_nx:
    inc si
    loop .nh_lp
    pop si
    pop cx
    xor ah, ah
    iret

.handle_pages:
    cmp dx, MAX_EMS_HANDLES
    jae near .bad_ems_h
    push si
    mov si, dx
    cmp byte [cs:ems_handle_used + si], 0
    pop si
    je near .bad_ems_h
    push si
    xor bx, bx
    xor si, si
.hp_lp:
    cmp [cs:ems_page_owner + si], dx
    jne .hp_nx
    inc bx
.hp_nx:
    add si, 2
    cmp si, 512
    jb .hp_lp
    pop si
    xor ah, ah
    iret

.all_handle_pages:
    ; AH=4Dh: Fill ES:DI with { word handle, word pages } for all active handles -> BX = count
    push cx
    push dx
    push si
    push di
    xor bx, bx
    xor dx, dx
.ahp_h:
    cmp dx, MAX_EMS_HANDLES
    jae .ahp_done
    mov si, dx
    cmp byte [cs:ems_handle_used + si], 0
    je .ahp_nx_h
    xor cx, cx
    xor si, si
.ahp_cnt:
    cmp [cs:ems_page_owner + si], dx
    jne .ahp_cnt_nx
    inc cx
.ahp_cnt_nx:
    add si, 2
    cmp si, 512
    jb .ahp_cnt
    mov [es:di + 0], dx
    mov [es:di + 2], cx
    add di, 4
    inc bx
.ahp_nx_h:
    inc dx
    jmp .ahp_h
.ahp_done:
    pop di
    pop si
    pop dx
    pop cx
    xor ah, ah
    iret

.get_set_page_map:
    ; AH=4Eh: AL=0 Get (ES:DI), AL=1 Set (DS:SI), AL=2 Get & Set, AL=3 Size (AL=8)
    cmp al, 3
    ja .bad_subfn
    je .gspm_size
    push bx
    push cx
    push si
    push di
    cmp al, 1
    je .gspm_set
    ; Get current 8-byte page map into ES:DI
    push si
    xor si, si
    mov cx, 4
.gspm_get_lp:
    mov bx, [cs:ems_slot_page + si]
    mov [es:di], bx
    add si, 2
    add di, 2
    loop .gspm_get_lp
    pop si
    cmp al, 0
    je .gspm_ok
.gspm_set:
    push ax
    xor cl, cl
.gspm_set_lp:
    mov bx, [ds:si]
    mov al, cl
    call ems_swap_slot_raw
    add si, 2
    inc cl
    cmp cl, 4
    jb .gspm_set_lp
    pop ax
.gspm_ok:
    pop di
    pop si
    pop cx
    pop bx
    xor ah, ah
    iret
.gspm_size:
    mov ax, 0x0008              ; AH=0, AL=8 bytes
    iret

.map_multi:
    ; AL=0 (physical page 0..3) or AL=1 (segment address), CX=count, DX=handle, DS:SI -> pairs
    cmp al, 1
    ja .bad_subfn
    push cx
    push si
    push bx
    push bp
    mov bp, ax                  ; Save caller AL (subfunction 0 or 1) in BP low byte
    jcxz .mm_ok
.mm_lp:
    mov bx, [ds:si]             ; Logical page (or 0xFFFF unmap)
    mov ax, [ds:si + 2]         ; Physical page index (AL=0) or segment (AL=1)
    test bp, 0x00FF
    jz .mm_do_one
    sub ax, [cs:ems_cur_frame_seg]
    jb .mm_bad_phys
    test ax, 0x03FF
    jnz .mm_bad_phys
    shr ax, 10                  ; Convert +0x0000..+0x0C00 -> slot 0..3
    cmp ax, 3
    ja .mm_bad_phys
.mm_do_one:
    call ems_map_one
    test ah, ah
    jnz .mm_err
    add si, 4
    loop .mm_lp
.mm_ok:
    mov ax, bp                  ; Restore caller AL
    xor ah, ah
    jmp short .mm_out
.mm_bad_phys:
    mov ax, bp
    mov ah, 0x8B
    jmp short .mm_out
.mm_err:
    mov bh, ah
    mov ax, bp
    mov ah, bh
.mm_out:
    pop bp
    pop bx
    pop si
    pop cx
    iret
.bad_subfn:
    mov ah, 0x8F
    iret

.handle_name:
    ; AH=53h: AL=0 Get 8-byte name (DX -> ES:DI), AL=1 Set 8-byte name (DX <- DS:SI)
    cmp al, 1
    ja .bad_subfn
    cmp dx, MAX_EMS_HANDLES
    jae .bad_ems_h
    push bx
    push cx
    push si
    push di
    mov bx, dx
    cmp byte [cs:ems_handle_used + bx], 0
    je .hn_bad_h
    shl bx, 3
    mov cx, 8
    cmp al, 1
    je .hn_set
.hn_get_lp:
    mov ah, [cs:ems_handle_names + bx]
    mov [es:di], ah
    inc bx
    inc di
    loop .hn_get_lp
    jmp short .hn_ok
.hn_set:
.hn_set_lp:
    mov ah, [ds:si]
    mov [cs:ems_handle_names + bx], ah
    inc si
    inc bx
    loop .hn_set_lp
.hn_ok:
    pop di
    pop si
    pop cx
    pop bx
    xor ah, ah
    iret
.hn_bad_h:
    pop di
    pop si
    pop cx
    pop bx
    jmp short .bad_ems_h

.mappable_array:
    ; AH=58h: AL=0 Get { word seg, word phys_page } * 4 into ES:DI, CX=4; AL=1 Get count CX=4
    cmp al, 1
    ja .bad_subfn
    je .ma_cnt
    push ax
    push bx
    push di
    mov ax, [cs:ems_cur_frame_seg]
    xor bx, bx
.ma_lp:
    mov [es:di + 0], ax
    mov [es:di + 2], bx
    add ax, 0x0400
    add di, 4
    inc bx
    cmp bx, 4
    jb .ma_lp
    pop di
    pop bx
    pop ax
.ma_cnt:
    mov cx, 4
    xor ah, ah
    iret

.bad_ems_h:
    mov ah, 0x83
    iret

; ems_map_one: AL = slot 0..3, BX = logical page (or FFFF), DX = handle -> AH = status
ems_map_one:
    cmp al, 3
    ja .bad_phys
    cmp dx, MAX_EMS_HANDLES
    jae .bad_h
    push bx
    mov bx, dx
    cmp byte [cs:ems_handle_used + bx], 0
    pop bx
    je .bad_h
    cmp bx, 0xFFFF
    je .do_unmap

    ; Find global EMS page index (0..255) matching (owner==DX, logidx==BX)
    push si
    push di
    xor si, si
.fnd:
    mov di, si
    shl di, 1
    cmp [cs:ems_page_owner + di], dx
    jne .fnx
    cmp [cs:ems_page_logidx + di], bx
    je .found
.fnx:
    inc si
    cmp si, 256
    jb .fnd
    pop di
    pop si
    mov ah, 0x8A                ; Logical page out of range
    ret

.found:
    pop di
    push bx
    mov bx, si
    call ems_swap_slot_raw
    pop bx
    pop si
    xor ah, ah
    ret

.do_unmap:
    call ems_swap_slot_raw
    xor ah, ah
    ret
.bad_phys:
    mov ah, 0x8B
    ret
.bad_h:
    mov ah, 0x83
    ret

; ems_swap_slot_raw: AL = slot (0..3), BX = new global page (0..255 or FFFF)
; Flushes previous 16 KB slot contents back to XMS backing store & loads new 16 KB page!
ems_swap_slot_raw:
    pushad
    movzx eax, al
    mov dx, [cs:ems_slot_page + eax*2]
    cmp dx, bx
    je .noop

    ; Slot physical address = (ems_cur_frame_seg << 4) + slot * 16384
    mov edi, eax
    shl edi, 14
    movzx ecx, word [cs:ems_cur_frame_seg]
    shl ecx, 4
    add edi, ecx

    ; 1. Save previous global page DX if valid (< 256)
    cmp dx, 256
    jae .load_new
    push edi
    mov esi, edi                ; Src = Page Frame slot
    movzx edx, dx
    shl edx, 14                 ; * 16384
    mov edi, [cs:ems_backing_phys_kb]
    shl edi, 10
    add edi, edx                ; Dst = XMS backing page
    mov ecx, 16384
    call copy_phys_32
    pop edi

.load_new:
    mov [cs:ems_slot_page + eax*2], bx
    cmp bx, 256
    jae .noop
    movzx ebx, bx
    shl ebx, 14
    mov esi, [cs:ems_backing_phys_kb]
    shl esi, 10
    add esi, ebx                ; Src = XMS backing page
    ; EDI is already Page Frame slot
    mov ecx, 16384
    call copy_phys_32

.noop:
    popad
    ret

; --- Memory Manager State in HMA ---
align 2
intel_pam59_ids:
    dw 0x0483, 0x04A3, 0x122D, 0x1237, 0x1250, 0x7030
    dw 0x7100, 0x7180, 0x7190, 0x7192, 0x71A0, 0x0000
umb_win_safe        times UMB_WIN_COUNT db 0
umb_prev_mcb        dw 0
umb_prev_end        dw 0
xms_a20_state       db 1
e820_iter_guard     dw 0
ems_cur_frame_seg   dw EMS_FRAME_SEG
align 4
e820_best_kb        dd 0
xms_highest_phys    dd 0x00FFFFFF
ems_backing_phys_kb dd 1088
dpmi_host_phys_kb   dd 5184
xms_tmp_eax         dd 0
xms_tmp_ebx         dd 0
xms_tmp_edx         dd 0

align 4
xms_handles         times (MAX_XMS_HANDLES * 16) db 0
ems_page_owner      times 256 dw 0xFFFF
ems_page_logidx     times 256 dw 0
ems_handle_used     times MAX_EMS_HANDLES db 0
ems_map_is_saved    times MAX_EMS_HANDLES db 0
ems_slot_page       times 4 dw 0xFFFF
ems_saved_map       times (MAX_EMS_HANDLES * 4) dw 0xFFFF
ems_handle_names    times (MAX_EMS_HANDLES * 8) db 0
