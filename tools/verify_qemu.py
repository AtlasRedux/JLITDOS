#!/usr/bin/env python3
"""
JLITDOS Automated QEMU Hardware Boot & Verification Harness (tools/verify_qemu.py)
"""

import shutil
import socket
import struct
import subprocess
import sys
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_LOCAL_QEMU = ROOT / "tools" / "qemu" / "qemu-system-i386.exe"
QEMU = _LOCAL_QEMU if _LOCAL_QEMU.exists() else Path(shutil.which("qemu-system-i386") or "qemu-system-i386")
QSHARE = ROOT / "tools" / "qemu" / "share"
QEMU_PREFIX = [str(QEMU)] + (["-L", str(QSHARE)] if QSHARE.exists() else [])
BUILD = ROOT / "build"

sys.path.insert(0, str(ROOT))
from build import build_all


def ppm_to_png(ppm_path: Path, png_path: Path):
    """Pure-Python P6 PPM -> PNG converter (zero external dependencies)."""
    raw = ppm_path.read_bytes()
    idx = 0

    def next_tok():
        nonlocal idx
        while idx < len(raw) and raw[idx:idx+1] in (b" ", b"\t", b"\r", b"\n", b"#"):
            if raw[idx:idx+1] == b"#":
                while idx < len(raw) and raw[idx:idx+1] != b"\n":
                    idx += 1
            else:
                idx += 1
        start = idx
        while idx < len(raw) and raw[idx:idx+1] not in (b" ", b"\t", b"\r", b"\n"):
            idx += 1
        return raw[start:idx].decode("ascii")

    magic = next_tok()
    assert magic == "P6", f"Unexpected PPM magic: {magic}"
    w = int(next_tok())
    h = int(next_tok())
    maxv = int(next_tok())
    idx += 1  # single whitespace byte before raster
    pixels = raw[idx:idx + w * h * 3]

    rows = bytearray()
    stride = w * 3
    for y in range(h):
        rows.append(0)  # Filter type 0 (None)
        rows.extend(pixels[y * stride:(y + 1) * stride])

    def chunk(tag: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(rows), 6)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")
    png_path.write_bytes(png)


def run_serial_test_suite() -> str:
    test_autoexec = (
        "VER\r\n"
        "SET\r\n"
        "MEM /C\r\n"
        "SELFTEST\r\n"
        "VBETEST /AUTO\r\n"
        "STARBLIT /DEMO\r\n"
        "STARBL32 /DEMO\r\n"
        "MEM\r\n"
        "ECHO === ALL_QEMU_TESTS_COMPLETE ===\r\n"
    )
    img = build_all(test_autoexec)

    log_file = BUILD / "qemu_serial_test.log"
    if log_file.exists():
        log_file.unlink()

    cmd = QEMU_PREFIX + [
        "-M", "pc", "-m", "16M",
        "-drive", "file=build/jlitdos.img,format=raw,if=ide,index=0",
        "-boot", "c",
        "-nic", "none",
        "-vga", "std",
        "-audiodev", "none,id=snd0",
        "-device", "sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5",
        "-device", "adlib,audiodev=snd0",
        "-display", "none",
        "-serial", "file:build/qemu_serial_test.log",
        "-no-reboot",
    ]

    proc = subprocess.Popen(cmd, cwd=str(ROOT), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    deadline = time.time() + 12.0

    try:
        while time.time() < deadline:
            if proc.poll() is not None:
                break
            if log_file.exists():
                data = log_file.read_bytes()
                if b"=== ALL_QEMU_TESTS_COMPLETE ===" in data:
                    time.sleep(0.2)
                    break
            time.sleep(0.1)
    finally:
        proc.kill()
        out, _ = proc.communicate()
        if out:
            print("[QEMU STDERR/STDOUT]:", out.decode("latin1", errors="replace"))

    text = log_file.read_bytes().decode("latin1", errors="replace") if log_file.exists() else ""
    return text


def capture_svga_game_screenshot() -> Path:
    img = build_all("STARBLIT /HOLD\r\n")
    ppm_path = BUILD / "starblit_svga.ppm"
    png_path = BUILD / "starblit_svga.png"
    if ppm_path.exists():
        ppm_path.unlink()

    mon_port = 44451
    cmd = QEMU_PREFIX + [
        "-M", "pc", "-m", "16M",
        "-drive", f"file={img},format=raw,if=ide,index=0",
        "-boot", "c",
        "-nic", "none",
        "-vga", "std",
        "-audiodev", "none,id=snd0",
        "-device", "sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5",
        "-device", "adlib,audiodev=snd0",
        "-display", "none",
        "-serial", "null",
        "-monitor", f"tcp:127.0.0.1:{mon_port},server,nowait",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        time.sleep(3.2)  # Give boot + 28 frames of 640x480x32 VESA 2.0 rendering time
        with socket.create_connection(("127.0.0.1", mon_port), timeout=5.0) as s:
            time.sleep(0.1)
            ppm_escaped = str(ppm_path).replace("\\", "/")
            s.sendall(f"screendump {ppm_escaped}\n".encode("ascii"))
            time.sleep(0.5)
            s.sendall(b"quit\n")
            time.sleep(0.2)
    finally:
        proc.kill()
        proc.wait()

    if ppm_path.exists():
        ppm_to_png(ppm_path, png_path)
    return png_path


if __name__ == "__main__":
    print(">>> Running QEMU Full Boot & 10-Subsystem Hardware Test Suite...")
    log = run_serial_test_suite()
    print(log)

    print(">>> Capturing 640x480x32 VESA 2.0 LFB Screenshot of STARBLIT.EXE...")
    png = capture_svga_game_screenshot()
    print(f"Screenshot written: {png} (exists={png.exists()})")

    print(">>> Restoring clean interactive AUTOEXEC.BAT image for user...")
    build_all("MEM\r\n")
