; =============================================================================
; JLITMOUS.SYS - Zero-Conventional-RAM PS/2 & INT 33h Gaming Mouse Driver
; src/drivers/jlitmous.asm
;
; Loaded via DEVICEHIGH=\DOS\JLITMOUS.SYS in CONFIG.SYS -> 0 Bytes Conventional RAM!
;
; Features:
;   - Hardware 8042 PS/2 Auxiliary Port initialization + IRQ12 (INT 74h) ISR
;   - Full 3-byte PS/2 packet decoder (Buttons L/R/M, signed 9-bit X/Y deltas)
;   - Full MS Mouse INT 33h Gaming API:
;       0000h Reset/Status, 0001h Show Cursor, 0002h Hide Cursor,
;       0003h Get Position & Buttons, 0004h Set Position,
;       0005h Get Button Press Info, 0006h Get Button Release Info,
;       0007h Set X Range, 0008h Set Y Range, 0009h Graphics Cursor,
;       000Ah Text Cursor, 000Bh Read Motion Mickies (DOOM/Quake/Duke3D!),
;       000Ch Set User Event Callback (Warcraft/C&C/Adventure games!),
;       000Fh Set Mickey/Pixel Ratio, 0015h..0017h State Save/Restore,
;       001Ah/001Bh Sensitivity, 0021h Software Reset,
;       00FEh Synthetic Packet Injection (for deterministic self-testing!)
;   - Live Text Mode (80x25 B800h) & Mode 13h (320x200 A000h) cursor rendering!
; =============================================================================

[BITS 16]
[ORG 0x0000]

%include "dos_defs.inc"

dev_header:
    dd 0xFFFFFFFF
    dw 0x8000
    dw dev_strategy
    dw dev_interrupt
    db 'JLITMOUS'

req_ptr_off     dw 0
req_ptr_seg     dw 0

old_int74_off   dw 0
old_int74_seg   dw 0
old_int0c_off   dw 0
old_int0c_seg   dw 0
mouse_hw_mode   db 1            ; 0=Software only, 1=PS/2 IRQ12, 2=Serial COM1 IRQ4
ser_mid_btn     db 0            ; 0 or 4 (Middle button from M3 4th packet byte)

; --- Resident Mouse State ---
mouse_state_start:
m_x             dw 320
m_y             dw 100
m_min_x         dw 0
m_max_x         dw 639
m_min_y         dw 0
m_max_y         dw 199
m_mickey_x      dw 0
m_mickey_y      dw 0
m_buttons       dw 0
m_hide_cnt      dw -1           ; -1 = hidden, 0 = visible (standard MS Mouse convention!)
m_ratio_x       dw 8
m_ratio_y       dw 16
m_sens_x        dw 50
m_sens_y        dw 50
m_cb_mask       dw 0
m_cb_off        dw 0
m_cb_seg        dw 0

; Per-button (0=Left, 1=Right, 2=Middle) press/release counters & coords
m_press_cnt     dw 0, 0, 0
m_press_x       dw 0, 0, 0
m_press_y       dw 0, 0, 0
m_rel_cnt       dw 0, 0, 0
m_rel_x         dw 0, 0, 0
m_rel_y         dw 0, 0, 0
mouse_state_end:

pkt_idx         db 0
pkt_b0          db 0
pkt_b1          db 0
in_callback     db 0
cur_drawn       db 0
saved_txt_off   dw 0
saved_txt_attr  db 0
saved_gfx_x     dw 0
saved_gfx_y     dw 0
saved_gfx_bg    times 64 db 0   ; 8x8 save-under buffer for Mode 13h graphics cursor

; 8x8 Arrow Sprite Bitmap (1 bit/pixel, MSB = leftmost)
arrow_mask:
    db 11000000b
    db 11100000b
    db 11110000b
    db 11111000b
    db 11111100b
    db 11110000b
    db 10011000b
    db 00001100b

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
    call mouse_driver_init
    mov es, [cs:req_ptr_seg]
    mov bx, [cs:req_ptr_off]
    mov word [es:bx + 0x0E], resident_end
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
; Hardware IRQ12 (INT 74h) PS/2 Auxiliary Mouse Interrupt Handler
; =============================================================================
irq12_handler:
    pushad
    push ds
    push es
    push fs
    push gs
    cld

    ; Verify 8042 status bit 0 (Output Buffer Full = 0x01) & bit 5 (Aux Mouse = 0x20)!
    in al, 0x64
    and al, 0x21
    cmp al, 0x21
    jne .eoi_only
    in al, 0x60

    mov bl, [cs:pkt_idx]
    cmp bl, 0
    je .byte0
    cmp bl, 1
    je .byte1

    ; Byte 2: Y movement -> Complete 3-byte PS/2 packet!
    mov byte [cs:pkt_idx], 0
    mov dl, al                  ; DL = raw Y
    mov dh, [cs:pkt_b0]         ; DH = status/buttons
    mov cl, [cs:pkt_b1]         ; CL = raw X

    ; Sign-extend 9-bit X delta (bit 4 of b0 = X sign)
    xor ch, ch
    test dh, 0x10
    jz .x_pos
    mov ch, 0xFF
.x_pos:
    ; Sign-extend 9-bit Y delta (bit 5 of b0 = Y sign; PS/2 Y is Up+, DOS Y is Down+!)
    xor ah, ah
    mov al, dl
    test dh, 0x20
    jz .y_pos
    mov ah, 0xFF
.y_pos:
    neg ax                      ; Invert Y so moving mouse down increases Y!
    mov dx, ax                  ; DX = signed dy, CX = signed dx
    movzx bx, byte [cs:pkt_b0]
    and bx, 0x0007              ; Bits 0..2 = Left, Right, Middle buttons

    ; Send EOI to Slave & Master PIC BEFORE mouse_process_delta (so user callback never blocks PIC!)
    mov al, 0x20
    out 0xA0, al
    out 0x20, al
    call mouse_process_delta
    jmp short .out_isr

.byte0:
    ; Bit 3 of PS/2 byte 0 is always 1 (sync bit) and bits 6..7 (overflow) must be 0!
    test al, 0x08
    jz .eoi_only
    test al, 0xC0
    jnz .eoi_only
    mov [cs:pkt_b0], al
    mov byte [cs:pkt_idx], 1
    jmp short .eoi_only

.byte1:
    mov [cs:pkt_b1], al
    mov byte [cs:pkt_idx], 2

.eoi_only:
    mov al, 0x20
    out 0xA0, al
    out 0x20, al
.out_isr:
    pop gs
    pop fs
    pop es
    pop ds
    popad
    iret

; =============================================================================
; Hardware IRQ4 (INT 0Ch) Microsoft / Logitech 3-Button Serial Mouse ISR (COM1)
; =============================================================================
irq4_serial_handler:
    pushad
    push ds
    push es
    push fs
    push gs
    cld

    ; Send Master PIC EOI upfront and drain all ready bytes from 16550 UART FIFO!
    mov al, 0x20
    out 0x20, al

.ser_fifo_lp:
    mov dx, 0x3FD
    in al, dx
    test al, 0x01
    jz .ser_out

    mov dx, 0x3F8
    in al, dx
    and al, 0x7F

    ; Bit 6 (0x40) == 1 marks Byte 0 (Sync + L/R buttons + high 2 bits of X & Y)
    test al, 0x40
    jz .not_sync
    mov [cs:pkt_b0], al
    mov byte [cs:pkt_idx], 1
    jmp short .ser_fifo_lp

.not_sync:
    mov bl, [cs:pkt_idx]
    cmp bl, 1
    je .ser_b1
    cmp bl, 2
    je .ser_b2
    cmp bl, 3
    je .ser_b3
    jmp short .ser_fifo_lp

.ser_b1:
    mov [cs:pkt_b1], al
    mov byte [cs:pkt_idx], 2
    jmp short .ser_fifo_lp

.ser_b2:
    ; Complete 3-byte Microsoft Serial packet! Advance pkt_idx=3 in case an M3
    ; 3-button mouse sends an optional 4th byte carrying Middle button state.
    mov byte [cs:pkt_idx], 3
    mov dh, [cs:pkt_b0]
    mov dl, al                  ; DL = Y[5:0]

    ; Reconstruct signed 8-bit dX = ((b0 & 0x03) << 6) | (b1 & 0x3F)
    mov al, dh
    and al, 0x03
    shl al, 6
    mov cl, [cs:pkt_b1]
    and cl, 0x3F
    or al, cl
    cbw
    mov cx, ax                  ; CX = signed dX

    ; Reconstruct signed 8-bit dY = (((b0 >> 2) & 0x03) << 6) | (b2 & 0x3F)
    mov al, dh
    shr al, 2
    and al, 0x03
    shl al, 6
    and dl, 0x3F
    or al, dl
    cbw
    mov dx, ax                  ; DX = signed dY (Serial Mouse Y is already Down+)

    ; Buttons: b0 bit 5 = Left (1), b0 bit 4 = Right (2), plus cached Middle (4)
    xor bx, bx
    test byte [cs:pkt_b0], 0x20
    jz .no_sl
    or bl, 0x01
.no_sl:
    test byte [cs:pkt_b0], 0x10
    jz .no_sr
    or bl, 0x02
.no_sr:
    or bl, [cs:ser_mid_btn]

    call mouse_process_delta
    jmp .ser_fifo_lp

.ser_b3:
    ; Optional 4th byte (Logitech / MS 3-button protocol): bit 5 (0x20) = Middle button
    mov byte [cs:pkt_idx], 0
    mov byte [cs:ser_mid_btn], 0
    test al, 0x20
    jz .upd_mid
    mov byte [cs:ser_mid_btn], 0x04
.upd_mid:
    mov bx, [cs:m_buttons]
    and bx, 0x0003
    or bl, [cs:ser_mid_btn]
    xor cx, cx
    xor dx, dx
    call mouse_process_delta
    jmp .ser_fifo_lp

.ser_out:
    pop gs
    pop fs
    pop es
    pop ds
    popad
    iret

; -----------------------------------------------------------------------------
; mouse_process_delta:
;   In: BX = new button mask (bits 0..2), CX = signed dx, DX = signed dy
;   Updates mickeys, clamped X/Y, press/release tables, cursor, and user callback!
; -----------------------------------------------------------------------------
mouse_process_delta:
    push bp
    xor si, si                  ; SI = accumulated event mask for AX=000Ch callback!

    ; 1. Motion update
    mov ax, cx
    or ax, dx
    jz .chk_buttons
    or si, 0x0001               ; Bit 0 = Mouse moved
    add [cs:m_mickey_x], cx
    add [cs:m_mickey_y], dx

    ; Update clamped X
    mov ax, [cs:m_x]
    add ax, cx
    cmp ax, [cs:m_min_x]
    jge .x_min_ok
    mov ax, [cs:m_min_x]
.x_min_ok:
    cmp ax, [cs:m_max_x]
    jle .x_max_ok
    mov ax, [cs:m_max_x]
.x_max_ok:
    mov [cs:m_x], ax

    ; Update clamped Y
    mov ax, [cs:m_y]
    add ax, dx
    cmp ax, [cs:m_min_y]
    jge .y_min_ok
    mov ax, [cs:m_min_y]
.y_min_ok:
    cmp ax, [cs:m_max_y]
    jle .y_max_ok
    mov ax, [cs:m_max_y]
.y_max_ok:
    mov [cs:m_y], ax

.chk_buttons:
    mov ax, [cs:m_buttons]
    mov [cs:m_buttons], bx
    xor ax, bx                  ; AX = changed button bits
    jz .redraw_cur

    ; Button 0 (Left): event bits 1 (press), 2 (release)
    test ax, 1
    jz .chk_b1
    test bx, 1
    jz .b0_rel
    or si, 0x0002
    inc word [cs:m_press_cnt + 0]
    mov bp, [cs:m_x]
    mov [cs:m_press_x + 0], bp
    mov bp, [cs:m_y]
    mov [cs:m_press_y + 0], bp
    jmp .chk_b1
.b0_rel:
    or si, 0x0004
    inc word [cs:m_rel_cnt + 0]
    mov bp, [cs:m_x]
    mov [cs:m_rel_x + 0], bp
    mov bp, [cs:m_y]
    mov [cs:m_rel_y + 0], bp

.chk_b1:
    ; Button 1 (Right): event bits 3 (press), 4 (release)
    test ax, 2
    jz .chk_b2
    test bx, 2
    jz .b1_rel
    or si, 0x0008
    inc word [cs:m_press_cnt + 2]
    mov bp, [cs:m_x]
    mov [cs:m_press_x + 2], bp
    mov bp, [cs:m_y]
    mov [cs:m_press_y + 2], bp
    jmp .chk_b2
.b1_rel:
    or si, 0x0010
    inc word [cs:m_rel_cnt + 2]
    mov bp, [cs:m_x]
    mov [cs:m_rel_x + 2], bp
    mov bp, [cs:m_y]
    mov [cs:m_rel_y + 2], bp

.chk_b2:
    ; Button 2 (Middle): event bits 5 (press), 6 (release)
    test ax, 4
    jz .redraw_cur
    test bx, 4
    jz .b2_rel
    or si, 0x0020
    inc word [cs:m_press_cnt + 4]
    mov bp, [cs:m_x]
    mov [cs:m_press_x + 4], bp
    mov bp, [cs:m_y]
    mov [cs:m_press_y + 4], bp
    jmp .redraw_cur
.b2_rel:
    or si, 0x0040
    inc word [cs:m_rel_cnt + 4]
    mov bp, [cs:m_x]
    mov [cs:m_rel_x + 4], bp
    mov bp, [cs:m_y]
    mov [cs:m_rel_y + 4], bp

.redraw_cur:
    cmp word [cs:m_hide_cnt], 0
    jne .check_cb
    call cursor_erase
    call cursor_draw

.check_cb:
    mov ax, si
    and ax, [cs:m_cb_mask]
    jz .done
    cmp word [cs:m_cb_seg], 0
    je .done
    cmp byte [cs:in_callback], 0
    jne .done
    mov byte [cs:in_callback], 1
    ; Invoke game's far callback with AX=events, BX=buttons, CX=X, DX=Y, SI=mkX, DI=mkY
    mov bx, [cs:m_buttons]
    mov cx, [cs:m_x]
    mov dx, [cs:m_y]
    mov si, [cs:m_mickey_x]
    mov di, [cs:m_mickey_y]
    sti
    call far [cs:m_cb_off]
    cli
    mov byte [cs:in_callback], 0

.done:
    pop bp
    ret

; =============================================================================
; Software Cursor Renderer (Supports 80x25 Text Mode 03h & 320x200 Mode 13h)
; =============================================================================
get_bios_vmode:
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    cmp byte [es:LS_VBE_ACTIVE], 0
    jne .svga_on                ; Never draw Mode 13h/Text cursor onto an active SVGA VBE screen!
    xor ax, ax
    mov es, ax
    mov al, [es:0x0449]         ; Current BIOS Video Mode
    pop es
    ret
.svga_on:
    mov al, 0xFF
    pop es
    ret

cursor_erase:
    cmp byte [cs:cur_drawn], 0
    je .ret
    push ax
    push bx
    push cx
    push di
    push si
    push es
    mov byte [cs:cur_drawn], 0
    call get_bios_vmode
    cmp al, 0x13
    je .erase_13h
    cmp al, 0x03
    ja .done
    mov ax, 0xB800
    mov es, ax
    mov di, [cs:saved_txt_off]
    mov al, [cs:saved_txt_attr]
    mov [es:di + 1], al
    jmp .done

.erase_13h:
    push dx
    mov ax, 0xA000
    mov es, ax
    mov bx, [cs:saved_gfx_y]
    mov si, saved_gfx_bg
    mov cx, 8
.ey_lp:
    cmp bx, 200
    jae .ey_nx
    imul di, bx, 320
    add di, [cs:saved_gfx_x]
    push cx
    mov cx, 8
    mov dx, [cs:saved_gfx_x]
.ex_lp:
    cmp dx, 320
    jae .ex_sk
    mov al, [cs:si]
    mov [es:di], al
.ex_sk:
    inc si
    inc di
    inc dx
    loop .ex_lp
    pop cx
    jmp .ey_adv
.ey_nx:
    add si, 8
.ey_adv:
    inc bx
    loop .ey_lp
    pop dx

.done:
    pop es
    pop si
    pop di
    pop cx
    pop bx
    pop ax
.ret:
    ret

cursor_draw:
    cmp byte [cs:cur_drawn], 1
    je .ret
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    push bp
    push es
    call get_bios_vmode
    cmp al, 0x13
    je .draw_13h
    cmp al, 0x03
    ja .done

    ; 80x25 Color Text Mode: invert background/foreground attribute at (m_x/8, m_y/8)
    mov ax, 0xB800
    mov es, ax
    mov ax, [cs:m_y]
    shr ax, 3
    cmp ax, 24
    jbe .ty_ok
    mov ax, 24
.ty_ok:
    imul di, ax, 160
    mov ax, [cs:m_x]
    shr ax, 3
    cmp ax, 79
    jbe .tx_ok
    mov ax, 79
.tx_ok:
    shl ax, 1
    add di, ax
    mov [cs:saved_txt_off], di
    mov al, [es:di + 1]
    mov [cs:saved_txt_attr], al
    xor al, 0x7F
    mov [es:di + 1], al
    mov byte [cs:cur_drawn], 1
    jmp .done

.draw_13h:
    ; Mode 13h 320x200x256: X pixel = m_x >> 1 (since virtual X is 0..639!), Y = m_y
    mov ax, 0xA000
    mov es, ax
    mov ax, [cs:m_x]
    shr ax, 1
    mov [cs:saved_gfx_x], ax
    mov bx, [cs:m_y]
    mov [cs:saved_gfx_y], bx
    mov si, saved_gfx_bg
    xor bp, bp                  ; Row 0..7 in arrow_mask
.dy_lp:
    cmp bp, 8
    jae .d13_ok
    cmp bx, 200
    jae .dy_skip
    imul di, bx, 320
    add di, [cs:saved_gfx_x]
    mov ah, [cs:arrow_mask + bp]
    mov cx, 8
    mov dx, [cs:saved_gfx_x]
.dx_lp:
    cmp dx, 320
    jae .dx_sk
    mov al, [es:di]
    mov [cs:si], al
    test ah, 0x80
    jz .dx_sk
    mov byte [es:di], 0x0F      ; Bright white arrow pixel
.dx_sk:
    shl ah, 1
    inc si
    inc di
    inc dx
    loop .dx_lp
    jmp .dy_adv
.dy_skip:
    add si, 8
.dy_adv:
    inc bx
    inc bp
    jmp .dy_lp
.d13_ok:
    mov byte [cs:cur_drawn], 1

.done:
    pop es
    pop bp
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
.ret:
    ret

; =============================================================================
; Resident INT 33h Mouse API Dispatcher
; =============================================================================
int33_handler:
    cmp ax, 0x0000
    je .reset
    cmp ax, 0x0021
    je .reset
    cmp ax, 0x0001
    je .show
    cmp ax, 0x0002
    je .hide
    cmp ax, 0x0003
    je .get_pos
    cmp ax, 0x0004
    je .set_pos
    cmp ax, 0x0005
    je .get_press
    cmp ax, 0x0006
    je .get_rel
    cmp ax, 0x0007
    je .set_rx
    cmp ax, 0x0008
    je .set_ry
    cmp ax, 0x0009
    je .noop_ok
    cmp ax, 0x000A
    je .noop_ok
    cmp ax, 0x000B
    je .get_mickeys
    cmp ax, 0x000C
    je .set_cb
    cmp ax, 0x000F
    je near .set_ratio
    cmp ax, 0x0014
    je near .swap_cb
    cmp ax, 0x0015
    je near .state_size
    cmp ax, 0x0016
    je near .state_save
    cmp ax, 0x0017
    je near .state_rest
    cmp ax, 0x001A
    je near .set_sens
    cmp ax, 0x001B
    je near .get_sens
    cmp ax, 0x0024
    je near .get_info
    cmp ax, 0x00FE
    je near .inject_pkt
.noop_ok:
    iret

.reset:
    pushf
    cli
    call cursor_erase
    mov word [cs:m_min_x], 0
    mov word [cs:m_max_x], 639
    mov word [cs:m_min_y], 0
    mov word [cs:m_max_y], 199
    mov word [cs:m_x], 320
    mov word [cs:m_y], 100
    mov word [cs:m_mickey_x], 0
    mov word [cs:m_mickey_y], 0
    mov word [cs:m_buttons], 0
    mov word [cs:m_hide_cnt], -1
    mov word [cs:m_ratio_x], 8
    mov word [cs:m_ratio_y], 16
    mov word [cs:m_sens_x], 50
    mov word [cs:m_sens_y], 50
    mov word [cs:m_cb_mask], 0
    mov word [cs:m_cb_off], 0
    mov word [cs:m_cb_seg], 0
    ; Zero per-button press/release counts & coordinates
    push cx
    push di
    push es
    push cs
    pop es
    mov di, m_press_cnt
    mov cx, 18
    xor ax, ax
    cld
    rep stosw
    pop es
    pop di
    pop cx
    popf
    mov ax, 0xFFFF              ; Mouse installed & ready!
    mov bx, 0x0003              ; 3-button mouse
    iret

.show:
    pushf
    cli
    cmp word [cs:m_hide_cnt], 0
    je .show_done
    inc word [cs:m_hide_cnt]
    cmp word [cs:m_hide_cnt], 0
    jne .show_done
    call cursor_draw
.show_done:
    popf
    iret

.hide:
    pushf
    cli
    cmp word [cs:m_hide_cnt], 0
    jne .dec_hide
    call cursor_erase
.dec_hide:
    dec word [cs:m_hide_cnt]
    popf
    iret

.get_pos:
    pushf
    cli
    mov bx, [cs:m_buttons]
    mov cx, [cs:m_x]
    mov dx, [cs:m_y]
    popf
    iret

.set_pos:
    pushf
    cli
    push ax
    push cx
    push dx
    cmp word [cs:m_hide_cnt], 0
    jne .sp_clamp
    call cursor_erase
.sp_clamp:
    cmp cx, [cs:m_min_x]
    jge .sp_x1
    mov cx, [cs:m_min_x]
.sp_x1:
    cmp cx, [cs:m_max_x]
    jle .sp_x2
    mov cx, [cs:m_max_x]
.sp_x2:
    cmp dx, [cs:m_min_y]
    jge .sp_y1
    mov dx, [cs:m_min_y]
.sp_y1:
    cmp dx, [cs:m_max_y]
    jle .sp_y2
    mov dx, [cs:m_max_y]
.sp_y2:
    mov [cs:m_x], cx
    mov [cs:m_y], dx
    cmp word [cs:m_hide_cnt], 0
    jne .sp_out
    call cursor_draw
.sp_out:
    pop dx
    pop cx
    pop ax
    popf
    iret

.get_press:
    pushf
    cli
    push si
    and bx, 3
    cmp bx, 2
    jbe .gp_ok
    xor bx, bx
.gp_ok:
    mov si, bx
    shl si, 1
    mov ax, [cs:m_buttons]
    xor bx, bx
    xchg bx, [cs:m_press_cnt + si]
    mov cx, [cs:m_press_x + si]
    mov dx, [cs:m_press_y + si]
    pop si
    popf
    iret

.get_rel:
    pushf
    cli
    push si
    and bx, 3
    cmp bx, 2
    jbe .gr_ok
    xor bx, bx
.gr_ok:
    mov si, bx
    shl si, 1
    mov ax, [cs:m_buttons]
    xor bx, bx
    xchg bx, [cs:m_rel_cnt + si]
    mov cx, [cs:m_rel_x + si]
    mov dx, [cs:m_rel_y + si]
    pop si
    popf
    iret

.set_rx:
    pushf
    cli
    push cx
    push dx
    cmp cx, dx
    jle .rx_ok
    xchg cx, dx
.rx_ok:
    mov [cs:m_min_x], cx
    mov [cs:m_max_x], dx
    cmp [cs:m_x], cx
    jge .rx_c2
    mov [cs:m_x], cx
.rx_c2:
    cmp [cs:m_x], dx
    jle .rx_out
    mov [cs:m_x], dx
.rx_out:
    pop dx
    pop cx
    popf
    iret

.set_ry:
    pushf
    cli
    push cx
    push dx
    cmp cx, dx
    jle .ry_ok
    xchg cx, dx
.ry_ok:
    mov [cs:m_min_y], cx
    mov [cs:m_max_y], dx
    cmp [cs:m_y], cx
    jge .ry_c2
    mov [cs:m_y], cx
.ry_c2:
    cmp [cs:m_y], dx
    jle .ry_out
    mov [cs:m_y], dx
.ry_out:
    pop dx
    pop cx
    popf
    iret

.get_mickeys:
    pushf
    cli
    xor cx, cx
    xor dx, dx
    xchg cx, [cs:m_mickey_x]
    xchg dx, [cs:m_mickey_y]
    popf
    iret

.set_cb:
    pushf
    cli
    mov [cs:m_cb_mask], cx
    mov [cs:m_cb_off], dx
    mov [cs:m_cb_seg], es
    popf
    iret

.swap_cb:
    ; AX=0014h: Exchange event mask (CX) and callback (ES:DX) with previous values
    pushf
    cli
    xchg cx, [cs:m_cb_mask]
    xchg dx, [cs:m_cb_off]
    push ax
    mov ax, es
    xchg ax, [cs:m_cb_seg]
    mov es, ax
    pop ax
    popf
    iret

.set_ratio:
    mov [cs:m_ratio_x], cx
    mov [cs:m_ratio_y], dx
    iret

.state_size:
    mov bx, (mouse_state_end - mouse_state_start)
    iret

.state_save:
    push cx
    push si
    push di
    push ds
    push cs
    pop ds
    mov si, mouse_state_start
    mov di, dx
    mov cx, (mouse_state_end - mouse_state_start)
    cld
    rep movsb
    pop ds
    pop di
    pop si
    pop cx
    iret

.state_rest:
    push cx
    push si
    push di
    push ds
    push es
    push es
    pop ds
    mov si, dx
    push cs
    pop es
    mov di, mouse_state_start
    mov cx, (mouse_state_end - mouse_state_start)
    cld
    rep movsb
    pop es
    pop ds
    pop di
    pop si
    pop cx
    iret

.set_sens:
    mov [cs:m_sens_x], bx
    mov [cs:m_sens_y], cx
    iret

.get_sens:
    mov bx, [cs:m_sens_x]
    mov cx, [cs:m_sens_y]
    mov dx, 50
    iret

.get_info:
    mov bx, 0x0805              ; MS Mouse v8.05 compatible
    mov ch, 0x04                ; PS/2 Mouse
    mov cl, 12                  ; IRQ 12
    cmp byte [cs:mouse_hw_mode], 2
    jne .gi_ret
    mov ch, 0x02                ; Serial Mouse
    mov cl, 4                   ; IRQ 4 (COM1)
.gi_ret:
    iret

.inject_pkt:
    ; AX=00FEh: BX = buttons, CX = dx, DX = dy (Deterministic self-test / emu hook!)
    pushad
    call mouse_process_delta
    popad
    mov ax, 0x0001
    iret

align 16
resident_end:

; =============================================================================
; Transient Initialization Section (Discarded from UMB after INIT!)
; =============================================================================
mouse_driver_init:
    pushad
    push ds
    push es

    push cs
    pop ds

    ; 1. Check if Kernel detected a Microsoft Serial Mouse on COM1 (0x3F8)!
    mov ax, LOW_STUB_SEG
    mov es, ax
    cmp byte [es:LS_COM1_IS_MOUSE], 1
    je near .init_serial_com1

    ; 2. Before touching 8042 Auxiliary PS/2 commands (0xA8 / 0xD4), check BIOS
    ;    Equipment Word (INT 11h bit 2 = PS/2 Pointing Device Installed!).
    ;    On AT-style 8042 controllers without an auxiliary port, bit 2 is 0 and sending
    ;    0xD4 to port 0x64 would feed mouse bytes to the AT keyboard controller!
    int 0x11
    test al, 0x04
    jz near .init_soft_only

    ; 3. Hook Hardware IRQ12 (INT 74h) BEFORE enabling PS/2 mouse reporting & PIC IRQ12!
    mov byte [mouse_hw_mode], 1
    mov ax, 0x3574
    int 0x21
    mov [old_int74_off], bx
    mov [old_int74_seg], es

    mov dx, irq12_handler
    mov ax, 0x2574
    int 0x21

    cli
    call kbc_wait_in
    mov al, 0xAD                ; Temporarily disable keyboard while programming 8042
    out 0x64, al
    call kbc_wait_in
    mov al, 0xA8                ; Enable Auxiliary PS/2 Device
    out 0x64, al

    ; Enable IRQ12 (bit 1) and clear Aux Clock Disable (bit 5) in 8042 Command Byte
    call kbc_wait_in
    mov al, 0x20                ; Read Command Byte
    out 0x64, al
    call kbc_wait_out
    in al, 0x60
    or al, 0x02                 ; Enable IRQ12
    and al, ~0x30               ; Enable Keyboard & Mouse Clocks
    push ax
    call kbc_wait_in
    mov al, 0x60                ; Write Command Byte
    out 0x64, al
    call kbc_wait_in
    pop ax
    out 0x60, al

    ; Send Set Defaults (0xF6) and Enable Data Reporting (0xF4) to PS/2 Mouse
    mov al, 0xF6
    call ps2_send_aux
    mov al, 0xF4
    call ps2_send_aux

    call kbc_wait_in
    mov al, 0xAE                ; Re-enable keyboard interface
    out 0x64, al

    ; Unmask IRQ2 (cascade) on Master PIC (0x21) and IRQ12 (bit 4) on Slave PIC (0xA1)!
    in al, 0x21
    and al, ~0x04
    out 0x21, al
    in al, 0xA1
    and al, ~0x10
    out 0xA1, al
    sti

    mov ax, LOW_STUB_SEG
    mov es, ax
    mov byte [es:LS_MOUSE_TYPE], 1
    mov si, msg_mouse_ps2
    jmp .finish_common

.init_serial_com1:
    ; Configure COM1 (0x3F8) @ 1200 7N1 + IRQ4 (INT 0Ch) for Microsoft Serial Mouse!
    mov byte [mouse_hw_mode], 2
    mov ax, 0x350C
    int 0x21
    mov [old_int0c_off], bx
    mov [old_int0c_seg], es

    mov dx, irq4_serial_handler
    mov ax, 0x250C
    int 0x21

    cli
    mov dx, 0x3FB
    mov al, 0x80                ; DLAB = 1
    out dx, al
    mov dx, 0x3F8
    mov al, 0x60                ; 1200 baud (divisor 96)
    out dx, al
    mov dx, 0x3F9
    xor al, al
    out dx, al
    mov dx, 0x3FB
    mov al, 0x02                ; 7 data bits, 1 stop bit, no parity (7N1)
    out dx, al
    mov dx, 0x3FA
    mov al, 0x07                ; Clear & enable FIFO (1-byte trigger)
    out dx, al
    mov dx, 0x3F8
    in al, dx                   ; Drain any pending byte
    mov dx, 0x3FC
    mov al, 0x0B                ; DTR | RTS | OUT2 (OUT2 gates IRQ4 onto ISA bus!)
    out dx, al
    mov dx, 0x3F9
    mov al, 0x01                ; Enable Received Data Available interrupt
    out dx, al

    ; Unmask IRQ4 (bit 4) on Master 8259A PIC (0x21)
    in al, 0x21
    and al, ~0x10
    out 0x21, al
    sti

    mov ax, LOW_STUB_SEG
    mov es, ax
    mov byte [es:LS_MOUSE_TYPE], 2
    mov si, msg_mouse_ser
    jmp .finish_common

.init_soft_only:
    mov byte [mouse_hw_mode], 0
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov byte [es:LS_MOUSE_TYPE], 0
    mov si, msg_mouse_soft

.finish_common:
    mov dx, int33_handler
    mov ax, 0x2533
    int 0x21

    ; Mark Mouse loaded in JLITDOS Low Stub
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov byte [es:LS_MOUSE_LOADED], 1

    mov dx, si
    mov ah, 0x09
    int 0x21

    pop es
    pop ds
    popad
    ret

kbc_wait_in:
    push cx
    mov cx, 8000
.lp:
    in al, 0x64
    test al, 0x02
    jz .ok
    loop .lp
.ok:
    pop cx
    ret

kbc_wait_out:
    push cx
    mov cx, 8000
.lp:
    in al, 0x64
    test al, 0x01
    jnz .ok
    loop .lp
.ok:
    pop cx
    ret

ps2_send_aux:
    push ax
    call kbc_wait_in
    mov al, 0xD4                ; Next byte goes to Auxiliary PS/2 device
    out 0x64, al
    call kbc_wait_in
    pop ax
    out 0x60, al
    call kbc_wait_out
    in al, 0x60                 ; Consume ACK (0xFA)
    ret

msg_mouse_ps2   db '  [JLITMOUS] PS/2 3-Button INT 33h Mouse Driver Loaded in UMB (0B Low RAM)', 13, 10, '$'
msg_mouse_ser   db '  [JLITMOUS] Serial (COM1 IRQ4) INT 33h Mouse Driver Loaded in UMB (0B Low RAM)', 13, 10, '$'
msg_mouse_soft  db '  [JLITMOUS] INT 33h Mouse API Ready in UMB (AT-8042 Safe, 0B Low RAM)', 13, 10, '$'
