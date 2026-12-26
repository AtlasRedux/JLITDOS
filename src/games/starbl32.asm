; =============================================================================
; STARBL32.EXE ("STARBLITZ 622 32-BIT") - 32-Bit TrueColor VESA 2.0 LFB Edition
; src/games/starbl32.asm
; =============================================================================
;
; Demonstrates every JLITDOS 6.22 Zero-Low-RAM Gaming Subsystem simultaneously:
;   - MZ .EXE Loader -> Switches to 32-bit Protected Mode via DPMI 0.9 (INT 2Fh 1687h)
;   - Allocates 1.5 MB Backbuffer in Extended Memory (> 1 MB) via INT 31h AX=0501h
;   - Enters UniVBE VESA 2.0 Mode 0x4112 (640x480x32 TrueColor Linear Framebuffer!)
;   - Maps PCI Linear Framebuffer via INT 31h AX=0800h for 60 FPS 32-bit blitting
;   - Controls: PS/2 Mouse (INT 33h) + Keyboard (Arrows / A,D / SPACE / ESC)
;   - Audio: Yamaha OPL3 FM Synth bassline & laser/explosion SFX + SB16 DSP
;   - Supports /DEMO (runs 40 frames autopilot & exits) and /HOLD (stays for screenshot)
; =============================================================================

[BITS 16]
SECTION .mz_hdr start=0

%include "dos_defs.inc"

%define SCR_W       640
%define SCR_H       480
%define NUM_STARS   64
%define NUM_ENEMIES 10
%define NUM_LASERS  8
%define STARBLIT_TOTAL_BYTES (32 + (game_end - code_base))

; --- MZ .EXE Header (32 bytes) ---
mz_hdr:
    dw 0x5A4D
    dw (STARBLIT_TOTAL_BYTES & 511)
    dw ((STARBLIT_TOTAL_BYTES + 511) >> 9)
    dw 1                        ; 1 relocation
    dw 2                        ; 32-byte header
    dw 512                      ; Min extra paragraphs (8 KB covers Initial SP 0x2000)
    dw 512
    dw 0
    dw 0x2000                   ; Initial SP
    dw 0
    dw game_entry
    dw 0
    dw 0x001C
    dw 0
    dw reloc_seg_chk
    dw 0x0000

SECTION .text vstart=0 follows=.mz_hdr
code_base:
game_entry:
    cld
    mov ax, cs
    mov ds, ax

    ; Parse PSP command tail (ES = PSP on entry!) for /DEMO or /HOLD
    mov byte [demo_mode], 0
    movzx cx, byte [es:0x0080]
    mov si, 0x0081
.arg_lp:
    jcxz .args_done
    mov al, [es:si]
    inc si
    dec cx
    cmp al, '/'
    jne .arg_lp
    jcxz .args_done
    mov al, [es:si]
    and al, 0xDF
    cmp al, 'D'
    jne .chk_h
    mov byte [demo_mode], 1
    jmp .arg_lp
.chk_h:
    cmp al, 'H'
    jne .arg_lp
    mov byte [demo_mode], 2

.args_done:
    ; Check Sound Blaster & OPL3 availability from Low Stub
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov ax, [es:LS_SB_PORT]
    mov [sb_base_port], ax
    mov al, [es:LS_OPL_DETECTED]
    mov [has_opl], al
    pop es

    ; Query VGA BIOS 8x8 ROM Font physical address (INT 10h AX=1130h BH=03h -> ES:BP)
    push bp
    push es
    mov ax, 0x1130
    mov bh, 0x03
    int 0x10
    mov ax, es
    movzx eax, ax
    shl eax, 4
    movzx ebx, bp
    add eax, ebx
    pop es
    pop bp
    mov [font8x8_phys], eax

    ; Query VESA 2.0 Mode 0x112 (640x480x24/32 TrueColor) LFB physical address
    push cs
    pop es
    mov ax, 0x4F01
    mov cx, 0x0112
    mov di, mode_info
    int 0x10
    cmp ax, 0x004F
    jne near .err_vbe
    mov ax, [mode_info + 0x00]
    and ax, 0x0091              ; Supported + Graphics + Linear Framebuffer
    cmp ax, 0x0091
    jne near .err_vbe
    mov al, [mode_info + 0x19]
    cmp al, 32
    je .bpp_ok
    cmp al, 24
    jne near .err_vbe
.bpp_ok:
    mov [vbe_bpp], al
    movzx eax, word [mode_info + 0x10]
    test eax, eax
    jnz .pitch32_ok
    mov eax, (SCR_W * 4)
.pitch32_ok:
    mov [vbe_pitch], eax
    mov eax, [mode_info + 0x28]
    test eax, eax
    jz near .err_vbe
    mov [lfb_phys], eax

    ; Initialize INT 33h Mouse (X range 24..616, Y range 60..452)
    xor ax, ax
    int 0x33
    cmp ax, 0xFFFF
    jne .no_mouse
    mov byte [has_mouse], 1
    mov ax, 0x0007
    mov cx, 24
    mov dx, 616
    int 0x33
    mov ax, 0x0008
    mov cx, 60
    mov dx, 452
    int 0x33
    mov ax, 0x0004
    mov cx, 320
    mov dx, 416
    int 0x33
.no_mouse:

    ; Query DPMI 0.9 Host & Switch to 32-bit Protected Mode!
    mov ax, 0x1687
    int 0x2F
    test ax, ax
    jnz near .err_dpmi
    mov [dpmi_sw + 0], di
    mov [dpmi_sw + 2], es
    test si, si
    jz .go_pm
    mov bx, si
    mov ah, 0x48
    int 0x21
    jc near .err_dpmi
    mov es, ax
.go_pm:
    mov ax, 1
    call far [dpmi_sw]
    jc near .err_dpmi

    ; Setup 32-bit Code & 4 GB Flat Data Selectors
    mov bx, ds
    mov ax, 0x0006
    int 0x31
    mov [base_lo], dx
    mov [base_hi], cx

    mov ax, 0x0000
    mov cx, 2
    int 0x31
    mov [sel_cs32], ax
    add ax, 8
    mov [sel_flat], ax

    mov bx, [sel_cs32]
    mov cx, [base_hi]
    mov dx, [base_lo]
    mov ax, 0x0007
    int 0x31
    xor cx, cx
    mov dx, 0xFFFF
    mov ax, 0x0008
    int 0x31
    mov cx, 0x409A
    mov ax, 0x0009
    int 0x31

    mov bx, [sel_flat]
    xor cx, cx
    xor dx, dx
    mov ax, 0x0007
    int 0x31
    mov cx, 0xFFFF
    mov dx, 0xFFFF
    mov ax, 0x0008
    int 0x31
    mov cx, 0xC092              ; G=1 (4 GB limit) | B=1 (32-bit Data R/W)
    mov ax, 0x0009
    int 0x31

    push word [sel_cs32]
    push word (pm32_game - code_base)
    retf

.err_vbe:
    mov dx, msg_no_vbe
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C01
    int 0x21
.err_dpmi:
    mov dx, msg_no_dpmi
    mov ah, 0x09
    int 0x21
    mov ax, 0x4C02
    int 0x21

; =============================================================================
; 32-Bit Protected-Mode SVGA Game Engine
; =============================================================================
[BITS 32]
%define G(sym) (sym - code_base)

pm32_game:
    mov fs, [G(sel_flat)]

    ; 1. Allocate 1.5 MB Backbuffer in Extended Memory (> 1 MB) via INT 31h AX=0501h
    mov ax, 0x0501
    mov bx, 0x0018              ; 0x00180000 = 1,572,864 bytes
    xor cx, cx
    int 0x31
    jc near .quit_err
    shl ebx, 16
    mov bx, cx
    mov [G(backbuf_ptr)], ebx
    mov [G(backbuf_hdl_hi)], si
    mov [G(backbuf_hdl_lo)], di

    ; 2. Map VESA 2.0 Linear Framebuffer via INT 31h AX=0800h
    mov edx, [G(lfb_phys)]
    mov cx, dx
    shr edx, 16
    mov bx, dx
    mov si, 0x0020              ; 2 MB window
    xor di, di
    mov ax, 0x0800
    int 0x31
    jc near .quit_free
    shl ebx, 16
    mov bx, cx
    mov [G(lfb_ptr)], ebx

    ; 3. Switch Display to VESA 2.0 Mode 0x4112 (640x480x32 TrueColor LFB!)
    mov ax, 0x4F02
    mov bx, 0x4112
    int 0x10
    cmp ax, 0x004F
    jne near .quit_free

    ; 4. Initialize OPL3 FM Synth Patch + Starfield & Enemy Waves!
    call opl3_init_patch
    call init_world

.frame_loop:
    inc dword [G(frame_num)]

    ; --- Input Polling: Mouse (INT 33h) + Non-blocking Keyboard (INT 16h / INT 21h) ---
    cmp byte [G(demo_mode)], 0
    jne .autopilot_input

    ; Poll INT 33h Mouse Position & Buttons
    cmp byte [G(has_mouse)], 0
    je .poll_keys
    mov ax, 0x0003
    int 0x33
    movzx ecx, cx
    movzx edx, dx
    ; If mouse moved, track player X/Y smoothly toward mouse!
    cmp ecx, [G(last_mouse_x)]
    jne .use_mouse_xy
    cmp edx, [G(last_mouse_y)]
    je .chk_mouse_btn
.use_mouse_xy:
    mov [G(last_mouse_x)], ecx
    mov [G(last_mouse_y)], edx
    mov [G(ship_x)], ecx
    mov [G(ship_y)], edx
.chk_mouse_btn:
    test bx, 1
    jz .poll_keys
    call try_fire_laser

.poll_keys:
    mov ah, 0x06
    mov dl, 0xFF
    int 0x21
    jz .update_sim
    test al, al                 ; 0x00 extended key prefix -> consume scan code!
    jz .poll_ext_scan
    cmp al, 0xE0                ; 0xE0 extended key prefix -> consume scan code!
    je .poll_ext_scan
    cmp al, 27                  ; ESC -> Exit!
    je near .clean_exit
    cmp al, 'q'
    je near .clean_exit
    cmp al, 'Q'
    je near .clean_exit
    cmp al, ' '
    jne .chk_ascii_move
    call try_fire_laser
    jmp .poll_keys
.chk_ascii_move:
    cmp al, 'a'
    je .go_left
    cmp al, 'A'
    je .go_left
    cmp al, 'd'
    je .go_right
    cmp al, 'D'
    je .go_right
    cmp al, 'w'
    je .go_up
    cmp al, 'W'
    je .go_up
    cmp al, 's'
    je .go_down
    cmp al, 'S'
    je .go_down
    jmp .poll_keys

.poll_ext_scan:
    mov ah, 0x06
    mov dl, 0xFF
    int 0x21
    jz .update_sim
    cmp al, 0x4B                ; Left Arrow
    je .go_left
    cmp al, 0x4D                ; Right Arrow
    je .go_right
    cmp al, 0x48                ; Up Arrow
    je .go_up
    cmp al, 0x50                ; Down Arrow
    je .go_down
    jmp .poll_keys

.go_left:
    sub dword [G(ship_x)], 18
    cmp dword [G(ship_x)], 28
    jge .poll_keys
    mov dword [G(ship_x)], 28
    jmp .poll_keys
.go_right:
    add dword [G(ship_x)], 18
    cmp dword [G(ship_x)], 612
    jle .poll_keys
    mov dword [G(ship_x)], 612
    jmp .poll_keys
.go_up:
    sub dword [G(ship_y)], 14
    cmp dword [G(ship_y)], 64
    jge .poll_keys
    mov dword [G(ship_y)], 64
    jmp .poll_keys
.go_down:
    add dword [G(ship_y)], 14
    cmp dword [G(ship_y)], 448
    jle .poll_keys
    mov dword [G(ship_y)], 448
    jmp .poll_keys

.autopilot_input:
    ; Smooth sinusoidal-like triangle sweep across screen + rapid plasma fire!
    mov eax, [G(ship_x)]
    add eax, [G(auto_vx)]
    cmp eax, 560
    jl .auto_chk_l
    mov dword [G(auto_vx)], -8
.auto_chk_l:
    cmp eax, 80
    jg .auto_set_x
    mov dword [G(auto_vx)], 8
.auto_set_x:
    mov [G(ship_x)], eax
    mov eax, [G(frame_num)]
    test eax, 3
    jnz .chk_demo_end
    call try_fire_laser
.chk_demo_end:
    cmp byte [G(demo_mode)], 1
    jne .chk_hold_mode
    cmp dword [G(frame_num)], 36
    jae near .clean_exit
    jmp .update_sim
.chk_hold_mode:
    ; /HOLD mode: simulate 34 action frames, then freeze live SVGA scene until keypress!
    cmp dword [G(frame_num)], 34
    jb .update_sim
    mov dword [G(frame_num)], 34
    call opl3_silence
    mov ah, 0x06
    mov dl, 0xFF
    int 0x21
    jnz near .clean_exit
    jmp .render_frame

.update_sim:
    cmp dword [G(fire_cooldown)], 0
    je .sim_music
    dec dword [G(fire_cooldown)]

.sim_music:
    call update_opl3_audio
    call update_stars_and_entities

.render_frame:
    ; --- Render Complete 640x480x32 TrueColor Scene into XMS Backbuffer ---
    call render_background_and_hud
    call render_stars
    call render_lasers
    call render_enemies
    call render_explosions
    call render_player_ship

    ; Wait for full VGA Vertical Retrace edge (0x3DA, bounded timeout) & Blit Backbuffer -> VESA 2.0 LFB!
    mov dx, 0x03DA
    mov ecx, 0x20000
.vsync_end:
    in al, dx
    test al, 8
    jz .vsync_wait_b
    dec ecx
    jnz .vsync_end
.vsync_wait_b:
    mov ecx, 0x20000
.vsync_begin:
    in al, dx
    test al, 8
    jnz .vsync_done
    dec ecx
    jnz .vsync_begin
.vsync_done:

    mov esi, [G(backbuf_ptr)]
    mov edi, [G(lfb_ptr)]
    cmp byte [G(vbe_bpp)], 24
    je .blit_24bpp

    mov edx, [G(vbe_pitch)]
    cmp edx, (SCR_W * 4)
    jne .blit_32_pitched

    mov ecx, (SCR_W * SCR_H)
    push ds
    push es
    mov ax, [G(sel_flat)]
    mov ds, ax
    mov es, ax
    cld
    rep movsd
    pop es
    pop ds
    jmp .frame_loop

.blit_32_pitched:
    mov ebx, SCR_H
    push ds
    push es
    mov ax, [G(sel_flat)]
    mov ds, ax
    mov es, ax
    cld
.b32_row:
    push edi
    mov ecx, SCR_W
    rep movsd
    pop edi
    add edi, edx
    dec ebx
    jnz .b32_row
    pop es
    pop ds
    jmp .frame_loop

.blit_24bpp:
    mov edx, SCR_H
.b24_row:
    push edi
    mov ecx, SCR_W
.b24_px:
    mov eax, [fs:esi]
    mov [fs:edi], ax
    shr eax, 16
    mov [fs:edi + 2], al
    add esi, 4
    add edi, 3
    dec ecx
    jnz .b24_px
    pop edi
    add edi, [G(vbe_pitch)]
    dec edx
    jnz .b24_row

    jmp .frame_loop

.clean_exit:
    call opl3_silence
    mov ax, 0x0003
    int 0x10

    mov si, [G(backbuf_hdl_hi)]
    mov di, [G(backbuf_hdl_lo)]
    mov ax, 0x0502
    int 0x31

    mov edx, G(msg_bye)
    mov ah, 0x09
    int 0x21

    mov ax, 0x4C00
    int 0x21

.quit_free:
    mov si, [G(backbuf_hdl_hi)]
    mov di, [G(backbuf_hdl_lo)]
    mov ax, 0x0502
    int 0x31
.quit_err:
    mov ax, 0x0003
    int 0x10
    mov ax, 0x4C03
    int 0x21

; =============================================================================
; World Simulation & Collision Detection
; =============================================================================
init_world:
    mov dword [G(ship_x)], 320
    mov dword [G(ship_y)], 418
    mov dword [G(score)], 0
    mov dword [G(rng_state)], 0x19940622

    ; Initialize 64 parallax stars
    xor ecx, ecx
.st_lp:
    call next_rand
    xor edx, edx
    mov ebx, SCR_W
    div ebx
    mov [G(star_x) + ecx*4], edx
    call next_rand
    xor edx, edx
    mov ebx, (SCR_H - 36)
    div ebx
    add edx, 36
    mov [G(star_y) + ecx*4], edx
    mov eax, ecx
    and eax, 3
    inc eax
    mov [G(star_spd) + ecx*4], eax
    inc ecx
    cmp ecx, NUM_STARS
    jb .st_lp

    ; Initialize 10 alien interceptors in dual-row formation
    xor ecx, ecx
.en_lp:
    mov eax, ecx
    imul eax, 56
    add eax, 68
    mov [G(en_x) + ecx*4], eax
    mov eax, ecx
    and eax, 1
    imul eax, 48
    add eax, 76
    mov [G(en_y) + ecx*4], eax
    mov dword [G(en_vx) + ecx*4], 3
    mov dword [G(en_alive) + ecx*4], 1
    inc ecx
    cmp ecx, NUM_ENEMIES
    jb .en_lp
    ret

next_rand:
    mov eax, [G(rng_state)]
    imul eax, 1664525
    add eax, 1013904223
    mov [G(rng_state)], eax
    ret

try_fire_laser:
    cmp dword [G(fire_cooldown)], 0
    jne .ret
    ; Find free laser slot
    xor ecx, ecx
.f_slot:
    cmp dword [G(las_active) + ecx*4], 0
    je .spawn
    inc ecx
    cmp ecx, NUM_LASERS
    jb .f_slot
.ret:
    ret
.spawn:
    mov dword [G(las_active) + ecx*4], 1
    mov eax, [G(ship_x)]
    mov [G(las_x) + ecx*4], eax
    mov eax, [G(ship_y)]
    sub eax, 18
    mov [G(las_y) + ecx*4], eax
    mov dword [G(fire_cooldown)], 5
    mov dword [G(sfx_timer)], 4
    mov word [G(sfx_freq)], 0x3690      ; High laser FM pitch!
    ret

update_stars_and_entities:
    ; 1. Scroll parallax stars
    xor ecx, ecx
.s_lp:
    mov eax, [G(star_y) + ecx*4]
    add eax, [G(star_spd) + ecx*4]
    cmp eax, SCR_H
    jb .s_ok
    mov eax, 36
.s_ok:
    mov [G(star_y) + ecx*4], eax
    inc ecx
    cmp ecx, NUM_STARS
    jb .s_lp

    ; 2. Move lasers upward & check enemy collisions
    xor ecx, ecx
.l_lp:
    cmp dword [G(las_active) + ecx*4], 0
    je .l_nx
    mov eax, [G(las_y) + ecx*4]
    sub eax, 14
    cmp eax, 38
    jg .l_pos_ok
    mov dword [G(las_active) + ecx*4], 0
    jmp .l_nx
.l_pos_ok:
    mov [G(las_y) + ecx*4], eax

    ; Check hit against all alive enemies
    xor esi, esi
.hit_lp:
    cmp dword [G(en_alive) + esi*4], 0
    je .hit_nx
    mov ebx, [G(las_x) + ecx*4]
    sub ebx, [G(en_x) + esi*4]
    cmp ebx, -20
    jl .hit_nx
    cmp ebx, 20
    jg .hit_nx
    mov ebx, [G(las_y) + ecx*4]
    sub ebx, [G(en_y) + esi*4]
    cmp ebx, -16
    jl .hit_nx
    cmp ebx, 16
    jg .hit_nx

    ; HIT! Trigger explosion, add 100 pts, respawn enemy at top, trigger OPL3 boom!
    mov dword [G(las_active) + ecx*4], 0
    add dword [G(score)], 100
    mov eax, [G(en_x) + esi*4]
    mov [G(exp_x)], eax
    mov eax, [G(en_y) + esi*4]
    mov [G(exp_y)], eax
    mov dword [G(exp_timer)], 10
    mov dword [G(sfx_timer)], 6
    mov word [G(sfx_freq)], 0x2940      ; Deep explosion FM pitch!

    ; Respawn enemy at random X near top
    push ecx
    call next_rand
    xor edx, edx
    mov ebx, 520
    div ebx
    add edx, 60
    mov [G(en_x) + esi*4], edx
    mov dword [G(en_y) + esi*4], 64
    pop ecx
    jmp .l_nx

.hit_nx:
    inc esi
    cmp esi, NUM_ENEMIES
    jb .hit_lp
.l_nx:
    inc ecx
    cmp ecx, NUM_LASERS
    jb .l_lp

    ; 3. Move enemies in sweeping wave
    xor ecx, ecx
.e_lp:
    mov eax, [G(en_x) + ecx*4]
    add eax, [G(en_vx) + ecx*4]
    cmp eax, 604
    jl .e_chk_l
    neg dword [G(en_vx) + ecx*4]
    add dword [G(en_y) + ecx*4], 16
    jmp .e_chk_y
.e_chk_l:
    cmp eax, 36
    jg .e_set_x
    neg dword [G(en_vx) + ecx*4]
    add dword [G(en_y) + ecx*4], 16
.e_set_x:
    mov [G(en_x) + ecx*4], eax
.e_chk_y:
    cmp dword [G(en_y) + ecx*4], 370
    jb .e_nx
    mov dword [G(en_y) + ecx*4], 68
.e_nx:
    inc ecx
    cmp ecx, NUM_ENEMIES
    jb .e_lp

    cmp dword [G(exp_timer)], 0
    je .done
    dec dword [G(exp_timer)]
.done:
    ret

; =============================================================================
; 32-Bit TrueColor SVGA Software Renderer (Writes to XMS Backbuffer)
; =============================================================================
; fill_rect: EAX=x, EBX=y, ECX=w, EDX=h, ESI=0x00RRGGBB
fill_rect:
    pushad
    test eax, eax
    jns .x0_ok
    add ecx, eax
    xor eax, eax
.x0_ok:
    test ebx, ebx
    jns .y0_ok
    add edx, ebx
    xor ebx, ebx
.y0_ok:
    cmp eax, SCR_W
    jge .out
    cmp ebx, SCR_H
    jge .out
    mov edi, eax
    add edi, ecx
    cmp edi, SCR_W
    jle .w_ok
    mov ecx, SCR_W
    sub ecx, eax
.w_ok:
    mov edi, ebx
    add edi, edx
    cmp edi, SCR_H
    jle .h_ok
    mov edx, SCR_H
    sub edx, ebx
.h_ok:
    cmp ecx, 0
    jle .out
    cmp edx, 0
    jle .out

    imul ebx, (SCR_W * 4)
    lea edi, [ebx + eax*4]
    add edi, [G(backbuf_ptr)]

.row_lp:
    push ecx
    push edi
.col_lp:
    mov [fs:edi], esi
    add edi, 4
    dec ecx
    jnz .col_lp
    pop edi
    pop ecx
    add edi, (SCR_W * 4)
    dec edx
    jnz .row_lp
.out:
    popad
    ret

render_background_and_hud:
    ; Deep space midnight gradient background (rows 34..479) + Metallic Blue HUD bar (0..33)
    mov edi, [G(backbuf_ptr)]

    ; Top HUD bar (32 scanlines = 0x102248, 2px neon cyan divider = 0x00E5FF)
    mov ecx, (SCR_W * 32)
    mov eax, 0x00102248
.hud_bg:
    mov [fs:edi], eax
    add edi, 4
    dec ecx
    jnz .hud_bg

    mov ecx, (SCR_W * 2)
    mov eax, 0x0000E5FF
.hud_line:
    mov [fs:edi], eax
    add edi, 4
    dec ecx
    jnz .hud_line

    ; Deep space gradient rows 34..479
    mov ebx, 34
.bg_row:
    mov eax, ebx
    shr eax, 4                  ; Subtle vertical horizon glow (0x040610 -> 0x041228)
    mov edx, 0x00040512
    add edx, eax
    mov ecx, SCR_W
.bg_col:
    mov [fs:edi], edx
    add edi, 4
    dec ecx
    jnz .bg_col
    inc ebx
    cmp ebx, SCR_H
    jb .bg_row

    ; Render HUD Banner Text & Live Score using embedded 8x8 bitmap font!
    mov esi, G(hud_title_str)
    mov eax, 12                 ; X
    mov ebx, 12                 ; Y
    mov edx, 0x0000F0FF         ; Bright Neon Cyan
    call draw_text_str

    mov esi, G(hud_score_lbl)
    mov eax, 492
    mov ebx, 12
    mov edx, 0x00FFE040         ; Gold
    call draw_text_str

    ; Format 6-digit score into score_digits_str
    mov eax, [G(score)]
    mov edi, G(score_digits_str) + 5
    mov ecx, 6
    mov ebx, 10
.sc_div:
    xor edx, edx
    div ebx
    add dl, '0'
    mov [edi], dl
    dec edi
    loop .sc_div

    mov esi, G(score_digits_str)
    mov eax, 556
    mov ebx, 12
    mov edx, 0x00FFFFFF
    call draw_text_str
    ret

render_stars:
    xor ecx, ecx
.lp:
    mov eax, [G(star_x) + ecx*4]
    mov ebx, [G(star_y) + ecx*4]
    imul ebx, SCR_W
    add ebx, eax
    shl ebx, 2
    add ebx, [G(backbuf_ptr)]
    mov edx, [G(star_spd) + ecx*4]
    mov esi, 0x00485888
    cmp edx, 2
    jb .put
    mov esi, 0x0090B0E8
    je .put
    mov esi, 0x00FFFFFF
.put:
    mov [fs:ebx], esi
    inc ecx
    cmp ecx, NUM_STARS
    jb .lp
    ret

render_lasers:
    xor ecx, ecx
.lp:
    cmp dword [G(las_active) + ecx*4], 0
    je .nx
    push ecx
    ; Twin cyan/white plasma bolts at (las_x - 10) and (las_x + 8)
    mov eax, [G(las_x) + ecx*4]
    mov ebx, [G(las_y) + ecx*4]
    sub eax, 11
    mov ecx, 3
    mov edx, 14
    mov esi, 0x0000FFFF
    call fill_rect
    add eax, 20
    call fill_rect
    pop ecx
.nx:
    inc ecx
    cmp ecx, NUM_LASERS
    jb .lp
    ret

render_enemies:
    xor ecx, ecx
.lp:
    cmp dword [G(en_alive) + ecx*4], 0
    je .nx
    push ecx
    mov edi, [G(en_x) + ecx*4]
    mov ebp, [G(en_y) + ecx*4]

    ; Wing pods (crimson 0xFF2050)
    lea eax, [edi - 18]
    lea ebx, [ebp - 6]
    mov ecx, 36
    mov edx, 12
    mov esi, 0x00E01848
    call fill_rect

    ; Fuselage (bright orange-red 0xFF6820)
    lea eax, [edi - 10]
    lea ebx, [ebp - 11]
    mov ecx, 20
    mov edx, 22
    mov esi, 0x00FF6820
    call fill_rect

    ; Glowing pulsing core (yellow/white)
    lea eax, [edi - 4]
    lea ebx, [ebp - 4]
    mov ecx, 8
    mov edx, 8
    mov esi, 0x00FFF060
    call fill_rect
    pop ecx
.nx:
    inc ecx
    cmp ecx, NUM_ENEMIES
    jb .lp
    ret

render_explosions:
    mov ecx, [G(exp_timer)]
    test ecx, ecx
    jz .ret
    ; Expanding fiery burst rings!
    mov edi, 12
    sub edi, ecx
    shl edi, 2                  ; Radius expansion

    mov eax, [G(exp_x)]
    sub eax, edi
    mov ebx, [G(exp_y)]
    sub ebx, edi
    mov ecx, edi
    shl ecx, 1
    mov edx, ecx
    mov esi, 0x00FF8010
    call fill_rect

    add eax, 6
    add ebx, 6
    sub ecx, 12
    sub edx, 12
    mov esi, 0x00FFFF80
    call fill_rect
.ret:
    ret

render_player_ship:
    mov edi, [G(ship_x)]
    mov ebp, [G(ship_y)]

    ; Swept delta wings (metallic azure 0x2088FF)
    lea eax, [edi - 22]
    lea ebx, [ebp + 2]
    mov ecx, 44
    mov edx, 10
    mov esi, 0x001E78F0
    call fill_rect

    ; Twin wingtip laser cannons (silver-cyan 0x80F0FF)
    lea eax, [edi - 12]
    lea ebx, [ebp - 8]
    mov ecx, 4
    mov edx, 20
    mov esi, 0x0070E8FF
    call fill_rect
    lea eax, [edi + 8]
    call fill_rect

    ; Central fuselage nosecone (bright white-silver 0xE8F4FF)
    lea eax, [edi - 6]
    lea ebx, [ebp - 16]
    mov ecx, 12
    mov edx, 30
    mov esi, 0x00E8F4FF
    call fill_rect

    ; Cockpit canopy (neon cyan 0x00E5FF)
    lea eax, [edi - 3]
    lea ebx, [ebp - 8]
    mov ecx, 6
    mov edx, 10
    mov esi, 0x0000D0FF
    call fill_rect

    ; Animated thruster flame (flickers orange/yellow every frame!)
    lea eax, [edi - 4]
    lea ebx, [ebp + 14]
    mov ecx, 8
    mov edx, 8
    mov esi, 0x00FF6000
    test byte [G(frame_num)], 1
    jz .fl_draw
    mov edx, 13
    mov esi, 0x00FFE030
.fl_draw:
    call fill_rect
    ret

; =============================================================================
; Compact 8x8 Bitmap Font Renderer (Reads Real-Mode VGA BIOS 8x8 Font atFFA6:000E
; or INT 1Fh/43h -> even better: reads standard IBM BIOS 8x8 ROM Font at F000:FA6E!)
; =============================================================================
draw_text_str:
    ; ESI = ASCIIZ string, EAX = X, EBX = Y, EDX = 0x00RRGGBB
    pushad
.ch_lp:
    movzx ecx, byte [esi]
    test cl, cl
    jz .done
    call draw_char_8x8
    add eax, 8
    inc esi
    jmp .ch_lp
.done:
    popad
    ret

draw_char_8x8:
    ; ECX = ASCII char (0..127), EAX = X, EBX = Y, EDX = color
    pushad
    and ecx, 0x7F
    shl ecx, 3
    add ecx, [G(font8x8_phys)]

    mov ebp, 8                  ; 8 rows
.r_lp:
    push ecx
    mov cl, [fs:ecx]            ; Glyph row byte in CL (leaves EAX intact!)
    mov edi, ebx
    imul edi, SCR_W
    add edi, eax
    shl edi, 2
    add edi, [G(backbuf_ptr)]

    mov ch, 8
.b_lp:
    test cl, 0x80
    jz .sk_px
    mov [fs:edi], edx
.sk_px:
    shl cl, 1
    add edi, 4
    dec ch
    jnz .b_lp

    pop ecx
    inc ecx
    inc ebx
    dec ebp
    jnz .r_lp
    popad
    ret

; =============================================================================
; Yamaha OPL3 FM Synth Bassline & Sound Effects Driver
; =============================================================================
opl3_write_pm:
    ; AL = reg, AH = val
    cmp byte [G(has_opl)], 0
    je .ret
    push ecx
    push edx
    mov dx, 0x0388
    out dx, al
    mov ecx, 12
.w1:
    in al, dx
    loop .w1
    inc dx
    mov al, ah
    out dx, al
    dec dx
    mov ecx, 40
.w2:
    in al, dx
    loop .w2
    pop edx
    pop ecx
.ret:
    ret

opl3_init_patch:
    ; Channel 0 = Synth Bassline, Channel 1 = Laser / Explosion SFX
    mov ax, 0x0120
    call opl3_write_pm
    mov ax, 0x1840
    call opl3_write_pm
    mov ax, 0xF460
    call opl3_write_pm
    mov ax, 0x8880
    call opl3_write_pm
    mov ax, 0x0123
    call opl3_write_pm
    mov ax, 0x0643
    call opl3_write_pm
    mov ax, 0xF463
    call opl3_write_pm
    mov ax, 0x8883
    call opl3_write_pm
    mov ax, 0x38C0
    call opl3_write_pm

    ; Channel 1 SFX patch
    mov ax, 0x0221
    call opl3_write_pm
    mov ax, 0x0841
    call opl3_write_pm
    mov ax, 0xF661
    call opl3_write_pm
    mov ax, 0x9981
    call opl3_write_pm
    mov ax, 0x0124
    call opl3_write_pm
    mov ax, 0x0044
    call opl3_write_pm
    mov ax, 0xF564
    call opl3_write_pm
    mov ax, 0x9984
    call opl3_write_pm
    mov ax, 0x3EC1
    call opl3_write_pm
    ret

update_opl3_audio:
    ; 1. Driving 8-step synthwave bassline every 8 frames on OPL3 Channel 0
    mov eax, [G(frame_num)]
    and eax, 7
    jnz .chk_sfx
    mov eax, [G(frame_num)]
    shr eax, 3
    and eax, 7
    mov bx, [G(bass_seq) + eax*2]
    mov ah, bh
    and ah, ~0x20
    mov al, 0xB0
    call opl3_write_pm
    mov ah, bl
    mov al, 0xA0
    call opl3_write_pm
    mov ah, bh
    mov al, 0xB0
    call opl3_write_pm

.chk_sfx:
    cmp dword [G(sfx_timer)], 0
    je .mute_sfx
    dec dword [G(sfx_timer)]
    mov bx, [G(sfx_freq)]
    sub word [G(sfx_freq)], 0x0030      ; Pitch sweep!
    mov ah, bl
    mov al, 0xA1
    call opl3_write_pm
    mov ah, bh
    mov al, 0xB1
    call opl3_write_pm
    ret
.mute_sfx:
    mov ax, 0x00B1
    call opl3_write_pm
    ret

opl3_silence:
    mov ax, 0x00B0
    call opl3_write_pm
    mov ax, 0x00B1
    call opl3_write_pm
    ret

; =============================================================================
; Game Data & Buffers
; =============================================================================
[BITS 16]
align 4
reloc_seg_chk       dw 0
base_lo             dw 0
base_hi             dw 0
sel_cs32            dw 0
sel_flat            dw 0
sb_base_port        dw 0
backbuf_hdl_hi      dw 0
backbuf_hdl_lo      dw 0
sfx_freq            dw 0
has_opl             db 0
has_mouse           db 0
demo_mode           db 0
vbe_bpp             db 32

align 4
vbe_pitch           dd (SCR_W * 4)
dpmi_sw             dd 0
font8x8_phys        dd 0x000FFA6E
lfb_phys            dd 0
lfb_ptr             dd 0
backbuf_ptr         dd 0
frame_num           dd 0
ship_x              dd 320
ship_y              dd 418
auto_vx             dd 8
last_mouse_x        dd 320
last_mouse_y        dd 418
fire_cooldown       dd 0
sfx_timer           dd 0
exp_x               dd 0
exp_y               dd 0
exp_timer           dd 0
score               dd 0
rng_state           dd 0x19940622

bass_seq:
    dw 0x29AE, 0x29AE, 0x2A05, 0x29AE, 0x2A5A, 0x2A40, 0x2A05, 0x298B

hud_title_str       db 'STARBLITZ 622 [32-BIT] | DPMI | VESA 2.0 LFB | SB16+OPL3', 0
hud_score_lbl       db 'SCORE:', 0
score_digits_str    db '000000', 0

msg_no_vbe          db 'ERROR: UniVBE VESA 2.0 Mode 112h LFB required!', 13, 10, '$'
msg_no_dpmi         db 'ERROR: 32-bit DPMI 0.9 Host required!', 13, 10, '$'
msg_bye             db 'STARBLITZ 622: Exited 32-bit Protected-Mode VESA 2.0 Engine cleanly!', 13, 10, '$'

align 4
star_x              times NUM_STARS dd 0
star_y              times NUM_STARS dd 0
star_spd            times NUM_STARS dd 0

en_x                times NUM_ENEMIES dd 0
en_y                times NUM_ENEMIES dd 0
en_vx               times NUM_ENEMIES dd 0
en_alive            times NUM_ENEMIES dd 0

las_x               times NUM_LASERS dd 0
las_y               times NUM_LASERS dd 0
las_active          times NUM_LASERS dd 0

mode_info           times 256 db 0
game_end:
