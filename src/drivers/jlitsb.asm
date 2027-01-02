; =============================================================================
; JLITSB.SYS - Zero-Resident-RAM Sound Blaster 16 / Pro / AdLib OPL3 Initializer
; src/drivers/jlitsb.asm
;
; Loaded via DEVICEHIGH=\DOS\JLITSB.SYS in CONFIG.SYS -> Frees 100% of its RAM
; after auto-detecting & configuring the Sound Blaster DSP, Mixer, IRQ/DMA, and
; Yamaha OPL2/OPL3 FM Synthesizer, leaving 0 B in Low RAM AND 0 B in UMB!
;
; Actions at boot:
;   1. Probes AdLib / Yamaha OPL2 & OPL3 FM Synthesizer at 0x388..0x38B,
;      enables OPL3 4-op / stereo extensions (0x38A/0x38B reg 0x05 = 1).
;   2. Probes Sound Blaster DSP at 0x220, 0x240, 0x260, 0x280 (activating an
;      inactive ISA Plug & Play Sound Blaster-compatible device first if needed),
;      queries DSP version (cmd 0xE1), turns on DSP speaker (cmd 0xD1).
;   3. Auto-detects SB16 IRQ & 8/16-bit DMA via Mixer registers 0x80 & 0x81
;      (with live DSP 0xF2 interrupt trigger fallback for SB 2.0 / SB Pro!).
;   4. Sets clean SB16/SBPro Mixer volumes (Master, Voice/PCM, FM/Synth).
;   5. Exports BLASTER=Axxx Ix Dx [Hx P330] Tx directly into JLITDOS Master Env!
; =============================================================================

[BITS 16]
[ORG 0x0000]

%include "dos_defs.inc"

dev_header:
    dd 0xFFFFFFFF
    dw 0x8000
    dw dev_strategy
    dw dev_interrupt
    db 'JLITSB$ '

req_ptr_off     dw 0
req_ptr_seg     dw 0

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
    cmp byte [es:bx + 2], 0
    jne .unk
    call sb_driver_init
    mov word [cs:dev_header + 4], 0
    mov es, [cs:req_ptr_seg]
    mov bx, [cs:req_ptr_off]
    ; Return Break Offset = 0x0000 -> Kernel frees entire UMB block (0 Bytes Resident!)
    mov word [es:bx + 0x0E], 0x0000
    mov [es:bx + 0x10], cs
    mov word [es:bx + 3], 0x0100
    jmp short .ret
.unk:
    mov word [es:bx + 3], 0x8103
.ret:
    pop bx
    pop es
    pop ds
    retf

; =============================================================================
; Sound Blaster & OPL3 Hardware Probe + Initialization
; =============================================================================
sb_driver_init:
    pushad
    push ds
    push es

    push cs
    pop ds

    ; 1. Probe Yamaha OPL2 / OPL3 FM Synthesizer at 0x388
    call probe_opl_fm

    ; 2. Probe Sound Blaster DSP across 0x220, 0x240, 0x260, 0x280
    call scan_sb_ports
    jnc .found_sb

    ; 3. If no jumpered SB DSP responded, configure any dormant ISA Plug & Play
    ;    Sound Blaster-compatible device (non-PnP BIOSes leave them inactive),
    ;    then re-probe OPL3 & DSP!
    call isapnp_wake_sb16
    call probe_opl_fm
    call scan_sb_ports
    jc near .no_sb_found

.found_sb:
    ; Query DSP Version (Command 0xE1 -> Major byte, Minor byte)
    mov al, 0xE1
    call sb_write_dsp
    call sb_read_dsp
    mov bh, al                  ; Major
    call sb_read_dsp
    mov bl, al                  ; Minor
    mov [sb_ver], bx

    ; Enable DSP Speaker (Command 0xD1)
    mov al, 0xD1
    call sb_write_dsp

    ; Detect IRQ & DMA from SB16 Mixer (0x80 / 0x81) if DSP Major >= 4
    cmp bh, 4
    jb .legacy_irq_probe

    mov al, 0x80                ; SB16 IRQ Select register
    call sb_mixer_read
    test al, 0x01
    jz .chk_i5
    mov byte [sb_irq], 2
    jmp .read_dma_mix
.chk_i5:
    test al, 0x02
    jz .chk_i7
    mov byte [sb_irq], 5
    jmp .read_dma_mix
.chk_i7:
    test al, 0x04
    jz .chk_i10
    mov byte [sb_irq], 7
    jmp .read_dma_mix
.chk_i10:
    test al, 0x08
    jz .read_dma_mix
    mov byte [sb_irq], 10

.read_dma_mix:
    mov al, 0x81                ; SB16 DMA Select register
    call sb_mixer_read
    test al, 0x01
    jz .chk_d1
    mov byte [sb_dma8], 0
    jmp .chk_hdma
.chk_d1:
    test al, 0x02
    jz .chk_d3
    mov byte [sb_dma8], 1
    jmp .chk_hdma
.chk_d3:
    test al, 0x08
    jz .chk_hdma
    mov byte [sb_dma8], 3

.chk_hdma:
    test al, 0x20
    jz .chk_hd6
    mov byte [sb_dma16], 5
    jmp .init_mixer_vols
.chk_hd6:
    test al, 0x40
    jz .chk_hd7
    mov byte [sb_dma16], 6
    jmp .init_mixer_vols
.chk_hd7:
    test al, 0x80
    jz .init_mixer_vols
    mov byte [sb_dma16], 7
    jmp .init_mixer_vols

.legacy_irq_probe:
    mov byte [sb_dma8], 1
    mov byte [sb_dma16], 1
    mov byte [sb_irq], 5
    call probe_legacy_sb_irq_f2

.init_mixer_vols:
    ; Set crisp Master (0x22), Voice/PCM (0x04), FM (0x26), and CD Audio (0x28) levels = 0xEE
    mov ax, 0xEE22
    call sb_mixer_write
    mov ax, 0xEE04
    call sb_mixer_write
    mov ax, 0xEE26
    call sb_mixer_write
    mov ax, 0xEE28
    call sb_mixer_write

    ; Probe & initialize Creative EMU8000 Wavetable Synth (SB AWE32 / AWE64) if SB16+
    call probe_and_init_emu8000

    ; Store detected parameters in JLITDOS Low Stub
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov ax, [sb_base]
    mov [es:LS_SB_PORT], ax
    mov al, [sb_irq]
    mov [es:LS_SB_IRQ], al
    mov al, [sb_dma8]
    mov [es:LS_SB_DMA8], al
    mov al, [sb_dma16]
    mov [es:LS_SB_DMA16], al
    mov ax, [sb_ver]
    mov [es:LS_SB_DSP_VER], ax
    mov al, [opl_ver]
    mov [es:LS_OPL_DETECTED], al

    ; Format & inject "BLASTER=A220 I5 D1 H5 P330 T6" into Master Environment in UMB!
    call inject_blaster_env

    ; Print boot summary
    mov dx, msg_sb_prefix
    mov ah, 0x09
    int 0x21
    mov ax, [sb_base]
    call print_hex12
    mov dx, msg_sb_irq
    mov ah, 0x09
    int 0x21
    movzx ax, byte [sb_irq]
    call print_dec8
    mov dx, msg_sb_dma
    mov ah, 0x09
    int 0x21
    movzx ax, byte [sb_dma8]
    call print_dec8
    mov dx, msg_sb_hdma
    mov ah, 0x09
    int 0x21
    movzx ax, byte [sb_dma16]
    call print_dec8
    mov dx, msg_sb_dsp
    mov ah, 0x09
    int 0x21
    movzx ax, byte [sb_ver + 1]
    call print_dec8
    mov dl, '.'
    mov ah, 0x02
    int 0x21
    movzx ax, byte [sb_ver + 0]
    call print_dec2_pad
    cmp byte [opl_ver], 0
    je .print_end
    mov dx, msg_opl3_tag
    mov ah, 0x09
    int 0x21
.print_end:
    mov dx, msg_sb_suffix
    mov ah, 0x09
    int 0x21
    cmp word [awe_base], 0
    je .done
    mov dx, msg_awe_prefix
    mov ah, 0x09
    int 0x21
    mov ax, [awe_base]
    call print_hex12
    mov dx, msg_awe_suffix
    mov ah, 0x09
    int 0x21
    jmp .done

.no_sb_found:
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov al, [opl_ver]
    mov [es:LS_OPL_DETECTED], al
    cmp al, 0
    je .done
    mov dx, msg_opl_only
    mov ah, 0x09
    int 0x21

.done:
    pop es
    pop ds
    popad
    ret

; --- AdLib / Yamaha OPL2 & OPL3 Hardware Detection ---
probe_opl_fm:
    mov byte [opl_ver], 0
    ; Reset Timer 1 & Timer 2: reg 0x04 = 0x60, then reg 0x04 = 0x80 (reset IRQ)
    mov ax, 0x6004
    call opl_write_388
    mov ax, 0x8004
    call opl_write_388
    mov dx, 0x0388
    in al, dx
    mov bl, al
    and bl, 0xE0                ; Must be 0x00

    ; Start Timer 1: reg 0x02 = 0xFF, reg 0x04 = 0x21
    mov ax, 0xFF02
    call opl_write_388
    mov ax, 0x2104
    call opl_write_388

    ; Delay ~120 microseconds via port 0x80/0x388 reads
    mov cx, 200
.dly:
    in al, dx
    loop .dly

    in al, dx
    mov bh, al
    ; Stop & reset timers
    push bx
    mov ax, 0x6004
    call opl_write_388
    mov ax, 0x8004
    call opl_write_388
    pop bx

    test bl, bl
    jnz .no_opl
    and bh, 0xE0
    cmp bh, 0xC0
    jne .no_opl

    ; OPL2 detected! Check bits 1..2 of 0x388 status for OPL3 (YMF262 == 0x00, OPL2 == 0x06)
    mov byte [opl_ver], 2
    mov dx, 0x0388
    in al, dx
    and al, 0x06
    jnz .no_opl
    mov byte [opl_ver], 3
    ; Leave OPL3 Bank 1 reg 0x05 = 0x00 (OPL2 compatibility mode NEW=0) so pure AdLib/OPL2
    ; games (which write C0h..C8h with speaker bits 4..5 == 0) are never muted on YMF262!
    ; OPL3-aware games enable reg 0x05 = 0x01 themselves during sound setup.
    mov dx, 0x038A
    mov al, 0x05
    out dx, al
    mov cx, 8
.od1:
    in al, dx
    loop .od1
    inc dx
    xor al, al
    out dx, al
.no_opl:
    ret

opl_write_388:
    ; AL = reg, AH = data
    push cx
    push dx
    mov dx, 0x0388
    out dx, al
    mov cx, 8
.w1:
    in al, dx
    loop .w1
    inc dx
    mov al, ah
    out dx, al
    dec dx
    mov cx, 36
.w2:
    in al, dx
    loop .w2
    pop dx
    pop cx
    ret

; --- Sound Blaster DSP & Mixer Primitives ---
sb_reset_dsp:
    mov dx, [sb_base]
    add dx, 0x06                ; DSP Reset port
    mov al, 1
    out dx, al
    mov cx, 64
.r_dly:
    in al, 0x80
    loop .r_dly
    xor al, al
    out dx, al

    mov cx, 2000
.wait_aa:
    mov dx, [sb_base]
    add dx, 0x0E                ; Read-Buffer Status
    in al, dx
    test al, 0x80
    jz .nx_aa
    sub dx, 4                   ; Read Data (base + 0x0A)
    in al, dx
    cmp al, 0xAA
    je .ok
.nx_aa:
    loop .wait_aa
    stc
    ret
.ok:
    clc
    ret

sb_write_dsp:
    push cx
    push dx
    push ax
    mov dx, [sb_base]
    add dx, 0x0C
    mov cx, 4000
.w:
    in al, dx
    test al, 0x80
    jz .send
    loop .w
.send:
    pop ax
    out dx, al
    pop dx
    pop cx
    ret

sb_read_dsp:
    push cx
    push dx
    mov cx, 4000
.r:
    mov dx, [sb_base]
    add dx, 0x0E
    in al, dx
    test al, 0x80
    jnz .got
    loop .r
    xor al, al
    jmp .out
.got:
    sub dx, 4
    in al, dx
.out:
    pop dx
    pop cx
    ret

sb_mixer_read:
    push dx
    mov dx, [sb_base]
    add dx, 0x04
    out dx, al
    inc dx
    in al, dx
    pop dx
    ret

sb_mixer_write:
    ; AL = reg, AH = val
    push dx
    mov dx, [sb_base]
    add dx, 0x04
    out dx, al
    inc dx
    mov al, ah
    out dx, al
    pop dx
    ret

; --- Inject BLASTER=... into [LS_MASTER_ENV_SEG] in UMB ---
inject_blaster_env:
    pushad
    push es

    ; Build "BLASTER=Axxx Ixx Dx [Hx] [P330|P300] Tx" dynamically in CS:blaster_dyn_buf!
    push cs
    pop es
    mov di, blaster_dyn_buf
    cld
    mov si, str_blaster_head
    mov cx, 9                   ; "BLASTER=A"
    rep movsb

    ; 3-digit hex base port (e.g. 220, 240)
    mov ax, [sb_base]
    mov cl, ah
    and cl, 0x0F
    add cl, '0'
    mov al, cl
    stosb
    mov ax, [sb_base]
    shr al, 4
    add al, '0'
    stosb
    mov ax, [sb_base]
    and al, 0x0F
    add al, '0'
    stosb

    ; " I" + 1- or 2-digit decimal IRQ (supports IRQ 10 / 11 properly!)
    mov ax, 'I' * 256 + ' '
    stosw
    movzx ax, byte [sb_irq]
    cmp al, 10
    jb .irq_1d
    mov bl, 10
    div bl
    add al, '0'
    stosb
    mov al, ah
.irq_1d:
    add al, '0'
    stosb

    ; " D" + 8-bit DMA
    mov ax, 'D' * 256 + ' '
    stosw
    mov al, [sb_dma8]
    add al, '0'
    stosb

    ; If SB16 (DSP >= 4.00): append " Hx" + optional " P330"/" P300" (only if MPU-401 responds!) + " T6"
    cmp byte [sb_ver + 1], 4
    jb .fmt_sb_legacy
    mov ax, 'H' * 256 + ' '
    stosw
    mov al, [sb_dma16]
    add al, '0'
    stosb

    ; Probe MPU-401 status port at 0x331, then 0x301 (non-floating != 0xFF)
    mov dx, 0x0331
    in al, dx
    cmp al, 0xFF
    jne .emit_p330
    mov dx, 0x0301
    in al, dx
    cmp al, 0xFF
    je .emit_t6
    mov dword [es:di], ' P30'
    mov byte  [es:di + 4], '0'
    add di, 5
    jmp short .emit_t6
.emit_p330:
    mov dword [es:di], ' P33'
    mov byte  [es:di + 4], '0'
    add di, 5
.emit_t6:
    ; If EMU8000 (AWE32/AWE64) detected, emit " E<hex3>" (e.g. " E620") before " T6"
    cmp word [awe_base], 0
    je .no_emit_awe
    mov ax, 'E' * 256 + ' '
    stosw
    mov bx, [awe_base]
    mov al, bh
    and al, 0x0F
    call .hex_nib_to_es_di
    mov al, bl
    shr al, 4
    call .hex_nib_to_es_di
    mov al, bl
    and al, 0x0F
    call .hex_nib_to_es_di
.no_emit_awe:
    mov dword [es:di], ' T6'
    add di, 3
    jmp short .write_m_env

.hex_nib_to_es_di:
    cmp al, 10
    jb .hn_dig
    add al, 7
.hn_dig:
    add al, '0'
    stosb
    ret

.fmt_sb_legacy:
    mov ax, 'T' * 256 + ' '
    stosw
    mov al, '1'                 ; SB 1.x = T1
    cmp byte [sb_ver + 1], 2
    jb .st_t
    mov al, '3'                 ; SB 2.0 = T3
    je .st_t
    mov al, '4'                 ; SB Pro 2 (DSP 3.xx) = T4
.st_t:
    stosb
    xor al, al
    stosb

.write_m_env:
    mov cx, di
    sub cx, blaster_dyn_buf     ; CX = length including NUL

    mov ax, LOW_STUB_SEG
    mov es, ax
    mov ax, [es:LS_MASTER_ENV_SEG]
    test ax, ax
    jz .out
    mov es, ax

    ; Scan Master Environment: if user already defined BLASTER= in CONFIG.SYS, keep theirs!
    xor di, di
.f_end:
    cmp byte [es:di], 0
    je .at_end
    cmp dword [es:di], 'BLAS'
    jne .sk_one
    cmp dword [es:di + 4], 'TER='
    je .out
.sk_one:
    inc di
    cmp byte [es:di - 1], 0
    jne .sk_one
    jmp .f_end

.at_end:
    mov ax, di
    add ax, cx
    cmp ax, 510
    jae .out
    mov si, blaster_dyn_buf
.cp:
    lodsb
    stosb
    test al, al
    jnz .cp
    mov byte [es:di], 0         ; Restore double-NUL terminator!

.out:
    pop es
    popad
    ret

print_hex12:
    push cx
    push dx
    shl ax, 4
    mov cx, 3
.lp:
    rol ax, 4
    push ax
    and al, 0x0F
    cmp al, 10
    jb .d
    add al, 7
.d:
    add al, '0'
    mov dl, al
    mov ah, 0x02
    int 0x21
    pop ax
    loop .lp
    pop dx
    pop cx
    ret

print_dec8:
    push bx
    push dx
    cmp al, 10
    jb .one
    xor ah, ah
    mov bl, 10
    div bl
    push ax
    mov dl, al
    add dl, '0'
    mov ah, 0x02
    int 0x21
    pop ax
    mov al, ah
.one:
    mov dl, al
    add dl, '0'
    mov ah, 0x02
    int 0x21
    pop dx
    pop bx
    ret

print_dec2_pad:
    push bx
    push dx
    xor ah, ah
    mov bl, 10
    div bl
    push ax
    mov dl, al
    add dl, '0'
    mov ah, 0x02
    int 0x21
    pop ax
    mov dl, ah
    add dl, '0'
    mov ah, 0x02
    int 0x21
    pop dx
    pop bx
    ret

scan_sb_ports:
    mov si, sb_ports_list
.port_lp:
    lodsw
    test ax, ax
    jz .none
    mov [sb_base], ax
    call sb_reset_dsp
    jnc .ok
    jmp .port_lp
.none:
    stc
    ret
.ok:
    clc
    ret

; --- ISA Plug & Play (v1.0a) Sound Blaster-compatible card activator ---
; Isolates every ISA PnP card, reads its resource data, and activates the first
; logical device that is Sound Blaster compatible: its logical/compatible device ID
; is PNPB000..PNPB00F, or its first I/O range is a 16-port block that can decode
; 0x220. Resources come from the device's own descriptors (first dependent function
; only): I/O prefers 0x220 / 0x330 / 0x388, IRQ prefers 5/7/10/9, DMA prefers 1 / 5.
; Runs at INIT only (the whole driver is discarded afterwards -> 0 B resident).
isapnp_wake_sb16:
    pushad
    ; 1. Return all PnP cards to Wait-for-Key, then clock out the 32-byte LFSR key
    mov ax, 0x0202              ; Reg 0x02 = 0x02 (Wait for Key)
    call pnp_write
    mov dx, 0x0279
    xor al, al
    out dx, al
    out dx, al
    mov cl, 32
    mov bl, 0x6A                ; Standard ISA PnP LFSR seed = 0x6A
.lfsr_lp:
    mov al, bl
    out dx, al
    mov al, bl
    shr al, 1
    xor al, bl
    and al, 0x01
    shl al, 7
    shr bl, 1
    or bl, al
    dec cl
    jnz .lfsr_lp

    ; 2. Reset all CSNs (Reg 0x02 = 0x04), set RD_DATA port = 0x0213 (avoids 0x200..0x20F gameport!)
    mov ax, 0x0402
    call pnp_write
    mov ax, 0x0003              ; Wake[0]
    call pnp_write
    mov ax, 0x8400              ; Set RD_DATA = (0x84 << 2) | 3 = 0x0213
    call pnp_write

    ; 3. Isolate up to 8 ISA PnP cards (CSN 1..8)
    mov byte [pnp_csn], 1
.iso_card:
    cmp byte [pnp_csn], 8
    ja .pnp_done
    mov ax, 0x0003              ; Wake[0]
    call pnp_write
    mov dx, 0x0279
    mov al, 0x01                ; Select Serial Isolation register (0x01)
    out dx, al
    mov cx, 1200                ; ~1 ms initial delay before first isolation pair
    call pnp_io_delay

    mov bh, 9                   ; 9 bytes = 72 bits (Vendor[4] + Serial[4] + Checksum[1])
    xor si, si                  ; Count valid 0x55/0xAA bits seen
.iso_byte:
    mov ch, 8
.iso_bit:
    ; ~250 us delay before reading isolation pair on 0x0213 (preserve CH bit counter!)
    push cx
    mov cx, 260
    call pnp_io_delay
    pop cx
    mov dx, 0x0213
    in al, dx
    mov ah, al
    in al, dx                   ; AH = first read, AL = second read
    cmp ah, 0x55
    jne .nx_bit
    cmp al, 0xAA
    jne .nx_bit
    inc si                      ; '1' bit isolated
.nx_bit:
    dec ch
    jnz .iso_bit
    dec bh
    jnz .iso_byte

    test si, si                 ; Zero '1' bits across all 72 bits -> no more PnP cards!
    jz .pnp_done

    ; Assign CSN (card enters Config state), then Wake[CSN] to rewind its resource data
    mov ah, [pnp_csn]
    mov al, 0x06
    call pnp_write
    mov ah, [pnp_csn]
    mov al, 0x03
    call pnp_write
    call pnp_parse_card         ; CF=0 -> Sound Blaster logical device activated
    jnc .pnp_done
    inc byte [pnp_csn]
    jmp .iso_card

.pnp_done:
    mov ax, 0x0202              ; Return all cards to Wait-for-Key
    call pnp_write
    popad
    ret

; Reads one resource data byte -> AL (CF=1 on timeout or read budget exhausted)
pnp_read_res:
    push cx
    push dx
    dec word [pnp_rd_budget]
    jz .fail
    mov cx, 1000
.st:
    mov dx, 0x0279
    mov al, 0x05                ; Status register: bit 0 = resource byte ready
    out dx, al
    mov dx, 0x0213
    in al, dx
    test al, 0x01
    jnz .rd
    push cx
    mov cx, 10
    call pnp_io_delay
    pop cx
    loop .st
.fail:
    stc
    jmp .out
.rd:
    mov dx, 0x0279
    mov al, 0x04                ; Resource Data register
    out dx, al
    mov dx, 0x0213
    in al, dx
    clc
.out:
    pop dx
    pop cx
    ret

; Parses the woken card's resource data. CF=0 -> a Sound Blaster LD was activated.
pnp_parse_card:
    mov word [pnp_rd_budget], 4096
    mov cx, 9                   ; Skip 9-byte serial identifier
.skip_hdr:
    call pnp_read_res
    jc .fail
    loop .skip_hdr
    mov byte [pnp_ld_active], 0
    mov byte [pnp_ld_idx], 0xFF
    mov byte [pnp_found_any], 0

.tag_lp:
    call pnp_read_res
    jc .fail
    test al, 0x80
    jnz .large
    mov bl, al
    and bl, 0x07                ; BL = small item length
    shr al, 3
    and al, 0x0F
    mov bh, al                  ; BH = small item type
    movzx cx, bl
    mov di, pnp_desc
    jcxz .got_desc
.rd_desc:
    call pnp_read_res
    jc .fail
    cmp di, pnp_desc + 8
    jae .rd_nx
    mov [di], al
    inc di
.rd_nx:
    loop .rd_desc
.got_desc:
    cmp bh, 0x0F                ; End tag
    je .end_tag
    cmp bh, 0x02                ; Logical Device ID
    je .ld_tag
    cmp byte [pnp_ld_active], 0
    je .tag_lp
    cmp bh, 0x03                ; Compatible Device ID
    je .compat_tag
    cmp bh, 0x06                ; Start Dependent Function
    je .dep_start
    cmp bh, 0x07                ; End Dependent Functions
    je .dep_end
    cmp byte [pnp_dep], 2       ; Inside a later (alternative) dependent set -> ignore
    je .tag_lp
    cmp bh, 0x08
    je .io_tag
    cmp bh, 0x09
    je .fio_tag
    cmp bh, 0x04
    je .irq_tag
    cmp bh, 0x05
    je .dma_tag
    jmp .tag_lp

.large:
    call pnp_read_res
    jc .fail
    mov cl, al
    call pnp_read_res
    jc .fail
    mov ch, al
    test cx, cx
    jz .tag_lp
.lg_skip:
    call pnp_read_res
    jc .fail
    loop .lg_skip
    jmp .tag_lp

.end_tag:
    call pnp_try_activate_ld
    jc .end_chk
    mov byte [pnp_found_any], 1
.end_chk:
    cmp byte [pnp_found_any], 0
    jne .ok
    jmp .fail

.ld_tag:
    call pnp_try_activate_ld
    jc .ld_next
    mov byte [pnp_found_any], 1
.ld_next:
    inc byte [pnp_ld_idx]
    mov byte [pnp_ld_active], 1
    xor ax, ax
    mov [pnp_is_sb], al
    mov [pnp_dep], al
    mov [pnp_dep_seen], al
    mov [pnp_io_cnt], al
    mov [pnp_irq_cnt], al
    mov [pnp_dma_cnt], al
    call pnp_check_sb_id
    jmp .tag_lp

.compat_tag:
    call pnp_check_sb_id
    jmp .tag_lp

.dep_start:
    mov byte [pnp_dep], 1
    cmp byte [pnp_dep_seen], 0
    je .ds_first
    mov byte [pnp_dep], 2
.ds_first:
    mov byte [pnp_dep_seen], 1
    jmp .tag_lp

.dep_end:
    mov byte [pnp_dep], 0
    jmp .tag_lp

.io_tag:
    ; [0] info, [1..2] min base, [3..4] max base, [5] alignment, [6] length
    movzx bx, byte [pnp_io_cnt]
    cmp bx, 8
    jae .tag_lp
    mov si, [pnp_desc + 1]
    mov dx, [pnp_desc + 3]
    test bx, bx
    jnz .io_pick
    cmp byte [pnp_desc + 6], 16 ; First I/O range = 16 ports able to decode 0x220?
    jne .io_chk_awe
    cmp si, 0x0220
    ja .io_chk_awe
    cmp dx, 0x0220
    jb .io_chk_awe
    mov byte [pnp_is_sb], 1
    jmp short .io_pick
.io_chk_awe:
    cmp byte [pnp_desc + 6], 4  ; EMU8000 WaveTable LD = 4-port range covering 0x620?
    jne .io_pick
    cmp si, 0x0620
    ja .io_pick
    cmp dx, 0x0620
    jb .io_pick
    mov byte [pnp_is_sb], 1
.io_pick:
    call pnp_choose_io
    shl bx, 1
    mov [pnp_io + bx], ax
    inc byte [pnp_io_cnt]
    jmp .tag_lp

.fio_tag:
    ; [0..1] base (10-bit), [2] length
    movzx bx, byte [pnp_io_cnt]
    cmp bx, 8
    jae .tag_lp
    mov ax, [pnp_desc]
    and ax, 0x03FF
    test bx, bx
    jnz .fio_store
    cmp byte [pnp_desc + 2], 16
    jne .fio_chk_awe
    cmp ax, 0x0220
    jne .fio_chk_awe
    mov byte [pnp_is_sb], 1
    jmp short .fio_store
.fio_chk_awe:
    cmp byte [pnp_desc + 2], 4
    jne .fio_store
    cmp ax, 0x0620
    jne .fio_store
    mov byte [pnp_is_sb], 1
.fio_store:
    shl bx, 1
    mov [pnp_io + bx], ax
    inc byte [pnp_io_cnt]
    jmp .tag_lp

.irq_tag:
    movzx bx, byte [pnp_irq_cnt]
    cmp bx, 2
    jae .tag_lp
    mov ax, [pnp_desc]
    mov si, pnp_irq_pref
    call pnp_pick_from_mask
    jc .tag_lp
    mov [pnp_irq + bx], al
    inc byte [pnp_irq_cnt]
    jmp .tag_lp

.dma_tag:
    movzx bx, byte [pnp_dma_cnt]
    cmp bx, 2
    jae .tag_lp
    movzx ax, byte [pnp_desc]
    mov si, pnp_dma8_pref
    test bx, bx
    jz .dma_pick
    mov si, pnp_dma16_pref
.dma_pick:
    call pnp_pick_from_mask
    jc .tag_lp
    mov [pnp_dma + bx], al
    inc byte [pnp_dma_cnt]
    jmp .tag_lp

.ok:
    clc
    ret
.fail:
    stc
    ret

; Sets pnp_is_sb if pnp_desc[0..3] is EISA ID PNPB000..PNPB00F (41 D0 B0 0x)
; or Creative WaveTable CTL0021..CTL0023 (0E 8C 00 21..23)
pnp_check_sb_id:
    cmp word [pnp_desc], 0xD041
    jne .chk_ctl_wt
    cmp byte [pnp_desc + 2], 0xB0
    jne .r
    test byte [pnp_desc + 3], 0xF0
    jnz .r
    mov byte [pnp_is_sb], 1
    ret
.chk_ctl_wt:
    cmp word [pnp_desc], 0x8C0E
    jne .r
    cmp byte [pnp_desc + 2], 0x00
    jne .r
    cmp byte [pnp_desc + 3], 0x21
    jb .r
    cmp byte [pnp_desc + 3], 0x23
    ja .r
    mov byte [pnp_is_sb], 1
.r:
    ret

; Programs & activates the current logical device if it is Sound Blaster compatible.
; CF=0 -> activated, CF=1 -> not a match
pnp_try_activate_ld:
    cmp byte [pnp_ld_active], 0
    je .no
    cmp byte [pnp_is_sb], 0
    je .no
    cmp byte [pnp_io_cnt], 0
    je .no
    mov al, 0x07                ; Select logical device
    mov ah, [pnp_ld_idx]
    call pnp_write
    xor bx, bx
.io_w:
    cmp bl, [pnp_io_cnt]
    jae .irq_start
    mov si, bx
    shl si, 1
    mov cx, [pnp_io + si]
    mov dl, bl
    shl dl, 1
    add dl, 0x60                ; I/O descriptor n -> regs 0x60+2n (high), 0x61+2n (low)
    mov al, dl
    mov ah, ch
    call pnp_write
    mov al, dl
    inc al
    mov ah, cl
    call pnp_write
    inc bl
    jmp .io_w
.irq_start:
    xor bx, bx
.irq_w:
    cmp bl, [pnp_irq_cnt]
    jae .dma_start
    mov dl, bl
    shl dl, 1
    add dl, 0x70                ; IRQ descriptor n -> regs 0x70+2n (level), 0x71+2n (type)
    mov al, dl
    mov ah, [pnp_irq + bx]
    call pnp_write
    mov al, dl
    inc al
    mov ah, 0x02                ; Edge-triggered, active high
    call pnp_write
    inc bl
    jmp .irq_w
.dma_start:
    xor bx, bx
.dma_w:
    cmp bl, [pnp_dma_cnt]
    jae .activate
    mov al, 0x74                ; DMA descriptor n -> reg 0x74+n
    add al, bl
    mov ah, [pnp_dma + bx]
    call pnp_write
    inc bl
    jmp .dma_w
.activate:
    mov ax, 0x0130              ; Activate logical device
    call pnp_write
    clc
    ret
.no:
    stc
    ret

; Picks an I/O base in [SI = min .. DX = max] honoring [pnp_desc+5] alignment,
; preferring the classic Sound Blaster / MPU-401 / OPL3 ports -> AX
pnp_choose_io:
    push bx
    push cx
    push di
    movzx cx, byte [pnp_desc + 5]
    test cx, cx
    jnz .al_ok
    mov cx, 1
.al_ok:
    mov di, pnp_io_pref
.lp:
    mov ax, [di]
    test ax, ax
    jz .use_min
    add di, 2
    cmp ax, si
    jb .lp
    cmp ax, dx
    ja .lp
    push ax
    push dx
    sub ax, si
    xor dx, dx
    div cx
    test dx, dx
    pop dx
    pop ax
    jnz .lp
    jmp .out
.use_min:
    mov ax, si
.out:
    pop di
    pop cx
    pop bx
    ret

; AX = channel bitmask, SI = 0xFF-terminated preference list -> AL = choice (CF=1 if mask 0)
pnp_pick_from_mask:
    push cx
.lp:
    movzx cx, byte [si]
    cmp cl, 0xFF
    je .lowest
    inc si
    bt ax, cx
    jnc .lp
    mov al, cl
    clc
    pop cx
    ret
.lowest:
    test ax, ax
    jz .none
    bsf cx, ax
    mov al, cl
    clc
    pop cx
    ret
.none:
    stc
    pop cx
    ret

pnp_write:
    ; AL = PnP index (0x0279), AH = PnP data (0x0A79)
    push dx
    mov dx, 0x0279
    out dx, al
    mov dx, 0x0A79
    mov al, ah
    out dx, al
    pop dx
    ret

pnp_io_delay:
    push ax
.d:
    in al, 0x80
    loop .d
    pop ax
    ret

; --- Live DSP 0xF2 Hardware IRQ Auto-Detector for SB 1.5 / 2.0 / Pro (DSP < 4) ---
probe_legacy_sb_irq_f2:
    pushad
    push ds
    push es
    xor ax, ax
    mov es, ax
    mov byte [cs:probed_irq_hit], 0

    cli
    in al, 0x21
    mov [cs:prb_pic1], al
    in al, 0xA1
    mov [cs:prb_pic2], al

    mov eax, [es:0x0A * 4]
    mov [cs:prb_old_0a], eax
    mov eax, [es:0x0D * 4]
    mov [cs:prb_old_0d], eax
    mov eax, [es:0x0F * 4]
    mov [cs:prb_old_0f], eax
    mov eax, [es:0x71 * 4]
    mov [cs:prb_old_71], eax
    mov eax, [es:0x72 * 4]
    mov [cs:prb_old_72], eax

    mov word [es:0x0A * 4 + 0], .isr_i2
    mov [es:0x0A * 4 + 2], cs
    mov word [es:0x0D * 4 + 0], .isr_i5
    mov [es:0x0D * 4 + 2], cs
    mov word [es:0x0F * 4 + 0], .isr_i7
    mov [es:0x0F * 4 + 2], cs
    mov word [es:0x71 * 4 + 0], .isr_i9
    mov [es:0x71 * 4 + 2], cs
    mov word [es:0x72 * 4 + 0], .isr_i10
    mov [es:0x72 * 4 + 2], cs

    ; Unmask IRQ 2 (cascade), 5, 7 on Master PIC and IRQ 9, 10 on Slave PIC
    mov al, [cs:prb_pic1]
    and al, ~0xA4
    out 0x21, al
    mov al, [cs:prb_pic2]
    and al, ~0x06
    out 0xA1, al
    sti

    ; Trigger 8-bit DSP Interrupt (Command 0xF2)
    mov al, 0xF2
    call sb_write_dsp
    mov cx, 2500
    call pnp_io_delay

    mov al, [cs:probed_irq_hit]
    test al, al
    jz .probe_dma
    mov [cs:sb_irq], al

.probe_dma:
    ; Probe 8-bit DMA channel (1, 3, 0) using a 1-byte silent 0x14 playback.
    ; All candidate IRQ vectors (2, 5, 7, 9, 10) are still hooked and unmasked.
    push cs
    pop ds
    mov si, sb_dma_probe_list
.dma_try:
    lodsb
    cmp al, 0xFF
    je .dma_done
    mov [cs:prb_dma_cur], al
    push si

    ; Reset DSP cleanly before each attempt and keep speaker muted during probe
    call sb_reset_dsp
    jc .dma_next_pop
    mov al, 0xD3                ; Speaker off during probe
    call sb_write_dsp
    mov al, 0x40                ; Set Time Constant
    call sb_write_dsp
    mov al, 0xD2                ; ~22050 Hz (1 sample ~45 us)
    call sb_write_dsp

    mov byte [cs:probed_irq_hit], 0

    ; Compute 20-bit physical address of CS:sb_dma_silence_byte (1 byte never crosses 64 KB)
    xor eax, eax
    mov ax, cs
    shl eax, 4
    xor ebx, ebx
    mov bx, sb_dma_silence_byte
    add eax, ebx
    mov ebx, eax                ; EBX = 20-bit physical address

    ; Mask candidate channel while programming 8237A #1
    mov al, [cs:prb_dma_cur]
    or al, 0x04
    out 0x0A, al

    ; Program 8237A #1 mode (Single, Increment, No auto-init, Read mem -> dev)
    mov al, [cs:prb_dma_cur]
    or al, 0x48
    out 0x0B, al

    ; Lookup addr, count (=addr+1), and page ports for channel [prb_dma_cur]
    movzx di, byte [cs:prb_dma_cur]
    movzx si, byte [cs:prb_dma_page_ports + di]
    shl di, 1
    mov dx, [cs:prb_dma_addr_ports + di]

    ; Clear flip-flop, write 16-bit base offset
    xor al, al
    out 0x0C, al
    mov al, bl
    out dx, al
    mov al, bh
    out dx, al

    ; Write 16-bit count-1 = 0 (1 byte)
    inc dx                      ; count port = addr port + 1
    xor al, al
    out 0x0C, al
    out dx, al
    out dx, al

    ; Write DMA page register (bits 16..23 of physical address)
    mov dx, si
    mov eax, ebx
    shr eax, 16
    out dx, al

    ; Unmask candidate DMA channel
    mov al, [cs:prb_dma_cur]
    out 0x0A, al

    ; Trigger 1-byte 8-bit single-cycle DMA playback (Command 0x14, len-1 = 0x0000)
    mov al, 0x14
    call sb_write_dsp
    xor al, al
    call sb_write_dsp
    xor al, al
    call sb_write_dsp

    ; Wait for DMA completion IRQ (~45 us on real/emulated hardware; allow generous timeout)
    mov cx, 4000
.dma_wait:
    cmp byte [cs:probed_irq_hit], 0
    jne .dma_hit
    in al, 0x80
    loop .dma_wait

    ; Miss: mask candidate DMA channel and try next
    mov al, [cs:prb_dma_cur]
    or al, 0x04
    out 0x0A, al
.dma_next_pop:
    pop si
    jmp .dma_try

.dma_hit:
    mov al, [cs:prb_dma_cur]
    or al, 0x04                 ; Mask DMA channel now that transfer finished
    out 0x0A, al
    mov al, [cs:prb_dma_cur]
    mov [cs:sb_dma8], al
    mov [cs:sb_dma16], al
    mov al, [cs:probed_irq_hit]
    test al, al
    jz .dma_hit_pop
    mov [cs:sb_irq], al
.dma_hit_pop:
    pop si

.dma_done:
    ; Leave DSP cleanly reset with speaker re-enabled for mixer setup & games
    call sb_reset_dsp
    mov al, 0xD1
    call sb_write_dsp

    cli
    mov eax, [cs:prb_old_0a]
    mov [es:0x0A * 4], eax
    mov eax, [cs:prb_old_0d]
    mov [es:0x0D * 4], eax
    mov eax, [cs:prb_old_0f]
    mov [es:0x0F * 4], eax
    mov eax, [cs:prb_old_71]
    mov [es:0x71 * 4], eax
    mov eax, [cs:prb_old_72]
    mov [es:0x72 * 4], eax
    mov al, [cs:prb_pic2]
    out 0xA1, al
    mov al, [cs:prb_pic1]
    out 0x21, al
    sti

    mov al, [cs:probed_irq_hit]
    test al, al
    jz .out
    mov [cs:sb_irq], al
.out:
    pop es
    pop ds
    popad
    ret

.isr_i2:
    push ax
    mov al, 2
    jmp short .isr_common
.isr_i5:
    push ax
    mov al, 5
    jmp short .isr_common
.isr_i7:
    push ax
    mov al, 7
    jmp short .isr_common
.isr_i9:
    push ax
    mov al, 9
    jmp short .isr_common
.isr_i10:
    push ax
    mov al, 10
.isr_common:
    push dx
    mov [cs:probed_irq_hit], al
    mov dx, [cs:sb_base]
    add dx, 0x0E
    in al, dx
    mov al, 0x20
    cmp byte [cs:probed_irq_hit], 8
    jb .eoi1
    out 0xA0, al
    cmp byte [cs:probed_irq_hit], 9
    jne .eoi1
    mov byte [cs:probed_irq_hit], 2     ; Report AT IRQ 9 as classic SB IRQ 2/9
.eoi1:
    out 0x20, al
    pop dx
    pop ax
    iret

probed_irq_hit  db 0
prb_dma_cur     db 0
sb_dma_silence_byte db 0x80
sb_dma_probe_list   db 1, 3, 0, 0xFF
prb_dma_addr_ports  dw 0x0000, 0x0002, 0x0004, 0x0006
prb_dma_page_ports  db 0x87, 0x83, 0x81, 0x82
prb_pic1        db 0
prb_pic2        db 0
prb_old_0a      dd 0
prb_old_0d      dd 0
prb_old_0f      dd 0
prb_old_71      dd 0
prb_old_72      dd 0

pnp_csn         db 1
pnp_ld_idx      db 0
pnp_ld_active   db 0
pnp_found_any   db 0
pnp_is_sb       db 0
pnp_dep         db 0            ; 0 = independent, 1 = first dependent set, 2 = later set (ignored)
pnp_dep_seen    db 0
pnp_io_cnt      db 0
pnp_irq_cnt     db 0
pnp_dma_cnt     db 0
pnp_irq         times 2 db 0
pnp_dma         times 2 db 0
pnp_desc        times 8 db 0
align 2
pnp_io          times 8 dw 0
pnp_rd_budget   dw 0
pnp_io_pref     dw 0x0220, 0x0330, 0x0388, 0x0620, 0x0A20, 0x0E20, 0
pnp_irq_pref    db 5, 7, 10, 9, 11, 0xFF
pnp_dma8_pref   db 1, 0, 3, 0xFF
pnp_dma16_pref  db 5, 6, 7, 0xFF

sb_ports_list   dw 0x0220, 0x0240, 0x0260, 0x0280, 0
awe_ports_list  dw 0x0620, 0x0640, 0x0660, 0x0680, 0
sb_base         dw 0x0220
awe_base        dw 0
sb_ver          dw 0
sb_irq          db 5
sb_dma8         db 1
sb_dma16        db 5
opl_ver         db 0

str_blaster_head db 'BLASTER=A'
blaster_dyn_buf  times 48 db 0

msg_sb_prefix   db '  [JLITSB]  Sound Blaster 16 @ 0x$'
msg_sb_irq      db ' IRQ $'
msg_sb_dma      db ' DMA $'
msg_sb_hdma     db ' HDMA $'
msg_sb_dsp      db ' DSP v$'
msg_opl3_tag    db ' + Yamaha OPL3 FM$'
msg_sb_suffix   db ' (0B RAM!)', 13, 10, '$'
msg_awe_prefix  db '  [JLITSB]  Sound Blaster AWE32 EMU8000 @ 0x$'
msg_awe_suffix  db ' Ready (0B RAM!)', 13, 10, '$'
msg_opl_only    db '  [JLITSB]  Yamaha OPL3/AdLib FM Synth @ 0x388 Ready (0B RAM!)', 13, 10, '$'

; =============================================================================
; Sound Blaster AWE32 / AWE64 EMU8000 Detection & ADIP Hardware Initialization
; =============================================================================
; Data ports relative to [awe_base]:
;   Data0   = base + 0x000 (32-bit voice regs)
;   Data1   = base + 0x400 (16/32-bit voice, HWCF, SMA, INIT1/3)
;   Data2   = base + 0x402 (16-bit envelope, INIT2/4, WC)
;   Data3   = base + 0x800 (16-bit pitch/filter, U1)
;   Pointer = base + 0x802 (16-bit: (reg << 5) | chan)
; =============================================================================
probe_and_init_emu8000:
    pushad
    push es
    mov word [awe_base], 0
    cmp byte [sb_ver + 1], 4
    jb .done

    ; Try sb_base + 0x400 first (e.g. 0x620 for 0x220)
    mov ax, [sb_base]
    add ax, 0x0400
    mov bx, ax                  ; BX = already-tried primary port
    call emu_detect_at_base
    jnc .found

    ; Scan standard EMU8000 ports (0x620, 0x640, 0x660, 0x680), skipping duplicate
    mov si, awe_ports_list
.scan_lp:
    lodsw
    test ax, ax
    jz .done
    cmp ax, bx
    je .scan_lp
    call emu_detect_at_base
    jnc .found
    jmp .scan_lp

.found:
    call emu_init_hw
.done:
    pop es
    popad
    ret

; AX = candidate EMU8000 base port. Returns CF=0 if confirmed (kept in [awe_base]), CF=1 otherwise.
emu_detect_at_base:
    push bx
    push dx
    mov [awe_base], ax

    ; 1. Read U1 (reg 7, ch 0 -> cmd 0xE0, Data3 +0x800) before any writes!
    ;    Rejects floating 0xFFFF / 0x0000 cleanly.
    mov al, 0xE0
    mov dx, 0x0800
    call emu_read16
    and ax, 0x000F
    cmp ax, 0x000C
    jne .fail

    ; 2. Initialize HWCF1/2/3 (HWCF3=0 mutes audio during init)
    mov al, 0x3D                ; HWCF1
    mov dx, 0x0400
    mov bx, 0x0059
    call emu_write16
    mov al, 0x3E                ; HWCF2
    mov bx, 0x0020
    call emu_write16
    mov al, 0x3F                ; HWCF3
    xor bx, bx
    call emu_write16

    ; 3. Verify HWCF1 & HWCF2 readback signatures per ADIP / ALSA emu8000.c
    mov al, 0x3D
    call emu_read16
    and ax, 0x007E
    cmp ax, 0x0058
    jne .fail

    mov al, 0x3E
    call emu_read16
    and ax, 0x0003
    cmp ax, 0x0003
    jne .fail

    clc
    jmp short .out
.fail:
    mov word [awe_base], 0
    stc
.out:
    pop dx
    pop bx
    ret

; Full ADIP EMU8000 initialization (mirrors ALSA sound/isa/sb/emu8000.c)
emu_init_hw:
    pushad
    push es

    ; HWCF1=0x0059, HWCF2=0x0020, HWCF3=0x0000 (mute audio)
    mov dx, 0x0400
    mov al, 0x3D
    mov bx, 0x0059
    call emu_write16
    mov al, 0x3E
    mov bx, 0x0020
    call emu_write16
    mov al, 0x3F
    xor bx, bx
    call emu_write16

    ; 1a. Turn off envelope engines on all 32 channels (DCYSUSV = 0x0080)
    xor cl, cl
.ch_env_off:
    mov al, 0xA0
    or al, cl
    mov dx, 0x0400
    mov bx, 0x0080
    call emu_write16
    inc cl
    cmp cl, 32
    jb .ch_env_off

    ; 1b. Zero all other per-channel parameters on channels 0..31
    xor cl, cl
    xor ebx, ebx
.ch_zero:
    ; Data1 (+0x400) 16-bit: ENVVOL(4), ENVVAL(6), DCYSUS(7)
    mov dx, 0x0400
    mov al, 0x80
    or al, cl
    call emu_write16
    mov al, 0xC0
    or al, cl
    call emu_write16
    mov al, 0xE0
    or al, cl
    call emu_write16

    ; Data2 (+0x402) 16-bit: ATKHLDV(4), LFO1VAL(5), ATKHLD(6), LFO2VAL(7)
    mov dx, 0x0402
    mov al, 0x80
    or al, cl
    call emu_write16
    mov al, 0xA0
    or al, cl
    call emu_write16
    mov al, 0xC0
    or al, cl
    call emu_write16
    mov al, 0xE0
    or al, cl
    call emu_write16

    ; Data3 (+0x800) 16-bit: IP(0), IFATN(1), PEFE(2), FMMOD(3), TREMFRQ(4), FM2FRQ2(5)
    mov dx, 0x0800
    mov al, cl
    call emu_write16
    mov al, 0x20
    or al, cl
    call emu_write16
    mov al, 0x40
    or al, cl
    call emu_write16
    mov al, 0x60
    or al, cl
    call emu_write16
    mov al, 0x80
    or al, cl
    call emu_write16
    mov al, 0xA0
    or al, cl
    call emu_write16

    ; Data0 (+0x000) 32-bit: PTRX(1), VTFT(3), PSST(6), CSL(7)
    xor dx, dx
    mov al, 0x20
    or al, cl
    call emu_write32
    mov al, 0x60
    or al, cl
    call emu_write32
    mov al, 0xC0
    or al, cl
    call emu_write32
    mov al, 0xE0
    or al, cl
    call emu_write32

    ; Data1 (+0x400) 32-bit: CCCA(0)
    mov dx, 0x0400
    mov al, cl
    call emu_write32

    inc cl
    cmp cl, 32
    jb .ch_zero

    ; 1c. Zero CPF(0) and CVCF(2) on Data0 (+0x000) for all 32 channels
    xor cl, cl
    xor dx, dx
.ch_zero2:
    mov al, cl
    call emu_write32
    mov al, 0x40
    or al, cl
    call emu_write32
    inc cl
    cmp cl, 32
    jb .ch_zero2

    ; 2. Zero DMA address pointers (Data1 +0x400, 32-bit)
    mov dx, 0x0400
    xor ebx, ebx
    mov al, 0x34                ; SMALR
    call emu_write32
    mov al, 0x35                ; SMARR
    call emu_write32
    mov al, 0x36                ; SMALW
    call emu_write32
    mov al, 0x37                ; SMARW
    call emu_write32

    ; 3. Send ADIP initialization arrays (init1, wait >=24 ms, init2, init3, HWCF4..6, init4)
    mov si, emu_init1
    call emu_send_array

    ; Wait for 2 BIOS timer tick transitions (~55-110 ms, safely >= 24 ms / 1024 clocks @ 44.1 kHz)
    sti
    push 0x0040
    pop es
    mov ch, 2
.tick_outer:
    mov eax, [es:0x006C]
    mov edx, 0x00200000         ; Bounded cap so a stalled PIT never hangs boot
.tick_spin:
    cmp eax, [es:0x006C]
    jne .tick_next
    dec edx
    jnz .tick_spin
    jmp short .after_wait
.tick_next:
    dec ch
    jnz .tick_outer
.after_wait:

    mov si, emu_init2
    call emu_send_array
    mov si, emu_init3
    call emu_send_array

    mov dx, 0x0400
    mov al, 0x29                ; HWCF4 = 0
    xor ebx, ebx
    call emu_write32
    mov al, 0x2A                ; HWCF5 = 0x83
    mov ebx, 0x00000083
    call emu_write32
    mov al, 0x2D                ; HWCF6 = 0x8000
    mov ebx, 0x00008000
    call emu_write32

    mov si, emu_init4
    call emu_send_array

    ; 4. Initialize FM / DRAM refresh channels 30 & 31
    call emu_init_fm

    ; 5. Terminate DRAM voices 0..29 (DCYSUSV = 0x807F)
    xor cl, cl
    mov dx, 0x0400
    mov bx, 0x807F
.term_lp:
    mov al, 0xA0
    or al, cl
    call emu_write16
    inc cl
    cmp cl, 30
    jb .term_lp

    ; 6. Unmute EMU8000 audio output (HWCF3 = 0x0004)
    mov al, 0x3F
    mov dx, 0x0400
    mov bx, 0x0004
    call emu_write16

    pop es
    popad
    ret

emu_init_fm:
    ; Channel 30 (FM left / DRAM refresh)
    mov dx, 0x0400
    mov al, 0xBE                ; DCYSUSV ch 30
    mov bx, 0x0080
    call emu_write16
    xor dx, dx
    mov al, 0xDE                ; PSST ch 30
    mov ebx, 0xFFFFFFE0
    call emu_write32
    mov al, 0xFE                ; CSL ch 30
    mov ebx, 0x00FFFFE8
    call emu_write32
    mov al, 0x3E                ; PTRX ch 30
    xor ebx, ebx
    call emu_write32
    mov al, 0x1E                ; CPF ch 30
    xor ebx, ebx
    call emu_write32
    mov dx, 0x0400
    mov al, 0x1E                ; CCCA ch 30
    mov ebx, 0x00FFFFE3
    call emu_write32

    ; Channel 31 (FM right / DRAM refresh)
    mov al, 0xBF                ; DCYSUSV ch 31
    mov bx, 0x0080
    call emu_write16
    xor dx, dx
    mov al, 0xDF                ; PSST ch 31
    mov ebx, 0x00FFFFF0
    call emu_write32
    mov al, 0xFF                ; CSL ch 31
    mov ebx, 0x00FFFFF8
    call emu_write32
    mov al, 0x3F                ; PTRX ch 31
    xor ebx, ebx
    call emu_write32
    mov al, 0x1F                ; CPF ch 31
    mov ebx, 0x00008000
    call emu_write32
    mov dx, 0x0400
    mov al, 0x1F                ; CCCA ch 31
    mov ebx, 0x00FFFFF3
    call emu_write32

    ; Sync PTRX ch 30 on Pointer bit 12 (bounded waits)
    xor dx, dx
    mov al, 0x3E
    xor bx, bx
    call emu_write16

    mov dx, [awe_base]
    add dx, 0x0802
    mov cx, 0xFFFF
.w_hi:
    in ax, dx
    test ax, 0x1000
    jnz .w_lo_init
    loop .w_hi
.w_lo_init:
    mov cx, 0xFFFF
.w_lo:
    in ax, dx
    test ax, 0x1000
    jz .w_done
    loop .w_lo
.w_done:

    xor dx, dx
    mov al, 0x3E
    mov bx, 0x4828
    call emu_write16

    mov dx, [awe_base]
    add dx, 0x0802
    mov al, 0x3C
    out dx, al
    mov dx, [awe_base]
    add dx, 0x0400
    xor al, al
    out dx, al

    ; Skew volume & cutoff on channels 30 & 31
    xor dx, dx
    mov ebx, 0x8000FFFF
    mov al, 0x7E                ; VTFT ch 30
    call emu_write32
    mov al, 0x7F                ; VTFT ch 31
    call emu_write32
    ret

; SI = pointer to 128-word ADIP init array (32 x INIT1, 32 x INIT2, 32 x INIT3, 32 x INIT4)
emu_send_array:
    push ax
    push bx
    push cx
    push dx
    push si
    cld

    ; INIT1: reg 2 (0x40|ch), Data1 (+0x400)
    mov dx, 0x0400
    xor cl, cl
.a1:
    lodsw
    mov bx, ax
    mov al, 0x40
    or al, cl
    call emu_write16
    inc cl
    cmp cl, 32
    jb .a1

    ; INIT2: reg 2 (0x40|ch), Data2 (+0x402)
    mov dx, 0x0402
    xor cl, cl
.a2:
    lodsw
    mov bx, ax
    mov al, 0x40
    or al, cl
    call emu_write16
    inc cl
    cmp cl, 32
    jb .a2

    ; INIT3: reg 3 (0x60|ch), Data1 (+0x400)
    mov dx, 0x0400
    xor cl, cl
.a3:
    lodsw
    mov bx, ax
    mov al, 0x60
    or al, cl
    call emu_write16
    inc cl
    cmp cl, 32
    jb .a3

    ; INIT4: reg 3 (0x60|ch), Data2 (+0x402)
    mov dx, 0x0402
    xor cl, cl
.a4:
    lodsw
    mov bx, ax
    mov al, 0x60
    or al, cl
    call emu_write16
    inc cl
    cmp cl, 32
    jb .a4

    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; AL = (reg << 5) | chan, DX = port offset from [awe_base], BX = 16-bit value
emu_write16:
    push ax
    push dx
    push dx
    mov dx, [awe_base]
    add dx, 0x0802
    xor ah, ah
    out dx, ax
    pop dx
    add dx, [awe_base]
    mov ax, bx
    out dx, ax
    pop dx
    pop ax
    ret

; AL = (reg << 5) | chan, DX = port offset from [awe_base] -> AX = 16-bit value
emu_read16:
    push dx
    push dx
    mov dx, [awe_base]
    add dx, 0x0802
    xor ah, ah
    out dx, ax
    pop dx
    add dx, [awe_base]
    in ax, dx
    pop dx
    ret

; AL = (reg << 5) | chan, DX = port offset from [awe_base], EBX = 32-bit value
emu_write32:
    push ax
    push dx
    push dx
    mov dx, [awe_base]
    add dx, 0x0802
    xor ah, ah
    out dx, ax
    pop dx
    add dx, [awe_base]
    mov eax, ebx
    out dx, ax
    add dx, 2
    shr eax, 16
    out dx, ax
    pop dx
    pop ax
    ret

; ADIP EMU8000 initialization arrays (128 words each, verbatim from ALSA emu8000.c)
emu_init1:
    dw 0x03ff, 0x0030, 0x07ff, 0x0130, 0x0bff, 0x0230, 0x0fff, 0x0330
    dw 0x13ff, 0x0430, 0x17ff, 0x0530, 0x1bff, 0x0630, 0x1fff, 0x0730
    dw 0x23ff, 0x0830, 0x27ff, 0x0930, 0x2bff, 0x0a30, 0x2fff, 0x0b30
    dw 0x33ff, 0x0c30, 0x37ff, 0x0d30, 0x3bff, 0x0e30, 0x3fff, 0x0f30

    dw 0x43ff, 0x0030, 0x47ff, 0x0130, 0x4bff, 0x0230, 0x4fff, 0x0330
    dw 0x53ff, 0x0430, 0x57ff, 0x0530, 0x5bff, 0x0630, 0x5fff, 0x0730
    dw 0x63ff, 0x0830, 0x67ff, 0x0930, 0x6bff, 0x0a30, 0x6fff, 0x0b30
    dw 0x73ff, 0x0c30, 0x77ff, 0x0d30, 0x7bff, 0x0e30, 0x7fff, 0x0f30

    dw 0x83ff, 0x0030, 0x87ff, 0x0130, 0x8bff, 0x0230, 0x8fff, 0x0330
    dw 0x93ff, 0x0430, 0x97ff, 0x0530, 0x9bff, 0x0630, 0x9fff, 0x0730
    dw 0xa3ff, 0x0830, 0xa7ff, 0x0930, 0xabff, 0x0a30, 0xafff, 0x0b30
    dw 0xb3ff, 0x0c30, 0xb7ff, 0x0d30, 0xbbff, 0x0e30, 0xbfff, 0x0f30

    dw 0xc3ff, 0x0030, 0xc7ff, 0x0130, 0xcbff, 0x0230, 0xcfff, 0x0330
    dw 0xd3ff, 0x0430, 0xd7ff, 0x0530, 0xdbff, 0x0630, 0xdfff, 0x0730
    dw 0xe3ff, 0x0830, 0xe7ff, 0x0930, 0xebff, 0x0a30, 0xefff, 0x0b30
    dw 0xf3ff, 0x0c30, 0xf7ff, 0x0d30, 0xfbff, 0x0e30, 0xffff, 0x0f30

emu_init2:
    dw 0x03ff, 0x8030, 0x07ff, 0x8130, 0x0bff, 0x8230, 0x0fff, 0x8330
    dw 0x13ff, 0x8430, 0x17ff, 0x8530, 0x1bff, 0x8630, 0x1fff, 0x8730
    dw 0x23ff, 0x8830, 0x27ff, 0x8930, 0x2bff, 0x8a30, 0x2fff, 0x8b30
    dw 0x33ff, 0x8c30, 0x37ff, 0x8d30, 0x3bff, 0x8e30, 0x3fff, 0x8f30

    dw 0x43ff, 0x8030, 0x47ff, 0x8130, 0x4bff, 0x8230, 0x4fff, 0x8330
    dw 0x53ff, 0x8430, 0x57ff, 0x8530, 0x5bff, 0x8630, 0x5fff, 0x8730
    dw 0x63ff, 0x8830, 0x67ff, 0x8930, 0x6bff, 0x8a30, 0x6fff, 0x8b30
    dw 0x73ff, 0x8c30, 0x77ff, 0x8d30, 0x7bff, 0x8e30, 0x7fff, 0x8f30

    dw 0x83ff, 0x8030, 0x87ff, 0x8130, 0x8bff, 0x8230, 0x8fff, 0x8330
    dw 0x93ff, 0x8430, 0x97ff, 0x8530, 0x9bff, 0x8630, 0x9fff, 0x8730
    dw 0xa3ff, 0x8830, 0xa7ff, 0x8930, 0xabff, 0x8a30, 0xafff, 0x8b30
    dw 0xb3ff, 0x8c30, 0xb7ff, 0x8d30, 0xbbff, 0x8e30, 0xbfff, 0x8f30

    dw 0xc3ff, 0x8030, 0xc7ff, 0x8130, 0xcbff, 0x8230, 0xcfff, 0x8330
    dw 0xd3ff, 0x8430, 0xd7ff, 0x8530, 0xdbff, 0x8630, 0xdfff, 0x8730
    dw 0xe3ff, 0x8830, 0xe7ff, 0x8930, 0xebff, 0x8a30, 0xefff, 0x8b30
    dw 0xf3ff, 0x8c30, 0xf7ff, 0x8d30, 0xfbff, 0x8e30, 0xffff, 0x8f30

emu_init3:
    dw 0x0C10, 0x8470, 0x14FE, 0xB488, 0x167F, 0xA470, 0x18E7, 0x84B5
    dw 0x1B6E, 0x842A, 0x1F1D, 0x852A, 0x0DA3, 0x8F7C, 0x167E, 0xF254
    dw 0x0000, 0x842A, 0x0001, 0x852A, 0x18E6, 0x8BAA, 0x1B6D, 0xF234
    dw 0x229F, 0x8429, 0x2746, 0x8529, 0x1F1C, 0x86E7, 0x229E, 0xF224

    dw 0x0DA4, 0x8429, 0x2C29, 0x8529, 0x2745, 0x87F6, 0x2C28, 0xF254
    dw 0x383B, 0x8428, 0x320F, 0x8528, 0x320E, 0x8F02, 0x1341, 0xF264
    dw 0x3EB6, 0x8428, 0x3EB9, 0x8528, 0x383A, 0x8FA9, 0x3EB5, 0xF294
    dw 0x3EB7, 0x8474, 0x3EBA, 0x8575, 0x3EB8, 0xC4C3, 0x3EBB, 0xC5C3

    dw 0x0000, 0xA404, 0x0001, 0xA504, 0x141F, 0x8671, 0x14FD, 0x8287
    dw 0x3EBC, 0xE610, 0x3EC8, 0x8C7B, 0x031A, 0x87E6, 0x3EC8, 0x86F7
    dw 0x3EC0, 0x821E, 0x3EBE, 0xD208, 0x3EBD, 0x821F, 0x3ECA, 0x8386
    dw 0x3EC1, 0x8C03, 0x3EC9, 0x831E, 0x3ECA, 0x8C4C, 0x3EBF, 0x8C55

    dw 0x3EC9, 0xC208, 0x3EC4, 0xBC84, 0x3EC8, 0x8EAD, 0x3EC8, 0xD308
    dw 0x3EC2, 0x8F7E, 0x3ECB, 0x8219, 0x3ECB, 0xD26E, 0x3EC5, 0x831F
    dw 0x3EC6, 0xC308, 0x3EC3, 0xB2FF, 0x3EC9, 0x8265, 0x3EC9, 0x8319
    dw 0x1342, 0xD36E, 0x3EC7, 0xB3FF, 0x0000, 0x8365, 0x1420, 0x9570

emu_init4:
    dw 0x0C10, 0x8470, 0x14FE, 0xB488, 0x167F, 0xA470, 0x18E7, 0x84B5
    dw 0x1B6E, 0x842A, 0x1F1D, 0x852A, 0x0DA3, 0x0F7C, 0x167E, 0x7254
    dw 0x0000, 0x842A, 0x0001, 0x852A, 0x18E6, 0x0BAA, 0x1B6D, 0x7234
    dw 0x229F, 0x8429, 0x2746, 0x8529, 0x1F1C, 0x06E7, 0x229E, 0x7224

    dw 0x0DA4, 0x8429, 0x2C29, 0x8529, 0x2745, 0x07F6, 0x2C28, 0x7254
    dw 0x383B, 0x8428, 0x320F, 0x8528, 0x320E, 0x0F02, 0x1341, 0x7264
    dw 0x3EB6, 0x8428, 0x3EB9, 0x8528, 0x383A, 0x0FA9, 0x3EB5, 0x7294
    dw 0x3EB7, 0x8474, 0x3EBA, 0x8575, 0x3EB8, 0x44C3, 0x3EBB, 0x45C3

    dw 0x0000, 0xA404, 0x0001, 0xA504, 0x141F, 0x0671, 0x14FD, 0x0287
    dw 0x3EBC, 0xE610, 0x3EC8, 0x0C7B, 0x031A, 0x07E6, 0x3EC8, 0x86F7
    dw 0x3EC0, 0x821E, 0x3EBE, 0xD208, 0x3EBD, 0x021F, 0x3ECA, 0x0386
    dw 0x3EC1, 0x0C03, 0x3EC9, 0x031E, 0x3ECA, 0x8C4C, 0x3EBF, 0x0C55

    dw 0x3EC9, 0xC208, 0x3EC4, 0xBC84, 0x3EC8, 0x0EAD, 0x3EC8, 0xD308
    dw 0x3EC2, 0x8F7E, 0x3ECB, 0x0219, 0x3ECB, 0xD26E, 0x3EC5, 0x031F
    dw 0x3EC6, 0xC308, 0x3EC3, 0x32FF, 0x3EC9, 0x0265, 0x3EC9, 0x8319
    dw 0x1342, 0xD36E, 0x3EC7, 0x33FF, 0x0000, 0x8365, 0x1420, 0x9570
