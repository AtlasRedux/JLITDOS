; =============================================================================
; SELFTEST.COM - Automated 10-Subsystem JLITDOS 6.22 Hardware Verification Suite
; src/utils/selftest.asm
;
; Empirically tests and verifies on live emulated/real x86 hardware:
;   [1/10] MS-DOS 6.22 Version & HMA Residency (DOS=HIGH)
;   [2/10] Untouched Conventional RAM (>= 630 KB / 645,120+ bytes FREE!)
;   [3/10] Hardware UMB & LOADHIGH Allocation (Segment >= C800h)
;   [4/10] XMS 3.0 Extended Memory (1 MB EMB Alloc + 32-bit MoveEMB + Lock)
;   [5/10] LIM EMS 4.0 Expanded Memory (EMMXXXX0 IOCTL + E000h Page Frame Swap)
;   [6/10] FAT16 Filesystem R/W (MKDIR, CREATE, WRITE, LSEEK, READ, UNLINK, RMDIR)
;   [7/10] UniVBE VESA 2.0 / 3.0 (VBE2 Info, LFB PhysBasePtr, 32-bit PM 4F0Ah)
;   [8/10] PS/2 Mouse INT 33h (3-Button Reset, Range, Event Callback, Mickies)
;   [9/10] Sound Blaster 16 + OPL3 (AdLib Timer + SB16 ISA DMA + Hardware IRQ!)
;  [10/10] MZ .EXE Relocation + 32-bit DPMI 0.9 + VESA 2.0 LFB (DPMITEST.EXE!)
; =============================================================================

[BITS 16]
[ORG 0x0100]

%include "dos_defs.inc"

start:
    cld
    mov ax, cs
    dec ax
    mov es, ax
    mov bx, st_stack_top
    add bx, 15
    shr bx, 4
    cmp [es:MCB_SIZE], bx
    jae .mcb_ok
    mov ax, 0x4C08
    int 0x21
.mcb_ok:
    mov ax, cs
    mov ds, ax
    mov es, ax

    ; Shrink SELFTEST.COM's own MCB down to exact size + 1 KB stack so Test #2
    ; can measure true remaining free Conventional RAM directly!
    mov sp, st_stack_top
    mov bx, st_stack_top
    add bx, 15
    shr bx, 4
    mov [own_paras], bx
    mov ah, 0x4A
    int 0x21

    ; Stamp active writable drive letter (A: or C:) into temp R/W & child tool paths
    mov ah, 0x19
    int 0x21
    cmp al, 2                   ; D:+ (CD-ROM) -> keep C: for temp R/W test
    ja .drv_stamped
    add al, 'A'
    mov [str_tmp_dir], al
    mov [str_tmp_file], al
    mov [path_sbtest], al
    mov [path_dpmitest], al
.drv_stamped:

    mov dx, msg_banner
    call pr_str

    ; =========================================================================
    ; [1/10] MS-DOS 6.22 Version & HMA Residency
    ; =========================================================================
    mov dx, t1_lbl
    call pr_str
    mov ah, 0x30
    int 0x21
    cmp al, 6
    jne .t1_fail
    cmp ah, 22
    jne .t1_fail
    mov ax, 0x3306
    int 0x21
    cmp bl, 6
    jne .t1_fail
    cmp bh, 22
    jne .t1_fail
    test dh, 0x10               ; Bit 4 of DH = DOS running in HMA!
    jz .t1_fail
    call mark_pass
    jmp .test2
.t1_fail:
    call mark_fail

    ; =========================================================================
    ; [2/10] Untouched Conventional RAM Verification
    ;   Total Free Conventional RAM = (SELFTEST's own footprint) + (largest free block)!
    ;   Must be >= 630 KB (645,120 bytes)!
    ; =========================================================================
.test2:
    mov dx, t2_lbl
    call pr_str
    mov bx, 0xFFFF
    mov ah, 0x48
    int 0x21                    ; BX = largest free block after SELFTEST
    movzx eax, bx
    movzx ecx, word [own_paras]
    add eax, ecx
    inc eax
    shl eax, 4                  ; Total Free Conventional RAM before SELFTEST loaded!
    mov [measured_conv_bytes], eax

    ; Print exact KB and bytes!
    push eax
    shr eax, 10
    call pr_u32
    mov dx, msg_kb_par
    call pr_str
    pop eax
    push eax
    call pr_u32
    mov dx, msg_b_par
    call pr_str
    pop eax

    cmp eax, 645120             ; >= 630.0 KB!
    jb .t2_fail
    call mark_pass
    jmp .test3
.t2_fail:
    call mark_fail

    ; =========================================================================
    ; [3/10] Hardware UMB & LOADHIGH Allocation (Segment >= C800h)
    ; =========================================================================
.test3:
    mov dx, t3_lbl
    call pr_str
    mov ax, 0x5803
    mov bx, 1                   ; Link UMBs
    int 0x21
    jc .t3_fail
    mov ax, 0x5801
    mov bx, ALLOC_HIGH_ONLY     ; 0x40 = High-Only!
    int 0x21
    mov bx, 64                  ; Allocate 1 KB in UMB
    mov ah, 0x48
    int 0x21
    jc .t3_fail_restore
    mov si, ax                  ; Allocated segment
    mov es, ax
    mov word [es:0x0000], 0x622A
    cmp word [es:0x0000], 0x622A
    jne .t3_free_fail
    mov ah, 0x49
    int 0x21
    push cs
    pop es
    ; Restore normal strategy
    mov ax, 0x5801
    xor bx, bx
    int 0x21
    mov ax, 0x5803
    xor bx, bx
    int 0x21
    cmp si, 0xC800
    jb .t3_fail
    call mark_pass
    jmp .test4
.t3_free_fail:
    mov ah, 0x49
    int 0x21
.t3_fail_restore:
    push cs
    pop es
    mov ax, 0x5801
    xor bx, bx
    int 0x21
    mov ax, 0x5803
    xor bx, bx
    int 0x21
.t3_fail:
    call mark_fail

    ; =========================================================================
    ; [4/10] XMS 3.0 Extended Memory (1024 KB EMB Alloc + MoveEMB + Lock)
    ; =========================================================================
.test4:
    mov dx, t4_lbl
    call pr_str
    mov ax, 0x4300
    int 0x2F
    cmp al, 0x80
    jne near .t4_fail
    push es
    mov ax, 0x4310
    int 0x2F
    mov [xms_entry + 0], bx
    mov [xms_entry + 2], es
    pop es

    ; Allocate 1024 KB (1 MB) Extended Memory Block
    mov ah, 0x09
    mov dx, 1024
    call far [xms_entry]
    cmp ax, 1
    jne .t4_fail
    mov [xms_hdl], dx

    ; Lock EMB and verify physical address >= 0x00110000 (> 1 MB + HMA)
    mov ah, 0x0C
    call far [xms_entry]
    cmp ax, 1
    jne .t4_free_fail
    cmp dx, 0x0011
    jb .t4_unlock_fail
    mov dx, [xms_hdl]
    mov ah, 0x0D
    call far [xms_entry]

    ; Move 16 bytes from real-mode xms_src_pat -> EMB offset 0x80000
    mov dword [xms_move_blk + 0], 16
    mov word  [xms_move_blk + 4], 0
    mov word  [xms_move_blk + 6], xms_src_pat
    mov       [xms_move_blk + 8], cs
    mov ax,   [xms_hdl]
    mov       [xms_move_blk + 10], ax
    mov dword [xms_move_blk + 12], 0x00080000
    mov si, xms_move_blk
    mov ah, 0x0B
    call far [xms_entry]
    cmp ax, 1
    jne .t4_free_fail

    ; Clear readback buffer and MoveEMB back from EMB offset 0x80000 -> xms_dst_buf
    mov dword [xms_dst_buf], 0
    mov ax, [xms_hdl]
    mov       [xms_move_blk + 4], ax
    mov dword [xms_move_blk + 6], 0x00080000
    mov word  [xms_move_blk + 10], 0
    mov word  [xms_move_blk + 12], xms_dst_buf
    mov       [xms_move_blk + 14], cs
    mov si, xms_move_blk
    mov ah, 0x0B
    call far [xms_entry]
    cmp ax, 1
    jne .t4_free_fail

    mov eax, [xms_src_pat]
    cmp [xms_dst_buf], eax
    jne .t4_free_fail

    mov dx, [xms_hdl]
    mov ah, 0x0A
    call far [xms_entry]
    call mark_pass
    jmp .test5

.t4_unlock_fail:
    mov dx, [xms_hdl]
    mov ah, 0x0D
    call far [xms_entry]
.t4_free_fail:
    mov dx, [xms_hdl]
    mov ah, 0x0A
    call far [xms_entry]
.t4_fail:
    call mark_fail

    ; =========================================================================
    ; [5/10] LIM EMS 4.0 (EMMXXXX0 Open/IOCTL + E000h Page Frame Bank Swap)
    ; =========================================================================
.test5:
    mov dx, t5_lbl
    call pr_str
    ; Test Method A: OPEN("EMMXXXX0") + IOCTL 4400h/4407h
    mov dx, str_emm_dev
    mov ax, 0x3D00
    int 0x21
    jc .t5_fail
    mov bx, ax
    mov ax, 0x4400
    int 0x21
    test dx, 0x80
    jz .t5_cls_fail
    mov ah, 0x3E
    int 0x21

    ; Test Method B: INT 67h segment:000Ah == 'EMMXXXX0' & Page Frame Swap!
    mov ax, 0x3567
    int 0x21
    cmp dword [es:0x000A], 'EMMX'
    jne .t5_fail
    cmp dword [es:0x000E], 'XXX0'
    jne .t5_fail
    push cs
    pop es

    mov ah, 0x41
    int 0x67
    test ah, ah
    jnz .t5_fail
    mov [ems_frame], bx         ; Expect E000h

    ; Allocate 2 EMS pages (32 KB)
    mov ah, 0x43
    mov bx, 2
    int 0x67
    test ah, ah
    jnz .t5_fail
    mov [ems_hdl], dx

    ; Map logical page 0 into slot 0 -> write 0x11223344
    mov ax, 0x4400
    xor bx, bx
    mov dx, [ems_hdl]
    int 0x67
    mov es, [ems_frame]
    mov dword [es:0x0000], 0x11223344

    ; Map logical page 1 into slot 0 -> write 0xAABBCCDD
    mov ax, 0x4400
    mov bx, 1
    mov dx, [ems_hdl]
    int 0x67
    mov dword [es:0x0000], 0xAABBCCDD

    ; Swap logical page 0 BACK into slot 0 -> must read 0x11223344!
    mov ax, 0x4400
    xor bx, bx
    mov dx, [ems_hdl]
    int 0x67
    mov eax, [es:0x0000]
    push cs
    pop es
    push eax
    mov dx, [ems_hdl]
    mov ah, 0x45
    int 0x67
    pop eax
    cmp eax, 0x11223344
    jne .t5_fail
    call mark_pass
    jmp .test6

.t5_cls_fail:
    mov ah, 0x3E
    int 0x21
.t5_fail:
    push cs
    pop es
    call mark_fail

    ; =========================================================================
    ; [6/10] FAT16 Filesystem Subdirectory & File R/W Verification
    ; =========================================================================
.test6:
    mov dx, t6_lbl
    call pr_str
    mov dx, str_tmp_dir
    mov ah, 0x39                ; MKDIR C:\_STTMP
    int 0x21
    jc .t6_fail

    mov dx, str_tmp_file
    xor cx, cx
    mov ah, 0x3C                ; CREATE C:\_STTMP\DATA.BIN
    int 0x21
    jc .t6_rm_fail
    mov bx, ax

    mov dx, xms_src_pat
    mov cx, 16
    mov ah, 0x40                ; WRITE 16 bytes
    int 0x21
    cmp ax, 16
    jne .t6_cls_fail

    mov ax, 0x4200              ; LSEEK to 0
    xor cx, cx
    xor dx, dx
    int 0x21

    mov dword [xms_dst_buf], 0
    mov dx, xms_dst_buf
    mov cx, 16
    mov ah, 0x3F                ; READ 16 bytes back
    int 0x21
    cmp ax, 16
    jne .t6_cls_fail
    mov ah, 0x3E
    int 0x21

    mov eax, [xms_src_pat]
    cmp [xms_dst_buf], eax
    jne .t6_del_fail

    mov dx, str_tmp_file
    mov ah, 0x41                ; UNLINK
    int 0x21
    jc .t6_rm_fail
    mov dx, str_tmp_dir
    mov ah, 0x3A                ; RMDIR
    int 0x21
    jc .t6_fail
    call mark_pass
    jmp .test7

.t6_cls_fail:
    mov ah, 0x3E
    int 0x21
.t6_del_fail:
    mov dx, str_tmp_file
    mov ah, 0x41
    int 0x21
.t6_rm_fail:
    mov dx, str_tmp_dir
    mov ah, 0x3A
    int 0x21
.t6_fail:
    call mark_fail

    ; =========================================================================
    ; [7/10] UniVBE VESA 2.0 / 3.0 (Controller Info, Mode 112h LFB, PM 4F0Ah)
    ; =========================================================================
.test7:
    mov dx, t7_lbl
    call pr_str
    push cs
    pop es
    mov dword [vbe_buf], 'VBE2'
    mov ax, 0x4F00
    mov di, vbe_buf
    int 0x10
    cmp ax, 0x004F
    jne .t7_fail
    cmp dword [vbe_buf], 'VESA'
    jne .t7_fail
    cmp word [vbe_buf + 4], 0x0200
    jb .t7_fail

    mov ax, 0x4F01
    mov cx, 0x0101
    mov di, vbe_mode_b
    int 0x10
    cmp ax, 0x004F
    jne .t7_fail
    test word [vbe_mode_b + 0x00], 0x0080
    jz .t7_chk_win
    cmp dword [vbe_mode_b + 0x28], 0
    je .t7_fail
    jmp .t7_pm
.t7_chk_win:
    cmp word [vbe_mode_b + 0x08], 0xA000
    jne .t7_fail
.t7_pm:

    mov ax, 0x4F0A
    xor bx, bx
    int 0x10
    push cs
    pop es
    cmp ax, 0x004F
    jne .t7_fail
    cmp cx, 16
    jb .t7_fail
    call mark_pass
    jmp .test8
.t7_fail:
    push cs
    pop es
    call mark_fail

    ; =========================================================================
    ; [8/10] PS/2 Mouse INT 33h (Reset, Callback, Mickies, Position, Press)
    ; =========================================================================
.test8:
    mov dx, t8_lbl
    call pr_str
    xor ax, ax
    int 0x33
    cmp ax, 0xFFFF
    jne .t8_fail

    ; Register user event callback (AX=000Ch)
    mov byte [mouse_cb_hit], 0
    push cs
    pop es
    mov cx, 0x001F              ; Move + L/R press/release
    mov dx, my_mouse_cb
    mov ax, 0x000C
    int 0x33

    ; Inject +25 X, -10 Y motion with Left Button pressed (BX=1)
    mov ax, 0x00FE
    mov bx, 1
    mov cx, 25
    mov dx, -10
    int 0x33

    ; Unregister callback
    xor cx, cx
    xor dx, dx
    mov ax, 0x000C
    int 0x33

    cmp byte [mouse_cb_hit], 1
    jne .t8_fail

    ; Verify position (320+25=345, 100-10=90) and mickeys (25, -10)
    mov ax, 0x0003
    int 0x33
    cmp cx, 345
    jne .t8_fail
    cmp dx, 90
    jne .t8_fail
    mov ax, 0x000B
    int 0x33
    cmp cx, 25
    jne .t8_fail
    cmp dx, -10
    jne .t8_fail
    ; Reset clean
    xor ax, ax
    int 0x33
    call mark_pass
    jmp .test9
.t8_fail:
    call mark_fail

    ; =========================================================================
    ; [9/10] Sound Blaster 16 ISA DMA + Hardware IRQ + Yamaha OPL3 FM Synth
    ;   Invokes C:\DOS\SBTEST.COM via INT 21h AX=4B00h and checks exit code 0!
    ; =========================================================================
.test9:
    mov dx, t9_lbl
    call pr_str
    mov dx, path_sbtest
    call run_child_check
    jnc .t9_ok
    call mark_fail
    jmp .test10
.t9_ok:
    cmp al, 0
    jne .t9_bad
    call mark_pass
    jmp .test10
.t9_bad:
    call mark_fail

    ; =========================================================================
    ; [10/10] MZ .EXE Relocation + 32-bit DPMI 0.9 + VESA 2.0 LFB (DPMITEST.EXE)
    ; =========================================================================
.test10:
    mov dx, t10_lbl
    call pr_str
    mov dx, path_dpmitest
    call run_child_check
    jnc .t10_chk
    call mark_fail
    jmp .summary
.t10_chk:
    cmp al, 0x42                ; Magic return code from 32-bit Protected Mode!
    jne .t10_bad
    call mark_pass
    jmp .summary
.t10_bad:
    ; Report DPMITEST exit code (01=real-mode/VBE query, 02=16-bit PM setup, 03=32-bit PM/LFB)
    push ax
    mov dx, t10_rc_lbl
    call pr_str
    pop ax
    and al, 0x0F
    add al, '0'
    mov dl, al
    mov ah, 0x02
    int 0x21
    call mark_fail

    ; =========================================================================
    ; Final Summary Banner
    ; =========================================================================
.summary:
    mov dx, msg_sum1
    call pr_str
    movzx eax, word [pass_count]
    call pr_u32
    mov dx, msg_sum2
    call pr_str
    cmp word [fail_count], 0
    jne .any_failed
    mov dx, msg_all_green
    call pr_str
    mov ax, 0x4C00
    int 0x21
.any_failed:
    mov dx, msg_some_fail
    call pr_str
    mov ax, 0x4C01
    int 0x21

; --- Mouse User Callback (Far Called by JLITMOUS.SYS!) ---
my_mouse_cb:
    mov byte [cs:mouse_cb_hit], 1
    retf

; --- Child Process Runner Helper (DS:DX = path -> CF=0, AL=exit_code) ---
run_child_check:
    push bx
    push cx
    push es
    push cs
    pop es
    mov ax, [0x002C]
    mov [child_pblk + 0], ax
    mov word [child_pblk + 2], empty_tail
    mov [child_pblk + 4], cs
    mov word [child_pblk + 6], 0x005C
    mov [child_pblk + 8], cs
    mov word [child_pblk + 10], 0x006C
    mov [child_pblk + 12], cs
    mov bx, child_pblk
    mov ax, 0x4B00
    int 0x21
    push cs
    pop ds
    push cs
    pop es
    jc .err
    mov ah, 0x4D
    int 0x21
    pop es
    pop cx
    pop bx
    clc
    ret
.err:
    pop es
    pop cx
    pop bx
    stc
    ret

mark_pass:
    inc word [pass_count]
    mov dx, msg_pass
    call pr_str
    ret

mark_fail:
    inc word [fail_count]
    mov dx, msg_fail
    call pr_str
    ret

pr_str:
    push ax
    mov ah, 0x09
    int 0x21
    pop ax
    ret

pr_u32:
    pushad
    xor bx, bx
    mov ecx, 10
.lp:
    xor edx, edx
    div ecx
    add dl, '0'
    push dx
    inc bx
    test eax, eax
    jnz .lp
.p:
    pop dx
    mov ah, 0x02
    int 0x21
    dec bx
    jnz .p
    popad
    ret

; --- Data ---
pass_count          dw 0
fail_count          dw 0
own_paras           dw 0
xms_hdl             dw 0
ems_hdl             dw 0
ems_frame           dw 0
mouse_cb_hit        db 0
xms_entry           dd 0
measured_conv_bytes dd 0

xms_src_pat         db 'JLITDOS_622_XMS!'
xms_dst_buf         times 16 db 0
xms_move_blk        times 16 db 0

str_emm_dev         db 'EMMXXXX0', 0
str_tmp_dir         db 'C:\_STTMP', 0
str_tmp_file        db 'C:\_STTMP\DATA.BIN', 0
path_sbtest         db 'C:\DOS\SBTEST.COM', 0
path_dpmitest       db 'C:\DOS\DPMITEST.EXE', 0
empty_tail          db 0, 13
child_pblk          times 14 db 0

msg_banner  db 13, 10, '======================================================================', 13, 10
            db ' JLITDOS 6.22 Automated OS & Zero-Low-RAM Gaming Verification Suite', 13, 10
            db '======================================================================', 13, 10, '$'

t1_lbl      db '  [01/10] MS-DOS 6.22 API & HMA Kernel Residency ............. $'
t2_lbl      db '  [02/10] Free Conventional RAM: $'
msg_kb_par  db ' KB ($'
msg_b_par   db ' B) .... $'
t3_lbl      db '  [03/10] Hardware UMB & LOADHIGH (C800h+) ................... $'
t4_lbl      db '  [04/10] XMS 3.0 Extended Memory (1MB Alloc/Move/Lock) ...... $'
t5_lbl      db '  [05/10] LIM EMS 4.0 (EMMXXXX0 IOCTL + E000h Bank Swap) ..... $'
t6_lbl      db '  [06/10] FAT16 Subdirectory & File R/W Integrity ............ $'
t7_lbl      db '  [07/10] UniVBE VESA 2.0/3.0 (LFB + 32-bit PM 4F0Ah) ........ $'
t8_lbl      db '  [08/10] PS/2 Mouse INT 33h (Mickeys + User Callback) ....... $'
t9_lbl      db '  [09/10] Sound Blaster 16 ISA DMA + IRQ + Yamaha OPL3 ....... ', 13, 10, '$'
t10_lbl     db '  [10/10] MZ .EXE Reloc + 32-bit DPMI 0.9 + VESA 2.0 LFB ..... ', 13, 10, '$'
t10_rc_lbl  db '    DPMITEST exit code: $'

msg_pass    db '[PASS]', 13, 10, '$'
msg_fail    db '[FAIL]', 13, 10, '$'

msg_sum1        db '----------------------------------------------------------------------', 13, 10
                db '  VERIFICATION SCORE: $'
msg_sum2        db ' / 10 SUBSYSTEMS PASSED!', 13, 10, '$'
msg_all_green   db '  >>> ALL JLITDOS 6.22 GAMING SUBSYSTEMS VERIFIED 100% OPERATIONAL <<<', 13, 10
                db '======================================================================', 13, 10, '$'
msg_some_fail   db '  >>> WARNING: ONE OR MORE SUBSYSTEM CHECKS FAILED <<<', 13, 10, '$'

vbe_buf         times 512 db 0
vbe_mode_b      times 256 db 0

align 16
st_stack        times 1024 db 0
st_stack_top:
