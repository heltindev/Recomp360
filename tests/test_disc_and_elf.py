#!/usr/bin/env python3
"""Testes automatizados com arquivos sinteticos (sem depender de jogos comerciais)."""
from __future__ import annotations

import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "src"
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

import recomp360  # noqa: E402
from core.iso_manager import ps2disc  # noqa: E402
from core.elf_analyzer import elf_report  # noqa: E402


def build_synthetic_elf() -> bytes:
    """Cria um ELF32 MIPS little-endian minimo com .text, .vutext e .DVP.overlay."""
    # MIPS LE: addiu $sp, $sp, -16; syscall; jr $ra; nop
    text_bytes = struct.pack("<IIII", 0x27BDFFF0, 0x0000000C, 0x03E00008, 0x00000000)
    vutext_bytes = b"\x00" * 16
    overlay_bytes = b"\x00" * 16
    rodata_bytes = b"libcdvd\x00"

    shstr_items = [b"", b".text", b".vutext", b".DVP.overlay..0x0.1.0", b".DVP.ovlytab", b".rodata", b".shstrtab"]
    shstrtab = b""
    shstr_offs = []
    for item in shstr_items:
        shstr_offs.append(len(shstrtab))
        shstrtab += item + b"\x00"

    ehdr_size = 52
    phdr_size = 32
    data_start = ehdr_size + phdr_size

    text_off = data_start
    vutext_off = text_off + len(text_bytes)
    overlay_off = vutext_off + len(vutext_bytes)
    rodata_off = overlay_off + len(overlay_bytes)
    shstr_off = rodata_off + len(rodata_bytes)
    shoff = (shstr_off + len(shstrtab) + 3) & ~3
    pad_before_sh = shoff - (shstr_off + len(shstrtab))

    e_ident = b"\x7fELF\x01\x01\x01" + b"\x00" * 9
    ehdr = e_ident + struct.pack(
        "<HHIIIIIHHHHHH",
        2,          # ET_EXEC
        8,          # EM_MIPS
        1,          # EV_CURRENT
        0x00100000, # e_entry
        ehdr_size,  # e_phoff
        shoff,      # e_shoff
        0x20924001, # e_flags
        ehdr_size,
        phdr_size,
        1,          # e_phnum
        40,         # e_shentsize
        7,          # e_shnum
        6,          # e_shstrndx
    )
    phdr = struct.pack(
        "<IIIIIIII",
        1,          # PT_LOAD
        text_off,
        0x00100000,
        0x00100000,
        len(text_bytes) + len(vutext_bytes),
        len(text_bytes) + len(vutext_bytes),
        7,
        0x1000,
    )

    def shdr(name_off, stype, flags, addr, off, sz):
        return struct.pack("<IIIIIIIIII", name_off, stype, flags, addr, off, sz, 0, 0, 4, 0)

    sections = b"".join([
        shdr(shstr_offs[0], 0, 0, 0, 0, 0),
        shdr(shstr_offs[1], 1, 0x6, 0x00100000, text_off, len(text_bytes)),
        shdr(shstr_offs[2], 1, 0x6, 0x00100010, vutext_off, len(vutext_bytes)),
        shdr(shstr_offs[3], 1, 0x6, 0x00000000, overlay_off, len(overlay_bytes)),
        shdr(shstr_offs[4], 1, 0x2, 0x00000000, overlay_off, 0),
        shdr(shstr_offs[5], 1, 0x2, 0x00100020, rodata_off, len(rodata_bytes)),
        shdr(shstr_offs[6], 3, 0x0, 0, shstr_off, len(shstrtab)),
    ])
    return (
        ehdr + phdr + text_bytes + vutext_bytes + overlay_bytes
        + rodata_bytes + shstrtab + (b"\x00" * pad_before_sh) + sections
    )


def _dir_record(name: bytes, lba: int, size: int, flags: int) -> bytes:
    rec_len = 33 + len(name)
    if rec_len % 2:
        rec_len += 1
    buf = bytearray(rec_len)
    buf[0] = rec_len
    struct.pack_into("<I", buf, 2, lba)
    struct.pack_into(">I", buf, 6, lba)
    struct.pack_into("<I", buf, 10, size)
    struct.pack_into(">I", buf, 14, size)
    buf[25] = flags
    buf[32] = len(name)
    buf[33:33 + len(name)] = name
    return bytes(buf)


def build_synthetic_iso(elf_bytes: bytes) -> bytes:
    """Cria uma imagem ISO 9660 minima com SYSTEM.CNF, ELF e LIBSD.IRX."""
    sec_sz = 2048
    cnf_bytes = b"BOOT2 = cdrom0:\\SCUS_999.01;1\r\nVER = 1.00\r\nVMODE = NTSC\r\n"
    irx_bytes = b"IOP_IRX_DUMMY"

    # Layout de setores:
    # 0..15: area de sistema
    # 16: PVD
    # 17: Volume Descriptor Set Terminator
    # 18: Diretorio raiz
    # 19: SYSTEM.CNF
    # 20: SCUS_999.01
    # 21: LIBSD.IRX
    total_sectors = 22
    img = bytearray(total_sectors * sec_sz)

    root_entries = b"".join([
        _dir_record(b"\x00", 18, sec_sz, 0x02),
        _dir_record(b"\x01", 18, sec_sz, 0x02),
        _dir_record(b"SYSTEM.CNF;1", 19, len(cnf_bytes), 0x00),
        _dir_record(b"SCUS_999.01;1", 20, len(elf_bytes), 0x00),
        _dir_record(b"LIBSD.IRX;1", 21, len(irx_bytes), 0x00),
    ])
    img[18 * sec_sz:18 * sec_sz + len(root_entries)] = root_entries
    img[19 * sec_sz:19 * sec_sz + len(cnf_bytes)] = cnf_bytes
    img[20 * sec_sz:20 * sec_sz + len(elf_bytes)] = elf_bytes
    img[21 * sec_sz:21 * sec_sz + len(irx_bytes)] = irx_bytes

    pvd = bytearray(sec_sz)
    pvd[0] = 1
    pvd[1:6] = b"CD001"
    pvd[6] = 1
    pvd[8:40] = b"PLAYSTATION".ljust(32, b" ")
    pvd[40:72] = b"TEST_PS2_DISC".ljust(32, b" ")
    struct.pack_into("<I", pvd, 80, total_sectors)
    struct.pack_into(">I", pvd, 84, total_sectors)
    struct.pack_into("<H", pvd, 128, sec_sz)
    struct.pack_into(">H", pvd, 130, sec_sz)
    root_rec = _dir_record(b"\x00", 18, sec_sz, 0x02)
    pvd[156:156 + len(root_rec)] = root_rec
    img[16 * sec_sz:17 * sec_sz] = pvd

    term = bytearray(sec_sz)
    term[0] = 255
    term[1:6] = b"CD001"
    term[6] = 1
    img[17 * sec_sz:18 * sec_sz] = term
    return bytes(img)


class TestDiscAndElf(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.elf_bytes = build_synthetic_elf()
        self.iso_bytes = build_synthetic_iso(self.elf_bytes)

    def tearDown(self):
        self.tmp.cleanup()

    def test_inspect_and_extract_synthetic_iso(self):
        iso_path = self.root / "Test Game (USA).iso"
        iso_path.write_bytes(self.iso_bytes)

        meta = ps2disc.inspect_iso(iso_path)
        self.assertTrue(meta["valid"])
        self.assertTrue(meta["size_ok"])
        self.assertEqual(meta["volume_id"], "TEST_PS2_DISC")
        self.assertEqual(meta["system_id"], "PLAYSTATION")

        disc_dir = self.root / "disc"
        stats = ps2disc.extract_iso(iso_path, disc_dir)
        self.assertEqual(stats["files"], 3)

        info = ps2disc.inspect_disc(disc_dir, iso_path)
        self.assertEqual(info["game_id"], "SCUS-99901")
        self.assertEqual(info["region"], "USA (NTSC-U)")
        self.assertEqual(info["scan"]["main_elf"], "SCUS_999.01")
        self.assertEqual(info["scan"]["main_kind"], "ps2-elf")
        self.assertEqual(info["scan"]["irx_modules"], ["LIBSD.IRX"])

    def test_invalid_iso_rejected(self):
        bad = self.root / "bad.iso"
        bad.write_bytes(b"not an iso")
        meta = ps2disc.inspect_iso(bad)
        self.assertFalse(meta["valid"])

    def test_elf_report_detects_overlays_vu_and_instructions(self):
        elf_path = self.root / "SCUS_999.01"
        elf_path.write_bytes(self.elf_bytes)

        info = elf_report.analyze_elf(elf_path)
        self.assertNotIn("error", info)
        self.assertEqual(info["overlays"]["count"], 1)
        self.assertEqual(info["overlays"]["total_bytes"], 16)
        self.assertIn(".DVP.ovlytab", info["overlays"]["tables"])
        self.assertEqual(info["vu"]["total_bytes"], 16)
        self.assertEqual(info["vu"]["sections"][0]["name"], ".vutext")
        self.assertTrue(any("libcdvd" in h for h in info["sdk_hints"]))
        if info["have_capstone"]:
            self.assertEqual(info["insn"]["syscalls"], 1)
            self.assertEqual(info["insn"]["jr"], 1)

        text = elf_report.format_report(info)
        self.assertIn("overlays DVP: 1 secoes", text)
        self.assertIn(".vutext", text)

    def test_import_game_iso_and_direct_elf(self):
        orig_games, orig_prof, orig_out = (
            recomp360.GAMES_DIR, recomp360.PROFILES_DIR, recomp360.OUTPUT_DIR
        )
        try:
            recomp360.GAMES_DIR = self.root / "games"
            recomp360.PROFILES_DIR = self.root / "profiles"
            recomp360.OUTPUT_DIR = self.root / "output"

            iso_src = self.root / "Test Game (USA).iso"
            iso_src.write_bytes(self.iso_bytes)
            res_iso = recomp360.import_game(iso_src, "test_iso")
            self.assertEqual(res_iso["platform"], "ps2")
            self.assertEqual(res_iso["game_id"], "SCUS-99901")
            self.assertEqual(res_iso["region"], "USA (NTSC-U)")
            self.assertEqual(res_iso["irx_count"], 1)
            disc_json = recomp360.OUTPUT_DIR / "test_iso" / "disc_info.json"
            self.assertTrue(disc_json.exists())
            parsed_json = json.loads(disc_json.read_text(encoding="utf-8"))
            self.assertEqual(parsed_json["game_id"], "SCUS-99901")

            elf_src = self.root / "SCUS_999.01"
            elf_src.write_bytes(self.elf_bytes)
            res_elf = recomp360.import_game(elf_src, "test_elf")
            self.assertIsNone(res_elf["image"])
            self.assertEqual(res_elf["platform"], "ps2")
            self.assertEqual(res_elf["game_id"], "SCUS-99901")
            self.assertTrue((recomp360.GAMES_DIR / "test_elf" / "disc" / "SCUS_999.01").exists())
        finally:
            recomp360.GAMES_DIR, recomp360.PROFILES_DIR, recomp360.OUTPUT_DIR = (
                orig_games, orig_prof, orig_out
            )


if __name__ == "__main__":
    unittest.main()
