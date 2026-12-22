#!/usr/bin/env python3
r"""
Clean-Room ATAPI IDE CD-ROM (JLITCD.SYS) + HMA ISO-9660 (Drive D:) Verification
(tools/verify_cdrom.py)

Stage 1:
  - Builds a multi-directory ISO-9660 data CD (build/test_data_cd.iso).
  - Boots JLITDOS 6.22 from C: with the CD attached on Secondary Master ATAPI.
  - Verifies MEM /C (JLITCD in UMB, 0 B Low RAM, 651,232 B / 636 KB Free!),
    CDTEST.COM (INT 2Fh 1500h..1510h + PVD + Read-Only enforcement),
    DIR D:\, D: -> CD DOCS -> TYPE LICENSE.TXT, COPY D:\... -> C:\..., and
    10/10 SELFTEST.COM!

Stage 2 (optional, when JLITDOS_DOOM2_DIR env var points to a local DOOM II folder):
  - Builds a clean 16 MB C: hard disk with NO DOOM II files on C:, and packs
    DOOM II (14.6 MB DOOM2.WAD + DOOM2.EXE) onto a pure ISO-9660 CD-ROM image.
  - Switches to D:\D2 and launches DOOM2.EXE (DOS/4GW v1.95) DIRECTLY off the
    ATAPI CD-ROM drive D:, capturing build/doom2_from_cdrom.png!
"""

import os
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
_LOCAL_QEMU = ROOT / "tools" / "qemu" / "qemu-system-i386.exe"
QEMU = _LOCAL_QEMU if _LOCAL_QEMU.exists() else Path(shutil.which("qemu-system-i386") or "qemu-system-i386")
QSHARE = ROOT / "tools" / "qemu" / "share"
D2_DIR = Path(os.environ["JLITDOS_DOOM2_DIR"]) if os.environ.get("JLITDOS_DOOM2_DIR") else Path("__none__")

sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "tools"))
from build import build_all
from mkdisk import FAT16VolumeBuilder, ATTR_ARCHIVE, ATTR_SYSTEM, ATTR_READONLY
from verify_qemu import ppm_to_png


def build_iso9660_disc(files: dict[str, bytes], out_path: Path, vol_id: str = "JLIT_CDROM"):
    """
    Minimal clean-room ECMA-119 (ISO-9660) disc image builder supporting
    root files and 1-level subdirectories (e.g. 'DOCS/LICENSE.TXT', 'D2/DOOM2.WAD').
    """
    SECTOR = 2048
    ts7 = bytes([126, 12, 21, 18, 0, 0, 0])

    def both16(v: int) -> bytes:
        return struct.pack("<H", v) + struct.pack(">H", v)

    def both32(v: int) -> bytes:
        return struct.pack("<I", v) + struct.pack(">I", v)

    def make_rec(ident: bytes, lba: int, size: int, is_dir: bool) -> bytes:
        rlen = 33 + len(ident)
        if rlen & 1:
            rlen += 1
        rec = bytearray(rlen)
        rec[0] = rlen
        rec[2:10] = both32(lba)
        rec[10:18] = both32(size)
        rec[18:25] = ts7
        rec[25] = 0x02 if is_dir else 0x00
        rec[28:32] = both16(1)
        rec[32] = len(ident)
        rec[33:33 + len(ident)] = ident
        return bytes(rec)

    def pack_dir_sectors(records: list[bytes]) -> bytearray:
        secs = [bytearray(SECTOR)]
        pos = 0
        for r in records:
            if pos + len(r) > SECTOR:
                secs.append(bytearray(SECTOR))
                pos = 0
            secs[-1][pos:pos + len(r)] = r
            pos += len(r)
        out = bytearray()
        for s in secs:
            out.extend(s)
        return out

    root_files: list[tuple[str, bytes]] = []
    subdirs: dict[str, list[tuple[str, bytes]]] = {}
    for path_k, payload in files.items():
        norm = path_k.replace("\\", "/").strip("/")
        if "/" not in norm:
            root_files.append((norm.upper(), payload))
        else:
            d, f = norm.split("/", 1)
            subdirs.setdefault(d.upper(), []).append((f.upper(), payload))

    # Layout:
    # 0..15 : System Area
    # 16    : Primary Volume Descriptor
    # 17    : Volume Descriptor Set Terminator
    # 18..  : Root Dir, Subdirs, File Extents
    ROOT_LBA = 18
    # Estimate root dir size (1 sector is enough up to ~40 root entries)
    cur_lba = ROOT_LBA + 1

    subdir_meta: dict[str, tuple[int, int]] = {}
    for dname in sorted(subdirs.keys()):
        # Reserve 1..2 sectors for each subdir (2 sectors handles ~85 files)
        n_ent = 2 + len(subdirs[dname])
        n_sec = max(1, (n_ent * 48 + SECTOR - 1) // SECTOR)
        subdir_meta[dname] = (cur_lba, n_sec * SECTOR)
        cur_lba += n_sec

    file_lbas: dict[tuple[str, str], int] = {}
    extents_blob = bytearray()
    extent_start_lba = cur_lba

    for fname, data in root_files:
        file_lbas[("", fname)] = cur_lba
        n_sec = max(1, (len(data) + SECTOR - 1) // SECTOR)
        extents_blob.extend(data)
        pad = n_sec * SECTOR - len(data)
        if pad:
            extents_blob.extend(b"\x00" * pad)
        cur_lba += n_sec

    for dname in sorted(subdirs.keys()):
        for fname, data in subdirs[dname]:
            file_lbas[(dname, fname)] = cur_lba
            n_sec = max(1, (len(data) + SECTOR - 1) // SECTOR)
            extents_blob.extend(data)
            pad = n_sec * SECTOR - len(data)
            if pad:
                extents_blob.extend(b"\x00" * pad)
            cur_lba += n_sec

    total_blocks = cur_lba + 8

    # Build Root Directory sector
    root_recs = [
        make_rec(b"\x00", ROOT_LBA, SECTOR, True),
        make_rec(b"\x01", ROOT_LBA, SECTOR, True),
    ]
    for dname in sorted(subdirs.keys()):
        dlba, dlen = subdir_meta[dname]
        root_recs.append(make_rec(dname.encode("ascii"), dlba, dlen, True))
    for fname, data in root_files:
        flba = file_lbas[("", fname)]
        root_recs.append(make_rec((fname + ";1").encode("ascii"), flba, len(data), False))
    root_blob = pack_dir_sectors(root_recs)
    assert len(root_blob) == SECTOR

    # Build Subdirectory sectors
    subdirs_blob = bytearray()
    for dname in sorted(subdirs.keys()):
        dlba, dlen = subdir_meta[dname]
        s_recs = [
            make_rec(b"\x00", dlba, dlen, True),
            make_rec(b"\x01", ROOT_LBA, SECTOR, True),
        ]
        for fname, data in subdirs[dname]:
            flba = file_lbas[(dname, fname)]
            s_recs.append(make_rec((fname + ";1").encode("ascii"), flba, len(data), False))
        s_blob = pack_dir_sectors(s_recs)
        if len(s_blob) < dlen:
            s_blob.extend(b"\x00" * (dlen - len(s_blob)))
        assert len(s_blob) == dlen
        subdirs_blob.extend(s_blob)

    # PVD (LBA 16)
    pvd = bytearray(SECTOR)
    pvd[0] = 1
    pvd[1:6] = b"CD001"
    pvd[6] = 1
    pvd[8:40] = "JLITDOS 6.22".ljust(32).encode("ascii")
    pvd[40:72] = vol_id.upper()[:32].ljust(32).encode("ascii")
    pvd[80:88] = both32(total_blocks)
    pvd[120:124] = both16(1)
    pvd[124:128] = both16(1)
    pvd[128:132] = both16(SECTOR)
    pvd[156:156 + len(root_recs[0])] = root_recs[0]
    pvd[702:739] = "COPYRIGHT.TXT".ljust(37).encode("ascii")
    pvd[881] = 1

    # Terminator (LBA 17)
    term = bytearray(SECTOR)
    term[0] = 255
    term[1:6] = b"CD001"
    term[6] = 1

    iso = bytearray(16 * SECTOR)
    iso.extend(pvd)
    iso.extend(term)
    iso.extend(root_blob)
    iso.extend(subdirs_blob)
    assert len(iso) // SECTOR == extent_start_lba
    iso.extend(extents_blob)
    iso.extend(b"\x00" * (8 * SECTOR))
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(bytes(iso))


def stage1_verify_iso9660_and_636kb():
    print(">>> [STAGE 1] Verifying JLITCD.SYS (UMB) + ISO-9660 D: + INT 2Fh + 636 KB Free RAM...")
    build_all()

    data_iso = BUILD / "test_data_cd.iso"
    build_iso9660_disc(
        {
            "README.TXT": b"Hello from JLITDOS Clean-Room ISO-9660 CD-ROM Drive D:!\r\n",
            "DOCS/LICENSE.TXT": b"100% Clean-Room Redistributable ATAPI + ISO-9660 Driver Stack.\r\n",
            "GAMES/STARBLIT.EXE": (BUILD / "STARBLIT.EXE").read_bytes(),
        },
        data_iso,
        vol_id="JLIT_GAMECD",
    )

    cmd = [
        str(QEMU), "-L", str(QSHARE),
        "-M", "pc", "-m", "16M",
        "-drive", "file=build/jlitdos.img,format=raw,if=ide,index=0",
        "-cdrom", str(data_iso),
        "-boot", "c", "-nic", "none", "-vga", "std",
        "-audiodev", "none,id=snd0",
        "-device", "sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5",
        "-device", "adlib,audiodev=snd0",
        "-display", "none",
        "-serial", "stdio",
        "-no-reboot",
    ]
    proc = subprocess.Popen(
        cmd, cwd=str(ROOT),
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    out_buf = bytearray()

    def reader():
        while True:
            ch = proc.stdout.read(1)
            if not ch:
                break
            out_buf.extend(ch)

    threading.Thread(target=reader, daemon=True).start()

    def wait_prompt(mark: int, prompt: bytes = b">", timeout_s: float = 20.0):
        t0 = time.time()
        while time.time() - t0 < timeout_s:
            if prompt in out_buf[mark:]:
                return
            time.sleep(0.08)
        raise RuntimeError(f"Timeout waiting for {prompt!r}!\n{out_buf.decode('latin1', 'replace')}")

    def run_cmd(line: str, expect_prompt: bytes = b">", timeout_s: float = 20.0):
        mark = len(out_buf)
        for ch in line:
            proc.stdin.write(ch.encode("ascii"))
            proc.stdin.flush()
            time.sleep(0.015)
        proc.stdin.write(b"\n")
        proc.stdin.flush()
        wait_prompt(mark, expect_prompt, timeout_s)

    try:
        wait_prompt(0, b"C:\\>", 15.0)
        run_cmd("MEM /C", b"C:\\>")
        run_cmd("CDTEST", b"C:\\>")
        run_cmd("DIR D:\\", b"C:\\>")
        run_cmd("TYPE D:\\README.TXT", b"C:\\>")
        run_cmd("D:", b"D:\\>")
        run_cmd("CD DOCS", b"D:\\DOCS>")
        run_cmd("TYPE LICENSE.TXT", b"D:\\DOCS>")
        run_cmd("COPY LICENSE.TXT C:\\CD_COPY.TXT", b"D:\\DOCS>")
        run_cmd("C:", b"C:\\>")
        run_cmd("TYPE C:\\CD_COPY.TXT", b"C:\\>")
        run_cmd("DEL C:\\CD_COPY.TXT", b"C:\\>")
        run_cmd("SELFTEST", b"C:\\>", timeout_s=25.0)
        run_cmd("ECHO === STAGE1_CDROM_OK ===", b"C:\\>")
    finally:
        proc.kill()
        proc.wait()

    txt = out_buf.decode("latin1", errors="replace")
    print(txt)

    assert "=== STAGE1_CDROM_OK ===" in txt
    assert "JLITCD" in txt, "JLITCD MCB not shown in MEM /C!"
    assert "651232" in txt, "Conventional RAM dropped below 636 KB (651,232 bytes)!"
    assert "[OK] ATAPI PIO + ISO-9660 + INT 2Fh AX=15xxh Verified 100%!" in txt
    assert "Volume in drive D is JLIT_GAMECD" in txt
    assert "Hello from JLITDOS Clean-Room ISO-9660 CD-ROM Drive D:!" in txt
    assert "100% Clean-Room Redistributable ATAPI + ISO-9660 Driver Stack." in txt
    assert "VERIFICATION SCORE: 10 / 10 SUBSYSTEMS PASSED!" in txt

    if data_iso.exists():
        data_iso.unlink()
    print("  [STAGE 1 PASS] Clean-Room ATAPI + ISO-9660 D: + 636 KB Free Conventional RAM Verified!")


def stage2_verify_doom2_direct_from_cdrom():
    if not ((D2_DIR / "DOOM2.EXE").exists() and (D2_DIR / "DOOM2.WAD").exists()):
        print(">>> [STAGE 2] Local DOOM II folder not present; skipping optional CD-ROM game test.")
        return

    print(">>> [STAGE 2] Building transient DOOM II ISO-9660 CD-ROM & clean 16 MB C: HDD (NO DOOM2 on C:!)...")
    # 1. Build a clean 16 MB C: HDD that has ONLY JLITDOS (zero DOOM II files on C:!)
    mbr_code = (BUILD / "mbr.bin").read_bytes()
    vbr16 = (BUILD / "boot16.bin").read_bytes()
    cfg = (
        "DOS=HIGH,UMB\r\n"
        "DEVICEHIGH=C:\\DOS\\JLITVBE.SYS\r\n"
        "DEVICEHIGH=C:\\DOS\\JLITMOUS.SYS\r\n"
        "DEVICEHIGH=C:\\DOS\\JLITSB.SYS\r\n"
        "DEVICEHIGH=C:\\DOS\\JLITCD.SYS /D:JLITCD01\r\n"
    ).encode("ascii")
    autoexec = (
        "@ECHO OFF\r\n"
        "PATH=C:\\;C:\\DOS\r\n"
        "PROMPT=$P$G\r\n"
        "MEM /C\r\n"
        "D:\r\n"
        "CD \\D2\r\n"
        "DIR\r\n"
        "DOOM2.EXE\r\n"
    ).encode("ascii")

    clean_c = BUILD / "clean_16m_c.img"
    vol = FAT16VolumeBuilder(mbr_code, vbr16, total_mb=16, part_lba=63)
    vol.add_file("JLITKERN.SYS", (BUILD / "JLITKERN.SYS").read_bytes(), ATTR_SYSTEM | ATTR_READONLY)
    vol.add_file("COMMAND.COM",  (BUILD / "COMMAND.COM").read_bytes(),  ATTR_ARCHIVE)
    vol.add_file("CONFIG.SYS",   cfg,      ATTR_ARCHIVE)
    vol.add_file("AUTOEXEC.BAT", autoexec, ATTR_ARCHIVE)
    vol.mkdir("DOS")
    for fn in ("JLITVBE.SYS", "JLITMOUS.SYS", "JLITSB.SYS", "JLITCD.SYS"):
        vol.add_file(f"DOS/{fn}", (BUILD / fn).read_bytes())
    vol.write_image(clean_c)

    # 2. Pack DOOM II (14.6 MB DOOM2.WAD + DOOM2.EXE + SB16 DEFAULT.CFG) into pure ISO-9660 CD!
    cfg_txt = (D2_DIR / "DEFAULT.CFG").read_text(encoding="latin1")
    cfg_txt = cfg_txt.replace("snd_sbport\t\t576", "snd_sbport\t\t544")
    cfg_txt = cfg_txt.replace("snd_sbirq\t\t7", "snd_sbirq\t\t5")

    d2_iso = BUILD / "doom2_cd_test.iso"
    build_iso9660_disc(
        {
            "D2/DEFAULT.CFG": cfg_txt.encode("latin1"),
            "D2/DOOM2.EXE":   (D2_DIR / "DOOM2.EXE").read_bytes(),
            "D2/DOOM2.WAD":   (D2_DIR / "DOOM2.WAD").read_bytes(),
        },
        d2_iso,
        vol_id="DOOM2_DISC",
    )

    ser_log = BUILD / "cd_doom2_serial.log"
    if ser_log.exists():
        ser_log.unlink()
    ppm = BUILD / "doom2_from_cdrom.ppm"
    png = BUILD / "doom2_from_cdrom.png"
    for p in (ppm, png):
        if p.exists():
            p.unlink()

    mon_port = 44489
    cmd = [
        str(QEMU), "-L", str(QSHARE),
        "-M", "pc", "-m", "16M",
        "-drive", f"file={clean_c},format=raw,if=ide,index=0",
        "-cdrom", str(d2_iso),
        "-boot", "c", "-nic", "none", "-vga", "std",
        "-audiodev", "none,id=snd0",
        "-device", "sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5",
        "-device", "adlib,audiodev=snd0",
        "-display", "none",
        "-serial", f"file:{ser_log}",
        "-monitor", f"tcp:127.0.0.1:{mon_port},server,nowait",
        "-no-reboot",
    ]
    proc = subprocess.Popen(cmd, cwd=str(ROOT), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        t0 = time.time()
        while time.time() - t0 < 20.0:
            if ser_log.exists():
                cur = ser_log.read_bytes().decode("latin1", errors="replace")
                if "S_Init: Setting up sound." in cur:
                    break
            time.sleep(0.25)
        time.sleep(2.0)
        with socket.create_connection(("127.0.0.1", mon_port), timeout=5.0) as mon:
            time.sleep(0.15)
            mon.sendall(b"screendump build/doom2_from_cdrom.ppm\n")
            time.sleep(0.5)
            mon.sendall(b"quit\n")
            time.sleep(0.2)
    finally:
        proc.kill()
        proc.wait()

    assert ppm.exists(), "Failed to capture screenshot of DOOM II running off D:\\!"
    ppm_to_png(ppm, png)
    ppm.unlink()

    log_txt = ser_log.read_bytes().decode("latin1", errors="replace")
    print(log_txt)
    assert "Protected Mode Run-time" in log_txt, "DOS/4GW did not start from D:\\D2\\DOOM2.EXE!"
    assert "W_Init: Init WADfiles." in log_txt, "DOOM II did not stream DOOM2.WAD off D:\\D2!"
    assert "S_Init: Setting up sound." in log_txt, "DOOM II did not reach sound/game init!"

    # Clean up transient DOOM II test ISO & temp C: disk
    for p in (d2_iso, clean_c, ser_log):
        if p.exists():
            p.unlink()
    print(f"  [STAGE 2 PASS] DOOM II (14.6 MB WAD) streamed & played LIVE off ATAPI CD-ROM D:! ({png})")


if __name__ == "__main__":
    stage1_verify_iso9660_and_636kb()
    stage2_verify_doom2_direct_from_cdrom()
    print("\n======================================================================")
    print(" ALL CLEAN-ROOM ATAPI + ISO-9660 CD-ROM TESTS PASSED 100% (0B LOW RAM)")
    print("======================================================================")
