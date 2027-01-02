# About JLITDOS 6.22

JLITDOS is an MS-DOS 6.22 compatible operating system written from scratch in NASM assembly, built specifically for DOS gaming.

**Alpha warning:** JLITDOS is still very much in alpha. Even though it already runs some fairly demanding mid-to-late 1990s commercial DOS games, a lot of legacy MS-DOS behavior is still untested or unimplemented. Do not treat it as a finished replacement for MS-DOS, and keep backups of anything important.

## Why build it this way?

On classic MS-DOS, getting enough free conventional RAM (< 640 KB) for picky games usually meant fighting with `CONFIG.SYS`, `AUTOEXEC.BAT`, `HIMEM.SYS`, `EMM386.EXE`, `MSCDEX`, mouse drivers, and keyboard drivers, and accepting the overhead and quirks of running in Virtual-8086 mode.

JLITDOS tries to solve that at the OS level:

1. **636-637 KB of free conventional RAM out of 640 KB**
   - The low-memory kernel stub (`JLITLOW`) is 1,520 bytes (1.5 KB).
   - The DOS 6.22 kernel runs in the High Memory Area (HMA) at `FFFF:0010`.
   - `COMMAND.COM` and every resident driver (`JLITVBE.SYS`, `JLITMOUS.SYS`, `JLITCD.SYS`, `JLITKEYB.SYS`) load into Upper Memory Blocks, using 0 bytes of conventional RAM.
   - `JLITSB.SYS` initializes the sound card, sets `BLASTER=`, and unloads itself completely (0 bytes resident).

2. **Hardware shadow-RAM UMBs instead of V86-mode EMM386**
   - Rather than enabling paging and trapping the CPU in Virtual-8086 mode just to create upper memory, JLITDOS unlocks upper RAM through motherboard shadow-RAM registers while probing safely around option ROMs.
   - The CPU stays in real mode, which avoids V86 slowdowns and conflicts with protected-mode DOS extenders.

3. **Automatic DPMI switching (`DPMI AUTO`)**
   - JLITDOS has a built-in 32-bit DPMI 0.9 host for native 32-bit tools.
   - In the default `DPMI AUTO` mode, the loader checks executables at `INT 21h AX=4B00h` and automatically hides the built-in DPMI host when a game ships with its own extender (DOS/4GW, CWSDPMI, PMODE/W, CauseWay, Phar Lap), then restores it on exit. You can still force `DPMI ON` or `DPMI OFF` manually.

4. **Written from scratch and redistributable**
   - Everything (bootloaders, kernel, FAT12/FAT16, ISO-9660, ATAPI CD-ROM, VBE, mouse, Sound Blaster init, keyboard layouts, shell, installer, text editor, utilities, and test games) is written from scratch in NASM assembly against public hardware and API specifications.

5. **Single 1.44 MB floppy or bootable ISO**
   - Builds into both a 1.44 MB FAT12 setup floppy (`jlitdos_setup_144m.img`) and an El Torito bootable CD-ROM (`jlitdos_setup.iso`) with a blue-screen TUI installer (`SETUP.EXE`) that partitions, formats FAT16, installs the full stack, and configures your keyboard layout.

## Capabilities

### Kernel, memory and filesystems
- **MS-DOS 6.22 API:** File and directory calls, SFT/JFT handles, MCB/PSP memory management, a dedicated re-entrant `INT 21h` kernel stack in UMB, `EXEC` (`4B00h`), overlay loading (`4B03h`), temp file creation (`5Ah`), `SWITCHAR` (`37h`), date/time range validation (`2Bh`/`2Dh`), extended open/create (`6Ch`), IOCTL (`44xxh`), and `MEM /C`.
- **Memory management:** HMA kernel with automatic A20 handling (BIOS INT 15h, Fast A20 port `0x92`, and 8042 KBC fallback), hardware shadow-RAM UMBs, XMS 3.0 (tested with 64-128 MB), LIM EMS 4.0 (64 KB page frame, 4 MB backing store), and 32-bit DPMI 0.9.
- **Filesystems:** FAT12 (720 KB and 1.44 MB floppies on `A:`), FAT16 (hard disks up to 2 GB, with dual-FAT mirroring and a 1-sector HDD read cache), and ISO-9660 / High Sierra (`D:`) with MSCDEX v2.23 (`INT 2Fh AH=15h`) support.

### Drivers
- **`JLITVBE.SYS` (UMB):** VBE 2.0/3.0 layer with Linear Framebuffer support, native VBE 2.0 ROM `PhysBasePtr` detection (supports BAR1-LFB cards like Matrox Mystique), automatic clearing of LFB flags on banked-only cards, 32-bit protected-mode interface (`4F0Ah`), and ROM-first plus VGA DAC palette fallback (`4F08h`/`4F09h`) for cards with VBE 1.2 BIOSes.
- **`JLITMOUS.SYS` (UMB):** PS/2 (IRQ 12) and Serial COM1 (IRQ 4) `INT 33h` mouse driver with mickeys, buttons, range limits, text/graphics cursor, and `AX=000Ch` user callbacks.
- **`JLITSB.SYS` (0 B resident):** Sound Blaster 2.0, SB Pro v2, SB16, AWE32 / AWE32 PnP (native EMU8000 detection, ADIP hardware init, PnP WaveTable activation, and `E620` export), and ISA Plug-and-Play compatible card detection, IRQ and 8-bit DMA auto-probing for pre-SB16 cards, DSP reset, mixer setup, OPL3 check, and `BLASTER=` setup.
- **`JLITCD.SYS` (UMB):** ATAPI IDE CD-ROM driver (`0x1F0`/`0x170`, master/slave) with a 2 KB sector cache, live disc eject and hot-swap detection (`TEST UNIT READY` / `REQUEST SENSE`), real ATAPI `READ TOC` (`0x43`), and RedBook CD audio (`PLAY AUDIO MSF` `0x47`, `PAUSE/RESUME` `0x4B`).
- **`JLITKEYB.SYS` (UMB) + `KEYB.COM`:** 7 keyboard layouts (`US`, `NO`, `DK`, `SE`, `DE`, `UK`, `FR`), ISO 102-key, AltGr, dead keys, and automatic CP865 Nordic VGA font patching (`ø`/`Ø`) that reapplies after text-mode resets.

### Shell, installer and utilities
- **`COMMAND.COM` (UMB):** `DIR`, `CD`, `MD`, `RD`, `COPY` (including directory targets), `DEL`, `REN`, `TYPE`, `CLS`, `SET`, `PATH`, `PROMPT`, `MEM /C`, `VER`, `LH`/`LOADHIGH`, `DPMI`, and a UMB-backed batch engine (`CALL`, `GOTO :label`, `IF [NOT] EXIST / ERRORLEVEL / ==`, `%0-%9`, `%VAR%`).
- **Installer, editor and disk tools:** `SETUP.EXE`, `SYS.COM`, `EDIT.COM`, `XCOPY.COM`, `DELTREE.COM`, `CHKDSK.COM` (with `/F` repair).
- **Diagnostics and built-in games:** `SELFTEST.COM`, `VBETEST.COM`, `SBTEST.COM`, `CDTEST.COM`, `DPMITEST.EXE`, `STARBLIT.EXE` (256-color SVGA), and `STARBL32.EXE` (32-bit TrueColor LFB).

## Games, tools, and hardware tested so far (alpha)

Full games:
- **DOOM II:** Runs via DOS/4GW from HDD or directly off CD-ROM `D:` with SB16/OPL3 and mouse.
- **Phantasmagoria (7-CD):** Runs with CD-ROM streaming, batch launcher, SVGA, mouse, and audio.
- **Quake v1.06:** Runs via CWSDPMI/DJGPP with full XMS memory and VBE 2.0 640x400+ SVGA modes.
- **Grand Theft Auto (3dfx):** Runs with Voodoo 1 Glide hardware acceleration.
- **Carmageddon:** Installs from CD-ROM via `MOREINST.EXE` and runs races in both software mode (`CARMA.EXE`) and 3dfx Voodoo 2 hardware mode (`VOODO2C.EXE`).
- **Tex Murphy: The Pandora Directive:** Installs from CD-ROM, detects Disc 1 (`PANDORA1`), streams SVGA FMV, and runs the 3D environment with AWE32 EMU8000 audio.

Commercial demos, utilities, and demoscene titles tested across 86Box hardware profiles:
- **3D, action, racing, and adventure demos:** Tomb Raider, Destruction Derby 2, The Need for Speed, IndyCar Racing 2, Hexen, Heretic, Descent 1.1, Star Wars: Dark Forces, Magic Carpet 2, Mortal Kombat 3, Rayman, FIFA 97, Tempest 2000, Mega Man X, Abuse, Full Throttle, Discworld, Bud Tucker, Capitalism, The Lion King, Earthworm Jim, Aladdin, Blake Stone, Dungeon Master II, TekWar, AMOK, Midnight Citadel, and Ms. Pac-Man.
- **Tools, trackers, and demoscene:** DJGPP 2.01 / GCC 2.7.2.1, MicroEMACS 3.12, FastTracker 2.06, Cubic Player 1.6, ARJ 2.50a, PKZIP/PKSFX, BNU 1.70 FOSSIL TSR, AcidWarp, Daydream, Juice, Wolf4KB, Spark, and Debut64K.

Hardware tested in 86Box:
- **CPUs and RAM:** 486DX2-66 through Pentium MMX 200, with 4 MB to 128 MB RAM.
- **Video:** S3 86c928, S3 Trio64, S3 ViRGE/DX, Cirrus Logic GD5446, Tseng ET4000/W32p, ATI Mach64GX, Matrox Mystique, Matrox Millennium, Rendition Verite V2200, and Trident TGUI9440.
- **Sound:** Sound Blaster 2.0, Sound Blaster Pro v2 (`0x240` IRQ 7 DMA 3), Sound Blaster 16, SB16 PnP, AWE32 / AWE32 PnP (with native EMU8000 init and `E620`), and soundless configs.
- **Input and storage:** PS/2 and serial mice, primary and secondary ATAPI CD-ROM drives, and 720 KB / 1.44 MB FAT12 floppies on `A:`.

## Known alpha limitations

- **DOS only:** Windows 3.1x and Windows 9x are not supported.
- **Storage and floppies:** FAT12 and FAT16 up to 2 GB only (no FAT32 or long filenames). Only floppy drive `A:` is implemented right now (`B:` is not supported yet).
- **Borland 16-bit DPMI (`DPMI16BI.OVL`):** Titles relying on this 16-bit runtime (such as Jazz Jackrabbit, Tyrian, and Chasm: The Rift) currently stall or reset.
- **Missing DOS corners:** Uncommon `INT 21h`/`INT 2Fh` calls, old FCB-based DOS 1.x programs, IPX/networking, and third-party memory managers (`EMM386`, `QEMM`) are not implemented or expected to work.
- **Hardware coverage:** Tested across several 486 and Pentium-class setups in 86Box and QEMU, but untested motherboards and expansion cards may still expose chipset or BIOS quirks.
