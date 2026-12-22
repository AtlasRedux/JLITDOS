#!/usr/bin/env python3
"""
JLITDOS 1.44 MB FAT12 Bootable Setup Floppy & El Torito Bootable ISO Builder
(tools/mkfloppy_iso.py)
"""

import struct
from pathlib import Path
from mkdisk import (
    format_83_name,
    dos_date_time,
    ATTR_ARCHIVE,
    ATTR_DIRECTORY,
    ATTR_VOLUME_ID,
)


class FAT12FloppyBuilder:
    """Builds a standard 1,474,560-byte (1.44 MB, 80x2x18) bootable FAT12 floppy."""

    def __init__(self, vbr_512: bytes, label: str = "JLITSETUP  "):
        assert len(vbr_512) == 512, "FAT12 VBR must be 512 bytes"
        self.total_secs = 2880
        self.sec_per_clus = 1
        self.reserved_secs = 1
        self.num_fats = 2
        self.secs_per_fat = 9
        self.root_entries = 224
        self.root_secs = (self.root_entries * 32) // 512  # 14
        self.data_start_sec = self.reserved_secs + self.num_fats * self.secs_per_fat + self.root_secs  # 33
        self.total_clusters = self.total_secs - self.data_start_sec  # 2847

        self.vbr = bytes(vbr_512)
        self.fat = [0] * (self.total_clusters + 2)
        self.fat[0] = 0xFF0
        self.fat[1] = 0xFFF
        self.next_cluster = 2

        self.root_dir = bytearray(self.root_entries * 32)
        self.root_count = 0
        self.cluster_data: dict[int, bytes] = {}
        self.subdirs: dict[str, tuple[int, list[bytearray], int]] = {}

        lbl11 = label.upper().ljust(11)[:11].encode("ascii")
        self._add_root_raw(lbl11, ATTR_VOLUME_ID, 0, 0)

    def _add_root_raw(self, name11: bytes, attr: int, start_clus: int, size: int):
        t, d = dos_date_time()
        off = self.root_count * 32
        struct.pack_into("<11sB10sHHHI", self.root_dir, off,
                         name11, attr, b"\x00" * 10, t, d, start_clus, size)
        self.root_count += 1

    def _alloc_chain(self, payload: bytes) -> int:
        if len(payload) == 0:
            return 0
        num_clus = (len(payload) + 511) // 512
        assert self.next_cluster + num_clus <= self.total_clusters + 2, "1.44 MB floppy full!"
        first = self.next_cluster
        for i in range(num_clus):
            c = self.next_cluster
            self.next_cluster += 1
            chunk = payload[i * 512:(i + 1) * 512]
            if len(chunk) < 512:
                chunk = chunk + b"\x00" * (512 - len(chunk))
            self.cluster_data[c] = chunk
            self.fat[c] = (c + 1) if (i + 1 < num_clus) else 0xFFF
        return first

    def mkdir(self, dirname: str):
        key = dirname.upper().strip("/\\")
        if key in self.subdirs:
            return
        c = self.next_cluster
        self.next_cluster += 1
        self.fat[c] = 0xFFF
        sec = bytearray(512)
        t, d = dos_date_time()
        struct.pack_into("<11sB10sHHHI", sec, 0,  format_83_name("."),  ATTR_DIRECTORY, b"\x00"*10, t, d, c, 0)
        struct.pack_into("<11sB10sHHHI", sec, 32, format_83_name(".."), ATTR_DIRECTORY, b"\x00"*10, t, d, 0, 0)
        self.subdirs[key] = (c, [sec], 2)
        self._add_root_raw(format_83_name(key), ATTR_DIRECTORY, c, 0)

    def add_file(self, dest_path: str, data: bytes, attr: int = ATTR_ARCHIVE):
        norm = dest_path.replace("\\", "/").strip("/")
        start_clus = self._alloc_chain(data)
        if "/" not in norm:
            self._add_root_raw(format_83_name(norm), attr, start_clus, len(data))
        else:
            dname, fname = norm.split("/", 1)
            self.mkdir(dname)
            first_c, secs, count = self.subdirs[dname.upper()]
            sec_idx = count // 16
            slot_in_sec = count % 16
            while len(secs) <= sec_idx:
                # Allocate extra directory cluster & chain from previous directory cluster
                new_c = self.next_cluster
                self.next_cluster += 1
                self.fat[new_c] = 0xFFF
                # Find tail cluster of dir chain
                cur = first_c
                while self.fat[cur] != 0xFFF:
                    cur = self.fat[cur]
                self.fat[cur] = new_c
                secs.append(bytearray(512))
            t, d = dos_date_time()
            struct.pack_into("<11sB10sHHHI", secs[sec_idx], slot_in_sec * 32,
                             format_83_name(fname), attr, b"\x00" * 10, t, d, start_clus, len(data))
            self.subdirs[dname.upper()] = (first_c, secs, count + 1)

    def _pack_fat12(self) -> bytes:
        buf = bytearray(self.secs_per_fat * 512)
        for clus, val in enumerate(self.fat):
            val &= 0xFFF
            off = clus + (clus >> 1)
            if clus & 1:
                buf[off] = (buf[off] & 0x0F) | ((val << 4) & 0xF0)
                buf[off + 1] = (val >> 4) & 0xFF
            else:
                buf[off] = val & 0xFF
                buf[off + 1] = (buf[off + 1] & 0xF0) | ((val >> 8) & 0x0F)
        return bytes(buf)

    def to_bytes(self) -> bytes:
        for first_c, secs, _ in self.subdirs.values():
            cur = first_c
            for sec in secs:
                self.cluster_data[cur] = bytes(sec)
                cur = self.fat[cur]

        img = bytearray()
        img.extend(self.vbr)
        fat_bytes = self._pack_fat12()
        for _ in range(self.num_fats):
            img.extend(fat_bytes)
        img.extend(self.root_dir)
        zero_sec = b"\x00" * 512
        for c in range(2, 2 + self.total_clusters):
            img.extend(self.cluster_data.get(c, zero_sec))
        assert len(img) == 1474560, f"Floppy size {len(img)} != 1474560"
        return bytes(img)

    def write_image(self, out_path: Path):
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_bytes(self.to_bytes())


def build_eltorito_iso(floppy_144m: bytes, out_iso_path: Path, vol_id: str = "JLITDOS_622_SETUP"):
    """
    Wraps a 1.44 MB bootable floppy image into a standard ISO-9660 + El Torito
    1.44 MB Floppy-Emulation Bootable CD-ROM (.ISO) image!
    """
    assert len(floppy_144m) == 1474560
    SECTOR = 2048

    # Layout in 2048-byte CD sectors:
    # 0..15   : System Area (zeros)
    # 16      : Primary Volume Descriptor (PVD)
    # 17      : Boot Record Volume Descriptor (El Torito)
    # 18      : Volume Descriptor Set Terminator
    # 19      : El Torito Boot Catalog
    # 20      : Root Directory Record (contains FLOPPY.IMG entry)
    # 21..740 : 1.44 MB Bootable Floppy Image (720 * 2048 = 1,474,560 bytes)
    # 741..756: Trailing pad sectors
    BOOT_CAT_LBA = 19
    ROOT_DIR_LBA = 20
    FLOPPY_LBA = 21
    FLOPPY_CD_SECS = len(floppy_144m) // SECTOR  # 720
    TOTAL_SECS = FLOPPY_LBA + FLOPPY_CD_SECS + 16

    def both16(v: int) -> bytes:
        return struct.pack("<H", v) + struct.pack(">H", v)

    def both32(v: int) -> bytes:
        return struct.pack("<I", v) + struct.pack(">I", v)

    # 1. Root Directory Sector (LBA 20)
    root_sec = bytearray(SECTOR)
    ts7 = bytes([126, 12, 21, 12, 0, 0, 0])  # 2026-12-21 12:00:00 UTC

    def make_dir_rec(name_bytes: bytes, extent_lba: int, data_len: int, flags: int) -> bytes:
        rec_len = 33 + len(name_bytes)
        if rec_len & 1:
            rec_len += 1
        rec = bytearray(rec_len)
        rec[0] = rec_len
        rec[1] = 0
        rec[2:10] = both32(extent_lba)
        rec[10:18] = both32(data_len)
        rec[18:25] = ts7
        rec[25] = flags
        rec[28:32] = both16(1)
        rec[32] = len(name_bytes)
        rec[33:33 + len(name_bytes)] = name_bytes
        return bytes(rec)

    dot_rec = make_dir_rec(b"\x00", ROOT_DIR_LBA, SECTOR, 0x02)
    dotdot_rec = make_dir_rec(b"\x01", ROOT_DIR_LBA, SECTOR, 0x02)
    img_rec = make_dir_rec(b"JLITSETUP.IMG;1", FLOPPY_LBA, len(floppy_144m), 0x00)
    pos = 0
    for r in (dot_rec, dotdot_rec, img_rec):
        root_sec[pos:pos + len(r)] = r
        pos += len(r)

    # 2. Primary Volume Descriptor (LBA 16)
    pvd = bytearray(SECTOR)
    pvd[0] = 1
    pvd[1:6] = b"CD001"
    pvd[6] = 1
    pvd[8:40] = "JLITDOS 6.22".ljust(32).encode("ascii")
    pvd[40:72] = vol_id[:32].ljust(32).encode("ascii")
    pvd[80:88] = both32(TOTAL_SECS)
    pvd[120:124] = both16(1)
    pvd[124:128] = both16(1)
    pvd[128:132] = both16(SECTOR)
    pvd[156:156 + len(dot_rec)] = dot_rec
    pvd[881] = 1

    # 3. El Torito Boot Record Volume Descriptor (LBA 17)
    brvd = bytearray(SECTOR)
    brvd[0] = 0
    brvd[1:6] = b"CD001"
    brvd[6] = 1
    brvd[7:39] = b"EL TORITO SPECIFICATION" + b"\x00" * 9
    struct.pack_into("<I", brvd, 0x47, BOOT_CAT_LBA)

    # 4. Volume Descriptor Set Terminator (LBA 18)
    term = bytearray(SECTOR)
    term[0] = 255
    term[1:6] = b"CD001"
    term[6] = 1

    # 5. El Torito Boot Catalog (LBA 19)
    cat = bytearray(SECTOR)
    # Validation Entry (32 bytes): Header ID=1, Platform=0 (80x86), Key=0x55 0xAA
    cat[0] = 0x01
    cat[1] = 0x00
    cat[4:28] = b"JLITDOS 6.22".ljust(24, b"\x00")
    cat[30] = 0x55
    cat[31] = 0xAA
    # Compute 16-bit checksum so sum of all 16 words in Validation Entry == 0
    csum = 0
    for off in range(0, 32, 2):
        csum = (csum + struct.unpack_from("<H", cat, off)[0]) & 0xFFFF
    struct.pack_into("<H", cat, 28, (-csum) & 0xFFFF)

    # Initial/Default Entry (32 bytes @ offset 32):
    # Bootable=0x88, Media Type=0x02 (1.44 MB Floppy Emulation!), Sector Count=1, RBA=FLOPPY_LBA
    cat[32] = 0x88
    cat[33] = 0x02  # 1.44 MB Floppy Emulation!
    struct.pack_into("<H", cat, 34, 0x0000)  # Default load segment 07C0h
    cat[36] = 0x00
    struct.pack_into("<H", cat, 38, 1)
    struct.pack_into("<I", cat, 40, FLOPPY_LBA)

    # Write complete ISO image
    iso = bytearray(16 * SECTOR)
    iso.extend(pvd)
    iso.extend(brvd)
    iso.extend(term)
    iso.extend(cat)
    iso.extend(root_sec)
    iso.extend(floppy_144m)
    iso.extend(b"\x00" * (16 * SECTOR))
    out_iso_path.parent.mkdir(parents=True, exist_ok=True)
    out_iso_path.write_bytes(bytes(iso))
