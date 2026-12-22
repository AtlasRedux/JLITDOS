#!/usr/bin/env python3
"""
JLITDOS Bootable FAT16 Hard Disk Image Builder (tools/mkdisk.py)

Creates a partitioned MBR + FAT16 Fixed Disk image (32 MB default, C: drive 0x80)
with our custom MBR + VBR (boot16.bin) and populates root & subdirectories
with JLITKERN.SYS, COMMAND.COM, CONFIG.SYS, AUTOEXEC.BAT, drivers, utilities,
and games with MS-DOS 6.22 compatible 8.3 directory entries and attributes.
"""

import os
import struct
import sys
from pathlib import Path

ATTR_READONLY  = 0x01
ATTR_HIDDEN    = 0x02
ATTR_SYSTEM    = 0x04
ATTR_VOLUME_ID = 0x08
ATTR_DIRECTORY = 0x10
ATTR_ARCHIVE   = 0x20


def build_mbr(mbr_code_446: bytes, part_lba_start: int, part_sectors: int, heads: int = 16, spt: int = 63) -> bytes:
    """Create a clean 512-byte x86 MBR from assembled 446-byte NASM mbr.bin + partition table."""
    assert len(mbr_code_446) == 446, f"mbr.bin must be 446 bytes, got {len(mbr_code_446)}"
    mbr = bytearray(512)
    mbr[:446] = mbr_code_446

    def lba_to_chs_bytes(lba: int) -> bytes:
        c = lba // (heads * spt)
        rem = lba % (heads * spt)
        h = rem // spt
        s = (rem % spt) + 1
        if c > 1023:
            c = 1023
        return bytes([h & 0xFF, ((c >> 2) & 0xC0) | (s & 0x3F), c & 0xFF])

    start_chs = lba_to_chs_bytes(part_lba_start)
    end_chs = lba_to_chs_bytes(part_lba_start + part_sectors - 1)
    # Partition 1 @ 0x1BE: Active (0x80), Type 0x06 (FAT16B)
    mbr[0x1BE] = 0x80
    mbr[0x1BF:0x1C2] = start_chs
    mbr[0x1C2] = 0x06
    mbr[0x1C3:0x1C6] = end_chs
    struct.pack_into("<II", mbr, 0x1C6, part_lba_start, part_sectors)
    mbr[510] = 0x55
    mbr[511] = 0xAA
    return bytes(mbr)


def format_83_name(name: str) -> bytes:
    name = name.upper().strip()
    if name == ".":
        return b".          "
    if name == "..":
        return b"..         "
    if "." in name:
        stem, ext = name.split(".", 1)
    else:
        stem, ext = name, ""
    return (stem[:8].ljust(8) + ext[:3].ljust(3)).encode("ascii")


def dos_date_time() -> tuple[int, int]:
    # 1994-06-22 06:22:00 (MS-DOS 6.22 tribute timestamp!)
    year = 1994 - 1980
    month = 6
    day = 22
    dos_date = (year << 9) | (month << 5) | day
    dos_time = (6 << 11) | (22 << 5) | 0
    return dos_time, dos_date


class FAT16VolumeBuilder:
    def __init__(self, mbr_code_446: bytes, vbr_template: bytes, total_mb: int = 32, part_lba: int = 63):
        self.mbr_code_446 = mbr_code_446
        self.heads = 16
        self.spt = 63
        cyls = (total_mb * 1024 * 2) // (self.heads * self.spt)
        self.disk_sectors = cyls * self.heads * self.spt
        self.part_lba = part_lba
        self.part_sectors = self.disk_sectors - self.part_lba

        self.bytes_per_sec = 512
        self.sec_per_clus = 4       # 2 KB clusters -> ~16,300 clusters (>4085 so true FAT16!)
        self.reserved_secs = 1
        self.num_fats = 2
        self.root_entries = 512
        self.root_secs = (self.root_entries * 32) // 512
        # Calculate secs_per_fat for FAT16
        max_clusters = self.part_sectors // self.sec_per_clus + 2
        self.secs_per_fat = (max_clusters * 2 + 511) // 512

        self.fat_lba_rel = self.reserved_secs
        self.root_lba_rel = self.fat_lba_rel + self.num_fats * self.secs_per_fat
        self.data_lba_rel = self.root_lba_rel + self.root_secs
        self.total_clusters = (self.part_sectors - self.data_lba_rel) // self.sec_per_clus

        assert 4086 <= self.total_clusters < 65525, f"Invalid FAT16 cluster count: {self.total_clusters}"

        # Patch VBR BPB
        assert len(vbr_template) == 512, "VBR must be 512 bytes"
        vbr = bytearray(vbr_template)
        struct.pack_into("<HBHBHHBHHHII", vbr, 0x0B,
                         self.bytes_per_sec,
                         self.sec_per_clus,
                         self.reserved_secs,
                         self.num_fats,
                         self.root_entries,
                         self.part_sectors if self.part_sectors < 65536 else 0,
                         0xF8,
                         self.secs_per_fat,
                         self.spt,
                         self.heads,
                         self.part_lba,
                         self.part_sectors if self.part_sectors >= 65536 else 0)
        vbr[0x24] = 0x80
        self.vbr = bytes(vbr)

        self.fat = [0] * (self.secs_per_fat * 256)
        self.fat[0] = 0xFFF8
        self.fat[1] = 0xFFFF
        self.next_cluster = 2

        self.root_dir = bytearray(self.root_entries * 32)
        self.root_count = 0
        self.cluster_data: dict[int, bytes] = {}
        self.subdirs: dict[str, tuple[int, bytearray, int]] = {}

        # Volume Label entry in root dir
        self._add_root_raw(b"JLITDOS622 ", ATTR_VOLUME_ID, 0, 0)

    def _alloc_chain(self, payload: bytes) -> int:
        clus_bytes = self.sec_per_clus * 512
        if len(payload) == 0:
            return 0
        num_clus = (len(payload) + clus_bytes - 1) // clus_bytes
        first = self.next_cluster
        for i in range(num_clus):
            c = self.next_cluster
            self.next_cluster += 1
            chunk = payload[i * clus_bytes:(i + 1) * clus_bytes]
            if len(chunk) < clus_bytes:
                chunk = chunk + b"\x00" * (clus_bytes - len(chunk))
            self.cluster_data[c] = chunk
            self.fat[c] = (c + 1) if (i + 1 < num_clus) else 0xFFFF
        return first

    def _add_root_raw(self, name11: bytes, attr: int, start_clus: int, size: int):
        t, d = dos_date_time()
        off = self.root_count * 32
        struct.pack_into("<11sB10sHHHI", self.root_dir, off,
                         name11, attr, b"\x00" * 10, t, d, start_clus, size)
        self.root_count += 1

    def mkdir(self, dirname: str):
        key = dirname.upper().strip("/\\")
        if key in self.subdirs:
            return
        clus_bytes = self.sec_per_clus * 512
        buf = bytearray(clus_bytes)
        c = self.next_cluster
        self.next_cluster += 1
        self.fat[c] = 0xFFFF
        t, d = dos_date_time()
        struct.pack_into("<11sB10sHHHI", buf, 0,  format_83_name("."),  ATTR_DIRECTORY, b"\x00"*10, t, d, c, 0)
        struct.pack_into("<11sB10sHHHI", buf, 32, format_83_name(".."), ATTR_DIRECTORY, b"\x00"*10, t, d, 0, 0)
        self.subdirs[key] = (c, buf, 2)
        self._add_root_raw(format_83_name(key), ATTR_DIRECTORY, c, 0)

    def add_file(self, dest_path: str, data: bytes, attr: int = ATTR_ARCHIVE):
        norm = dest_path.replace("\\", "/").strip("/")
        start_clus = self._alloc_chain(data)
        if "/" not in norm:
            self._add_root_raw(format_83_name(norm), attr, start_clus, len(data))
        else:
            dname, fname = norm.split("/", 1)
            self.mkdir(dname)
            c, buf, count = self.subdirs[dname.upper()]
            t, d = dos_date_time()
            struct.pack_into("<11sB10sHHHI", buf, count * 32,
                             format_83_name(fname), attr, b"\x00" * 10, t, d, start_clus, len(data))
            self.subdirs[dname.upper()] = (c, buf, count + 1)

    def write_image(self, out_path: Path):
        for c, buf, _ in self.subdirs.values():
            self.cluster_data[c] = bytes(buf)

        out_path.parent.mkdir(parents=True, exist_ok=True)
        with open(out_path, "wb") as f:
            # 1. Sector 0: MBR, Sectors 1..part_lba-1: padding
            f.write(build_mbr(self.mbr_code_446, self.part_lba, self.part_sectors, self.heads, self.spt))
            f.write(b"\x00" * ((self.part_lba - 1) * 512))

            # 2. Partition VBR
            f.write(self.vbr)

            # 3. Two FAT16 tables
            fat_bytes = bytearray(self.secs_per_fat * 512)
            for idx, val in enumerate(self.fat):
                struct.pack_into("<H", fat_bytes, idx * 2, val & 0xFFFF)
            for _ in range(self.num_fats):
                f.write(fat_bytes)

            # 4. Root Directory
            f.write(self.root_dir)

            # 5. Data Clusters
            clus_bytes = self.sec_per_clus * 512
            zero_clus = b"\x00" * clus_bytes
            for c in range(2, 2 + self.total_clusters):
                f.write(self.cluster_data.get(c, zero_clus))

            # Pad remaining trailing sectors in disk geometry
            written_secs = self.part_lba + self.data_lba_rel + self.total_clusters * self.sec_per_clus
            if written_secs < self.disk_sectors:
                f.write(b"\x00" * ((self.disk_sectors - written_secs) * 512))


if __name__ == "__main__":
    print("FAT16VolumeBuilder module ready.")
