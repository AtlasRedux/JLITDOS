; =============================================================================
; JLITDOS Built-in 32-bit DPMI 0.9 Host (Zero Conventional RAM!)
; src/kernel/dpmi.inc (Runs in HMA + Extended Memory above 1 MB)
;
; Implements:
;   - INT 2Fh AX=1687h DPMI Detection (32-bit & 16-bit clients, 0 paras low RAM!)
;   - Mode switch entry (Real Mode -> 16/32-bit Protected Mode)
;   - Full GDT (64 user descriptors + system descriptors) & 256-gate 32-bit IDT
;   - Transparent reflection of INT 21h, INT 10h, INT 16h, INT 33h, INT 67h
;     and hardware IRQs (8259A PIC ISR inspection -> zero dropped SB16/Mouse/Timer IRQs!)
;   - INT 31h DPMI 0.9 Gaming Functions:
;       0000h..000Ch : LDT/GDT Descriptor Management (Alloc, Free, Seg->Desc,
;                      Get/Set Base, Set Limit, Set Access Rights, Create Alias)
;       0100h..0102h : Allocate / Free / Resize DOS Memory Block
;       0200h..0205h : Get/Set Real-Mode & Protected-Mode Interrupt Vectors
;       0300h..0302h : Simulate Real-Mode Interrupt / Far Call (DPMI Call Struct!)
;       0400h        : Get DPMI Version (0.90, 32-bit, 386+)
;       0500h..0503h : Free Memory Info / Allocate / Free / Resize Extended Memory
;       0600h..0601h : Lock / Unlock Linear Region (No-op in non-paged flat RAM)
;       0800h..0801h : Physical Address Mapping (Direct 4 GB flat VESA 2.0 LFB!)
;       0900h..0902h : Virtual Interrupt State
; =============================================================================

%define DPMI_GDT_ENTRIES        96
%define DPMI_FIRST_USER_IDX     8       ; Selectors 0x40..0x2F8 available to client

; Fixed System Selectors in DPMI GDT:
%define SEL_NULL                0x00
%define SEL_HOST_CS16           0x08    ; 16-bit Code at HMA (base 0xFFFF0, limit 64K)
%define SEL_HOST_DS16           0x10    ; 16-bit Data at HMA (base 0xFFFF0, limit 64K)
%define SEL_FLAT_DS32           0x18    ; 32-bit 4 GB Flat Data (base 0, limit 4G)
%define SEL_FLAT_CS32           0x20    ; 32-bit 4 GB Flat Code (base 0, limit 4G)
%define SEL_LOW_STUB            0x28    ; 16-bit Data at LOW_STUB_SEG (0x00610)
%define SEL_HOST_SS32           0x30    ; 32-bit Host Stack in Extended Memory
%define SEL_BIOS_BDA            0x38    ; 16-bit Data at 0x00400 (BDA)

; DPMI Real-Mode Call Structure (50 bytes, INT 31h AX=0300h ES:EDI):
; +00 EDI, +04 ESI, +08 EBP, +0C res, +10 EBX, +14 EDX, +18 ECX, +1C EAX
; +20 Flags(w), +22 ES(w), +24 DS(w), +26 FS(w), +28 GS(w), +2A IP(w), +2C CS(w),
; +2E SP(w), +30 SS(w)

; -----------------------------------------------------------------------------
; init_dpmi_host: Sets up DPMI GDT, 256-entry 32-bit IDT, and PM stacks in XMS
; -----------------------------------------------------------------------------
init_dpmi_host:
    pushad
    push ds
    push es

    ; Guard machines with <2 MB RAM where DPMI host pool was not reserved
    cmp dword [cs:dpmi_host_phys_kb], 0
    je .disable_dpmi

    ; Allocate 1.5 KB (96 paragraphs) in UMB for <1MB Real-Mode Reflection Stack & 512B Bounce!
    mov cx, 96
    mov dx, MCB_OWNER_DOS
    call alloc_sys_umb_or_low
    jc .disable_dpmi
    mov [cs:dpmi_rm_stack_seg], ax
    dec ax
    mov es, ax
    mov dword [es:MCB_NAME], 'DPMI'
    mov dword [es:MCB_NAME + 4], '32  '
    jmp short .init_tables

.disable_dpmi:
    mov ax, LOW_STUB_SEG
    mov ds, ax
    mov byte [ds:LS_DPMI_ENABLED], 0
    pop es
    pop ds
    popad
    ret

.init_tables:

    ; Clear user descriptors & PM custom vector table
    push cs
    pop es
    mov di, dpmi_desc_used
    mov cx, DPMI_GDT_ENTRIES
    xor al, al
    rep stosb

    ; Mark system slots 0..7 as used
    mov di, dpmi_desc_used
    mov cx, DPMI_FIRST_USER_IDX
    mov al, 1
    rep stosb

    ; Setup Host Stack Base in Extended Memory (dpmi_host_phys_kb * 1024 + 64 KB)
    mov eax, [cs:dpmi_host_phys_kb]
    shl eax, 10
    mov [cs:dpmi_rm_buf_phys], eax          ; First 4 KB for RM reflection stack
    add eax, 0x10000                        ; +64 KB top of 32-bit PM host stack
    mov [cs:dpmi_host_esp_top], eax

    ; Build 256-entry 32-bit IDT at (dpmi_host_phys_kb * 1024 + 0x2000) (2 KB)
    mov edi, [cs:dpmi_host_phys_kb]
    shl edi, 10
    add edi, 0x2000
    mov [cs:dpmi_idtr_base], edi

    ; Assemble 256 8-byte stubs in Extended Memory at (edi + 0x1000):
    ; Each stub i (0..255): push byte/dword i ; jmp near pm_common_isr_32
    mov ebx, edi
    add ebx, 0x1000             ; Physical address of 256-stub array
    mov [cs:dpmi_stubs_phys], ebx

    ; Build IDT gates + 256 stubs in HMA scratch buffer (512B chunks) or via flat DS
    ; Let's build directly in Extended Memory using flat Unreal DS!
    pushfd
    cli
    lgdt [cs:copy_gdtr]
    mov eax, cr0
    or al, 1
    mov cr0, eax
    jmp short $+2
    mov cx, 0x0008
    mov ds, cx
    and al, 0xFE
    mov cr0, eax
    jmp short $+2
    xor cx, cx
    mov ds, cx

    mov ecx, 0
.build_idt_lp:
    ; Stub address = ebx + ecx * 16
    mov edx, ecx
    shl edx, 4
    add edx, ebx                ; EDX = 32-bit linear/physical stub address

    ; Write 8-byte 32-bit Interrupt Gate at [edi + ecx*8]:
    ; Selector = SEL_FLAT_CS32 (0x20), Type = 0x8E (32-bit Interrupt Gate, DPL=0)
    mov eax, edx
    mov [ds:edi + ecx*8 + 0], ax
    mov word [ds:edi + ecx*8 + 2], SEL_FLAT_CS32
    mov word [ds:edi + ecx*8 + 4], 0x8E00
    shr eax, 16
    mov [ds:edi + ecx*8 + 6], ax

    ; Write 16-byte 32-bit Stub at [edx]:
    ;   68 <imm32 vector>       ; push dword vec  (5 bytes)
    ;   E9 <rel32 to HMA handler>; jmp near (0xFFFF0 + dpmi_isr_entry32) (5 bytes)
    mov byte [ds:edx + 0], 0x68
    mov [ds:edx + 1], ecx
    mov byte [ds:edx + 5], 0xE9
    mov eax, (0x000FFFF0 + dpmi_isr_entry32)
    sub eax, edx
    sub eax, 10
    mov [ds:edx + 6], eax

    ; Initialize default PM interrupt vector table at [edi + 0x0800 + ecx*8]
    ; and 32-entry CPU exception handler table at [edi + 0x2000 + ecx*8]
    mov [ds:edi + 0x0800 + ecx*8 + 0], edx
    mov word [ds:edi + 0x0800 + ecx*8 + 4], SEL_FLAT_CS32
    mov word [ds:edi + 0x0800 + ecx*8 + 6], 0
    cmp ecx, 32
    jae .skip_exc_init
    mov [ds:edi + 0x2000 + ecx*8 + 0], edx
    mov word [ds:edi + 0x2000 + ecx*8 + 4], SEL_FLAT_CS32
    mov word [ds:edi + 0x2000 + ecx*8 + 6], 0
.skip_exc_init:

    inc ecx
    cmp ecx, 256
    jb .build_idt_lp

    popfd
    pop es
    pop ds
    popad
    ret

; Resets all 256 PM interrupt vectors & 32 exception vectors to default stubs
; so a previous DPMI client's hooked timer/IRQ/exception handlers never crash the next client!
dpmi_reset_pm_vectors:
    pushad
    push ds
    pushfd
    cli
    lgdt [cs:copy_gdtr]
    mov eax, cr0
    or al, 1
    mov cr0, eax
    jmp short $+2
    mov cx, 0x0008
    mov ds, cx
    and al, 0xFE
    mov cr0, eax
    jmp short $+2
    xor cx, cx
    mov ds, cx

    mov edi, [cs:dpmi_idtr_base]
    mov ebx, [cs:dpmi_stubs_phys]
    xor ecx, ecx
.rv_lp:
    mov edx, ecx
    shl edx, 4
    add edx, ebx
    mov [ds:edi + 0x0800 + ecx*8 + 0], edx
    mov word [ds:edi + 0x0800 + ecx*8 + 4], SEL_FLAT_CS32
    mov word [ds:edi + 0x0800 + ecx*8 + 6], 0
    cmp ecx, 32
    jae .rv_nx
    mov [ds:edi + 0x2000 + ecx*8 + 0], edx
    mov word [ds:edi + 0x2000 + ecx*8 + 4], SEL_FLAT_CS32
    mov word [ds:edi + 0x2000 + ecx*8 + 6], 0
.rv_nx:
    inc ecx
    cmp ecx, 256
    jb .rv_lp

    popfd
    pop ds
    popad
    ret

; -----------------------------------------------------------------------------
; hma_dpmi_switch: Real-Mode -> Protected-Mode Initial Entry (from 0061:0120)
;   AX bit 0: 1 = 32-bit DPMI client, 0 = 16-bit DPMI client
;   Caller CS, DS, ES, SS + PSP are converted into Protected-Mode LDT/GDT selectors!
;   Returns CF=0 in Protected Mode at caller's CS:IP!
; -----------------------------------------------------------------------------
hma_dpmi_switch:
    ; Stack on entry from `call far [entry]`: [SP+0]=ret_ip, [SP+2]=ret_cs
    pop word [cs:dpmi_entry_ip]
    pop word [cs:dpmi_entry_cs]
    mov [cs:dpmi_client_flags], ax
    mov [cs:dpmi_entry_ds], ds
    mov [cs:dpmi_entry_es], es
    mov [cs:dpmi_entry_ss], ss
    mov [cs:dpmi_entry_sp], sp

    ; Read current PSP and its environment segment
    push ds
    mov bx, LOW_STUB_SEG
    mov ds, bx
    mov bx, [ds:LS_CUR_PSP]
    mov [cs:dpmi_client_psp_rm], bx
    pop ds

    ; Reset user descriptors & PM interrupt/exception vectors for fresh client!
    cmp byte [cs:dpmi_active], 0
    jne .alloc_sels
    mov word [cs:dpmi_nest_depth], 0
    call dpmi_reset_pm_vectors
    push es
    push di
    push cx
    push cs
    pop es
    mov di, dpmi_desc_used + DPMI_FIRST_USER_IDX
    mov cx, DPMI_GDT_ENTRIES - DPMI_FIRST_USER_IDX
    xor al, al
    rep stosb
    pop cx
    pop di
    pop es

.alloc_sels:
    mov byte [cs:dpmi_active], 1

    ; Allocate Protected-Mode Selectors for Caller CS, DS, ES, SS, and PSP!
    ; 1. Client CS (16-bit code descriptor pointing to dpmi_entry_cs << 4, limit 64KB)
    mov ax, [cs:dpmi_entry_cs]
    mov cl, 0x9A                ; Present, Code, Exec/Read, 16-bit (client sets 32-bit desc via INT 31h!)
    call dpmi_create_rm_seg_desc
    mov [cs:dpmi_pm_cs], ax

    ; 2. Client DS
    mov ax, [cs:dpmi_entry_ds]
    mov cl, 0x92                ; Present, Data, Read/Write
    call dpmi_create_rm_seg_desc
    mov [cs:dpmi_pm_ds], ax

    ; 3. Client SS (alias if equal to DS, else separate)
    mov bx, [cs:dpmi_entry_ss]
    cmp bx, [cs:dpmi_entry_ds]
    je .same_ss
    mov ax, bx
    mov cl, 0x92
    call dpmi_create_rm_seg_desc
.same_ss:
    mov [cs:dpmi_pm_ss], ax

    ; 4. Client PSP selector (16-bit Data, limit 0xFF = 256 bytes, per DPMI 0.9 spec!)
    mov ax, [cs:dpmi_client_psp_rm]
    mov cl, 0x92
    call dpmi_create_rm_seg_desc
    mov [cs:dpmi_pm_psp], ax
    push bx
    mov bx, ax
    mov word [cs:dpmi_gdt + bx + 0], 0x00FF
    pop bx
    ;Also convert PSP[0x2C] environment segment to a PM selector if non-zero!
    push es
    mov es, [cs:dpmi_client_psp_rm]
    mov ax, [es:0x002C]
    mov [cs:dpmi_saved_env_rm], ax
    test ax, ax
    jz .no_env_sel
    mov cl, 0x92
    call dpmi_create_rm_seg_desc
    mov [es:0x002C], ax
.no_env_sel:
    pop es

    ; Enter Protected Mode and return to Client PM_CS:ENTRY_IP with CF=0!
    cli
    lgdt [cs:dpmi_gdtr]
    lidt [cs:dpmi_idtr]
    mov eax, cr0
    or al, 1
    mov cr0, eax
    jmp SEL_HOST_CS16:.in_pm16

.in_pm16:
    mov ax, [cs:dpmi_pm_ds]
    mov ds, ax
    mov ax, [cs:dpmi_pm_psp]
    mov es, ax                  ; Per DPMI 0.9 spec: ES = selector of client's PSP!
    xor ax, ax
    mov fs, ax
    mov gs, ax
    mov ax, [cs:dpmi_pm_ss]
    mov ss, ax
    movzx esp, word [cs:dpmi_entry_sp]

    ; Far return to client in Protected Mode with interrupts enabled & CF=0
    push word [cs:dpmi_pm_cs]
    push word [cs:dpmi_entry_ip]
    sti
    clc
    retf

; Helper: Creates a GDT descriptor for real-mode segment AX with access byte CL
; Returns selector in AX
dpmi_create_rm_seg_desc:
    push bx
    push edx
    movzx edx, ax
    shl edx, 4                  ; 20-bit physical base
    call dpmi_alloc_one_desc    ; Out: BX = GDT index, AX = selector
    jc .err
    ; Populate 8-byte GDT entry at dpmi_gdt + BX*8 (limit = 0xFFFF)
    shl bx, 3
    mov word [cs:dpmi_gdt + bx + 0], 0xFFFF
    mov word [cs:dpmi_gdt + bx + 2], dx
    shr edx, 16
    mov byte [cs:dpmi_gdt + bx + 4], dl
    mov byte [cs:dpmi_gdt + bx + 5], cl
    mov byte [cs:dpmi_gdt + bx + 6], 0x00
    mov byte [cs:dpmi_gdt + bx + 7], dh
.err:
    pop edx
    pop bx
    ret

dpmi_alloc_one_desc:
    push cx
    mov bx, DPMI_FIRST_USER_IDX
.lp:
    cmp bx, DPMI_GDT_ENTRIES
    jae .full
    cmp byte [cs:dpmi_desc_used + bx], 0
    je .found
    inc bx
    jmp .lp
.found:
    mov byte [cs:dpmi_desc_used + bx], 1
    mov ax, bx
    shl ax, 3
    pop cx
    clc
    ret
.full:
    pop cx
    stc
    ret

; =============================================================================
; 32-bit Protected-Mode Common Interrupt / Exception / DPMI Dispatcher
; Entered via 32-bit Flat Code Selector SEL_FLAT_CS32 (0x20)!
; Stack on entry:
;   [ESP + 0]  = dword vector_number (pushed by stub)
;   [ESP + 4]  = EIP (or error_code if CPU exception with error code!)
;   [ESP + 8]  = CS
;   [ESP + 12] = EFLAGS
; =============================================================================
[BITS 32]
dpmi_isr_entry32:
    push eax
    push ebx
    mov eax, [esp + 8]          ; Vector number (0..255)

    ; Check if INT 31h (DPMI API Service!)
    cmp eax, 0x31
    je near .handle_int31

    ; Distinguish fatal 32-bit CPU faults (#DE=00h, #UD=06h, #DF..#PF=08h..0Eh)
    ; from Master 8259A PIC Hardware IRQs (IRQ 0..6 also mapped at 08h..0Eh!)
    ; BEFORE checking 0205h PM interrupt hooks so an IRQ 5 (INT 0Dh) handler
    ; never receives a #GP fault frame with a CPU error code on the stack!
    cmp eax, 0x00
    je near .dpmi_fault_abort
    cmp eax, 0x06
    je near .dpmi_fault_abort
    cmp eax, 0x08
    jb .chk_custom_pm_vec
    cmp eax, 0x0E
    ja .chk_custom_pm_vec
    ; Read Master PIC In-Service Register (OCW3 = 0x0B -> port 0x20)
    push ecx
    mov cl, al
    sub cl, 8
    mov bl, 1
    shl bl, cl
    mov al, 0x0B
    out 0x20, al
    in al, 0x20
    test al, bl
    pop ecx
    mov eax, [esp + 8]
    jz near .dpmi_fault_abort   ; PIC ISR bit == 0 -> CPU Exception (#GP/#PF/#SS/#NP), abort cleanly!

.chk_custom_pm_vec:
    ; Check if client hooked this PM interrupt vector via INT 31h AX=0205h!
    ; MUST preserve ECX and EDX so reflected INTs (e.g. INT 21h DS:EDX!) are untouched!
    push ecx
    push edx
    push ds
    mov bx, SEL_FLAT_DS32
    mov ds, bx
    mov ebx, [ds:0x000FFFF0 + dpmi_idtr_base]
    mov edx, [ds:ebx + 0x0800 + eax*8 + 0]      ; Custom offset
    mov cx,  [ds:ebx + 0x0800 + eax*8 + 4]      ; Custom selector
    ; Compare against default stub address (dpmi_stubs_phys + vec*16)
    push eax
    shl eax, 4
    add eax, [ds:0x000FFFF0 + dpmi_stubs_phys]
    cmp edx, eax
    pop eax
    jne .dispatch_custom_pm_vec
    cmp cx, SEL_FLAT_CS32
    jne .dispatch_custom_pm_vec
    pop ds
    pop edx
    pop ecx

    ; Check if INT 21h AH=4Ch or AH=00h (Program Terminate from Protected Mode!)
    cmp eax, 0x21
    jne .reflect_to_rm
    mov ebx, [esp + 4]          ; Saved EAX is at [esp+4]
    cmp bh, 0x4C
    je .dpmi_client_exit
    test bh, bh
    je .dpmi_client_exit0

.reflect_to_rm:
    ; Reflect Hardware IRQs (08h..0Fh, 70h..77h) and Software INTs (10h, 16h, 21h, 2Fh, 33h, 67h...)
    ; straight to Real Mode and return updated registers/flags back to 32-bit PM!
    pop ebx
    pop eax
    jmp dpmi_reflect_int_to_rm32

.dispatch_custom_pm_vec:
    ; Transfer control to client's custom PM interrupt handler (CX:EDX)
    mov [ds:0x000FFFF0 + dpmi_jmp_off32], edx
    mov [ds:0x000FFFF0 + dpmi_jmp_sel32], cx
    pop ds
    pop edx
    pop ecx
    pop ebx
    pop eax
    add esp, 4                  ; Discard pushed vector dword
    jmp far [cs:0x000FFFF0 + dpmi_jmp_off32]

.handle_int31:
    pop ebx
    pop eax
    add esp, 4                  ; Pop vector number (0x31) -> top of stack is IRET32 frame!
    call dpmi_int31_handler32
    ; Update Carry Flag in caller's EFLAGS ([ESP + 8]) from current CF!
    jc .set_cf
    and byte [esp + 8], 0xFE
    iretd
.set_cf:
    or byte [esp + 8], 0x01
    iretd

.dpmi_client_exit0:
    mov word [esp + 4], 0x4C00
    jmp short .dpmi_client_exit
.dpmi_fault_abort:
    mov word [esp + 4], 0x4CFF  ; Exit cleanly with error code 0xFF on unhandled PM fault
.dpmi_client_exit:
    ; Cleanly exit Protected Mode back to Real Mode and invoke DOS INT 21h AH=4Ch!
    mov eax, [esp + 4]          ; Restore client's EAX (AH=4Ch, AL=return_code)
    mov bx, SEL_FLAT_DS32
    mov ds, bx
    mov [ds:0x000FFFF0 + dpmi_exit_ax], ax
    cli
    jmp SEL_HOST_CS16:dpmi_exit_to_rm16

[BITS 16]
dpmi_exit_to_rm16:
    mov ax, SEL_HOST_DS16
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    mov sp, 0xFF00
    mov eax, cr0
    and al, 0xFE
    mov cr0, eax
    jmp HMA_SEG:.back_in_rm
.back_in_rm:
    lidt [cs:rm_idtr]
    mov byte [cs:dpmi_active], 0
    mov word [cs:dpmi_nest_depth], 0

    ; Free all Extended Memory blocks allocated by this DPMI client via INT 31h AX=0501h
    ; so repeated DPMI runs never leak XMS memory!
    mov si, xms_handles
    mov cx, MAX_XMS_HANDLES
.free_dpmi_xms:
    cmp byte [cs:si + 0], 1
    jne .fdx_nx
    cmp byte [cs:si + 2], 1     ; DPMI client ownership tag?
    jne .fdx_nx
    mov byte [cs:si + 0], 2     ; Return to free XMS pool
    mov byte [cs:si + 1], 0
    mov word [cs:si + 2], 0
.fdx_nx:
    add si, 16
    loop .free_dpmi_xms
    call xms_coalesce_free
    call dpmi_reset_pm_vectors

    ; Restore original real-mode environment segment in client's PSP before DOS frees MCBs!
    mov es, [cs:dpmi_client_psp_rm]
    mov ax, [cs:dpmi_saved_env_rm]
    mov [es:0x002C], ax
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ax, LOW_STUB_SEG
    mov ss, ax
    mov sp, 0x05E0
    sti
    mov ax, [cs:dpmi_exit_ax]
    int 0x21                    ; Terminates process cleanly and returns to parent!

; -----------------------------------------------------------------------------
; dpmi_reflect_int_to_rm32:
;   Reflects any software INT or hardware IRQ from 32-bit PM to Real Mode!
;   Handles INT 21h pointer translation for AH=09h, 39h..3Eh, 3Fh, 40h, 41h, 43h
;   when client buffer resides in low 1 MB, AND handles hardware IRQs, INT 10h VESA,
;   INT 16h Keyboard, INT 33h Mouse, INT 67h EMS transparently!
; -----------------------------------------------------------------------------
[BITS 32]
dpmi_reflect_int_to_rm32:
    ; Stack: [ESP+0]=vec, [ESP+4]=EIP, [ESP+8]=CS, [ESP+12]=EFLAGS
    pushad                      ; Pushes EAX, ECX, EDX, EBX, ESP_orig, EBP, ESI, EDI (32 bytes)
    push ds
    push es
    push fs
    push gs                     ; +16 bytes -> vector is at [ESP + 48]

    mov ax, SEL_FLAT_DS32
    mov ds, ax
    mov es, ax

    ; Save current PM SS:ESP onto nesting stack in Extended Memory!
    movzx ebx, word [ds:0x000FFFF0 + dpmi_nest_depth]
    mov edi, [ds:0x000FFFF0 + dpmi_rm_buf_phys]
    ; Save PM SS and ESP at [edi + 0x0C00 + ebx*8]
    mov [ds:edi + 0x0C00 + ebx*8 + 0], esp
    mov [ds:edi + 0x0C00 + ebx*8 + 4], ss
    inc word [ds:0x000FFFF0 + dpmi_nest_depth]

    ; Populate Real-Mode Call Structure at [edi + ebx*64]:
    mov ebp, ebx
    shl ebp, 6
    add ebp, edi
    mov eax, [esp + 16]         ; EDI
    mov [ds:ebp + 0x00], eax
    mov eax, [esp + 20]         ; ESI
    mov [ds:ebp + 0x04], eax
    mov eax, [esp + 24]         ; EBP
    mov [ds:ebp + 0x08], eax
    mov eax, [esp + 32]         ; EBX
    mov [ds:ebp + 0x10], eax
    mov eax, [esp + 36]         ; EDX
    mov [ds:ebp + 0x14], eax
    mov eax, [esp + 40]         ; ECX
    mov [ds:ebp + 0x18], eax
    mov eax, [esp + 44]         ; EAX
    mov [ds:ebp + 0x1C], eax
    mov eax, [esp + 60]         ; Caller EFLAGS
    mov [ds:ebp + 0x20], ax

    ; Convert PM DS & ES bases into Real-Mode segments if < 1 MB!
    movzx eax, word [esp + 12]  ; Saved PM DS
    call dpmi_sel_to_rm_seg32
    mov [ds:ebp + 0x24], ax
    movzx eax, word [esp + 8]   ; Saved PM ES
    call dpmi_sel_to_rm_seg32
    mov [ds:ebp + 0x22], ax
    mov dword [ds:ebp + 0x2E], 0 ; SS:SP = 0 -> use host UMB reflection stack

    mov eax, [esp + 48]         ; Vector number
    mov [ds:0x000FFFF0 + dpmi_cur_rm_vec], al
    mov byte [ds:0x000FFFF0 + dpmi_rm_call_mode], 0

    ; Translate 32-bit flat/PM pointers for INT 21h (including >1 MB XMS bounce for Read/Write/Paths!)
    cmp al, 0x21
    jne .chk_vbe_ptr_xlat
    call dpmi_int21_reflect_with_xlat32
    jmp short .after_rm_exec

.chk_vbe_ptr_xlat:
    cmp al, 0x10
    jne .std_rm_exec
    mov eax, [ds:ebp + 0x1C]
    cmp ah, 0x4F                ; VESA ES:EDI buffer translation for <1 MB 32-bit flat pointers
    jne .std_rm_exec
    mov cx, [esp + 8]
    call dpmi_get_sel_base32
    add ecx, [ds:ebp + 0x00]
    cmp ecx, 0x00100000
    jae .std_rm_exec
    mov eax, ecx
    shr eax, 4
    mov [ds:ebp + 0x22], ax
    and ecx, 0x000F
    mov [ds:ebp + 0x00], ecx
    call dpmi_exec_rm_int_struct32
    mov eax, [esp + 16]         ; Restore caller's 32-bit EDI
    mov [ds:ebp + 0x00], eax
    jmp short .after_rm_exec

.std_rm_exec:
    ; Execute the Real-Mode Interrupt via our shared RM switcher!
    call dpmi_exec_rm_int_struct32

.after_rm_exec:

    ; Copy updated general registers & flags back into saved PM frame (unless Hardware IRQ!)
    movzx eax, byte [ds:0x000FFFF0 + dpmi_cur_rm_vec]
    cmp al, 0x08
    jb .copy_back
    cmp al, 0x0F
    jbe .check_was_hw_irq
    cmp al, 0x70
    jb .copy_back
    cmp al, 0x77
    jbe .skip_reg_overwrite     ; Slave PIC IRQ 8..15 never clobbers interrupted PM regs!
    jmp .copy_back
.check_was_hw_irq:
    ; Software never calls INT 08h..0Fh for return regs in PM; preserve PM regs!
    jmp .skip_reg_overwrite

.copy_back:
    mov eax, [ds:ebp + 0x00]
    mov [esp + 16], eax         ; EDI
    mov eax, [ds:ebp + 0x04]
    mov [esp + 20], eax         ; ESI
    mov eax, [ds:ebp + 0x08]
    mov [esp + 24], eax         ; EBP
    mov eax, [ds:ebp + 0x10]
    mov [esp + 32], eax         ; EBX
    mov eax, [ds:ebp + 0x14]
    mov [esp + 36], eax         ; EDX
    mov eax, [ds:ebp + 0x18]
    mov [esp + 40], eax         ; ECX
    mov eax, [ds:ebp + 0x1C]
    mov [esp + 44], eax         ; EAX
    mov ax,  [ds:ebp + 0x20]
    and ax, 0x0CD5              ; Status flags (CF, PF, AF, ZF, SF, OF, DF)
    and word [esp + 60], ~0x0CD5
    or  [esp + 60], ax

.skip_reg_overwrite:
    dec word [ds:0x000FFFF0 + dpmi_nest_depth]
    pop gs
    pop fs
    pop es
    pop ds
    popad
    add esp, 4                  ; Pop vector number
    iretd

; Converts PM selector EAX to Real-Mode segment AX if its base < 0x100000 (else 0)
dpmi_sel_to_rm_seg32:
    shr eax, 3
    jz .zero
    cmp eax, DPMI_GDT_ENTRIES
    jae .zero
    mov ecx, (0x000FFFF0 + dpmi_gdt)
    movzx edx, word [ds:ecx + eax*8 + 2]
    mov bh, [ds:ecx + eax*8 + 7]
    mov bl, [ds:ecx + eax*8 + 4]
    shl ebx, 16
    or edx, ebx
    cmp edx, 0x00100000
    jae .zero
    shr edx, 4
    mov eax, edx
    ret
.zero:
    xor eax, eax
    ret

; -----------------------------------------------------------------------------
; dpmi_exec_rm_int_struct32:
;   DS = SEL_FLAT_DS32, EBP = physical address of 50-byte DPMI RM Call Struct,
;   [0xFFFF0 + dpmi_cur_rm_vec] = interrupt vector to invoke in Real Mode!
; -----------------------------------------------------------------------------
dpmi_exec_rm_int_struct32:
    pushad
    cli

    ; Switch to Host 32-bit Stack while salvar client PM SS:ESP
    mov [ds:0x000FFFF0 + dpmi_tmp_esp], esp
    mov [ds:0x000FFFF0 + dpmi_tmp_ss], ss
    mov [ds:0x000FFFF0 + dpmi_struct_phys], ebp

    jmp SEL_HOST_CS16:dpmi_do_rm16

[BITS 16]
dpmi_do_rm16:
    mov ax, SEL_HOST_DS16
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    mov sp, dpmi_hma_rm_stack_top

    mov eax, cr0
    and al, 0xFE
    mov cr0, eax
    jmp HMA_SEG:.in_real_mode

.in_real_mode:
    mov ax, HMA_SEG
    mov ds, ax
    lidt [cs:rm_idtr]

    ; Set up dedicated <1MB Real-Mode Stack in [dpmi_rm_stack_seg] (UMB) so BIOS
    ; INT 10h / INT 13h / INT 16h never receives SS=0xFFFF (>1 MB)!
    ; (Bytes 0x0000..0x01FF of dpmi_rm_stack_seg are reserved as 512B DPMI I/O bounce buffer!)
    mov bx, [cs:dpmi_nest_depth]
    shl bx, 7                   ; 128 bytes per nesting level below 0x0600 (0x0200..0x0600)
    mov ax, 0x0600
    sub ax, bx
    cmp ax, 0x0260
    jae .rm_sp_ok
    mov ax, 0x0260
.rm_sp_ok:
    mov ss, [cs:dpmi_rm_stack_seg]
    mov sp, ax

    ; Copy 50-byte call struct from physical [dpmi_struct_phys] into [SS:BP] (<1 MB!)
    sub sp, 64
    mov bp, sp
    push es
    mov esi, [cs:dpmi_struct_phys]
    movzx edi, word [cs:dpmi_rm_stack_seg]
    shl edi, 4
    movzx eax, bp
    add edi, eax
    mov ecx, 50
    call copy_phys_32
    pop es

    ; Store target INT vector or CS:IP far pointer in Low Stub A20-safe <640 KB trampoline
    push es
    mov ax, LOW_STUB_SEG
    mov es, ax
    mov al, [cs:dpmi_cur_rm_vec]
    mov [es:LS_DYN_INT_VEC], al
    mov eax, [ss:bp + 0x2A]     ; struct IP (+2A) and CS (+2C)
    mov [es:LS_DRV_CALL_PTR], eax
    pop es

    ; Switch to caller-provided RM SS:SP if non-zero (per DPMI 0.9 0300h/0301h/0302h spec!)
    mov [cs:dpmi_saved_host_ss], ss
    mov [cs:dpmi_saved_host_sp], bp
    mov ax, [ss:bp + 0x2E]
    or  ax, [ss:bp + 0x30]
    jz .load_rm_regs
    mov ss, [ss:bp + 0x30]
    mov sp, [ss:bp + 0x2E]

.load_rm_regs:
    ; Load all registers from [dpmi_saved_host_ss : dpmi_saved_host_sp] call struct
    mov fs, [cs:dpmi_saved_host_ss]
    mov bx, [cs:dpmi_saved_host_sp]
    mov ax, [fs:bx + 0x22]
    mov es, ax
    mov ax, [fs:bx + 0x24]
    mov ds, ax
    mov gs, [fs:bx + 0x28]
    mov edi, [fs:bx + 0x00]
    mov esi, [fs:bx + 0x04]
    mov edx, [fs:bx + 0x14]
    mov ecx, [fs:bx + 0x18]
    mov eax, [fs:bx + 0x1C]
    push word [fs:bx + 0x20]
    mov ebp, [fs:bx + 0x08]
    push dword [fs:bx + 0x10]   ; EBX
    mov fs, [fs:bx + 0x26]
    pop ebx
    popfw

    cmp byte [cs:dpmi_rm_call_mode], 1
    je .do_far_call
    ja .do_iret_call
    call LOW_STUB_SEG:LS_CALL_DYN_INT
    jmp short .save_rm_regs
.do_far_call:
    call LOW_STUB_SEG:LS_CALL_FAR_DRV
    jmp short .save_rm_regs
.do_iret_call:
    call LOW_STUB_SEG:LS_CALL_FAR_IRET

.save_rm_regs:
    ; Switch back to host UMB stack frame & save returned registers cleanly
    pushf
    cli
    mov [cs:dpmi_ret_eax], eax
    mov [cs:dpmi_ret_ebx], ebx
    pop word [cs:dpmi_ret_fl]
    mov ss, [cs:dpmi_saved_host_ss]
    mov bp, [cs:dpmi_saved_host_sp]
    mov sp, bp
    mov [ss:bp + 0x00], edi
    mov [ss:bp + 0x04], esi
    mov [ss:bp + 0x08], ebp
    mov eax, [cs:dpmi_ret_ebx]
    mov [ss:bp + 0x10], eax
    mov [ss:bp + 0x14], edx
    mov [ss:bp + 0x18], ecx
    mov eax, [cs:dpmi_ret_eax]
    mov [ss:bp + 0x1C], eax
    mov ax, [cs:dpmi_ret_fl]
    mov [ss:bp + 0x20], ax
    mov [ss:bp + 0x22], es
    mov [ss:bp + 0x24], ds
    mov [ss:bp + 0x26], fs
    mov [ss:bp + 0x28], gs

    ; Copy updated 50-byte struct from [SS:BP] (<1 MB) back to physical [dpmi_struct_phys]
    movzx esi, word [cs:dpmi_rm_stack_seg]
    shl esi, 4
    movzx eax, bp
    add esi, eax
    mov edi, [cs:dpmi_struct_phys]
    mov ecx, 50
    call copy_phys_32
    add sp, 64

    ; Ensure A20 enabled (guarding 0xFF floating Port 0x92!) & re-enter 32-bit Protected Mode!
    in al, 0x92
    cmp al, 0xFF
    jne .p92_rm_ok
    xor al, al
.p92_rm_ok:
    or al, 2
    and al, 0xFE
    out 0x92, al

    lgdt [cs:dpmi_gdtr]
    lidt [cs:dpmi_idtr]
    mov eax, cr0
    or al, 1
    mov cr0, eax
    jmp dword SEL_FLAT_CS32:(0x000FFFF0 + dpmi_back_in_pm32)

[BITS 32]
dpmi_back_in_pm32:
    mov ax, SEL_FLAT_DS32
    mov ds, ax
    mov es, ax
    xor ax, ax
    mov fs, ax
    mov gs, ax
    mov ss, [ds:0x000FFFF0 + dpmi_tmp_ss]
    mov esp, [ds:0x000FFFF0 + dpmi_tmp_esp]
    popad
    ret

; =============================================================================
; INT 31h DPMI 0.9 Service Handler (32-bit Protected Mode)
; Returns CF=0 on success, CF=1 on failure (with DPMI error code in AX)
; =============================================================================
dpmi_int31_handler32:
    push ds
    push edx
    mov dx, SEL_FLAT_DS32
    mov ds, dx
    pop edx

    cmp ax, 0x0000
    je .alloc_ldt
    cmp ax, 0x0001
    je .free_ldt
    cmp ax, 0x0002
    je .seg_to_desc
    cmp ax, 0x0003
    je .get_inc
    cmp ax, 0x0006
    je .get_base
    cmp ax, 0x0007
    je .set_base
    cmp ax, 0x0008
    je .set_limit
    cmp ax, 0x0009
    je .set_rights
    cmp ax, 0x000A
    je .create_alias
    cmp ax, 0x000B
    je .get_desc
    cmp ax, 0x000C
    je .set_desc
    cmp ax, 0x0100
    je near .alloc_dos
    cmp ax, 0x0101
    je near .free_dos
    cmp ax, 0x0102
    je near .resize_dos
    cmp ax, 0x0200
    je near .get_rm_vec
    cmp ax, 0x0201
    je near .set_rm_vec
    cmp ax, 0x0202
    je near .get_exc_vec
    cmp ax, 0x0203
    je near .set_exc_vec
    cmp ax, 0x0204
    je near .get_pm_vec
    cmp ax, 0x0205
    je near .set_pm_vec
    cmp ax, 0x0300
    je near .sim_rm_int
    cmp ax, 0x0301
    je near .call_rm_far
    cmp ax, 0x0302
    je near .call_rm_iret
    cmp ax, 0x0400
    je near .get_ver
    cmp ax, 0x0500
    je near .free_mem_info
    cmp ax, 0x0501
    je near .alloc_mem
    cmp ax, 0x0502
    je near .free_mem
    cmp ax, 0x0503
    je near .resize_mem
    cmp ax, 0x0600
    je .ok_noop
    cmp ax, 0x0601
    je .ok_noop
    cmp ax, 0x0702
    je .ok_noop
    cmp ax, 0x0703
    je .ok_noop
    cmp ax, 0x0800
    je .map_phys
    cmp ax, 0x0801
    je .ok_noop
    cmp ax, 0x0900
    je .vint_dis
    cmp ax, 0x0901
    je .vint_en
    cmp ax, 0x0902
    je .vint_get

    mov ax, 0x8001              ; Unsupported DPMI function
    pop ds
    stc
    ret

.ok_noop:
    pop ds
    clc
    ret

.get_inc:
    mov ax, 8
    pop ds
    clc
    ret

; --- 0000h: Allocate CX contiguous descriptors -> AX = base selector ---
.alloc_ldt:
    push ebx
    push ecx
    push esi
    push edi
    movzx ecx, cx
    test ecx, ecx
    jz .err_8021
    mov esi, DPMI_FIRST_USER_IDX
.find_run:
    mov eax, esi
    add eax, ecx
    cmp eax, DPMI_GDT_ENTRIES
    ja .err_8011
    xor edi, edi
.chk_run:
    cmp byte [ds:0x000FFFF0 + dpmi_desc_used + esi + edi], 0
    jne .next_run
    inc edi
    cmp edi, ecx
    jb .chk_run
    ; Mark allocated & initialize as Present R/W Data, base=0, limit=0
    xor edi, edi
.init_run:
    mov byte [ds:0x000FFFF0 + dpmi_desc_used + esi + edi], 1
    lea ebx, [esi + edi]
    shl ebx, 3
    mov dword [ds:0x000FFFF0 + dpmi_gdt + ebx + 0], 0x00000000
    mov dword [ds:0x000FFFF0 + dpmi_gdt + ebx + 4], 0x00009200
    inc edi
    cmp edi, ecx
    jb .init_run
    mov eax, esi
    shl eax, 3
    pop edi
    pop esi
    pop ecx
    pop ebx
    pop ds
    clc
    ret
.next_run:
    inc esi
    jmp .find_run
.err_8011:
    pop edi
    pop esi
    pop ecx
    pop ebx
    mov ax, 0x8011
    pop ds
    stc
    ret
.err_8021:
    pop edi
    pop esi
    pop ecx
    pop ebx
    mov ax, 0x8021
    pop ds
    stc
    ret

; --- 0001h: Free descriptor BX ---
.free_ldt:
    push ebx
    movzx ebx, bx
    shr ebx, 3
    cmp ebx, DPMI_FIRST_USER_IDX
    jb .bad_sel_b
    cmp ebx, DPMI_GDT_ENTRIES
    jae .bad_sel_b
    mov byte [ds:0x000FFFF0 + dpmi_desc_used + ebx], 0
    shl ebx, 3
    mov dword [ds:0x000FFFF0 + dpmi_gdt + ebx + 0], 0
    mov dword [ds:0x000FFFF0 + dpmi_gdt + ebx + 4], 0
    pop ebx
    pop ds
    clc
    ret
.bad_sel_b:
    pop ebx
    mov ax, 0x8022
    pop ds
    stc
    ret

; --- 0002h: Segment to Descriptor (BX = real-mode seg -> AX = selector) ---
.seg_to_desc:
    push ebx
    push ecx
    push edx
    movzx edx, bx
    shl edx, 4
    ; Check if a data descriptor already maps this exact 64K base
    mov ebx, DPMI_FIRST_USER_IDX
.s2d_chk:
    cmp ebx, DPMI_GDT_ENTRIES
    jae .s2d_new
    cmp byte [ds:0x000FFFF0 + dpmi_desc_used + ebx], 0
    je .s2d_nx
    movzx eax, word [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 2]
    mov ch, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 7]
    mov cl, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 4]
    shl ecx, 16
    or eax, ecx
    cmp eax, edx
    jne .s2d_nx
    mov al, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 5]
    cmp al, 0x92
    je .s2d_hit
.s2d_nx:
    inc ebx
    jmp .s2d_chk
.s2d_hit:
    mov eax, ebx
    shl eax, 3
    pop edx
    pop ecx
    pop ebx
    pop ds
    clc
    ret
.s2d_new:
    mov ebx, DPMI_FIRST_USER_IDX
.s2d_alloc:
    cmp ebx, DPMI_GDT_ENTRIES
    jae .s2d_fail
    cmp byte [ds:0x000FFFF0 + dpmi_desc_used + ebx], 0
    je .s2d_fill
    inc ebx
    jmp .s2d_alloc
.s2d_fill:
    mov byte [ds:0x000FFFF0 + dpmi_desc_used + ebx], 1
    mov word [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 0], 0xFFFF
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 2], dx
    shr edx, 16
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 4], dl
    mov byte [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 5], 0x92
    mov byte [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 6], 0x00
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 7], dh
    mov eax, ebx
    shl eax, 3
    pop edx
    pop ecx
    pop ebx
    pop ds
    clc
    ret
.s2d_fail:
    pop edx
    pop ecx
    pop ebx
    mov ax, 0x8011
    pop ds
    stc
    ret

; --- 0006h: Get Segment Base Address (BX -> CX:DX) ---
.get_base:
    push ebx
    movzx ebx, bx
    shr ebx, 3
    cmp ebx, DPMI_GDT_ENTRIES
    jae .bad_sel_b
    mov dx, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 2]
    mov cl, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 4]
    mov ch, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 7]
    pop ebx
    pop ds
    clc
    ret

; --- 0007h: Set Segment Base Address (BX, CX:DX) ---
.set_base:
    push ebx
    movzx ebx, bx
    shr ebx, 3
    cmp ebx, DPMI_FIRST_USER_IDX
    jb .bad_sel_b
    cmp ebx, DPMI_GDT_ENTRIES
    jae .bad_sel_b
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 2], dx
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 4], cl
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 7], ch
    pop ebx
    pop ds
    clc
    ret

; --- 0008h: Set Segment Limit (BX, CX:DX) ---
.set_limit:
    push ebx
    push eax
    push ecx
    push edx
    movzx ebx, bx
    shr ebx, 3
    cmp ebx, DPMI_FIRST_USER_IDX
    jb .lim_err
    cmp ebx, DPMI_GDT_ENTRIES
    jae .lim_err
    shl ecx, 16
    mov cx, dx                  ; ECX = 32-bit byte limit
    mov al, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 6]
    and al, 0x70                ; Preserve D/B bit (bit 6), clear G & limit[19:16]
    cmp ecx, 0x000FFFFF
    jbe .byte_gran
    shr ecx, 12                 ; 4 KB page granularity
    or al, 0x80
.byte_gran:
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 0], cx
    shr ecx, 16
    and cl, 0x0F
    or al, cl
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 6], al
    pop edx
    pop ecx
    pop eax
    pop ebx
    pop ds
    clc
    ret
.lim_err:
    pop edx
    pop ecx
    pop eax
    pop ebx
    mov ax, 0x8022
    pop ds
    stc
    ret

; --- 0009h: Set Descriptor Access Rights (BX, CX: CL=access, CH=ext flags) ---
.set_rights:
    push ebx
    push eax
    movzx ebx, bx
    shr ebx, 3
    cmp ebx, DPMI_FIRST_USER_IDX
    jb .sr_err
    cmp ebx, DPMI_GDT_ENTRIES
    jae .sr_err
    mov al, cl
    and al, 0x9F                ; Ring-0 flat execution (DPL=0 so client CS/DS match Ring 0!)
    or al, 0x90
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 5], al
    mov al, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 6]
    and al, 0x8F                ; Preserve existing G=1 (page gran set by 0008h) & limit[19:16]!
    and ch, 0xF0
    or al, ch
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 6], al
    pop eax
    pop ebx
    pop ds
    clc
    ret
.sr_err:
    pop eax
    pop ebx
    mov ax, 0x8022
    pop ds
    stc
    ret

; --- 000Ah: Create Alias Data Descriptor for Code Selector BX -> AX ---
.create_alias:
    push ebx
    push ecx
    movzx ebx, bx
    shr ebx, 3
    cmp ebx, DPMI_FIRST_USER_IDX
    jb .ca_err
    cmp ebx, DPMI_GDT_ENTRIES
    jae .ca_err
    mov ecx, DPMI_FIRST_USER_IDX
.ca_fnd:
    cmp ecx, DPMI_GDT_ENTRIES
    jae .ca_full
    cmp byte [ds:0x000FFFF0 + dpmi_desc_used + ecx], 0
    je .ca_got
    inc ecx
    jmp .ca_fnd
.ca_got:
    mov byte [ds:0x000FFFF0 + dpmi_desc_used + ecx], 1
    mov eax, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 0]
    mov [ds:0x000FFFF0 + dpmi_gdt + ecx*8 + 0], eax
    mov eax, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 4]
    mov [ds:0x000FFFF0 + dpmi_gdt + ecx*8 + 4], eax
    mov byte [ds:0x000FFFF0 + dpmi_gdt + ecx*8 + 5], 0x92
    mov eax, ecx
    shl eax, 3
    pop ecx
    pop ebx
    pop ds
    clc
    ret
.ca_err:
    pop ecx
    pop ebx
    mov ax, 0x8022
    pop ds
    stc
    ret
.ca_full:
    pop ecx
    pop ebx
    mov ax, 0x8011
    pop ds
    stc
    ret

; --- 000Bh / 000Ch: Get / Set 8-byte Descriptor (BX, ES:EDI) ---
.get_desc:
    push ebx
    push eax
    push ecx
    movzx ebx, bx
    shr ebx, 3
    cmp ebx, DPMI_GDT_ENTRIES
    jae .gd_err
    mov cx, es
    call dpmi_get_sel_base32    ; ECX = base of ES
    add ecx, edi
    mov eax, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 0]
    mov [ds:ecx + 0], eax
    mov eax, [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 4]
    mov [ds:ecx + 4], eax
    pop ecx
    pop eax
    pop ebx
    pop ds
    clc
    ret
.gd_err:
    pop ecx
    pop eax
    pop ebx
    mov ax, 0x8022
    pop ds
    stc
    ret

.set_desc:
    push ebx
    push eax
    push ecx
    movzx ebx, bx
    shr ebx, 3
    cmp ebx, DPMI_FIRST_USER_IDX
    jb .gd_err
    cmp ebx, DPMI_GDT_ENTRIES
    jae .gd_err
    mov cx, es
    call dpmi_get_sel_base32
    add ecx, edi
    mov eax, [ds:ecx + 0]
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 0], eax
    mov eax, [ds:ecx + 4]
    and ah, 0x9F                ; Keep Ring 0 DPL
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 4], eax
    pop ecx
    pop eax
    pop ebx
    pop ds
    clc
    ret

; --- 0100h / 0101h: Allocate / Free DOS Memory Block via RM INT 21h 48h/49h ---
.alloc_dos:
    push ecx
    push ebp
    mov ebp, [ds:0x000FFFF0 + dpmi_rm_buf_phys]
    add ebp, 0x0A00             ; Dedicated scratch struct
    mov dword [ds:ebp + 0x1C], 0x00004800
    movzx edx, bx
    mov [ds:ebp + 0x10], edx
    mov word [ds:ebp + 0x20], 0
    mov byte [ds:0x000FFFF0 + dpmi_cur_rm_vec], 0x21
    mov byte [ds:0x000FFFF0 + dpmi_rm_call_mode], 0
    mov dword [ds:ebp + 0x2E], 0
    call dpmi_exec_rm_int_struct32
    test byte [ds:ebp + 0x20], 1
    jnz .dos_alloc_fail
    push word [ds:ebp + 0x1C]   ; Save RM seg
    ; Allocate descriptor for RM segment [ebp + 0x1C]
    movzx edx, word [ds:ebp + 0x1C]
    shl edx, 4
    mov ecx, DPMI_FIRST_USER_IDX
.da_f:
    cmp ecx, DPMI_GDT_ENTRIES
    jae .da_no_sel
    cmp byte [ds:0x000FFFF0 + dpmi_desc_used + ecx], 0
    je .da_ok
    inc ecx
    jmp .da_f
.da_ok:
    mov byte [ds:0x000FFFF0 + dpmi_desc_used + ecx], 1
    mov word [ds:0x000FFFF0 + dpmi_gdt + ecx*8 + 0], 0xFFFF
    mov [ds:0x000FFFF0 + dpmi_gdt + ecx*8 + 2], dx
    shr edx, 16
    mov [ds:0x000FFFF0 + dpmi_gdt + ecx*8 + 4], dl
    mov byte [ds:0x000FFFF0 + dpmi_gdt + ecx*8 + 5], 0x92
    mov byte [ds:0x000FFFF0 + dpmi_gdt + ecx*8 + 6], 0x00
    mov [ds:0x000FFFF0 + dpmi_gdt + ecx*8 + 7], dh
    mov edx, ecx
    shl edx, 3                  ; DX = PM selector
    pop ax                      ; AX = RM segment
    pop ebp
    pop ecx
    pop ds
    clc
    ret
.da_no_sel:
    ; Free RM block if GDT descriptors were exhausted!
    pop ax
    mov [ds:ebp + 0x22], ax
    mov dword [ds:ebp + 0x1C], 0x00004900
    mov word [ds:ebp + 0x20], 0
    mov byte [ds:0x000FFFF0 + dpmi_cur_rm_vec], 0x21
    mov byte [ds:0x000FFFF0 + dpmi_rm_call_mode], 0
    call dpmi_exec_rm_int_struct32
    pop ebp
    pop ecx
    mov ax, 0x8011
    pop ds
    stc
    ret
.dos_alloc_fail:
    mov ax, [ds:ebp + 0x1C]
    mov bx, [ds:ebp + 0x10]
    pop ebp
    pop ecx
    pop ds
    stc
    ret

.free_dos:
    ; DX = PM selector of DOS block
    push ebx
    push ecx
    push ebp
    mov cx, dx
    call dpmi_get_sel_base32    ; ECX = physical base
    shr ecx, 4                  ; RM segment
    mov ebp, [ds:0x000FFFF0 + dpmi_rm_buf_phys]
    add ebp, 0x0A00
    mov dword [ds:ebp + 0x1C], 0x00004900
    mov [ds:ebp + 0x22], cx     ; ES = RM segment
    mov word [ds:ebp + 0x20], 0
    mov dword [ds:ebp + 0x2E], 0
    mov byte [ds:0x000FFFF0 + dpmi_cur_rm_vec], 0x21
    mov byte [ds:0x000FFFF0 + dpmi_rm_call_mode], 0
    call dpmi_exec_rm_int_struct32
    test byte [ds:ebp + 0x20], 1
    jnz .fd_err
    movzx ebx, dx
    shr ebx, 3
    cmp ebx, DPMI_FIRST_USER_IDX
    jb .fd_out
    cmp ebx, DPMI_GDT_ENTRIES
    jae .fd_out
    mov byte [ds:0x000FFFF0 + dpmi_desc_used + ebx], 0
    mov dword [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 0], 0
    mov dword [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 4], 0
.fd_out:
    pop ebp
    pop ecx
    pop ebx
    pop ds
    clc
    ret
.fd_err:
    mov ax, [ds:ebp + 0x1C]
    pop ebp
    pop ecx
    pop ebx
    pop ds
    stc
    ret

; --- 0102h: Resize DOS Memory Block (BX = new paras, DX = selector) ---
.resize_dos:
    push ecx
    push ebp
    mov cx, dx
    call dpmi_get_sel_base32
    shr ecx, 4
    mov ebp, [ds:0x000FFFF0 + dpmi_rm_buf_phys]
    add ebp, 0x0A00
    mov dword [ds:ebp + 0x1C], 0x00004A00
    movzx eax, bx
    mov [ds:ebp + 0x10], eax    ; BX = new paras
    mov [ds:ebp + 0x22], cx     ; ES = RM segment
    mov word [ds:ebp + 0x20], 0
    mov dword [ds:ebp + 0x2E], 0
    mov byte [ds:0x000FFFF0 + dpmi_cur_rm_vec], 0x21
    mov byte [ds:0x000FFFF0 + dpmi_rm_call_mode], 0
    call dpmi_exec_rm_int_struct32
    test byte [ds:ebp + 0x20], 1
    jnz .dos_alloc_fail
    ; Update descriptor limit for DX
    push ebx
    movzx ecx, bx
    shl ecx, 4
    jz .rd_zero_lim
    dec ecx
.rd_zero_lim:
    movzx ebx, dx
    shr ebx, 3
    cmp ebx, DPMI_FIRST_USER_IDX
    jb .rd_done
    cmp ebx, DPMI_GDT_ENTRIES
    jae .rd_done
    xor al, al
    cmp ecx, 0x000FFFFF
    jbe .rd_bgran
    shr ecx, 12
    mov al, 0x80
.rd_bgran:
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 0], cx
    shr ecx, 16
    and cl, 0x0F
    or al, cl
    mov [ds:0x000FFFF0 + dpmi_gdt + ebx*8 + 6], al
.rd_done:
    pop ebx
    pop ebp
    pop ecx
    pop ds
    clc
    ret

; --- 0200h / 0201h: Get / Set Real-Mode Interrupt Vector (BL -> CX:DX) ---
.get_rm_vec:
    push ebx
    movzx ebx, bl
    mov dx, [ds:ebx*4 + 0]
    mov cx, [ds:ebx*4 + 2]
    pop ebx
    pop ds
    clc
    ret

.set_rm_vec:
    push ebx
    movzx ebx, bl
    mov [ds:ebx*4 + 0], dx
    mov [ds:ebx*4 + 2], cx
    pop ebx
    pop ds
    clc
    ret

; --- 0202h..0205h: Get / Set Exception (00h..1Fh) & PM Interrupt (00h..FFh) Vectors ---
.get_exc_vec:
    cmp bl, 32
    jae .exc_bad_vec
    push ebx
    push eax
    movzx ebx, bl
    mov eax, [ds:0x000FFFF0 + dpmi_idtr_base]
    mov edx, [ds:eax + 0x2000 + ebx*8 + 0]
    mov cx,  [ds:eax + 0x2000 + ebx*8 + 4]
    pop eax
    pop ebx
    pop ds
    clc
    ret
.exc_bad_vec:
    mov ax, 0x8021
    pop ds
    stc
    ret

.set_exc_vec:
    cmp bl, 32
    jae .exc_bad_vec
    push ebx
    push eax
    movzx ebx, bl
    mov eax, [ds:0x000FFFF0 + dpmi_idtr_base]
    mov [ds:eax + 0x2000 + ebx*8 + 0], edx
    mov [ds:eax + 0x2000 + ebx*8 + 4], cx
    pop eax
    pop ebx
    pop ds
    clc
    ret

.get_pm_vec:
    push ebx
    push eax
    movzx ebx, bl
    mov eax, [ds:0x000FFFF0 + dpmi_idtr_base]
    mov edx, [ds:eax + 0x0800 + ebx*8 + 0]
    mov cx,  [ds:eax + 0x0800 + ebx*8 + 4]
    pop eax
    pop ebx
    pop ds
    clc
    ret

.set_pm_vec:
    push ebx
    push eax
    movzx ebx, bl
    mov eax, [ds:0x000FFFF0 + dpmi_idtr_base]
    mov [ds:eax + 0x0800 + ebx*8 + 0], edx
    mov [ds:eax + 0x0800 + ebx*8 + 4], cx
    pop eax
    pop ebx
    pop ds
    clc
    ret

; --- 0300h..0302h: Simulate Real-Mode Interrupt / Far Call / IRET Call ---
.sim_rm_int:
    mov byte [ds:0x000FFFF0 + dpmi_rm_call_mode], 0
    mov [ds:0x000FFFF0 + dpmi_cur_rm_vec], bl
    jmp short .exec_caller_rm_struct
.call_rm_far:
    mov byte [ds:0x000FFFF0 + dpmi_rm_call_mode], 1
    jmp short .exec_caller_rm_struct
.call_rm_iret:
    mov byte [ds:0x000FFFF0 + dpmi_rm_call_mode], 2
.exec_caller_rm_struct:
    push ecx
    push ebp
    mov cx, es
    call dpmi_get_sel_base32
    lea ebp, [ecx + edi]        ; EBP = 32-bit linear/physical addr of caller's RM struct!
    call dpmi_exec_rm_int_struct32
    pop ebp
    pop ecx
    pop ds
    clc
    ret

; --- 0400h: Get DPMI Version ---
.get_ver:
    mov ax, 0x005A              ; DPMI v0.90 (AH=0, AL=90)
    mov bx, 0x0001              ; Bit 0: 32-bit DPMI host (non-V86, direct physical DMA!)
    mov cl, 0x04                ; 80486+ CPU
    mov dx, 0x0870              ; Master PIC=08h, Slave PIC=70h
    pop ds
    clc
    ret

; --- 0500h: Get Free Extended Memory Information (ES:EDI -> 48-byte buffer) ---
.free_mem_info:
    push eax
    push ecx
    push edx
    push edi
    mov cx, es
    call dpmi_get_sel_base32
    add edi, ecx
    ; Query our XMS pool free bytes directly!
    xor eax, eax                ; largest KB
    xor edx, edx                ; total KB
    xor ecx, ecx
.fm_lp:
    cmp byte [ds:0x000FFFF0 + xms_handles + ecx], 2
    jne .fm_nx
    add edx, [ds:0x000FFFF0 + xms_handles + ecx + 8]
    cmp [ds:0x000FFFF0 + xms_handles + ecx + 8], eax
    jbe .fm_nx
    mov eax, [ds:0x000FFFF0 + xms_handles + ecx + 8]
.fm_nx:
    add ecx, 16
    cmp ecx, (MAX_XMS_HANDLES * 16)
    jb .fm_lp
    shl eax, 10                 ; Largest free block in bytes
    mov [ds:edi + 0x00], eax
    shr eax, 12                 ; Pages
    mov [ds:edi + 0x04], eax
    mov [ds:edi + 0x08], eax
    shl edx, 10
    shr edx, 12
    mov [ds:edi + 0x0C], edx
    mov ecx, 8
.fm_ff:
    mov dword [ds:edi + 0x10 + ecx*4 - 4], 0xFFFFFFFF
    loop .fm_ff
    pop edi
    pop edx
    pop ecx
    pop eax
    pop ds
    clc
    ret

; --- 0501h / 0502h: Allocate / Free Extended Memory Block ---
; In: BX:CX = size in bytes -> Out: BX:CX = 32-bit linear address, SI:DI = handle
.alloc_mem:
    push eax
    push edx
    push ebp
    mov ax, bx
    shl eax, 16
    mov ax, cx                  ; EAX = byte size
    add eax, 1023
    shr eax, 10                 ; EAX = size in KB
    jz .am_err

    ; Allocate directly from XMS pool table in HMA
    xor ecx, ecx
.am_fnd:
    cmp ecx, (MAX_XMS_HANDLES * 16)
    jae .am_err
    cmp byte [ds:0x000FFFF0 + xms_handles + ecx], 2
    jne .am_nx
    cmp [ds:0x000FFFF0 + xms_handles + ecx + 8], eax
    jae .am_got
.am_nx:
    add ecx, 16
    jmp .am_fnd

.am_got:
    mov edx, [ds:0x000FFFF0 + xms_handles + ecx + 8]
    cmp edx, eax
    je .am_exact
    ; Find empty slot to split remainder
    xor ebp, ebp
.am_emp:
    cmp ebp, (MAX_XMS_HANDLES * 16)
    jae .am_err
    cmp byte [ds:0x000FFFF0 + xms_handles + ebp], 0
    je .am_split
    add ebp, 16
    jmp .am_emp
.am_split:
    sub edx, eax
    mov ebx, [ds:0x000FFFF0 + xms_handles + ecx + 4]
    add ebx, eax
    mov byte [ds:0x000FFFF0 + xms_handles + ebp + 0], 2
    mov byte [ds:0x000FFFF0 + xms_handles + ebp + 1], 0
    mov word [ds:0x000FFFF0 + xms_handles + ebp + 2], 0
    mov [ds:0x000FFFF0 + xms_handles + ebp + 4], ebx
    mov [ds:0x000FFFF0 + xms_handles + ebp + 8], edx
    mov [ds:0x000FFFF0 + xms_handles + ecx + 8], eax
.am_exact:
    mov byte [ds:0x000FFFF0 + xms_handles + ecx + 0], 1
    mov byte [ds:0x000FFFF0 + xms_handles + ecx + 1], 1
    mov word [ds:0x000FFFF0 + xms_handles + ecx + 2], 1 ; Tag as DPMI-owned for auto-cleanup on exit!
    mov eax, [ds:0x000FFFF0 + xms_handles + ecx + 4]
    shl eax, 10                 ; Linear = Physical byte address!
    shr ecx, 4
    inc ecx                     ; 1-based handle in SI:DI
    xor esi, esi
    mov edi, ecx
    pop ebp
    pop edx
    mov cx, ax
    shr eax, 16
    mov bx, ax
    pop eax
    pop ds
    clc
    ret
.am_err:
    pop ebp
    pop edx
    pop eax
    mov ax, 0x8012
    pop ds
    stc
    ret

.free_mem:
    ; SI:DI = handle (1..MAX_XMS_HANDLES)
    test si, si
    jnz .fm_bad_no_pop
    push ecx
    movzx ecx, di
    dec ecx
    cmp ecx, MAX_XMS_HANDLES
    jae .fm_bad
    shl ecx, 4
    cmp byte [ds:0x000FFFF0 + xms_handles + ecx], 1
    jne .fm_bad
    mov byte [ds:0x000FFFF0 + xms_handles + ecx + 0], 2
    mov byte [ds:0x000FFFF0 + xms_handles + ecx + 1], 0
    mov word [ds:0x000FFFF0 + xms_handles + ecx + 2], 0
    call dpmi_coalesce_xms32
    pop ecx
    pop ds
    clc
    ret
.fm_bad:
    pop ecx
.fm_bad_no_pop:
    mov ax, 0x8023
    pop ds
    stc
    ret

; --- 0503h: Resize Extended Memory Block (BX:CX = new bytes, SI:DI = handle) ---
.resize_mem:
    test si, si
    jnz .fm_bad_no_pop
    push eax
    push edx
    push ebp
    mov ax, bx
    shl eax, 16
    mov ax, cx                  ; EAX = requested byte size
    add eax, 1023
    shr eax, 10                 ; EAX = new size in KB
    jz .rm_val_err

    movzx ecx, di
    dec ecx
    cmp ecx, MAX_XMS_HANDLES
    jae .rm_hdl_err
    shl ecx, 4
    cmp byte [ds:0x000FFFF0 + xms_handles + ecx], 1
    jne .rm_hdl_err

    call dpmi_coalesce_xms32
    mov edx, [ds:0x000FFFF0 + xms_handles + ecx + 8] ; Old size KB
    cmp eax, edx
    je .rm_same
    ja .rm_grow

    ; Shrink in place: split surplus into free block if empty slot exists
    sub edx, eax
    xor ebp, ebp
.rm_sh_emp:
    cmp ebp, (MAX_XMS_HANDLES * 16)
    jae .rm_same
    cmp byte [ds:0x000FFFF0 + xms_handles + ebp], 0
    je .rm_sh_split
    add ebp, 16
    jmp .rm_sh_emp
.rm_sh_split:
    mov ebx, [ds:0x000FFFF0 + xms_handles + ecx + 4]
    add ebx, eax
    mov byte [ds:0x000FFFF0 + xms_handles + ebp + 0], 2
    mov byte [ds:0x000FFFF0 + xms_handles + ebp + 1], 0
    mov word [ds:0x000FFFF0 + xms_handles + ebp + 2], 0
    mov [ds:0x000FFFF0 + xms_handles + ebp + 4], ebx
    mov [ds:0x000FFFF0 + xms_handles + ebp + 8], edx
    mov [ds:0x000FFFF0 + xms_handles + ecx + 8], eax
    call dpmi_coalesce_xms32
    jmp .rm_same

.rm_grow:
    ; Allocate a new block of EAX KB, copy old bytes, free old block!
    push ecx                    ; Save old slot offset
    push eax                    ; Save new KB
    xor ebp, ebp
.rm_fnd:
    cmp ebp, (MAX_XMS_HANDLES * 16)
    jae .rm_oom_pop2
    cmp byte [ds:0x000FFFF0 + xms_handles + ebp], 2
    jne .rm_fnd_nx
    cmp [ds:0x000FFFF0 + xms_handles + ebp + 8], eax
    jae .rm_fnd_ok
.rm_fnd_nx:
    add ebp, 16
    jmp .rm_fnd
.rm_fnd_ok:
    mov edx, [ds:0x000FFFF0 + xms_handles + ebp + 8]
    cmp edx, eax
    je .rm_g_exact
    xor ebx, ebx
.rm_g_emp:
    cmp ebx, (MAX_XMS_HANDLES * 16)
    jae .rm_oom_pop2
    cmp byte [ds:0x000FFFF0 + xms_handles + ebx], 0
    je .rm_g_split
    add ebx, 16
    jmp .rm_g_emp
.rm_g_split:
    sub edx, eax
    mov ecx, [ds:0x000FFFF0 + xms_handles + ebp + 4]
    add ecx, eax
    mov byte [ds:0x000FFFF0 + xms_handles + ebx + 0], 2
    mov byte [ds:0x000FFFF0 + xms_handles + ebx + 1], 0
    mov word [ds:0x000FFFF0 + xms_handles + ebx + 2], 0
    mov [ds:0x000FFFF0 + xms_handles + ebx + 4], ecx
    mov [ds:0x000FFFF0 + xms_handles + ebx + 8], edx
    mov [ds:0x000FFFF0 + xms_handles + ebp + 8], eax
.rm_g_exact:
    mov byte [ds:0x000FFFF0 + xms_handles + ebp + 0], 1
    mov byte [ds:0x000FFFF0 + xms_handles + ebp + 1], 1
    mov word [ds:0x000FFFF0 + xms_handles + ebp + 2], 1
    pop eax                     ; New KB
    pop ecx                     ; Old slot offset

    ; Copy old_kb * 1024 bytes from old base to new base (32-bit flat ES=DS=SEL_FLAT_DS32!)
    push es
    push esi
    push edi
    mov bx, ds
    mov es, bx
    mov esi, [ds:0x000FFFF0 + xms_handles + ecx + 4]
    shl esi, 10
    mov edi, [ds:0x000FFFF0 + xms_handles + ebp + 4]
    shl edi, 10
    mov edx, [ds:0x000FFFF0 + xms_handles + ecx + 8]
    shl edx, 8                  ; KB * 256 dwords = KB * 1024 bytes
    push ecx
    mov ecx, edx
    cld
    rep movsd
    pop ecx
    pop edi
    pop esi
    pop es

    ; Free old slot ECX and coalesce; return new handle EBP
    mov byte [ds:0x000FFFF0 + xms_handles + ecx + 0], 2
    mov byte [ds:0x000FFFF0 + xms_handles + ecx + 1], 0
    mov word [ds:0x000FFFF0 + xms_handles + ecx + 2], 0
    mov ecx, ebp
    call dpmi_coalesce_xms32

.rm_same:
    mov eax, [ds:0x000FFFF0 + xms_handles + ecx + 4]
    shl eax, 10
    shr ecx, 4
    inc ecx
    xor esi, esi
    mov edi, ecx
    pop ebp
    pop edx
    mov cx, ax
    shr eax, 16
    mov bx, ax
    pop eax
    pop ds
    clc
    ret

.rm_oom_pop2:
    pop eax
    pop ecx
    jmp .am_err
.rm_val_err:
    pop ebp
    pop edx
    pop eax
    mov ax, 0x8021
    pop ds
    stc
    ret
.rm_hdl_err:
    pop ebp
    pop edx
    pop eax
    mov ax, 0x8023
    pop ds
    stc
    ret

; --- 0800h: Physical Address Mapping (BX:CX = phys addr, SI:DI = size) ---
; In non-paged 4 GB flat mode, Linear Address == Physical Address directly!
; VESA 2.0 Linear Framebuffers (e.g. 0xFD000000 / 0xE0000000) work at full PCI speed!
.map_phys:
    pop ds
    clc
    ret

; --- 0900h..0902h: Virtual Interrupt State ---
; Stack inside dpmi_int31_handler32: [ESP+0]=DS(4), [ESP+4]=ret_EIP(4),
; [ESP+8]=client_EIP(4), [ESP+12]=client_CS(4), [ESP+16]=client_EFLAGS(4)!
; IF is bit 9 of EFLAGS = bit 1 (0x02) of byte [ESP + 17]!
.vint_dis:
    mov al, [esp + 17]
    shr al, 1
    and al, 1
    and byte [esp + 17], ~0x02
    pop ds
    clc
    ret
.vint_en:
    mov al, [esp + 17]
    shr al, 1
    and al, 1
    or byte [esp + 17], 0x02
    pop ds
    clc
    ret
.vint_get:
    mov al, [esp + 17]
    shr al, 1
    and al, 1
    pop ds
    clc
    ret

; Coalesces adjacent free XMS pool blocks (state == 2) from 32-bit Protected Mode (DS = SEL_FLAT_DS32)
dpmi_coalesce_xms32:
    pushad
    xor esi, esi
.outer:
    cmp esi, (MAX_XMS_HANDLES * 16)
    jae .done
    cmp byte [ds:0x000FFFF0 + xms_handles + esi], 2
    jne .nx_o
    mov eax, [ds:0x000FFFF0 + xms_handles + esi + 4]
    add eax, [ds:0x000FFFF0 + xms_handles + esi + 8]
    xor edi, edi
.inner:
    cmp edi, (MAX_XMS_HANDLES * 16)
    jae .nx_o
    cmp edi, esi
    je .nx_i
    cmp byte [ds:0x000FFFF0 + xms_handles + edi], 2
    jne .nx_i
    cmp [ds:0x000FFFF0 + xms_handles + edi + 4], eax
    jne .nx_i
    mov ebx, [ds:0x000FFFF0 + xms_handles + edi + 8]
    add [ds:0x000FFFF0 + xms_handles + esi + 8], ebx
    mov byte [ds:0x000FFFF0 + xms_handles + edi], 0
    xor esi, esi
    jmp .outer
.nx_i:
    add edi, 16
    jmp .inner
.nx_o:
    add esi, 16
    jmp .outer
.done:
    popad
    ret

; Translates 32-bit PM DS:EDX / DS:ESI / ES:EDI pointers for INT 21h reflection!
; Supports BOTH <1 MB 32-bit flat offsets AND >1 MB XMS/DPMI heap pointers via
; the 512-byte bounce window at [dpmi_rm_stack_seg : 0x0000]!
; In: DS = ES = SEL_FLAT_DS32, EBP -> 50-byte RM Call Struct, [ESP+4..] = reflect stack:
;     Caller reflect stack offsets (+4 for our return EIP):
;     saved PM ES = [ESP + 4 + 8], saved PM DS = [ESP + 4 + 12]
dpmi_int21_reflect_with_xlat32:
    mov eax, [ds:ebp + 0x1C]    ; Client EAX (AH = DOS function)
    cmp ah, 0x3F
    je near .rw_bounce_3f
    cmp ah, 0x40
    je near .rw_bounce_40
    cmp ah, 0x09
    je near .dollar_xlat
    cmp ah, 0x1A
    je .ds_edx_low_only
    cmp ah, 0x4E
    je .asciiz_edx_xlat
    cmp ah, 0x39
    jb .plain_int21
    cmp ah, 0x3D
    jbe .asciiz_edx_xlat
    cmp ah, 0x41
    je .asciiz_edx_xlat
    cmp ah, 0x43
    je .asciiz_edx_xlat
    cmp ah, 0x5B
    je .asciiz_edx_xlat
    cmp ah, 0x6C
    je .asciiz_esi_xlat
    cmp ah, 0x56
    je .rename_xlat

.plain_int21:
    call dpmi_exec_rm_int_struct32
    ret

.ds_edx_low_only:
    mov cx, [esp + 4 + 12]      ; Client PM DS
    call dpmi_get_sel_base32
    add ecx, [ds:ebp + 0x14]    ; Linear = base(DS) + EDX
    cmp ecx, 0x00100000
    jae .plain_int21
    mov eax, ecx
    shr eax, 4
    mov [ds:ebp + 0x24], ax
    and ecx, 0x000F
    mov eax, [ds:ebp + 0x14]    ; Save original 32-bit EDX
    push eax
    mov [ds:ebp + 0x14], ecx
    call dpmi_exec_rm_int_struct32
    pop dword [ds:ebp + 0x14]
    ret

.asciiz_edx_xlat:
    ; Copy up to 128-byte ASCIIZ path from linear(PM_DS:EDX) into [dpmi_rm_stack_seg:0000]
    mov cx, [esp + 4 + 12]
    call dpmi_get_sel_base32
    mov esi, ecx
    add esi, [ds:ebp + 0x14]
    movzx edi, word [ds:0x000FFFF0 + dpmi_rm_stack_seg]
    mov ax, di
    mov [ds:ebp + 0x24], ax
    shl edi, 4
    mov ecx, 127
    cld
.az_cp:
    lodsb
    stosb
    test al, al
    jz .az_go
    loop .az_cp
    mov byte [es:edi], 0
.az_go:
    push dword [ds:ebp + 0x14]
    mov dword [ds:ebp + 0x14], 0
    call dpmi_exec_rm_int_struct32
    pop dword [ds:ebp + 0x14]
    ret

.asciiz_esi_xlat:
    mov cx, [esp + 4 + 12]
    call dpmi_get_sel_base32
    mov esi, ecx
    add esi, [ds:ebp + 0x04]
    movzx edi, word [ds:0x000FFFF0 + dpmi_rm_stack_seg]
    mov ax, di
    mov [ds:ebp + 0x24], ax
    shl edi, 4
    mov ecx, 127
    cld
.az_si_cp:
    lodsb
    stosb
    test al, al
    jz .az_si_go
    loop .az_si_cp
    mov byte [es:edi], 0
.az_si_go:
    push dword [ds:ebp + 0x04]
    mov dword [ds:ebp + 0x04], 0
    call dpmi_exec_rm_int_struct32
    pop dword [ds:ebp + 0x04]
    ret

.rename_xlat:
    ; Copy old path (DS:EDX) to +0x0000 and new path (ES:EDI) to +0x0080 in dpmi_rm_stack_seg!
    mov cx, [esp + 4 + 12]
    call dpmi_get_sel_base32
    mov esi, ecx
    add esi, [ds:ebp + 0x14]
    movzx edi, word [ds:0x000FFFF0 + dpmi_rm_stack_seg]
    mov ax, di
    mov [ds:ebp + 0x24], ax
    mov [ds:ebp + 0x22], ax
    shl edi, 4
    push edi
    mov ecx, 127
    cld
.rn_c1:
    lodsb
    stosb
    test al, al
    jz .rn_p2
    loop .rn_c1
    mov byte [es:edi], 0
.rn_p2:
    pop edi
    add edi, 0x0080
    mov cx, [esp + 4 + 8]       ; Client PM ES
    call dpmi_get_sel_base32
    mov esi, ecx
    add esi, [ds:ebp + 0x00]
    mov ecx, 127
.rn_c2:
    lodsb
    stosb
    test al, al
    jz .rn_go
    loop .rn_c2
    mov byte [es:edi], 0
.rn_go:
    push dword [ds:ebp + 0x14]
    push dword [ds:ebp + 0x00]
    mov dword [ds:ebp + 0x14], 0x0000
    mov dword [ds:ebp + 0x00], 0x0080
    call dpmi_exec_rm_int_struct32
    pop dword [ds:ebp + 0x00]
    pop dword [ds:ebp + 0x14]
    ret

.dollar_xlat:
    ; Print '$'-terminated string from any 32-bit linear address in 256B chunks
    mov cx, [esp + 4 + 12]
    call dpmi_get_sel_base32
    mov esi, ecx
    add esi, [ds:ebp + 0x14]
    push dword [ds:ebp + 0x14]
.dl_chunk:
    movzx edi, word [ds:0x000FFFF0 + dpmi_rm_stack_seg]
    mov [ds:ebp + 0x24], di
    shl edi, 4
    mov ecx, 255
    xor dl, dl
    cld
.dl_cp:
    lodsb
    cmp al, '$'
    je .dl_hit_end
    stosb
    loop .dl_cp
    jmp short .dl_emit
.dl_hit_end:
    mov dl, 1
.dl_emit:
    mov byte [es:edi], '$'
    mov dword [ds:ebp + 0x14], 0
    mov dword [ds:ebp + 0x1C], 0x00000900
    push esi
    push edx
    call dpmi_exec_rm_int_struct32
    pop edx
    pop esi
    test dl, dl
    jz .dl_chunk
    pop dword [ds:ebp + 0x14]
    ret

.rw_bounce_3f:
    ; AH=3Fh Read: CX (16-bit DOS count, or 0) bytes into linear(PM_DS:EDX), 512B bounce chunks!
    mov cx, [esp + 4 + 12]
    call dpmi_get_sel_base32
    mov edi, ecx
    add edi, [ds:ebp + 0x14]    ; EDI = 32-bit destination linear address
    movzx ebx, word [ds:ebp + 0x18] ; Remaining bytes (16-bit CX, standard INT 21h 3Fh)
    push dword [ds:ebp + 0x14]
    push dword [ds:ebp + 0x18]
    xor esi, esi                ; ESI = total bytes read
    test ebx, ebx
    jz .r3f_zero
.r3f_lp:
    mov ecx, 512
    cmp ebx, ecx
    jae .r3f_sz
    mov ecx, ebx
.r3f_sz:
    movzx eax, word [ds:0x000FFFF0 + dpmi_rm_stack_seg]
    mov [ds:ebp + 0x24], ax
    mov dword [ds:ebp + 0x14], 0
    mov [ds:ebp + 0x18], ecx
    mov word [ds:ebp + 0x1C], 0x3F00
    and word [ds:ebp + 0x20], ~1
    push ebx
    push ecx
    push esi
    push edi
    call dpmi_exec_rm_int_struct32
    pop edi
    pop esi
    pop ecx
    pop ebx
    test byte [ds:ebp + 0x20], 1
    jnz .r3f_out
    movzx eax, word [ds:ebp + 0x1C]
    test eax, eax
    jz .r3f_done_ok
    ; Copy EAX bytes from [dpmi_rm_stack_seg:0000] to [EDI]
    push ecx
    push esi
    movzx esi, word [ds:0x000FFFF0 + dpmi_rm_stack_seg]
    shl esi, 4
    mov ecx, eax
    cld
    rep movsb                   ; Advances EDI by EAX!
    pop esi
    pop ecx
    add esi, eax
    sub ebx, eax
    jz .r3f_done_ok
    cmp eax, ecx
    je .r3f_lp
.r3f_done_ok:
    mov [ds:ebp + 0x1C], si
    and word [ds:ebp + 0x20], ~1
    jmp short .r3f_out
.r3f_zero:
    mov word [ds:ebp + 0x1C], 0
    and word [ds:ebp + 0x20], ~1
.r3f_out:
    pop dword [ds:ebp + 0x18]
    pop dword [ds:ebp + 0x14]
    ret

.rw_bounce_40:
    ; AH=40h Write: CX bytes from linear(PM_DS:EDX), 512B bounce chunks (handles CX=0 truncate too!)
    mov cx, [esp + 4 + 12]
    call dpmi_get_sel_base32
    mov esi, ecx
    add esi, [ds:ebp + 0x14]    ; ESI = 32-bit source linear address
    movzx ebx, word [ds:ebp + 0x18]
    push dword [ds:ebp + 0x14]
    push dword [ds:ebp + 0x18]
    xor edx, edx                ; EDX = total bytes written
    test ebx, ebx
    jnz .w40_lp
    ; CX == 0: truncate file at current offset!
    mov word [ds:ebp + 0x18], 0
    mov word [ds:ebp + 0x1C], 0x4000
    and word [ds:ebp + 0x20], ~1
    call dpmi_exec_rm_int_struct32
    jmp short .w40_out
.w40_lp:
    mov ecx, 512
    cmp ebx, ecx
    jae .w40_sz
    mov ecx, ebx
.w40_sz:
    push ecx
    push edi
    movzx edi, word [ds:0x000FFFF0 + dpmi_rm_stack_seg]
    mov [ds:ebp + 0x24], di
    shl edi, 4
    cld
    rep movsb                   ; Advances ESI by chunk size!
    pop edi
    pop ecx
    mov dword [ds:ebp + 0x14], 0
    mov [ds:ebp + 0x18], ecx
    mov word [ds:ebp + 0x1C], 0x4000
    and word [ds:ebp + 0x20], ~1
    push ebx
    push ecx
    push edx
    push esi
    call dpmi_exec_rm_int_struct32
    pop esi
    pop edx
    pop ecx
    pop ebx
    test byte [ds:ebp + 0x20], 1
    jnz .w40_out
    movzx eax, word [ds:ebp + 0x1C]
    add edx, eax
    sub ebx, eax
    jz .w40_done_ok
    cmp eax, ecx
    je .w40_lp
.w40_done_ok:
    mov [ds:ebp + 0x1C], dx
    and word [ds:ebp + 0x20], ~1
.w40_out:
    pop dword [ds:ebp + 0x18]
    pop dword [ds:ebp + 0x14]
    ret

; Helper: CX = selector -> ECX = 32-bit segment base (DS must be SEL_FLAT_DS32)
dpmi_get_sel_base32:
    push eax
    push ebx
    movzx eax, cx
    shr eax, 3
    cmp eax, DPMI_GDT_ENTRIES
    jae .z
    movzx ecx, word [ds:0x000FFFF0 + dpmi_gdt + eax*8 + 2]
    mov bh, [ds:0x000FFFF0 + dpmi_gdt + eax*8 + 7]
    mov bl, [ds:0x000FFFF0 + dpmi_gdt + eax*8 + 4]
    shl ebx, 16
    or ecx, ebx
    pop ebx
    pop eax
    ret
.z:
    xor ecx, ecx
    pop ebx
    pop eax
    ret

[BITS 16]
; --- DPMI Host Tables & State in HMA ---
align 8
dpmi_gdt:
    dq 0x0000000000000000       ; 0x00: Null
    ; 0x08: SEL_HOST_CS16 (Base = 0x000FFFF0, Limit = 0xFFFF, 16-bit Code R/X)
    dw 0xFFFF, 0xFFF0
    db 0x0F, 0x9A, 0x00, 0x00
    ; 0x10: SEL_HOST_DS16 (Base = 0x000FFFF0, Limit = 0xFFFF, 16-bit Data R/W)
    dw 0xFFFF, 0xFFF0
    db 0x0F, 0x92, 0x00, 0x00
    ; 0x18: SEL_FLAT_DS32 (Base = 0x00000000, Limit = 4 GB, 32-bit Data R/W)
    dq 0x00CF92000000FFFF
    ; 0x20: SEL_FLAT_CS32 (Base = 0x00000000, Limit = 4 GB, 32-bit Code R/X)
    dq 0x00CF9A000000FFFF
    ; 0x28: SEL_LOW_STUB  (Base = 0x00000610, Limit = 0xFFFF, 16-bit Data R/W)
    dw 0xFFFF, 0x0610
    db 0x00, 0x92, 0x00, 0x00
    ; 0x30: SEL_HOST_SS32 (Base = 0x00000000, Limit = 4 GB, 32-bit Stack R/W)
    dq 0x00CF92000000FFFF
    ; 0x38: SEL_BIOS_BDA  (Base = 0x00000400, Limit = 0xFFFF, 16-bit Data R/W)
    dw 0xFFFF, 0x0400
    db 0x00, 0x92, 0x00, 0x00
    ; 0x40..0x2F8: User Descriptors (88 entries)
    times (DPMI_GDT_ENTRIES - DPMI_FIRST_USER_IDX) dq 0

dpmi_gdtr:
    dw (DPMI_GDT_ENTRIES * 8 - 1)
    dd (0x000FFFF0 + dpmi_gdt)

dpmi_idtr:
    dw (256 * 8 - 1)
dpmi_idtr_base:
    dd 0

rm_idtr:
    dw 0x03FF
    dd 0x00000000

hma_seg_const       dw HMA_SEG
dpmi_rm_stack_seg   dw 0
dpmi_active         db 0
dpmi_cur_rm_vec     db 0
dpmi_rm_call_mode   db 0
                    db 0
dpmi_saved_host_ss  dw 0
dpmi_saved_host_sp  dw 0
dpmi_ret_fl         dw 0
dpmi_nest_depth     dw 0
dpmi_client_flags   dw 0
dpmi_entry_ip       dw 0
dpmi_entry_cs       dw 0
dpmi_entry_ds       dw 0
dpmi_entry_es       dw 0
dpmi_entry_ss       dw 0
dpmi_entry_sp       dw 0
dpmi_client_psp_rm  dw 0
dpmi_saved_env_rm   dw 0
dpmi_pm_cs          dw 0
dpmi_pm_ds          dw 0
dpmi_pm_ss          dw 0
dpmi_pm_psp         dw 0
dpmi_exit_ax        dw 0

align 4
dpmi_rm_buf_phys    dd 0
dpmi_host_esp_top   dd 0
dpmi_stubs_phys     dd 0
dpmi_tmp_esp        dd 0
dpmi_ret_eax        dd 0
dpmi_ret_ebx        dd 0
dpmi_tmp_ss         dw 0
dpmi_struct_phys    dd 0
dpmi_jmp_off32      dd 0
dpmi_jmp_sel32      dw 0
dpmi_desc_used      times DPMI_GDT_ENTRIES db 0

align 16
dpmi_hma_rm_stack   times 1024 db 0
dpmi_hma_rm_stack_top:
