; =============================================================================
; JLITDOS - MS-DOS 6.22 Compatible Ultra-Low-Conventional-RAM Gaming OS
; src/include/dos_defs.inc - Shared Architectural Constants & Structures
; =============================================================================

%ifndef JLITDOS_DEFS_INC
%define JLITDOS_DEFS_INC

; --- DOS Version Identity (MS-DOS 6.22 Compatible) ---
%define DOS_VER_MAJOR           6
%define DOS_VER_MINOR           22      ; 0x16 -> AX=1606h in INT 21h AH=30h
%define DOS_OEM_ID              0xFF    ; Microsoft / MS-DOS compatible OEM ID

; --- Memory Map Layout ---
; 0000:0000 - 0000:03FF : IVT (1 KB)
; 0040:0000 - 0040:00FF : BIOS Data Area (256 B)
; 0050:0000 - 0050:00FF : DOS Communication Area (256 B)
; 0060:0000 - 0060:000F : System MCB #0 ('M', owner 0008h 'SD', size 005Fh = 1,520 B)
; 0061:0000 - 00BF:000F : JLITDOS Low Anchor (SYSVARS, SDA, A20-safe INT trampolines)
; 00C0:0000 - 9FBE:000F : Primary Free Conventional RAM MCB (~636+ KB FREE!)
; (Top paragraph before EBDA/A000h reserved as 'SC' UMB bridge MCB)
; C800:0000 - EFFF:000F : Candidate area (10 x 16 KB): usable RAM windows not covered by
;                         Option ROMs / System BIOS become UMBs, and the highest 4
;                         consecutive usable windows become the 64 KB EMS 4.0 page frame
; FFFF:0010 - FFFF:FFFF : HMA Resident DOS 6.22 Kernel (~64 KB)
; 0x00110000+           : XMS 3.0 / EMS 4.0 Backing Store / DPMI 0.9 32-bit Host Pool

%define SYS_MCB_SEG             0x0060
%define LOW_STUB_SEG            0x0061
%define FIRST_USER_MCB_SEG      0x00C0
%define LOW_STUB_PARAS          (FIRST_USER_MCB_SEG - LOW_STUB_SEG) ; 0x005F (1,520 B)

%define KERNEL_LOAD_SEG         0x1000  ; Bootloader loads JLITKERN.SYS at 1000:0000 (above 0000:7C00 VBR!)
%define HMA_SEG                 0xFFFF
%define HMA_OFFSET              0x0010  ; Physical 0x100000

%define UMB_SCAN_START_SEG      0xC800
%define UMB_SCAN_END_SEG        0xF000  ; Candidate UMB / EMS area C800h..EFFFh (10 x 16 KB)
%define UMB_WIN_COUNT           10
%define EMS_FRAME_SEG           0xD800  ; Default 64 KB EMS frame (actual frame chosen at boot)

%define XMS_POOL_PHYS_BASE      0x00110000  ; Start of Extended Memory pool (>1 MB + 64 KB HMA)
%define EMS_POOL_SIZE_KB        4096        ; 4 MB default EMS 4.0 backing pool in XMS
%define DPMI_HOST_SIZE_KB       512         ; 512 KB reserved for DPMI 0.9 page tables/GDT/IDT

; --- MCB Constants ---
%define MCB_SIG_CONT            'M'
%define MCB_SIG_END             'Z'
%define MCB_OWNER_FREE          0x0000
%define MCB_OWNER_DOS           0x0008

; MCB Structure Offsets (16 bytes = 1 paragraph)
%define MCB_TYPE                0x00    ; byte: 'M' or 'Z'
%define MCB_OWNER               0x01    ; word: PSP segment of owner (0=free, 8=DOS)
%define MCB_SIZE                0x03    ; word: size in paragraphs
%define MCB_RESERVED            0x05    ; 3 bytes
%define MCB_NAME                0x08    ; 8 bytes: ASCII owner name (DOS 4.0-6.22)

; --- Allocation Strategies (INT 21h AX=5800h/5801h) ---
%define ALLOC_FIRST_FIT         0x00
%define ALLOC_BEST_FIT          0x01
%define ALLOC_LAST_FIT          0x02
%define ALLOC_HIGH_ONLY         0x40
%define ALLOC_HIGH_FIRST        0x80

; --- File Attributes ---
%define ATTR_READONLY           0x01
%define ATTR_HIDDEN             0x02
%define ATTR_SYSTEM             0x04
%define ATTR_VOLUME_ID          0x08
%define ATTR_DIRECTORY          0x10
%define ATTR_ARCHIVE            0x20

; --- Standard File Handles ---
%define STDIN                   0
%define STDOUT                  1
%define STDERR                  2
%define STDAUX                  3
%define STDPRN                  4

; --- DOS Error Codes ---
%define ERR_NONE                0x00
%define ERR_INVALID_FUNC        0x01
%define ERR_FILE_NOT_FOUND      0x02
%define ERR_PATH_NOT_FOUND      0x03
%define ERR_TOO_MANY_FILES      0x04
%define ERR_ACCESS_DENIED       0x05
%define ERR_INVALID_HANDLE      0x06
%define ERR_MCB_DESTROYED       0x07
%define ERR_INSUFFICIENT_MEM    0x08
%define ERR_INVALID_BLOCK       0x09
%define ERR_INVALID_ENV         0x0A
%define ERR_INVALID_FORMAT      0x0B
%define ERR_INVALID_ACCESS      0x0C
%define ERR_INVALID_DATA        0x0D
%define ERR_INVALID_DRIVE       0x0F
%define ERR_CURRENT_DIR         0x10
%define ERR_NOT_SAME_DEV        0x11
%define ERR_NO_MORE_FILES       0x12
%define ERR_WRITE_PROTECT       0x13
%define ERR_BAD_UNIT            0x14
%define ERR_NOT_READY           0x15
%define ERR_BAD_COMMAND         0x16
%define ERR_CRC                 0x17
%define ERR_READ_FAULT          0x1E
%define ERR_GEN_FAILURE         0x1F
%define ERR_FILE_EXISTS         0x50

; --- System File Table (SFT) Entry (32 bytes compact internal) ---
%define MAX_SFT_ENTRIES         48
%define SFT_ENTRY_SIZE          32
%define SFT_REF_COUNT           0x00    ; word (0 = free)
%define SFT_MODE                0x02    ; word (open mode / device flags; bit 15 = char dev)
%define SFT_ATTR                0x04    ; byte
%define SFT_DEV_ID              0x05    ; byte (0=CON, 1=AUX, 2=PRN, 3=NUL, 0x80+drive=disk)
%define SFT_START_CLUSTER       0x06    ; word
%define SFT_CUR_CLUSTER         0x08    ; word
%define SFT_CUR_CLUSTER_IDX     0x0A    ; word (cluster index from start)
%define SFT_FILE_SIZE           0x0C    ; dword
%define SFT_FILE_POS            0x10    ; dword
%define SFT_DIR_SECTOR          0x14    ; dword (LBA of directory sector containing entry)
%define SFT_DIR_OFFSET          0x18    ; word  (byte offset 0..480 within dir sector)
%define SFT_TIME                0x1A    ; word
%define SFT_DATE                0x1C    ; word
%define SFT_FLAGS               0x1E    ; word  (bit 0 = dirty/modified)

; --- Low Stub Fixed Offsets (Segment LOW_STUB_SEG = 0061h) ---
; Keeping fixed offsets at the start of LOW_STUB_SEG lets HMA kernel, UMB drivers,
; and COMMAND.COM inspect shared DOS state cleanly with zero dynamic relocations.
%define LS_MAGIC                0x0000  ; dword 'JLIT'
%define LS_FIRST_MCB_WRAP       0x001E  ; word at SYSVARS-2 -> 0060h (SYS_MCB_SEG)!
%define LS_SYSVARS              0x0020  ; MS-DOS 6.22 List of Lists (INT 21h AH=52h ES:BX)
%define LS_INDOS_FLAG           0x0090  ; byte InDOS flag (INT 21h AH=34h)
%define LS_CRITERR_FLAG         0x0091  ; byte Critical Error flag
%define LS_CUR_PSP              0x0092  ; word Current active PSP segment
%define LS_CUR_DTA_OFF          0x0094  ; word Current DTA offset
%define LS_CUR_DTA_SEG          0x0096  ; word Current DTA segment
%define LS_CUR_DRIVE            0x0098  ; byte Current drive (0=A:, 2=C:)
%define LS_BOOT_DRIVE_BIOS      0x0099  ; byte BIOS drive number (0x00 or 0x80)
%define LS_ALLOC_STRAT          0x009A  ; byte Memory allocation strategy
%define LS_UMB_LINK_STATE       0x009B  ; byte 0=unlinked, 1=linked
%define LS_TOP_CONV_SEG         0x009C  ; word Top of conventional RAM (e.g. 9FC0h or A000h)
%define LS_BRIDGE_MCB_SEG       0x009E  ; word Segment of 'SC' bridge MCB (TOP_CONV_SEG - 1)
%define LS_FIRST_UMB_SEG        0x00A0  ; word First UMB MCB segment (e.g. C800h, 0 if none)
%define LS_UMB_TOTAL_PARAS      0x00A2  ; word Total UMB paragraphs discovered
%define LS_EMS_ENABLED          0x00A4  ; byte 1 if EMS 4.0 enabled, 0 if disabled
%define LS_EMS_DEV_SEG          0x00A6  ; word UMB segment holding 'EMMXXXX0' header
%define LS_DPMI_ENABLED         0x00A8  ; byte 0=OFF, 1=ON, 2=AUTO (auto-suppress for DOS extenders)
%define LS_LAST_RC              0x00AA  ; word Last child return code (INT 21h AH=4Dh)
%define LS_VERIFY_FLAG          0x00AC  ; byte Verify flag
%define LS_CTRL_BREAK           0x00AD  ; byte Ctrl-Break check flag
%define LS_SETVER_MAJOR         0x00AE  ; byte Reported DOS major (6)
%define LS_SETVER_MINOR         0x00AF  ; byte Reported DOS minor (22)
%define LS_SFT_SEG              0x00B0  ; word Segment of SFT table (in UMB!)
%define LS_DISK_BUF_SEG         0x00B2  ; word Segment of FAT/sector cache buffer (in UMB!)
%define LS_SHELL_PSP            0x00B4  ; word Master COMMAND.COM PSP segment
%define LS_MASTER_ENV_SEG       0x00B6  ; word Master Environment block segment (in UMB!)
%define LS_XMS_TOTAL_KB         0x00B8  ; dword Total XMS KB discovered (>1 MB)
%define LS_VBE_LOADED           0x00BC  ; byte 1 if JLITVBE UniVBE loaded
%define LS_MOUSE_LOADED         0x00BD  ; byte 1 if JLITMOUS INT 33h loaded
%define LS_SB_PORT              0x00BE  ; word Detected Sound Blaster base port (e.g. 0x220)
%define LS_SB_IRQ               0x00C0  ; byte Detected Sound Blaster IRQ
%define LS_SB_DMA8              0x00C1  ; byte Detected SB 8-bit DMA
%define LS_SB_DMA16             0x00C2  ; byte Detected SB 16-bit DMA
%define LS_SB_DSP_VER           0x00C4  ; word Detected SB DSP version (major<<8 | minor)
%define LS_OPL_DETECTED         0x00C6  ; byte 0=none, 2=OPL2, 3=OPL3
%define LS_PART_LBA_BASE        0x00C8  ; dword Partition LBA start of boot volume
%define LS_CD_LOADED            0x00CC  ; byte 1 if JLITCD.SYS ATAPI CD-ROM active
%define LS_CD_DRIVE_NUM         0x00CD  ; byte Logical DOS drive index (3 = D:)
%define LS_CD_IO_BASE           0x00CE  ; word ATAPI IDE base port (0x170 or 0x1F0)
%define LS_CD_DRV_SEL           0x00D0  ; byte 0xA0 (Master) or 0xB0 (Slave)
%define LS_CD_MEDIA_SEQ         0x00D1  ; byte Incremented on ATAPI media-change sense
%define LS_CD_DEV_SEG           0x00D2  ; word UMB segment of 'JLITCD01' device header
%define LS_CD_READ_OFF          0x00D4  ; word Far entry offset: jlitcd_read_cached_far
%define LS_CD_READ_SEG          0x00D6  ; word Far entry segment (UMB)
%define LS_COM1_IS_MOUSE        0x00D8  ; byte 1 if Serial Mouse detected on COM1 (disables COM1 console!)
%define LS_MOUSE_TYPE           0x00D9  ; byte 0=none, 1=PS/2, 2=Serial COM1
%define LS_DRV_CALL_PTR         0x00DA  ; dword Far pointer used by LS_CALL_FAR_DRV

; Entry offsets inside LOW_STUB_SEG filled by HMA kernel init:
%define LS_XMS_ENTRY_OFF        0x0100  ; Far callable XMS 3.0 entry point (0061:0100)
%define LS_DPMI_SWITCH_OFF      0x0120  ; Far callable DPMI mode-switch entry (0061:0120)
%define LS_EMS_TRAMP_OFF        0x0130  ; Far jump A20-safe INT 67h EMS trampoline (0061:0130)

; A20-Safe <640 KB BIOS Interrupt & Driver Call Wrappers in LOW_STUB_SEG (0061:0270+):
%define LS_CALL_INT10           0x0270  ; Far call: executes INT 10h from <640 KB + re-asserts A20
%define LS_CALL_INT11           0x0274  ; Far call: executes INT 11h from <640 KB + re-asserts A20
%define LS_CALL_INT12           0x0278  ; Far call: executes INT 12h from <640 KB + re-asserts A20
%define LS_CALL_INT13           0x027C  ; Far call: executes INT 13h from <640 KB + re-asserts A20
%define LS_CALL_INT15           0x0280  ; Far call: executes INT 15h from <640 KB + re-asserts A20
%define LS_CALL_INT16           0x0284  ; Far call: executes INT 16h from <640 KB + re-asserts A20
%define LS_CALL_INT1A           0x0288  ; Far call: executes INT 1Ah from <640 KB + re-asserts A20
%define LS_CALL_FAR_DRV         0x028C  ; Far call: calls [LS_DRV_CALL_PTR] from <640 KB + re-asserts A20
%define LS_DYN_INT_VEC          0x00DE  ; byte Dynamic RM interrupt vector for DPMI reflection
%define LS_KEYB_SEG             0x00E0  ; word UMB segment of resident JLITKEYB.SYS (0 if absent)
%define LS_KEYB_SET_OFF         0x00E2  ; word Far entry offset inside JLITKEYB.SYS for KEYB.COM
%define LS_VBE_ACTIVE           0x00E4  ; byte 1 while an SVGA VBE mode (>= 0x100) is active
%define LS_CALL_DYN_INT         0x0294  ; Far call: executes INT [LS_DYN_INT_VEC] from <640 KB + A20
%define LS_CPM_CALL5            0x0360  ; CP/M CALL 5 stack-frame converter -> INT 21h
%define LS_CALL_FAR_IRET        0x037C  ; Far call with IRET frame to [LS_DRV_CALL_PTR] + A20
%define LS_TRAMP_INT25          0x0386  ; A20-safe INT 25h Absolute Disk Read trampoline
%define LS_TRAMP_INT26          0x0392  ; A20-safe INT 26h Absolute Disk Write trampoline
%define LS_CASEMAP_FAR          0x03A0  ; Far callable DOS Country Case-Map routine (AH=38h +12h)

; Pre-allocated <640 KB DMA-safe Disk I/O Scratch Area at top of LOW_STUB_SEG:
%define LS_BIOS_DAP             0x03D0  ; 16-byte INT 13h LBA Disk Address Packet (0x03D0..0x03DF)
%define LS_BIOS_SEC_BUF         0x03E0  ; 512-byte INT 13h sector bounce/cache buffer (0x03E0..0x05DF)

; Fixed HMA Entry Jump Vector Offsets (Segment FFFFh)
%define HMA_VEC_INIT            0x0010
%define HMA_VEC_INT20           0x0013
%define HMA_VEC_INT21           0x0016
%define HMA_VEC_INT27           0x0019
%define HMA_VEC_INT28           0x001C
%define HMA_VEC_INT29           0x001F
%define HMA_VEC_INT2F           0x0022
%define HMA_VEC_XMS             0x0025
%define HMA_VEC_EMS             0x0028
%define HMA_VEC_DPMI            0x002B
%define HMA_VEC_INT23           0x002E
%define HMA_VEC_INT24           0x0031
%define HMA_VEC_INT25           0x0034
%define HMA_VEC_INT26           0x0037

%endif ; JLITDOS_DEFS_INC
