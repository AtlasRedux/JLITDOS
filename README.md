# JLITDOS 6.22

JLITDOS is an MS-DOS 6.22 compatible gaming operating system written from scratch in NASM assembly.

**Note:** JLITDOS is still very much in alpha. Even though it boots on 486/Pentium hardware configurations and already runs several demanding 1990s commercial DOS games, it is under active development. Expect bugs, missing MS-DOS edge cases, and software that does not work yet. Always back up your disk images before testing.

See [JLITDOS.md](JLITDOS.md) for a fuller breakdown of how it works, what is implemented, and current alpha limitations.

## What makes it different

- **636-637 KB free conventional RAM:** With the full driver stack and shell loaded, only 1.5 KB (1,520 bytes) of low memory is used by the OS stub.
- **Kernel in HMA:** The DOS 6.22 kernel (INT 21h, FAT12/FAT16, ISO-9660, MSCDEX v2.23, XMS 3.0, LIM EMS 4.0, and DPMI 0.9) runs in the High Memory Area at `FFFF:0010`.
- **Real-mode hardware UMBs (no V86 EMM386):** Upper Memory Blocks are unlocked through motherboard shadow-RAM registers instead of switching the CPU into Virtual-8086 mode. `COMMAND.COM` and all resident drivers (`JLITVBE.SYS`, `JLITMOUS.SYS`, `JLITCD.SYS`, `JLITKEYB.SYS`) load into UMBs. `JLITVBE.SYS` handles both VBE 1.2 and native VBE 2.0 cards (including cards with BAR1 LFB like Matrox Mystique), and `JLITSB.SYS` auto-probes IRQ and DMA for SB 2.0, SB Pro, SB16, AWE32, and ISA PnP cards before freeing itself completely.
- **Automatic DPMI switching (`DPMI AUTO`):** Includes a built-in 32-bit DPMI 0.9 host, but automatically steps out of the way when launching games bundled with their own DOS extender (DOS/4GW, CWSDPMI, PMODE/W, CauseWay, Phar Lap) and turns back on when they exit.
- **Written from scratch:** Every file in this repository is written from scratch against public specs, with no third-party copyrighted binaries.
- **Fits on a single 1.44 MB floppy or bootable ISO:** Includes an interactive blue-screen installer (`SETUP.EXE`), full-screen text editor (`EDIT.COM`), international keyboard layouts (`US`, `NO`, `DK`, `SE`, `DE`, `UK`, `FR` plus CP865 Nordic font), disk utilities (`SYS`, `XCOPY`, `DELTREE`, `CHKDSK`), hardware diagnostics, and two 32-bit SVGA demo games (`STARBLIT.EXE` and `STARBL32.EXE`).

## Building from source

Requirements:
- Python 3.10+
- NASM (`nasm` in `PATH`, or placed at `tools/nasm/nasm.exe`)
- QEMU (`qemu-system-i386`, optional, for running the test scripts)

Build everything:
```bash
python build.py
```

Outputs in `build/`:
- `jlitdos.img` (32 MB pre-installed FAT16 hard disk image)
- `jlitdos_setup_144m.img` (bootable 1.44 MB FAT12 setup floppy)
- `jlitdos_setup.iso` (bootable El Torito setup CD-ROM ISO)

Run the headless QEMU test suites:
```bash
python tools/verify_qemu.py
python tools/verify_installer.py
python tools/verify_cdrom.py
```

## Software and hardware tested so far (alpha)

Full games tested in 86Box and QEMU:
- **DOOM II** (DOS/4GW, both from HDD and straight off CD-ROM, SB16/OPL3, mouse)
- **Phantasmagoria** (7-CD FMV, batch launcher, SVGA, mouse, audio)
- **Quake v1.06** (CWSDPMI/DJGPP, XMS, VBE 2.0 640x400+ SVGA)
- **Grand Theft Auto** (3dfx Voodoo 1 Glide)
- **Carmageddon** (CD-ROM installer, software mode `CARMA.EXE`, and 3dfx Voodoo 2 `VOODO2C.EXE`)
- **Tex Murphy: The Pandora Directive** (6-CD DOS/4GW, CD-ROM installer, SVGA FMV, 3D navigation, and AWE32 EMU8000 audio)

Commercial demos, utilities, and demoscene titles tested across 86Box profiles:
- **3D, action, racing, and adventure demos:** Tomb Raider, Destruction Derby 2, The Need for Speed, IndyCar Racing 2, Hexen, Heretic, Descent 1.1, Star Wars: Dark Forces, Magic Carpet 2, Mortal Kombat 3, Rayman, FIFA 97, Tempest 2000, Mega Man X, Abuse, Full Throttle, Discworld, Bud Tucker, Capitalism, The Lion King, Earthworm Jim, Aladdin, Blake Stone, Dungeon Master II, TekWar, AMOK, Midnight Citadel, and Ms. Pac-Man.
- **Tools, trackers, and demoscene:** DJGPP 2.01 / GCC 2.7.2.1, MicroEMACS 3.12, FastTracker 2.06, Cubic Player 1.6, ARJ 2.50a, PKZIP/PKSFX, BNU 1.70 FOSSIL TSR, AcidWarp, Daydream, Juice, Wolf4KB, Spark, and Debut64K.

Hardware tested in 86Box:
- **CPUs and RAM:** 486DX2-66 through Pentium MMX 200, with 4 MB to 128 MB RAM.
- **Video:** S3 86c928, S3 Trio64, S3 ViRGE/DX, Cirrus Logic GD5446, Tseng ET4000/W32p, ATI Mach64GX, Matrox Mystique, Matrox Millennium, Rendition Verite V2200, and Trident TGUI9440.
- **Sound:** Sound Blaster 2.0, Sound Blaster Pro v2 (including non-default `0x240` IRQ 7 DMA 3), Sound Blaster 16, SB16 PnP, AWE32 / AWE32 PnP (with native EMU8000 init and `BLASTER` `E620`), and soundless configs.
- **Input and storage:** PS/2 and serial mice, primary and secondary ATAPI CD-ROM drives, and 720 KB / 1.44 MB FAT12 floppies on `A:`.

Current known limitations include Borland 16-bit DPMI (`DPMI16BI.OVL`) games (such as Jazz Jackrabbit, Tyrian, and Chasm: The Rift), no `B:` floppy drive support yet, and no Windows 3.1x/9x, FAT32, or long filename support.

## Source layout

```text
src/
  boot/        MBR, FAT12 and FAT16 boot sectors
  kernel/      Low stub, HMA kernel, FAT16, ISO-9660, XMS/EMS/UMB, DPMI 0.9
  drivers/     JLITVBE, JLITMOUS, JLITSB, JLITCD, JLITKEYB
  shell/       COMMAND.COM and batch engine
  installer/   SETUP.EXE and SYS.COM
  utils/       EDIT, KEYB, XCOPY, DELTREE, CHKDSK, SELFTEST, VBETEST, SBTEST, CDTEST, DPMITEST
  games/       STARBLIT.EXE (256-color) and STARBL32.EXE (32-bit LFB)
  include/     Shared constants
tools/         Disk/floppy/ISO builders and QEMU verification scripts
build.py       Master build script
```

## License

JLITDOS is licensed under the **PolyForm Noncommercial License 1.0.0** (see [LICENSE](LICENSE)). Free to use, study, modify, and share for personal and non-commercial purposes. Commercial use and reselling are not permitted.

