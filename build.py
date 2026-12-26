#!/usr/bin/env python3
"""
JLITDOS Master Build & FAT16 Hard Disk Packaging Script (build.py)

Assembles every bootloader, HMA kernel, UMB gaming driver, COMMAND.COM shell,
diagnostic utility, and 32-bit Protected-Mode SVGA showcase game from scratch
using NASM, validates all size invariants, and generates a bootable 32 MB
FAT16 Hard Disk image (build/jlitdos.img) plus user launch scripts.
"""

import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent
_LOCAL_NASM = ROOT / "tools" / "nasm" / "nasm.exe"
NASM = str(_LOCAL_NASM) if _LOCAL_NASM.exists() else (shutil.which("nasm") or "nasm")
BUILD = ROOT / "build"
INC = str(ROOT / "src" / "include").replace("\\", "/") + "/"
KINC = str(ROOT / "src" / "kernel").replace("\\", "/") + "/"
BINC = str(BUILD).replace("\\", "/") + "/"

sys.path.insert(0, str(ROOT / "tools"))
from mkdisk import FAT16VolumeBuilder, ATTR_ARCHIVE, ATTR_SYSTEM, ATTR_READONLY
from mkfloppy_iso import FAT12FloppyBuilder, build_eltorito_iso


def run_nasm(src: Path, out: Path, extra_inc: list[str] = None):
    cmd = [str(NASM), "-f", "bin", f"-I{INC}"]
    if extra_inc:
        for inc in extra_inc:
            cmd.append(f"-I{inc}")
    cmd.extend([str(src), "-o", str(out)])
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        print(f"NASM FAILED on {src}:\n{res.stderr}", file=sys.stderr)
        sys.exit(1)


def build_all(autoexec_extra: str = "") -> Path:
    BUILD.mkdir(parents=True, exist_ok=True)

    # 1. MBR (446 B) + Boot Sector VBR (512 B)
    run_nasm(ROOT / "src/boot/mbr.asm", BUILD / "mbr.bin")
    mbr_code = (BUILD / "mbr.bin").read_bytes()
    assert len(mbr_code) == 446, f"MBR size {len(mbr_code)} != 446"

    run_nasm(ROOT / "src/boot/boot16.asm", BUILD / "boot16.bin")
    vbr = (BUILD / "boot16.bin").read_bytes()
    assert len(vbr) == 512, f"VBR size {len(vbr)} != 512"

    run_nasm(ROOT / "src/boot/boot12.asm", BUILD / "boot12.bin")
    vbr12 = (BUILD / "boot12.bin").read_bytes()
    assert len(vbr12) == 512, f"FAT12 VBR size {len(vbr12)} != 512"

    # 2. Low-Memory Stub (1,520 B) + HMA Kernel (< 65,500 B) + Bootstrap JLITKERN.SYS
    run_nasm(ROOT / "src/kernel/lowstub.asm", BUILD / "lowstub.bin")
    low_len = (BUILD / "lowstub.bin").stat().st_size
    assert low_len == 1520, f"lowstub.bin size {low_len} != 1520"

    run_nasm(ROOT / "src/kernel/hmakern.asm", BUILD / "hmakern.bin", [KINC])
    hma_len = (BUILD / "hmakern.bin").stat().st_size
    assert hma_len < 62000, f"hmakern.bin too large for HMA: {hma_len}"

    run_nasm(ROOT / "src/kernel/jlitkern.asm", BUILD / "JLITKERN.SYS", [BINC])

    # 3. Zero-Conventional-RAM UMB Gaming & CD-ROM Drivers (.SYS)
    run_nasm(ROOT / "src/drivers/jlitvbe.asm",  BUILD / "JLITVBE.SYS")
    run_nasm(ROOT / "src/drivers/jlitmous.asm", BUILD / "JLITMOUS.SYS")
    run_nasm(ROOT / "src/drivers/jlitsb.asm",   BUILD / "JLITSB.SYS")
    run_nasm(ROOT / "src/drivers/jlitcd.asm",   BUILD / "JLITCD.SYS")
    run_nasm(ROOT / "src/drivers/jlitkeyb.asm", BUILD / "JLITKEYB.SYS")

    # 4. UMB-Resident Shell, Installer (SETUP.EXE + SYS.COM) & Utilities
    run_nasm(ROOT / "src/shell/command.asm",    BUILD / "COMMAND.COM")
    run_nasm(ROOT / "src/installer/setup.asm",  BUILD / "SETUP.EXE")
    run_nasm(ROOT / "src/installer/sys.asm",    BUILD / "SYS.COM")
    run_nasm(ROOT / "src/utils/keyb.asm",       BUILD / "KEYB.COM")
    run_nasm(ROOT / "src/utils/xcopy.asm",      BUILD / "XCOPY.COM")
    run_nasm(ROOT / "src/utils/deltree.asm",    BUILD / "DELTREE.COM")
    run_nasm(ROOT / "src/utils/chkdsk.asm",     BUILD / "CHKDSK.COM")
    run_nasm(ROOT / "src/utils/edit.asm",       BUILD / "EDIT.COM")
    run_nasm(ROOT / "src/utils/vbetest.asm",    BUILD / "VBETEST.COM")
    run_nasm(ROOT / "src/utils/sbtest.asm",     BUILD / "SBTEST.COM")
    run_nasm(ROOT / "src/utils/cdtest.asm",     BUILD / "CDTEST.COM")
    run_nasm(ROOT / "src/utils/dpmitest.asm",   BUILD / "DPMITEST.EXE")
    run_nasm(ROOT / "src/utils/selftest.asm",   BUILD / "SELFTEST.COM")

    # 5. 32-Bit Protected-Mode SVGA + SB16/OPL3 + Mouse Arcade Games
    run_nasm(ROOT / "src/games/starblit.asm",   BUILD / "STARBLIT.EXE")
    run_nasm(ROOT / "src/games/starbl32.asm",   BUILD / "STARBL32.EXE")

    # 6. Build CONFIG.SYS, AUTOEXEC.BAT, and README.TXT
    config_sys = (
        "; JLITDOS 6.22 Ultra-Low-Conventional-RAM Gaming Configuration\r\n"
        "DOS=HIGH,UMB\r\n"
        "FILES=48\r\n"
        "BUFFERS=20\r\n"
        "DEVICEHIGH=C:\\DOS\\JLITVBE.SYS\r\n"
        "DEVICEHIGH=C:\\DOS\\JLITMOUS.SYS\r\n"
        "DEVICEHIGH=C:\\DOS\\JLITSB.SYS\r\n"
        "DEVICEHIGH=C:\\DOS\\JLITCD.SYS /D:JLITCD01\r\n"
        "DEVICEHIGH=C:\\DOS\\JLITKEYB.SYS US\r\n"
    ).encode("ascii")

    autoexec_bat = (
        "@ECHO OFF\r\n"
        "PATH=C:\\;C:\\DOS;C:\\GAMES\r\n"
        "PROMPT=$P$G\r\n"
        + (autoexec_extra if autoexec_extra else "")
    ).encode("ascii")

    readme_txt = (
        "=====================================================================\r\n"
        " JLITDOS Version 6.22 - Zero-Low-RAM MS-DOS 6.22 Gaming OS\r\n"
        "=====================================================================\r\n"
        " Architecture:\r\n"
        "   - HMA Resident DOS 6.22 Kernel (FFFF:0010, only 1.5 KB low anchor)\r\n"
        "   - Hardware Shadow-RAM UMB Manager (C800h-EFFFh) + XMS 3.0 + EMS 4.0\r\n"
        "   - Built-in 32-bit DPMI 0.9 Host (auto-yields to game DOS extenders)\r\n"
        "   - JLITVBE.SYS  : UniVBE VESA 2.0/3.0 Driver in UMB (0 B Low RAM)\r\n"
        "   - JLITMOUS.SYS : PS/2 & Serial INT 33h Mouse in UMB (0 B Low RAM)\r\n"
        "   - JLITSB.SYS   : Sound Blaster / PnP + OPL3 Init (0 B Resident)\r\n"
        "   - JLITCD.SYS   : ATAPI IDE CD-ROM + RedBook Audio in UMB (0 B Low)\r\n"
        "   - JLITKEYB.SYS : International Keyboard & CP865 in UMB (0 B Low)\r\n"
        "   - COMMAND.COM  : Command Shell & Batch Engine in UMB (0 B Low RAM)\r\n"
        "\r\n"
        " Commands & Utilities:\r\n"
        "   MEM /C     - Inspect Conventional (636 KB Free!) & Upper Memory\r\n"
        "   EDIT <fn>  - Full-screen text editor (F2/Ctrl+S save, Esc quit)\r\n"
        "   KEYB <XX>  - Switch keyboard live (US, NO, DK, SE, DE, UK, FR)\r\n"
        "   XCOPY / DELTREE / CHKDSK [/F] / SYS - Disk & file utilities\r\n"
        "   SELFTEST   - Run 10-point hardware & OS compatibility test suite\r\n"
        "   VBETEST / SBTEST / CDTEST - Video, Sound Blaster, and CD-ROM tests\r\n"
        "   STARBLIT   - Fast 256-color SVGA space game (LFB + Banked SVGA)\r\n"
        "   STARBL32   - 32-bit TrueColor VESA 2.0 LFB edition of StarBlitz\r\n"
        "=====================================================================\r\n"
    ).encode("ascii")

    # 7. Assemble Partitioned 32 MB FAT16 Bootable Hard Disk Image
    vol = FAT16VolumeBuilder(mbr_code, vbr, total_mb=32, part_lba=63)
    vol.add_file("JLITKERN.SYS", (BUILD / "JLITKERN.SYS").read_bytes(), ATTR_SYSTEM | ATTR_READONLY)
    vol.add_file("COMMAND.COM",  (BUILD / "COMMAND.COM").read_bytes(),  ATTR_ARCHIVE)
    vol.add_file("CONFIG.SYS",   config_sys,  ATTR_ARCHIVE)
    vol.add_file("AUTOEXEC.BAT", autoexec_bat, ATTR_ARCHIVE)
    vol.add_file("README.TXT",   readme_txt,  ATTR_ARCHIVE)

    vol.mkdir("DOS")
    vol.add_file("DOS/SYS.COM",      (BUILD / "SYS.COM").read_bytes())
    vol.add_file("DOS/KEYB.COM",     (BUILD / "KEYB.COM").read_bytes())
    vol.add_file("DOS/XCOPY.COM",    (BUILD / "XCOPY.COM").read_bytes())
    vol.add_file("DOS/DELTREE.COM",  (BUILD / "DELTREE.COM").read_bytes())
    vol.add_file("DOS/CHKDSK.COM",   (BUILD / "CHKDSK.COM").read_bytes())
    vol.add_file("DOS/EDIT.COM",     (BUILD / "EDIT.COM").read_bytes())
    vol.add_file("DOS/JLITVBE.SYS",  (BUILD / "JLITVBE.SYS").read_bytes())
    vol.add_file("DOS/JLITMOUS.SYS", (BUILD / "JLITMOUS.SYS").read_bytes())
    vol.add_file("DOS/JLITSB.SYS",   (BUILD / "JLITSB.SYS").read_bytes())
    vol.add_file("DOS/JLITCD.SYS",   (BUILD / "JLITCD.SYS").read_bytes())
    vol.add_file("DOS/JLITKEYB.SYS", (BUILD / "JLITKEYB.SYS").read_bytes())
    vol.add_file("DOS/VBETEST.COM",  (BUILD / "VBETEST.COM").read_bytes())
    vol.add_file("DOS/SBTEST.COM",   (BUILD / "SBTEST.COM").read_bytes())
    vol.add_file("DOS/CDTEST.COM",   (BUILD / "CDTEST.COM").read_bytes())
    vol.add_file("DOS/DPMITEST.EXE", (BUILD / "DPMITEST.EXE").read_bytes())
    vol.add_file("DOS/SELFTEST.COM", (BUILD / "SELFTEST.COM").read_bytes())

    vol.mkdir("GAMES")
    vol.add_file("GAMES/STARBLIT.EXE", (BUILD / "STARBLIT.EXE").read_bytes())
    vol.add_file("GAMES/STARBL32.EXE", (BUILD / "STARBL32.EXE").read_bytes())

    img_path = BUILD / "jlitdos.img"
    vol.write_image(img_path)
    print(f"[BUILD OK] {img_path} ({img_path.stat().st_size // (1024*1024)} MB FAT16 HDD)")
    print(f"  Low Stub : {low_len} B | HMA Kernel : {hma_len} B | Shell : {(BUILD/'COMMAND.COM').stat().st_size} B (in UMB)")

    # 8. Build Bootable 1.44 MB FAT12 Setup Floppy & El Torito Bootable Setup ISO!
    build_installer_media(vbr12, mbr_code, vbr, readme_txt)
    return img_path


def build_installer_media(
    vbr12: bytes,
    mbr_code: bytes,
    vbr16: bytes,
    readme_txt: bytes,
    setup_cmd: str = "SETUP.EXE\r\n",
) -> tuple[Path, Path]:
    setup_config_sys = (
        "; JLITDOS 6.22 Bootable Setup Disk Configuration (636 KB Free Low RAM!)\r\n"
        "DOS=HIGH,UMB\r\n"
        "FILES=48\r\n"
        "BUFFERS=20\r\n"
        "DEVICEHIGH=A:\\DOS\\JLITVBE.SYS\r\n"
        "DEVICEHIGH=A:\\DOS\\JLITMOUS.SYS\r\n"
        "DEVICEHIGH=A:\\DOS\\JLITSB.SYS\r\n"
        "DEVICEHIGH=A:\\DOS\\JLITCD.SYS /D:JLITCD01\r\n"
        "DEVICEHIGH=A:\\DOS\\JLITKEYB.SYS US\r\n"
    ).encode("ascii")

    setup_autoexec_bat = (
        "@ECHO OFF\r\n"
        "PATH=A:\\;A:\\DOS;A:\\GAMES\r\n"
        "PROMPT=$P$G\r\n"
        + setup_cmd
    ).encode("ascii")

    flop = FAT12FloppyBuilder(vbr12, label="JLITSETUP  ")
    flop.add_file("JLITKERN.SYS", (BUILD / "JLITKERN.SYS").read_bytes(), ATTR_SYSTEM | ATTR_READONLY)
    flop.add_file("COMMAND.COM",  (BUILD / "COMMAND.COM").read_bytes(),  ATTR_ARCHIVE)
    flop.add_file("CONFIG.SYS",   setup_config_sys,  ATTR_ARCHIVE)
    flop.add_file("AUTOEXEC.BAT", setup_autoexec_bat, ATTR_ARCHIVE)
    flop.add_file("SETUP.EXE",    (BUILD / "SETUP.EXE").read_bytes(),    ATTR_ARCHIVE)
    flop.add_file("README.TXT",   readme_txt,        ATTR_ARCHIVE)

    flop.mkdir("INSTALL")
    flop.add_file("INSTALL/MBR.BIN",    mbr_code)
    flop.add_file("INSTALL/BOOT16.BIN", vbr16)
    flop.add_file("INSTALL/BOOT12.BIN", vbr12)

    flop.mkdir("DOS")
    flop.add_file("DOS/SYS.COM",      (BUILD / "SYS.COM").read_bytes())
    flop.add_file("DOS/KEYB.COM",     (BUILD / "KEYB.COM").read_bytes())
    flop.add_file("DOS/XCOPY.COM",    (BUILD / "XCOPY.COM").read_bytes())
    flop.add_file("DOS/DELTREE.COM",  (BUILD / "DELTREE.COM").read_bytes())
    flop.add_file("DOS/CHKDSK.COM",   (BUILD / "CHKDSK.COM").read_bytes())
    flop.add_file("DOS/EDIT.COM",     (BUILD / "EDIT.COM").read_bytes())
    flop.add_file("DOS/JLITVBE.SYS",  (BUILD / "JLITVBE.SYS").read_bytes())
    flop.add_file("DOS/JLITMOUS.SYS", (BUILD / "JLITMOUS.SYS").read_bytes())
    flop.add_file("DOS/JLITSB.SYS",   (BUILD / "JLITSB.SYS").read_bytes())
    flop.add_file("DOS/JLITCD.SYS",   (BUILD / "JLITCD.SYS").read_bytes())
    flop.add_file("DOS/JLITKEYB.SYS", (BUILD / "JLITKEYB.SYS").read_bytes())
    flop.add_file("DOS/SELFTEST.COM", (BUILD / "SELFTEST.COM").read_bytes())
    flop.add_file("DOS/VBETEST.COM",  (BUILD / "VBETEST.COM").read_bytes())
    flop.add_file("DOS/SBTEST.COM",   (BUILD / "SBTEST.COM").read_bytes())
    flop.add_file("DOS/CDTEST.COM",   (BUILD / "CDTEST.COM").read_bytes())
    flop.add_file("DOS/DPMITEST.EXE", (BUILD / "DPMITEST.EXE").read_bytes())

    flop.mkdir("GAMES")
    flop.add_file("GAMES/STARBLIT.EXE", (BUILD / "STARBLIT.EXE").read_bytes())
    flop.add_file("GAMES/STARBL32.EXE", (BUILD / "STARBL32.EXE").read_bytes())

    floppy_path = BUILD / "jlitdos_setup_144m.img"
    floppy_bytes = flop.to_bytes()
    floppy_path.write_bytes(floppy_bytes)

    iso_path = BUILD / "jlitdos_setup.iso"
    build_eltorito_iso(floppy_bytes, iso_path, vol_id="JLITDOS_622_SETUP")

    used_kb = (flop.next_cluster - 2) // 2
    print(f"[SETUP OK] {floppy_path} (1,440 KB Bootable FAT12 Floppy, {used_kb} KB payload)")
    print(f"[ISO   OK] {iso_path} ({iso_path.stat().st_size // 1024} KB El Torito Bootable CD-ROM)")

    # Prepare isolated 86Box Installer VM profile + 64 MB blank target HDD if absent
    target_hdd = BUILD / "installed_hdd.img"
    if not target_hdd.exists():
        target_hdd.write_bytes(b"\x00" * (64 * 1024 * 1024))
    write_86box_installer_cfg(floppy_path, target_hdd)
    return floppy_path, iso_path


def write_86box_installer_cfg(floppy_path: Path, target_hdd: Path):
    vm_dir = BUILD / "86box_installer_vm"
    nvr_dir = vm_dir / "nvr"
    nvr_dir.mkdir(parents=True, exist_ok=True)

    total_sectors = target_hdd.stat().st_size // 512
    cyls = total_sectors // (16 * 63)
    hdd_str = str(target_hdd).replace("\\", "/")
    fdd_str = str(floppy_path).replace("\\", "/")

    cfg = f"""[General]
vid_renderer = qt_software
confirm_save = 0
confirm_exit = 0
confirm_reset = 0
vid_resize = 1

[Machine]
machine = p55t2p4
cpu_family = pentium_p55c
cpu_speed = 200000000
cpu_multi = 3.0
fpu_type = internal
mem_size = 16384
cpu_use_dynarec = 1
time_sync = disabled

[Video]
gfxcard = virge375_pci

[Input devices]
mouse_type = ps2

[Sound]
fm_driver = nuked
sndcard = sbawe32

[Storage controllers]
hdc = internal
fdc = internal

[S3 ViRGE/DX (375) PCI]
memory = 4

[Standard PS/2 Mouse]
buttons = 3

[Sound Blaster AWE32 #1]
base = 0220
emu_base = 0620
base401 = 0330
irq = 5
dma = 1
dma16 = 5
onboard_ram = 512
opl = 1
receive_input = 1

[Floppy and CD-ROM drives]
fdd_01_type = 35_2hd
fdd_01_fn = {fdd_str}
cdrom_01_parameters = 1, atapi
cdrom_01_ide_channel = 1:0
cdrom_01_speed = 24

[Hard disks]
hdd_01_parameters = 63, 16, {cyls}, 0, ide
hdd_01_fn = {hdd_str}
hdd_01_speed = ramdisk
hdd_01_ide_channel = 0:0
"""
    (vm_dir / "86box.cfg").write_text(cfg, encoding="utf-8")


if __name__ == "__main__":
    extra = sys.argv[1] if len(sys.argv) > 1 else ""
    build_all(extra)
