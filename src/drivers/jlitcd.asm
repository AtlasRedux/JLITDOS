; =============================================================================
; JLITCD.SYS - Zero-Low-RAM ATAPI IDE CD-ROM Device Driver
; src/drivers/jlitcd.asm
;
; Implements the SFF-8020i / ATA-ATAPI Packet Interface specification.
; Loaded into Upper Memory via:
;   DEVICEHIGH=C:\DOS\JLITCD.SYS /D:JLITCD01
; -> Consumes 0 Bytes of Conventional RAM!
;
; Features:
;   - Probes Secondary (0x170) & Primary (0x1F0) IDE Master/Slave for an ATAPI
;     CD/DVD-ROM Packet Device (IDENTIFY PACKET DEVICE 0xA1).
;   - Frees its entire UMB block (0 B resident!) if no CD-ROM drive is present.
;   - Implements ATAPI PIO Packet Command READ(10) (0x28) + automatic
;     REQUEST SENSE (0x03) Unit-Attention / Media-Change recovery!
;   - Includes a resident 2,048-byte sector cache in UMB for instant intra-sector
;     hits during ISO-9660 directory traversal & WAD/resource streaming.
;   - Implements standard DOS CD-ROM Character Device Commands (INIT, IOCTL
;     Input/Output, Open/Close, READ LONG 0x80, Audio stubs) for INT 2Fh 1510h.
; =============================================================================

[BITS 16]
[ORG 0x0000]

%include "dos_defs.inc"

; --- Standard DOS + CD-ROM Character Device Header (22 bytes) ---
dev_header:
    dd 0xFFFFFFFF               ; +00: Next device header pointer
    dw 0xC800                   ; +04: Char dev | IOCTL | Open/Close/Removable
    dw dev_strategy             ; +06: Strategy routine
    dw dev_interrupt            ; +08: Interrupt routine
dev_name_8:
    db 'JLITCD01'               ; +0A: 8-char device name (overridable via /D:)
    dw 0x0000                   ; +12: Reserved (CD-ROM spec)
dev_drv_letter:
    db 0x04                     ; +14: Drive letter (4 = D:)
dev_num_units:
    db 0x01                     ; +15: Number of CD-ROM subunits (1)

; --- Resident Driver State (in UMB!) ---
req_off         dw 0
req_seg         dw 0
atapi_base      dw 0x0170
atapi_ctrl      dw 0x0376
atapi_sel       db 0xA0
ioctl_seen_seq  db 1
audio_playing   db 0
                db 0
cached_lba      dd 0xFFFFFFFF
cd_vol_sectors  dd 333000

; 12-byte ATAPI Packet Command Buffer (6 words)
atapi_cdb       times 12 db 0
sense_buf       times 18 db 0

; -----------------------------------------------------------------------------
; DOS Device Strategy & Interrupt Entry Points
; -----------------------------------------------------------------------------
dev_strategy:
    mov [cs:req_off], bx
    mov [cs:req_seg], es
    retf

dev_interrupt:
    pushad
    push ds
    push es

    mov es, [cs:req_seg]
    mov bx, [cs:req_off]
    mov al, [es:bx + 0x02]      ; Command code

    cmp al, 0x00                ; 00h = INIT
    je .cmd_init
    cmp al, 0x03                ; 03h = IOCTL INPUT
    je .cmd_ioctl_in
    cmp al, 0x0C                ; 0Ch = IOCTL OUTPUT
    je .cmd_done_ok
    cmp al, 0x0D                ; 0Dh = DEVICE OPEN
    je .cmd_done_ok
    cmp al, 0x0E                ; 0Eh = DEVICE CLOSE
    je .cmd_done_ok
    cmp al, 0x80                ; 80h = READ LONG (2048-byte CD sectors!)
    je .cmd_read_long
    cmp al, 0x82                ; 82h = READ LONG PREFETCH
    je .cmd_done_ok
    cmp al, 0x83                ; 83h = SEEK
    je .cmd_done_ok
    cmp al, 0x84                ; 84h = PLAY AUDIO
    je near .cmd_play_audio
    cmp al, 0x85                ; 85h = STOP AUDIO
    je near .cmd_stop_audio
    cmp al, 0x88                ; 88h = RESUME AUDIO
    je near .cmd_resume_audio
    mov word [es:bx + 0x03], 0x8103     ; ERROR | DONE | Unknown Command
    jmp .out

.cmd_done_ok:
    mov ax, 0x0100                      ; DONE (+ 0x0200 BUSY while CD Audio playing!)
    cmp byte [cs:audio_playing], 1
    jne .st_done
    or ax, 0x0200
.st_done:
    mov [es:bx + 0x03], ax
    jmp .out

.cmd_init:
    call init_cd_driver
    jmp .out

.cmd_ioctl_in:
    lds si, [es:bx + 0x0E]              ; DS:SI -> IOCTL control block
    mov al, [ds:si]
    cmp al, 0x00                        ; Return Device Header Address
    jne .ic_06
    mov word [ds:si + 1], 0x0000
    mov [ds:si + 3], cs
    jmp .cmd_done_ok
.ic_06:
    cmp al, 0x06                        ; Device Status
    jne .ic_07
    mov dword [ds:si + 1], 0x00000200   ; Door closed, HSG+RedBook, Data+Audio
    jmp .cmd_done_ok
.ic_07:
    cmp al, 0x07                        ; Return Sector Size
    jne .ic_08
    mov word [ds:si + 2], 2048
    cmp byte [ds:si + 1], 0
    je .cmd_done_ok
    mov word [ds:si + 2], 2352
    jmp .cmd_done_ok
.ic_08:
    cmp al, 0x08                        ; Return Volume Size (query real TOC Lead-Out MSF!)
    jne .ic_09
    mov al, 0xAA
    call jlitcd_read_toc_local
    jc .ic_08_cached
    movzx eax, byte [cs:toc_buf + 9]    ; M
    imul eax, 60
    movzx edx, byte [cs:toc_buf + 10]   ; S
    add eax, edx
    imul eax, 75
    movzx edx, byte [cs:toc_buf + 11]   ; F
    add eax, edx
    cmp eax, 150
    jb .ic_08_cached
    sub eax, 150
    mov [cs:cd_vol_sectors], eax
.ic_08_cached:
    mov eax, [cs:cd_vol_sectors]
    mov [ds:si + 1], eax
    jmp .cmd_done_ok
.ic_09:
    cmp al, 0x09                        ; Media Changed query: 1=Unchanged, 0xFF=Changed, 0=Not Ready
    jne .ic_0a
    call jlitcd_check_media_local
    jnc .ic_09_ready
    mov byte [ds:si + 1], 0xFF
    jmp .cmd_done_ok
.ic_09_ready:
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov al, [es:LS_CD_MEDIA_SEQ]
    pop es
    cmp al, [cs:ioctl_seen_seq]
    je .ic_09_same
    mov [cs:ioctl_seen_seq], al
    mov byte [ds:si + 1], 0xFF          ; -1 = Disc changed since last IOCTL 09h!
    jmp .cmd_done_ok
.ic_09_same:
    mov byte [ds:si + 1], 1             ; 1 = Not changed
    jmp .cmd_done_ok
.ic_0a:
    cmp al, 0x0A                        ; Audio Disk Info (via real ATAPI READ TOC 0x43!)
    jne .ic_0b
    mov al, 0xAA                        ; Request Lead-Out track 0xAA + header
    call jlitcd_read_toc_local
    jc .ic_fail
    mov al, [cs:toc_buf + 2]            ; First track
    mov [ds:si + 1], al
    mov al, [cs:toc_buf + 3]            ; Last track
    mov [ds:si + 2], al
    mov al, [cs:toc_buf + 11]           ; Lead-out F
    mov [ds:si + 3], al
    mov al, [cs:toc_buf + 10]           ; Lead-out S
    mov [ds:si + 4], al
    mov al, [cs:toc_buf + 9]            ; Lead-out M
    mov [ds:si + 5], al
    mov byte [ds:si + 6], 0
    jmp .cmd_done_ok
.ic_0b:
    cmp al, 0x0B                        ; Audio Track Info (track# in [ds:si + 1])
    jne .ic_0c
    mov al, [ds:si + 1]
    call jlitcd_read_toc_local
    jc .ic_fail
    mov al, [cs:toc_buf + 11]           ; Start F
    mov [ds:si + 2], al
    mov al, [cs:toc_buf + 10]           ; Start S
    mov [ds:si + 3], al
    mov al, [cs:toc_buf + 9]            ; Start M
    mov [ds:si + 4], al
    mov byte [ds:si + 5], 0
    mov al, [cs:toc_buf + 5]            ; ATAPI (ADR<<4)|Control -> MSCDEX (Control<<4)|ADR
    rol al, 4
    mov [ds:si + 6], al
    jmp .cmd_done_ok
.ic_0c:
    cmp al, 0x0C                        ; Audio Q-Channel Info (ATAPI READ SUB-CHANNEL 0x42!)
    jne .ic_0f
    call jlitcd_read_subq_local
    jc .ic_fail
    mov al, [cs:toc_buf + 5]
    rol al, 4
    mov [ds:si + 1], al                 ; Control & ADR
    mov al, [cs:toc_buf + 6]
    mov [ds:si + 2], al                 ; Track number
    mov al, [cs:toc_buf + 7]
    mov [ds:si + 3], al                 ; Index
    mov al, [cs:toc_buf + 13]           ; Track-relative M, S, F
    mov [ds:si + 4], al
    mov al, [cs:toc_buf + 14]
    mov [ds:si + 5], al
    mov al, [cs:toc_buf + 15]
    mov [ds:si + 6], al
    mov byte [ds:si + 7], 0
    mov al, [cs:toc_buf + 9]            ; Disc-absolute M, S, F
    mov [ds:si + 8], al
    mov al, [cs:toc_buf + 10]
    mov [ds:si + 9], al
    mov al, [cs:toc_buf + 11]
    mov [ds:si + 10], al
    jmp .cmd_done_ok
.ic_0f:
    cmp al, 0x0F                        ; Audio Status Info
    jne .cmd_done_ok
    call jlitcd_read_subq_local
    xor ax, ax
    cmp byte [cs:audio_playing], 2
    jne .ic_0f_st
    mov ax, 1                           ; Bit 0 = Paused
.ic_0f_st:
    mov [ds:si + 1], ax
    mov dword [ds:si + 3], 0
    mov dword [ds:si + 7], 0
    jmp .cmd_done_ok
.ic_fail:
    mov word [es:bx + 0x03], 0x8102     ; ERROR | DONE | Drive Not Ready
    jmp .out

.cmd_play_audio:
    ; +0Dh: addr mode (0=HSG/LBA, 1=RedBook MSF), +0Eh: dword start, +12h: dword count
    mov eax, [es:bx + 0x0E]
    cmp byte [es:bx + 0x0D], 1
    jne .pa_lba
    ; Convert MSF (F,S,M,0) -> LBA (clamp < 00:02:00 pregap to 0 so it never underflows!)
    call msf_eax_to_lba
.pa_lba:
    mov edx, eax
    add edx, [es:bx + 0x12]             ; EDX = end LBA
    call jlitcd_play_audio_lba          ; EAX = start LBA, EDX = end LBA
    mov byte [cs:audio_playing], 1
    jmp .cmd_done_ok

.cmd_stop_audio:
    xor al, al                          ; 0 = Pause/Stop
    call jlitcd_pause_resume
    cmp byte [cs:audio_playing], 1
    jne .cmd_done_ok
    mov byte [cs:audio_playing], 2
    jmp .cmd_done_ok

.cmd_resume_audio:
    mov al, 1                           ; 1 = Resume
    call jlitcd_pause_resume
    mov byte [cs:audio_playing], 1
    jmp .cmd_done_ok

.cmd_read_long:
    ; Request Packet:
    ;   +0Dh: byte addressing mode (0 = HSG/LBA, 1 = RedBook 00:MM:SS:FF)
    ;   +0Eh: far ptr transfer buffer (off, seg)
    ;   +12h: word sector count
    ;   +14h: dword starting sector
    mov cx, [es:bx + 0x12]
    test cx, cx
    jz near .cmd_done_ok
    mov eax, [es:bx + 0x14]
    cmp byte [es:bx + 0x0D], 1
    jne .rl_have_lba
    call msf_eax_to_lba

.rl_have_lba:
    mov di, [es:bx + 0x0E]      ; Destination offset
    mov dx, [es:bx + 0x10]      ; Destination segment
.rl_sec_lp:
    push eax
    push cx
    push dx
    push di
    push es
    call jlitcd_read_cached_local   ; Out: CF=0 -> CS:cd_sector_cache holds 2048 B!
    jc .rl_fail
    ; Normalize destination DX:DI before copying 2048 bytes so DI never wraps 64 KB!
    mov ax, di
    shr ax, 4
    add dx, ax
    and di, 0x000F
    mov es, dx
    push cs
    pop ds
    mov si, cd_sector_cache
    mov cx, 512
    cld
    rep movsd
    pop es
    pop di
    pop dx
    pop cx
    pop eax
    add dx, 0x0080              ; Advance destination segment by 2048 B (128 paras)
    inc eax
    loop .rl_sec_lp
    jmp .cmd_done_ok

.rl_fail:
    pop es
    pop di
    pop dx
    pop cx
    pop eax
    mov word [es:bx + 0x03], 0x8102     ; ERROR | DONE | Drive Not Ready

.out:
    pop es
    pop ds
    popad
    retf

; -----------------------------------------------------------------------------
; Far Entry Point Registered in Low Stub [0061:LS_CD_READ_OFF/SEG]:
;   jlitcd_read_cached_far:
;     In:  EAX = 32-bit 2048-byte CD-ROM Logical Block Address (LBA)
;     Out: CF=0 -> ES:BX points to 2048-byte cached sector in UMB (CS:cd_sector_cache)
;          CF=1 -> Read error or no disc present
; -----------------------------------------------------------------------------
jlitcd_read_cached_far:
    ; Special sentinel EAX = 0xFFFFFFFF -> ATAPI TEST UNIT READY media-change / eject probe!
    cmp eax, 0xFFFFFFFF
    je .do_tur
    call jlitcd_read_cached_local
    jc .err
    push cs
    pop es
    mov bx, cd_sector_cache
    clc
    retf
.do_tur:
    call jlitcd_check_media_local
    retf
.err:
    stc
    retf

; -----------------------------------------------------------------------------
; jlitcd_check_media_local:
;   Issues ATAPI TEST UNIT READY (0x00) to detect disc ejects & hot swaps!
;   Out: CF=0 -> Disc present and ready (LS_CD_MEDIA_SEQ incremented if swapped!)
;        CF=1 -> No disc / tray open / drive not ready
; -----------------------------------------------------------------------------
jlitcd_check_media_local:
    pushad
    push ds
    push es
    push cs
    pop ds
    push cs
    pop es

    mov bp, 4
.tur_lp:
    call atapi_test_unit_ready
    jnc .tur_ok
    mov byte [sense_buf + 2], 0xFF
    call atapi_request_sense
    ; Retry on UNIT ATTENTION (0x06) or transitional NOT READY (0x02) — ATAPI drives
    ; report NOT_READY -> UNIT_ATTENTION -> READY across a hot disc swap!
    mov al, [sense_buf + 2]
    and al, 0x0F
    cmp al, 0x06
    je .tur_retry
    cmp al, 0x02
    jne .tur_not_ready
.tur_retry:
    dec bp
    jnz .tur_lp
.tur_not_ready:
    mov dword [cached_lba], 0xFFFFFFFF
    call atapi_restore_pri_master
    pop es
    pop ds
    popad
    stc
    ret
.tur_ok:
    call atapi_restore_pri_master
    pop es
    pop ds
    popad
    clc
    ret

; Issues 12-byte ATAPI TEST UNIT READY (0x00) with zero data transfer
; Out: CF=0 if ready & no error, CF=1 if ERR bit set (caller should REQUEST SENSE)
atapi_test_unit_ready:
    xor ax, ax
    mov di, atapi_cdb
    mov cx, 6
    cld
    rep stosw                           ; 12 zero bytes = TEST UNIT READY (0x00)

    call atapi_wait_not_busy
    jc .fail
    mov dx, [atapi_base]
    add dx, 6
    mov al, [atapi_sel]
    out dx, al
    call atapi_delay_400ns
    call atapi_wait_not_busy
    jc .fail

    mov dx, [atapi_base]
    inc dx                              ; Features = 0
    xor al, al
    out dx, al
    add dx, 3                           ; Byte Count Low = 0
    out dx, al
    inc dx                              ; Byte Count High = 0
    out dx, al
    add dx, 2                           ; Command = 0xA0 PACKET
    mov al, 0xA0
    out dx, al

    call atapi_delay_400ns
    call atapi_wait_drq_or_err
    jc .fail

    mov dx, [atapi_base]
    mov si, atapi_cdb
    mov cx, 6
    rep outsw

    call atapi_delay_400ns
    call atapi_wait_not_busy
    jc .fail
    ; Check ATAPI Status ERR bit (bit 0)
    mov dx, [atapi_base]
    add dx, 7
    in al, dx
    test al, 0x01
    jnz .fail
    clc
    ret
.fail:
    stc
    ret

jlitcd_read_cached_local:
    cmp eax, [cs:cached_lba]
    jne .miss
    clc
    ret

.miss:
    pushad
    push ds
    push es

    push cs
    pop ds
    push cs
    pop es

    mov [cached_lba], dword 0xFFFFFFFF
    mov [req_target_lba], eax

    ; Up to 3 attempts (clears power-on / disc-swap UNIT ATTENTION via REQUEST SENSE!)
    mov bp, 3
.attempt:
    call atapi_try_read_one
    jnc .read_ok
    call atapi_request_sense
    dec bp
    jnz .attempt

    call atapi_restore_pri_master
    pop es
    pop ds
    popad
    stc
    ret

.read_ok:
    call atapi_restore_pri_master
    mov eax, [req_target_lba]
    mov [cached_lba], eax
    pop es
    pop ds
    popad
    clc
    ret

; If ATAPI CD-ROM is Slave (0xB0), re-select Master (0xA0) on that IDE channel
; so BIOS INT 13h fixed-disk calls never see Slave left selected!
atapi_restore_pri_master:
    cmp byte [cs:atapi_sel], 0xB0
    jne .ret
    push ax
    push dx
    mov dx, [cs:atapi_base]
    add dx, 6
    mov al, 0xA0
    out dx, al
    pop dx
    pop ax
.ret:
    ret

; Safely converts RedBook MSF in EAX (AL=F, AH=S, bits 23..16=M) -> EAX = LBA (clamped >= 0)
msf_eax_to_lba:
    push edx
    push esi
    mov edx, eax
    shr edx, 16
    and edx, 0xFF
    imul edx, 60
    movzx esi, ah
    add edx, esi
    imul edx, 75
    movzx esi, al
    add edx, esi
    cmp edx, 150
    jae .sub_ok
    xor eax, eax
    pop esi
    pop edx
    ret
.sub_ok:
    sub edx, 150
    mov eax, edx
    pop esi
    pop edx
    ret

req_target_lba  dd 0

; -----------------------------------------------------------------------------
; SFF-8020i ATAPI PIO Packet Command: READ(10) (Opcode 0x28, 1 x 2048-byte block)
; -----------------------------------------------------------------------------
atapi_try_read_one:
    ; Build 12-byte READ(10) CDB in CS:atapi_cdb
    xor ax, ax
    mov di, atapi_cdb
    mov cx, 6
    cld
    rep stosw

    mov byte [atapi_cdb + 0], 0x28      ; READ(10)
    mov eax, [req_target_lba]
    bswap eax                           ; Big-endian 32-bit LBA!
    mov [atapi_cdb + 2], eax
    mov byte [atapi_cdb + 8], 0x01      ; Transfer length = 1 sector (big-endian 0x0001)

    ; 1. Select ATAPI drive & wait for BSY=0, DRQ=0
    call atapi_wait_not_busy
    jc .fail

    mov dx, [atapi_base]
    add dx, 6
    mov al, [atapi_sel]
    out dx, al
    call atapi_delay_400ns

    call atapi_wait_not_busy
    jc .fail

    ; 2. Program Features=0 (PIO) & Byte Count Limit = 2048 (0x0800)
    mov dx, [atapi_base]
    inc dx                              ; base + 1 (Features)
    xor al, al
    out dx, al
    add dx, 3                           ; base + 4 (Byte Count Low)
    xor al, al
    out dx, al
    inc dx                              ; base + 5 (Byte Count High = 0x08)
    mov al, 0x08
    out dx, al
    add dx, 2                           ; base + 7 (Command = 0xA0 PACKET)
    mov al, 0xA0
    out dx, al

    call atapi_delay_400ns
    call atapi_wait_drq_or_err
    jc .fail

    ; 3. Output 6 words (12 bytes) of CDB to Data port (base + 0)
    mov dx, [atapi_base]
    mov si, atapi_cdb
    mov cx, 6
    rep outsw

    call atapi_delay_400ns

    ; 4. Wait for data phase (BSY=0, ERR=0, DRQ=1)
    call atapi_wait_drq_or_err
    jc .fail

    ; 5. Read transfer words from Data port into CS:cd_sector_cache & verify ERR/DF == 0!
    mov dx, [atapi_base]
    mov di, cd_sector_cache
    mov cx, 1024
    rep insw

    call atapi_delay_400ns
    call atapi_wait_not_busy
    jc .fail
    mov dx, [atapi_base]
    add dx, 7
    in al, dx
    test al, 0x21
    jnz .fail
    clc
    ret

.fail:
    stc
    ret

; Issues 12-byte ATAPI REQUEST SENSE (0x03) to clear Unit Attention & detect disc swaps
atapi_request_sense:
    xor ax, ax
    mov di, atapi_cdb
    mov cx, 6
    cld
    rep stosw
    mov byte [atapi_cdb + 0], 0x03      ; REQUEST SENSE
    mov byte [atapi_cdb + 4], 18        ; Allocation length = 18 bytes

    call atapi_wait_not_busy
    jc .done
    mov dx, [atapi_base]
    add dx, 6
    mov al, [atapi_sel]
    out dx, al
    call atapi_delay_400ns

    mov dx, [atapi_base]
    inc dx
    xor al, al
    out dx, al
    add dx, 3
    mov al, 18
    out dx, al
    inc dx
    xor al, al
    out dx, al
    add dx, 2
    mov al, 0xA0
    out dx, al

    call atapi_delay_400ns
    call atapi_wait_drq_or_err
    jc .done

    mov dx, [atapi_base]
    mov si, atapi_cdb
    mov cx, 6
    rep outsw

    call atapi_delay_400ns
    call atapi_wait_drq_or_err
    jc .done

    mov dx, [atapi_base]
    mov di, sense_buf
    mov cx, 9
    rep insw
    call atapi_wait_not_busy

    ; Check Sense Key (sense_buf[2] & 0x0F):
    ;   0x06 = UNIT ATTENTION (disc changed/reset!)
    ;   0x02 = NOT READY (tray open / no disc!)
    mov al, [sense_buf + 2]
    and al, 0x0F
    cmp al, 0x06
    je .bump_seq
    cmp al, 0x02
    jne .done
.bump_seq:
    mov dword [cached_lba], 0xFFFFFFFF
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    inc byte [es:LS_CD_MEDIA_SEQ]
    pop es
.done:
    ret

; -----------------------------------------------------------------------------
; ATAPI READ TOC (0x43, MSF=1): In AL = track number (1..99 or 0xAA Lead-Out)
;   Out: CF=0 -> CS:toc_buf holds 20-byte TOC response; CF=1 -> error
; -----------------------------------------------------------------------------
jlitcd_read_toc_local:
    pushad
    push ds
    push es
    push cs
    pop ds
    push cs
    pop es
    mov [toc_req_trk], al

    mov bp, 3
.rt_att:
    xor ax, ax
    mov di, atapi_cdb
    mov cx, 6
    cld
    rep stosw
    mov byte [atapi_cdb + 0], 0x43      ; READ TOC
    mov byte [atapi_cdb + 1], 0x02      ; MSF = 1
    mov al, [toc_req_trk]
    mov [atapi_cdb + 6], al             ; Starting track / session
    mov byte [atapi_cdb + 8], 20        ; Allocation length = 20 bytes

    call atapi_wait_not_busy
    jc .rt_retry
    mov dx, [atapi_base]
    add dx, 6
    mov al, [atapi_sel]
    out dx, al
    call atapi_delay_400ns
    call atapi_wait_not_busy
    jc .rt_retry

    mov dx, [atapi_base]
    inc dx
    xor al, al
    out dx, al
    add dx, 3
    mov al, 20
    out dx, al
    inc dx
    xor al, al
    out dx, al
    add dx, 2
    mov al, 0xA0
    out dx, al

    call atapi_delay_400ns
    call atapi_wait_drq_or_err
    jc .rt_retry
    mov dx, [atapi_base]
    mov si, atapi_cdb
    mov cx, 6
    rep outsw

    call atapi_delay_400ns
    call atapi_wait_drq_or_err
    jc .rt_retry

    ; Read actual byte count reported by drive (clamped to 20 bytes into toc_buf)
    mov dx, [atapi_base]
    add dx, 4
    in al, dx
    mov cl, al
    inc dx
    in al, dx
    mov ch, al
    inc cx
    shr cx, 1                           ; Words to read
    mov dx, [atapi_base]
    mov di, toc_buf
    mov bx, 10                          ; Max 10 words (20 bytes) stored
.rt_in:
    test cx, cx
    jz .rt_in_done
    in ax, dx
    test bx, bx
    jz .rt_in_nx
    stosw
    dec bx
.rt_in_nx:
    dec cx
    jmp .rt_in
.rt_in_done:
    call atapi_wait_not_busy
    jc .rt_retry
    mov dx, [atapi_base]
    add dx, 7
    in al, dx
    test al, 0x21
    jnz .rt_retry
    call atapi_restore_pri_master
    pop es
    pop ds
    popad
    clc
    ret
.rt_retry:
    call atapi_request_sense
    dec bp
    jnz near .rt_att
    call atapi_restore_pri_master
    pop es
    pop ds
    popad
    stc
    ret

; Reads 16-byte ATAPI Sub-Channel Q Position (0x42, MSF=1, SubQ=1, Format=01h) into CS:toc_buf
; and updates CS:audio_playing from ATAPI Audio Status byte [toc_buf + 1]!
jlitcd_read_subq_local:
    pushad
    push ds
    push es
    push cs
    pop ds
    push cs
    pop es
    xor ax, ax
    mov di, atapi_cdb
    mov cx, 6
    cld
    rep stosw
    mov word [atapi_cdb + 0], 0x0242    ; 0x42 READ SUB-CHANNEL, MSF=1 (0x02)
    mov word [atapi_cdb + 2], 0x0140    ; SubQ=1 (0x40), Format=0x01 (Current Position)
    mov byte [atapi_cdb + 8], 16        ; Allocation length = 16 bytes
    call atapi_wait_not_busy
    jc .sq_err
    mov dx, [atapi_base]
    add dx, 6
    mov al, [atapi_sel]
    out dx, al
    call atapi_delay_400ns
    call atapi_wait_not_busy
    jc .sq_err
    mov dx, [atapi_base]
    inc dx
    xor al, al
    out dx, al
    add dx, 3
    mov al, 16
    out dx, al
    inc dx
    xor al, al
    out dx, al
    add dx, 2
    mov al, 0xA0
    out dx, al
    call atapi_delay_400ns
    call atapi_wait_drq_or_err
    jc .sq_err
    mov dx, [atapi_base]
    mov si, atapi_cdb
    mov cx, 6
    rep outsw
    call atapi_delay_400ns
    call atapi_wait_drq_or_err
    jc .sq_err
    mov dx, [atapi_base]
    add dx, 4
    in al, dx
    mov cl, al
    inc dx
    in al, dx
    mov ch, al
    inc cx
    shr cx, 1
    mov dx, [atapi_base]
    mov di, toc_buf
    mov bx, 8
.sq_in:
    test cx, cx
    jz .sq_done
    in ax, dx
    test bx, bx
    jz .sq_nx
    stosw
    dec bx
.sq_nx:
    dec cx
    jmp .sq_in
.sq_done:
    call atapi_wait_not_busy
    jc .sq_err
    mov al, [toc_buf + 1]               ; 0x11 = playing, 0x12 = paused, else idle
    mov byte [audio_playing], 0
    cmp al, 0x11
    jne .sq_chk_p
    mov byte [audio_playing], 1
    jmp short .sq_ok
.sq_chk_p:
    cmp al, 0x12
    jne .sq_ok
    mov byte [audio_playing], 2
.sq_ok:
    call atapi_restore_pri_master
    pop es
    pop ds
    popad
    clc
    ret
.sq_err:
    call atapi_restore_pri_master
    pop es
    pop ds
    popad
    stc
    ret

; Convert EAX (LBA) -> AL=M, AH=S, DL=F
lba_to_msf:
    push ebx
    add eax, 150
    xor edx, edx
    mov ebx, 75
    div ebx                             ; EAX = total seconds, EDX = F (0..74)
    push dx                             ; Save F
    xor edx, edx
    mov ebx, 60
    div ebx                             ; EAX = M, EDX = S (0..59)
    mov ah, dl                          ; AH = S, AL = M
    pop dx                              ; DL = F
    pop ebx
    ret

; ATAPI PLAY AUDIO MSF (0x47): EAX = start LBA, EDX = end LBA
jlitcd_play_audio_lba:
    pushad
    push ds
    push es
    push cs
    pop ds
    push cs
    pop es
    push edx
    push eax
    xor ax, ax
    mov di, atapi_cdb
    mov cx, 6
    cld
    rep stosw
    mov byte [atapi_cdb + 0], 0x47      ; PLAY AUDIO MSF
    pop eax
    call lba_to_msf
    mov [atapi_cdb + 3], al             ; Start M
    mov [atapi_cdb + 4], ah             ; Start S
    mov [atapi_cdb + 5], dl             ; Start F
    pop eax
    call lba_to_msf
    mov [atapi_cdb + 6], al             ; End M
    mov [atapi_cdb + 7], ah             ; End S
    mov [atapi_cdb + 8], dl             ; End F
    call atapi_send_nodata_cdb
    call atapi_restore_pri_master
    pop es
    pop ds
    popad
    ret

; ATAPI PAUSE/RESUME (0x4B): AL = 0 (pause/stop) or 1 (resume)
jlitcd_pause_resume:
    pushad
    push ds
    push es
    push cs
    pop ds
    push cs
    pop es
    push ax
    xor ax, ax
    mov di, atapi_cdb
    mov cx, 6
    cld
    rep stosw
    pop ax
    mov byte [atapi_cdb + 0], 0x4B      ; PAUSE / RESUME
    mov [atapi_cdb + 8], al
    call atapi_send_nodata_cdb
    call atapi_restore_pri_master
    pop es
    pop ds
    popad
    ret

atapi_send_nodata_cdb:
    call atapi_wait_not_busy
    jc .out
    mov dx, [atapi_base]
    add dx, 6
    mov al, [atapi_sel]
    out dx, al
    call atapi_delay_400ns
    call atapi_wait_not_busy
    jc .out
    mov dx, [atapi_base]
    inc dx
    xor al, al
    out dx, al
    add dx, 3
    out dx, al
    inc dx
    out dx, al
    add dx, 2
    mov al, 0xA0
    out dx, al
    call atapi_delay_400ns
    call atapi_wait_drq_or_err
    jc .out
    mov dx, [atapi_base]
    mov si, atapi_cdb
    mov cx, 6
    rep outsw
    call atapi_delay_400ns
    call atapi_wait_not_busy
.out:
    ret

toc_req_trk     db 0
toc_buf         times 20 db 0

atapi_delay_400ns:
    push ax
    push dx
    mov dx, [cs:atapi_ctrl]
    in al, dx
    in al, dx
    in al, dx
    in al, dx
    pop dx
    pop ax
    ret

; Wall-clock ~4 second timeout (73 BIOS ticks at [0000:046C]) when IF=1,
; with a 256K I/O-read fallback counter so disabled-interrupt callers never hang!
atapi_wait_not_busy:
    push eax
    push ebx
    push ecx
    push dx
    push es
    xor ax, ax
    mov es, ax
    mov ebx, [es:0x046C]
    mov ecx, 0x00040000
    mov dx, [cs:atapi_base]
    add dx, 7
.lp:
    in al, dx
    cmp al, 0xFF
    je .err
    test al, 0x80               ; BSY
    jz .ok
    mov eax, [es:0x046C]
    sub eax, ebx
    cmp eax, 73
    jae .err
    dec ecx
    jnz .lp
.err:
    pop es
    pop dx
    pop ecx
    pop ebx
    pop eax
    stc
    ret
.ok:
    pop es
    pop dx
    pop ecx
    pop ebx
    pop eax
    clc
    ret

atapi_wait_drq_or_err:
    push eax
    push ebx
    push ecx
    push dx
    push es
    xor ax, ax
    mov es, ax
    mov ebx, [es:0x046C]
    mov ecx, 0x00040000
    mov dx, [cs:atapi_base]
    add dx, 7
.lp:
    in al, dx
    cmp al, 0xFF
    je .err
    test al, 0x80               ; Still BSY?
    jnz .nxt
    test al, 0x21               ; ERR (bit 0) or DF (bit 5)?
    jnz .err
    test al, 0x08               ; DRQ (bit 3) ready!
    jnz .ok
.nxt:
    mov eax, [es:0x046C]
    sub eax, ebx
    cmp eax, 73
    jae .err
    dec ecx
    jnz .lp
.err:
    pop es
    pop dx
    pop ecx
    pop ebx
    pop eax
    stc
    ret
.ok:
    pop es
    pop dx
    pop ecx
    pop ebx
    pop eax
    clc
    ret

; --- 2,048-Byte Resident CD-ROM Sector Cache in UMB (0 B Conventional RAM!) ---
align 4
cd_sector_cache times 2048 db 0

align 16
resident_end:

; =============================================================================
; Transient INIT Section (Discarded & Freed from UMB right after CONFIG.SYS!)
; =============================================================================
init_cd_driver:
    push cs
    pop ds

    ; Parse optional "/D:DEVNAME" from CONFIG.SYS command line ([es:bx + 0x12])
    push es
    push bx
    les di, [es:bx + 0x12]
.scan_cl:
    mov al, [es:di]
    cmp al, 0
    je .cl_done
    cmp al, 13
    je .cl_done
    cmp al, 10
    je .cl_done
    cmp al, '/'
    jne .cl_adv
    mov al, [es:di + 1]
    and al, 0xDF
    cmp al, 'D'
    jne .cl_adv
    cmp byte [es:di + 2], ':'
    jne .cl_adv
    add di, 3
    ; Fill dev_name_8 with 8 spaces then copy up to 8 chars
    mov cx, 8
    mov si, dev_name_8
.sp8:
    mov byte [cs:si], ' '
    inc si
    loop .sp8
    mov cx, 8
    mov si, dev_name_8
.cp_dn:
    mov al, [es:di]
    cmp al, ' '
    jbe .cl_done
    cmp al, '/'
    je .cl_done
    cmp al, 'a'
    jb .up_ok
    cmp al, 'z'
    ja .up_ok
    sub al, 32
.up_ok:
    mov [cs:si], al
    inc si
    inc di
    loop .cp_dn
    jmp .cl_done
.cl_adv:
    inc di
    jmp .scan_cl
.cl_done:
    pop bx
    pop es

    ; Probe 4 IDE slots: Secondary Master, Secondary Slave, Primary Slave, Primary Master
    mov si, probe_table
    mov cx, 4
.probe_lp:
    push cx
    push si
    mov dx, [si + 0]            ; base port
    mov cx, [si + 2]            ; ctrl port
    mov al, [si + 4]            ; 0xA0 / 0xB0
    call probe_one_atapi
    pop si
    pop cx
    jnc .found_atapi

    ; If we just probed a Slave slot (0xB0), re-select Master (0xA0) on that channel!
    cmp byte [si + 4], 0xB0
    jne .nx_slot
    push dx
    mov dx, [si + 0]
    add dx, 6
    mov al, 0xA0
    out dx, al
    pop dx

.nx_slot:
    add si, 8
    loop .probe_lp

    ; No ATAPI drive found -> Clear header attr & return Break Offset = 0 (0 B resident!)
    mov word [cs:dev_header + 4], 0
    mov dx, msg_no_cd
    mov ah, 0x09
    int 0x21
    mov es, [cs:req_seg]
    mov bx, [cs:req_off]
    mov word [es:bx + 0x0E], 0x0000
    mov [es:bx + 0x10], cs
    mov word [es:bx + 0x03], 0x0100
    ret

.found_atapi:
    ; Save detected channel & drive select
    mov ax, [si + 0]
    mov [atapi_base], ax
    mov ax, [si + 2]
    mov [atapi_ctrl], ax
    mov al, [si + 4]
    mov [atapi_sel], al
    mov di, [si + 6]            ; Channel label string

    ; Extract & byte-swap 24 chars of ATAPI Model Name (Identify words 27..38)
    push es
    push cs
    pop es
    push di
    mov si, init_id_buf + (27 * 2)
    mov di, model_str
    mov cx, 12
.swp_m:
    lodsw
    xchg al, ah
    stosw
    loop .swp_m
    ; Trim trailing spaces from model_str
    mov di, model_str + 23
    mov cx, 24
.trim_m:
    cmp byte [di], ' '
    jne .trimmed
    mov byte [di], 0
    dec di
    loop .trim_m
.trimmed:
    pop di
    pop es

    ; Register JLITCD.SYS in Low Stub (0061:LS_CD_*) so HMA ISO-9660 & INT 2Fh activate D:!
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov byte [es:LS_CD_LOADED], 1
    mov byte [es:LS_CD_DRIVE_NUM], 3    ; 3 = Drive D:
    mov ax, [atapi_base]
    mov [es:LS_CD_IO_BASE], ax
    mov al, [atapi_sel]
    mov [es:LS_CD_DRV_SEL], al
    mov byte [es:LS_CD_MEDIA_SEQ], 1
    mov [es:LS_CD_DEV_SEG], cs
    mov word [es:LS_CD_READ_OFF], jlitcd_read_cached_far
    mov [es:LS_CD_READ_SEG], cs
    pop es

    ; Ensure Primary Master (0xA0) is left selected if CD-ROM is Primary Slave!
    call atapi_restore_pri_master

    ; Print clean startup banner
    mov dx, msg_cd_pre
    mov ah, 0x09
    int 0x21
    mov si, di
    call init_print_z
    mov dx, msg_cd_open_br
    mov ah, 0x09
    int 0x21
    mov si, model_str
    call init_print_z
    mov dx, msg_cd_post
    mov ah, 0x09
    int 0x21

    ; Return exact resident_end break offset so transient INIT code is freed!
    mov es, [cs:req_seg]
    mov bx, [cs:req_off]
    mov word [es:bx + 0x0E], resident_end
    mov [es:bx + 0x10], cs
    mov word [es:bx + 0x03], 0x0100
    ret

; Probes DX=base, CX=ctrl, AL=sel with IDENTIFY PACKET DEVICE (0xA1)
probe_one_atapi:
    mov [atapi_base], dx
    mov [atapi_ctrl], cx
    mov [atapi_sel], al

    ; Check floating bus
    add dx, 7
    in al, dx
    cmp al, 0xFF
    je .no

    ; Select Master/Slave
    mov dx, [atapi_base]
    add dx, 6
    mov al, [atapi_sel]
    out dx, al
    call atapi_delay_400ns

    ; Wait briefly for BSY to settle
    mov dx, [atapi_base]
    add dx, 7
    mov cx, 8000
.w_bsy0:
    in al, dx
    test al, 0x80
    jz .send_a1
    loop .w_bsy0

.send_a1:
    mov dx, [atapi_base]
    add dx, 4
    xor al, al
    out dx, al
    inc dx
    out dx, al
    add dx, 2                   ; base + 7 (Command = 0xA1 IDENTIFY PACKET DEVICE)
    mov al, 0xA1
    out dx, al
    call atapi_delay_400ns

    in al, dx
    test al, al
    jz .no
    cmp al, 0xFF
    je .no

    mov cx, 30000
.w_a1:
    in al, dx
    test al, 0x80               ; BSY?
    jnz .nx_a1
    test al, 0x01               ; ERR? (ATA hard disk aborts 0xA1 with ERR=1!)
    jnz .no
    test al, 0x08               ; DRQ?
    jnz .read_id
.nx_a1:
    loop .w_a1
    jmp .no

.read_id:
    push es
    push cs
    pop es
    mov dx, [atapi_base]
    mov di, init_id_buf
    mov cx, 256
    cld
    rep insw
    pop es

    ; Word 0 of ATAPI Identify: bits 15..14 == 10b (ATAPI) & bits 12..8 == 05h (CD-ROM)
    mov ax, [init_id_buf + 0]
    and ax, 0xDF00
    cmp ax, 0x8500
    jne .no
    clc
    ret

.no:
    stc
    ret

init_print_z:
    lodsb
    test al, al
    jz .ret
    mov dl, al
    mov ah, 0x02
    int 0x21
    jmp init_print_z
.ret:
    ret

; IDE Slot Probe Table: { word base, word ctrl, byte sel, byte pad, word label_ptr }
probe_table:
    dw 0x0170, 0x0376
    db 0xA0, 0
    dw lbl_sec_mas

    dw 0x0170, 0x0376
    db 0xB0, 0
    dw lbl_sec_slv

    dw 0x01F0, 0x03F6
    db 0xB0, 0
    dw lbl_pri_slv

    dw 0x01F0, 0x03F6
    db 0xA0, 0
    dw lbl_pri_mas

lbl_sec_mas     db '0x170 Secondary Master', 0
lbl_sec_slv     db '0x170 Secondary Slave', 0
lbl_pri_slv     db '0x1F0 Primary Slave', 0
lbl_pri_mas     db '0x1F0 Primary Master', 0

msg_cd_pre      db '  [JLITCD]  ATAPI CD-ROM @ $'
msg_cd_open_br  db ' [$'
msg_cd_post     db '] -> Drive D: (0B Low RAM)', 13, 10, '$'
msg_no_cd       db '  [JLITCD]  No ATAPI IDE CD-ROM drive present (0B RAM)', 13, 10, '$'

model_str       times 26 db 0
init_id_buf     times 512 db 0
