#!/usr/bin/env python3
"""Testes unitarios independentes para o pipeline PS1 (PS-X EXE, R3000A, CFG, Router)."""
from __future__ import annotations

import struct
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "src"
for p in (ROOT, SRC):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

from engine import router as engine_router  # noqa: E402
from engine.ps1.analyzer.cfg import analyze_ps1_executable  # noqa: E402
from engine.ps1.executable.psx_exe import PSX_HEADER_SIZE, parse_psx_exe, to_kseg0  # noqa: E402
from engine.ps1.mips_r3000a.decoder import decode_word  # noqa: E402


def build_synthetic_psx_exe(words: list[int], t_addr: int = 0x80010000, pc0: int = 0x80010000) -> bytes:
    """Gera um PS-X EXE valido de 2048 + 4*N bytes."""
    hdr = bytearray(PSX_HEADER_SIZE)
    hdr[0:8] = b"PS-X EXE"
    payload = b"".join(struct.pack("<I", w) for w in words)
    struct.pack_into("<10I", hdr, 0x10, pc0, 0x80020000, t_addr, len(payload), 0, 0, 0, 0, 0x801FFFF0, 0)
    marker = b"Sony Computer Entertainment Inc. for North America area"
    hdr[0x4C:0x4C + len(marker)] = marker
    return bytes(hdr) + payload


class TestPS1Pipeline(unittest.TestCase):
    def test_psx_exe_header_parsing(self):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "SLUS_000.01"
            exe.write_bytes(build_synthetic_psx_exe([0x00000000], t_addr=0x00010000, pc0=0x00010000))
            info = parse_psx_exe(exe)
            self.assertTrue(info["valid"])
            self.assertEqual(info["pc0_kseg0"], 0x80010000)
            self.assertEqual(info["t_addr_kseg0"], 0x80010000)
            self.assertEqual(info["t_size"], 4)
            self.assertEqual(info["s_addr"], 0x801FFFF0)
            self.assertIn("North America", info["marker"])

    def test_r3000a_decoder_instructions_and_delays(self):
        # addiu $sp, $sp, -16
        i_addiu = decode_word(0x27BDFFF0, 0x80010000)
        self.assertEqual(i_addiu.mnemonic, "addiu")
        self.assertFalse(i_addiu.has_delay_slot)

        # lw $v0, 4($sp) -> delayed load!
        i_lw = decode_word(0x8FA20004, 0x80010004)
        self.assertEqual(i_lw.mnemonic, "lw")
        self.assertTrue(i_lw.is_load_delay)

        # beq $v0, $zero, +8 -> target = 0x80010008 + 4 + 8 = 0x80010014
        i_beq = decode_word(0x10400002, 0x80010008)
        self.assertEqual(i_beq.mnemonic, "beq")
        self.assertTrue(i_beq.has_delay_slot)
        self.assertEqual(i_beq.branch_target, 0x80010014)

        # jal 0x80010020 -> ((0x8001000C+4)&0xF0000000) | (0x00010020)
        i_jal = decode_word(0x0C004008, 0x8001000C)
        self.assertEqual(i_jal.mnemonic, "jal")
        self.assertTrue(i_jal.is_call)
        self.assertTrue(i_jal.has_delay_slot)
        self.assertEqual(i_jal.branch_target, 0x80010020)

        # jr $ra
        i_jr = decode_word(0x03E00008, 0x80010010)
        self.assertEqual(i_jr.mnemonic, "jr")
        self.assertTrue(i_jr.has_delay_slot)
        self.assertTrue(i_jr.is_unconditional_end)

        # COP0: mfc0 $t0, $cop0_12  |  rfe
        i_mfc0 = decode_word(0x40086000, 0x80010014)
        self.assertEqual(i_mfc0.mnemonic, "mfc0")
        self.assertTrue(i_mfc0.is_load_delay)
        i_rfe = decode_word(0x42000010, 0x80010018)
        self.assertEqual(i_rfe.mnemonic, "rfe")

        # COP2 / GTE: lwc2, swc2, rtps (0x4A180001)
        i_lwc2 = decode_word(0xC8800000, 0x8001001C)
        self.assertEqual(i_lwc2.mnemonic, "lwc2")
        self.assertTrue(i_lwc2.is_load_delay)
        i_swc2 = decode_word(0xE8800000, 0x80010020)
        self.assertEqual(i_swc2.mnemonic, "swc2")
        i_rtps = decode_word(0x4A180001, 0x80010024)
        self.assertEqual(i_rtps.mnemonic, "rtps")
        self.assertTrue(i_rtps.supported)

        # syscall
        i_sys = decode_word(0x0000000C, 0x80010028)
        self.assertEqual(i_sys.mnemonic, "syscall")

    def test_cfg_separates_reachable_code_from_embedded_data(self):
        # 0x80010000: jal 0x80010010
        # 0x80010004: nop (delay slot)
        # 0x80010008: jr $ra
        # 0x8001000C: nop (delay slot)
        # 0x80010010: rtps (funcao chamada por jal)
        # 0x80010014: jr $ra
        # 0x80010018: nop (delay slot)
        # 0x8001001C: 0xDEADBEEF (dados embutidos inalcancaveis!)
        words = [
            0x0C004004,  # jal 0x80010010
            0x00000000,  # nop
            0x03E00008,  # jr $ra
            0x00000000,  # nop
            0x4A180001,  # rtps
            0x03E00008,  # jr $ra
            0x00000000,  # nop
            0xDEADBEEF,  # data
        ]
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "TEST.EXE"
            exe.write_bytes(build_synthetic_psx_exe(words))
            res = analyze_ps1_executable(exe)
            self.assertTrue(res["valid"])
            self.assertEqual(res["reachable_instructions"], 7)
            self.assertEqual(res["unsupported_count"], 0)
            self.assertEqual(res["functions_discovered"], 2)
            self.assertEqual(res["stats"]["gte"], 1)
            self.assertEqual(res["stats"]["delay_slots"], 3)

    def test_engine_router_separates_ps1_and_ps2(self):
        r1 = engine_router.classify_game({"kind": "ps1-exe", "platform": "ps1"})
        r2 = engine_router.classify_game({"kind": "ps2-elf", "platform": "ps2"})
        self.assertEqual(r1["engine"], "ps1")
        self.assertEqual(r2["engine"], "ps2")
        self.assertIn("analyze", r1["supported_stages"])
        self.assertIn("recompile", r1["supported_stages"])
        self.assertNotIn("xex", r1["supported_stages"])


if __name__ == "__main__":
    unittest.main()
