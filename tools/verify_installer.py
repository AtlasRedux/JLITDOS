#!/usr/bin/env python3
"""
End-to-End Headless Verification Suite for JLITDOS 6.22 Installer
(tools/verify_installer.py)

Tests:
  1. Booting 1.44 MB FAT12 Setup Floppy (jlitdos_setup_144m.img) against an
     all-zero 128 MB raw file (blank_128m.img), driving the MS-DOS 6.22
     Blue-Screen TUI SETUP.EXE interactively via QEMU monitor, and capturing
     PNG screenshots of all 4 TUI screens.
  2. Detaching all boot media and cold-booting ONLY the newly partitioned,
     formatted, and installed 128 MB Hard Disk (C:), verifying 636 KB
     (651,232 bytes) free Conventional RAM in MEM /C and 10/10 PASS in SELFTEST!
  3. Booting the El Torito Bootable CD-ROM ISO (jlitdos_setup.iso, -boot d)
     against a blank 32 MB disk, installing via SETUP.EXE, and verifying
     standalone SYS.COM ("SYS C:" -> "System transferred").
"""

import shutil
import socket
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
QEMU_PREFIX = [str(QEMU)] + (["-L", str(QSHARE)] if QSHARE.exists() else [])

sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "tools"))
from build import build_all
from verify_qemu import ppm_to_png


def hmp_cmd(sock: socket.socket, cmd: str, delay: float = 0.25) -> str:
    sock.sendall((cmd + "\n").encode("ascii"))
    time.sleep(delay)
    sock.setblocking(False)
    chunks = []
    try:
        while True:
            data = sock.recv(16384)
            if not data:
                break
            chunks.append(data)
    except (BlockingIOError, ConnectionResetError, OSError):
        pass
    finally:
        try:
            sock.setblocking(True)
        except OSError:
            pass
    return b"".join(chunks).decode("latin1", errors="replace")


def wait_for_serial_text(log_path: Path, needle: str, timeout: float = 20.0) -> str:
    t0 = time.time()
    while time.time() - t0 < timeout:
        if log_path.exists():
            txt = log_path.read_bytes().decode("latin1", errors="replace")
            if needle in txt:
                return txt
        time.sleep(0.15)
    cur = log_path.read_bytes().decode("latin1", errors="replace") if log_path.exists() else ""
    raise RuntimeError(f"Timed out waiting for '{needle}' in {log_path}!\nLog so far:\n{cur}")


def stage1_floppy_install_128mb() -> Path:
    print(">>> [STAGE 1] Booting 1.44 MB FAT12 Setup Floppy against all-zero 128 MB HDD...")
    blank_128m = BUILD / "blank_128m.img"
    blank_128m.write_bytes(b"\x00" * (128 * 1024 * 1024))
    assert blank_128m.stat().st_size == 134217728

    ser_log = BUILD / "installer_stage1.log"
    if ser_log.exists():
        ser_log.unlink()

    for name in ("setup_welcome", "setup_config", "setup_progress", "setup_complete"):
        for ext in (".ppm", ".png"):
            p = BUILD / f"{name}{ext}"
            if p.exists():
                p.unlink()

    mon_port = 44481
    cmd = QEMU_PREFIX + [
        "-M", "pc", "-m", "16M",
        "-fda", "build/jlitdos_setup_144m.img",
        "-drive", "file=build/blank_128m.img,format=raw,if=ide,index=0",
        "-boot", "a", "-nic", "none", "-vga", "std",
        "-audiodev", "none,id=snd0",
        "-device", "sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5",
        "-device", "adlib,audiodev=snd0",
        "-display", "none",
        "-serial", "file:build/installer_stage1.log",
        "-monitor", f"tcp:127.0.0.1:{mon_port},server,nowait",
        "-no-reboot",
    ]
    proc = subprocess.Popen(cmd, cwd=str(ROOT), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        wait_for_serial_text(ser_log, "[SETUP] JLITDOS 6.22 Blue-Screen TUI Installer Started", timeout=15.0)
        time.sleep(0.4)

        with socket.create_connection(("127.0.0.1", mon_port), timeout=5.0) as mon:
            time.sleep(0.15)
            # 1. Capture Screen 1: Welcome & Detected Hardware Summary
            hmp_cmd(mon, "screendump build/setup_welcome.ppm", delay=0.35)

            # 2. Press ENTER -> Advance to Screen 2: Partition/FAT16 Plan & Checkboxes
            hmp_cmd(mon, "sendkey ret", delay=0.45)
            hmp_cmd(mon, "screendump build/setup_config.ppm", delay=0.35)

            # 3. Press ENTER -> Launch Partition, Format & File Copy!
            hmp_cmd(mon, "sendkey ret", delay=0.30)
            # Capture mid-install progress bar screenshot!
            hmp_cmd(mon, "screendump build/setup_progress.ppm", delay=0.25)

            # 4. Wait for 100% completion on serial telemetry, then capture Screen 4
            wait_for_serial_text(ser_log, "[SETUP] INSTALLATION COMPLETE (100%)", timeout=25.0)
            time.sleep(0.35)
            hmp_cmd(mon, "screendump build/setup_complete.ppm", delay=0.35)

            # 5. Press F3 to exit Setup cleanly to live A:\> prompt, then quit QEMU
            hmp_cmd(mon, "sendkey f3", delay=0.5)
            hmp_cmd(mon, "quit", delay=0.2)
    finally:
        proc.kill()
        proc.wait()

    for name in ("setup_welcome", "setup_config", "setup_progress", "setup_complete"):
        ppm = BUILD / f"{name}.ppm"
        png = BUILD / f"{name}.png"
        assert ppm.exists(), f"Missing screenshot {ppm}"
        ppm_to_png(ppm, png)
        print(f"  [SCREENSHOT OK] {png} ({png.stat().st_size} bytes)")

    print(ser_log.read_bytes().decode("latin1", errors="replace"))
    return blank_128m


def stage2_boot_installed_128mb(hdd_path: Path):
    print(">>> [STAGE 2] Cold-booting freshly installed 128 MB HDD alone (-boot c, no floppy/ISO)...")
    cmd = QEMU_PREFIX + [
        "-M", "pc", "-m", "16M",
        "-drive", f"file={hdd_path},format=raw,if=ide,index=0",
        "-boot", "c", "-nic", "none", "-vga", "std",
        "-audiodev", "none,id=snd0",
        "-device", "sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5",
        "-device", "adlib,audiodev=snd0",
        "-display", "none",
        "-serial", "stdio",
        "-no-reboot",
    ]
    proc = subprocess.Popen(
        cmd,
        cwd=str(ROOT),
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    out_buf = bytearray()

    def reader():
        while True:
            ch = proc.stdout.read(1)
            if not ch:
                break
            out_buf.extend(ch)

    t_rd = threading.Thread(target=reader, daemon=True)
    t_rd.start()

    try:
        # Wait for C:\> prompt from newly installed OS
        t0 = time.time()
        while time.time() - t0 < 15.0:
            if b"C:\\>" in out_buf:
                break
            time.sleep(0.1)
        assert b"C:\\>" in out_buf, f"Installed HDD did not reach C:\\> prompt!\n{out_buf.decode('latin1', 'replace')}"

        def wait_next_prompt(prev_len: int, timeout_s: float = 20.0):
            t_start = time.time()
            while time.time() - t_start < timeout_s:
                if b"C:\\>" in out_buf[prev_len:]:
                    return
                time.sleep(0.1)
            raise RuntimeError(
                f"Timed out waiting for C:\\> prompt!\n{out_buf.decode('latin1', 'replace')}"
            )

        def send_cmd_serial(cmd_str: str, timeout_s: float = 20.0):
            mark = len(out_buf)
            for ch in cmd_str:
                proc.stdin.write(ch.encode("ascii"))
                proc.stdin.flush()
                time.sleep(0.015)
            proc.stdin.write(b"\n")
            proc.stdin.flush()
            wait_next_prompt(mark, timeout_s=timeout_s)

        for cmd_line, tmo in [
            ("VER", 10.0),
            ("MEM /C", 10.0),
            ("DIR", 10.0),
            ("SELFTEST", 25.0),
            ("ECHO === INSTALLED_128MB_OS_VERIFIED ===", 10.0),
        ]:
            send_cmd_serial(cmd_line, timeout_s=tmo)
    finally:
        proc.kill()
        proc.wait()

    full_txt = out_buf.decode("latin1", errors="replace")
    print(full_txt)

    assert "=== INSTALLED_128MB_OS_VERIFIED ===" in full_txt, "Did not finish interactive commands on installed C:!"
    assert "651232" in full_txt, "Expected full 636 KB (651,232 bytes) free Conventional RAM at interactive C:\\>!"
    assert "VERIFICATION SCORE: 10 / 10 SUBSYSTEMS PASSED!" in full_txt, "SELFTEST did not score 10/10 on installed HDD!"
    print("  [STAGE 2 PASS] Freshly partitioned & formatted 128 MB HDD booted natively with 636 KB free RAM & 10/10 PASS!")


def stage3_eltorito_iso_and_sys_com():
    print(">>> [STAGE 3] Booting El Torito CD-ROM ISO (-cdrom jlitdos_setup.iso -boot d) + Testing SYS.COM...")
    blank_32m = BUILD / "blank_32m_iso.img"
    blank_32m.write_bytes(b"\x00" * (32 * 1024 * 1024))

    ser_log = BUILD / "installer_stage3_iso.log"
    if ser_log.exists():
        ser_log.unlink()

    mon_port = 44483
    cmd = QEMU_PREFIX + [
        "-M", "pc", "-m", "16M",
        "-cdrom", "build/jlitdos_setup.iso",
        "-drive", "file=build/blank_32m_iso.img,format=raw,if=ide,index=0",
        "-boot", "d", "-nic", "none", "-vga", "std",
        "-audiodev", "none,id=snd0",
        "-device", "sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5",
        "-device", "adlib,audiodev=snd0",
        "-display", "none",
        "-serial", "file:build/installer_stage3_iso.log",
        "-monitor", f"tcp:127.0.0.1:{mon_port},server,nowait",
        "-no-reboot",
    ]
    proc = subprocess.Popen(cmd, cwd=str(ROOT), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        wait_for_serial_text(ser_log, "[SETUP] JLITDOS 6.22 Blue-Screen TUI Installer Started", timeout=15.0)
        with socket.create_connection(("127.0.0.1", mon_port), timeout=5.0) as mon:
            time.sleep(0.2)
            hmp_cmd(mon, "sendkey ret", delay=0.4)
            hmp_cmd(mon, "sendkey ret", delay=0.4)
            wait_for_serial_text(ser_log, "[SETUP] INSTALLATION COMPLETE (100%)", timeout=25.0)
            time.sleep(0.3)
            # Exit Setup to A:\> prompt via F3 and run standalone "SYS C:"!
            hmp_cmd(mon, "sendkey f3", delay=0.6)
            for key in ("s", "y", "s", "spc", "c", "shift-semicolon", "ret"):
                hmp_cmd(mon, f"sendkey {key}", delay=0.12)
            wait_for_serial_text(ser_log, "System transferred", timeout=10.0)
            hmp_cmd(mon, "quit", delay=0.2)
    finally:
        proc.kill()
        proc.wait()

    iso_txt = ser_log.read_bytes().decode("latin1", errors="replace")
    print(iso_txt)
    assert "System transferred" in iso_txt
    print("  [STAGE 3 PASS] El Torito Bootable CD-ROM ISO + standalone SYS C: verified 100%!")


def main():
    build_all()
    hdd_128m = stage1_floppy_install_128mb()
    stage2_boot_installed_128mb(hdd_128m)
    stage3_eltorito_iso_and_sys_com()
    print("\n======================================================================")
    print(" ALL 3 END-TO-END INSTALLER STAGES (FLOPPY, 128MB COLD BOOT, ISO+SYS) ")
    print(" PASSED 100%!")
    print("======================================================================")


if __name__ == "__main__":
    main()
