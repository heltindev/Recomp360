#!/usr/bin/env python3
"""Testes de equivalencia e compilacao C++20 do recompilador estatico PS1 (Fase 3)."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "src"
for p in (ROOT, SRC):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

from engine.ps1.mips_r3000a.decoder import decode_word  # noqa: E402
from engine.ps1.recompiler.emitter import GTE_HEADER_PATH, RUNTIME_HEADER_PATH, emit_function_cpp  # noqa: E402
from integrations.ps2recomp import ps2recomp  # noqa: E402


def _decode_seq(words: list[int], base: int = 0x80010000):
    return {base + 4 * i: decode_word(w, base + 4 * i) for i, w in enumerate(words)}


class TestPS1Recompiler(unittest.TestCase):
    def test_deterministic_emission_and_unimplemented_reporting(self):
        words = [
            0x24040005,  # addiu $a0, $zero, 5
            0x4A18001E,  # ncs (GTE ainda nao implementado no emitter)
        ]
        insns = _decode_seq(words)
        c1, s1 = emit_function_cpp("fn_test", insns, 0x80010000)
        c2, s2 = emit_function_cpp("fn_test", insns, 0x80010000)
        self.assertEqual(c1, c2)
        self.assertEqual(s1, s2)
        self.assertEqual(s1["unimplemented"], {"ncs": 1})
        self.assertIn("ps1_unimplemented", c1)

    def test_compile_and_run_equivalence_suite(self):
        # 1) ALU + mult/div + mfhi/mflo
        #    $a0 = 7, $a1 = 3 -> mult ($lo=21, $hi=0), div ($lo=2, $hi=1)
        alu_insns = _decode_seq([
            0x24040007,  # addiu $a0, $zero, 7
            0x24050003,  # addiu $a1, $zero, 3
            0x00850018,  # mult $a0, $a1
            0x00004012,  # mflo $t0 (21)
            0x0085001A,  # div $a0, $a1
            0x00004812,  # mflo $t1 (2)
            0x00005010,  # mfhi $t2 (1)
            0x03E00008,  # jr $ra
            0x00000000,  # nop
        ])
        alu_cpp, _ = emit_function_cpp("fn_alu", alu_insns, 0x80010000)

        # 2) Delayed load: $t0 inicial = 99; mem[0x80020000] = 42
        #    lw $t0, 0($a0)
        #    addu $t1, $t0, $zero   -> DEVE ler 99 (valor antigo!)
        #    addu $t2, $t0, $zero   -> DEVE ler 42 (valor carregado!)
        dl_insns = _decode_seq([
            0x8C880000,  # lw $t0, 0($a0)
            0x01004821,  # addu $t1, $t0, $zero
            0x01005021,  # addu $t2, $t0, $zero
            0x03E00008,  # jr $ra
            0x00000000,  # nop
        ])
        dl_cpp, _ = emit_function_cpp("fn_delay_load", dl_insns, 0x80010000)

        # 3) Delayed branch + loop: soma 1+2+3+4 = 10
        #    0x80010000: addiu $v0, $zero, 0
        #    0x80010004: addiu $t0, $zero, 4
        #    0x80010008: addu  $v0, $v0, $t0
        #    0x8001000C: bne   $t0, $zero, 0x80010008
        #    0x80010010: addiu $t0, $t0, -1   (delay slot! avalia $t0!=0 antes de decrementar)
        #    0x80010014: jr $ra
        #    0x80010018: nop
        loop_insns = _decode_seq([
            0x24020000,  # addiu $v0, $zero, 0
            0x24080004,  # addiu $t0, $zero, 4
            0x00481021,  # addu $v0, $v0, $t0
            0x1500FFFE,  # bne $t0, $zero, 0x80010008
            0x2508FFFF,  # addiu $t0, $t0, -1
            0x03E00008,  # jr $ra
            0x00000000,  # nop
        ])
        loop_cpp, _ = emit_function_cpp("fn_loop", loop_insns, 0x80010000)

        # 4) Unimplemented instruction halts cleanly
        unimpl_insns = _decode_seq([0x4A18001E])  # ncs
        unimpl_cpp, _ = emit_function_cpp("fn_unimpl", unimpl_insns, 0x80010000)

        # 5) COP0 (mtc0/mfc0/rfe), LWL/LWR/SWL/SWR e GTE (mtc2/mfc2/nclip/sqr)
        #    SXY0=(0,0), SXY1=(10,0), SXY2=(0,10) -> NCLIP = 10*10 - 0 = 100
        cop_gte_insns = _decode_seq([
            0x2408003C,  # addiu $t0, $zero, 0x3C (SR com bits de modo)
            0x40886000,  # mtc0 $t0, $cop0_12
            0x42000010,  # rfe -> SR = 0x3F (0x30 | (0x3C >> 2))
            0x40096000,  # mfc0 $t1, $cop0_12 (load delay)
            0x00000000,  # nop
            0x48806000,  # mtc2 $zero, SXY0 (reg 12) = (0,0)
            0x240A000A,  # addiu $t2, $zero, 10
            0x488A6800,  # mtc2 $t2, SXY1 (reg 13) = (10,0)
            0x3C0B000A,  # lui $t3, 10 -> (0, 10)
            0x488B7000,  # mtc2 $t3, SXY2 (reg 14) = (0,10)
            0x4A000006,  # nclip -> MAC0 (reg 24) = 100
            0x480CC000,  # mfc2 $t4, MAC0 (reg 24, load delay)
            0x00000000,  # nop
            0xA8840003,  # swl $a0, 3($a0) -> grava 0x11223344 desalinhado
            0xB8840000,  # swr $a0, 0($a0)
            0x888D0003,  # lwl $t5, 3($a0)
            0x988D0000,  # lwr $t5, 0($a0)
            0x03E00008,  # jr $ra
            0x00000000,  # nop
        ])
        cop_gte_cpp, _ = emit_function_cpp("fn_cop_gte", cop_gte_insns, 0x80010000)

        # 6) Despacho indireto via jalr e jr (tail call)
        callee_insns = _decode_seq([
            0x2482000A,  # addiu $v0, $a0, 10
            0x03E00008,  # jr $ra
            0x00000000,  # nop
        ], base=0x80011000)
        callee_cpp, _ = emit_function_cpp("fn_callee", callee_insns, 0x80011000)

        caller_insns = _decode_seq([
            0x0080F809,  # jalr $ra, $a0 (chama 0x80011000)
            0x24040005,  # addiu $a0, $zero, 5 (delay slot)
            0x03E00008,  # jr $ra
            0x00000000,  # nop
        ], base=0x80012000)
        caller_cpp, _ = emit_function_cpp("fn_caller", caller_insns, 0x80012000)

        main_cpp = """
#include <cassert>
#include "ps1_recomp_runtime.h"

""" + "\n\n".join([alu_cpp, dl_cpp, loop_cpp, unimpl_cpp, cop_gte_cpp, callee_cpp, caller_cpp]) + """

static bool test_dispatch(PS1CpuState& cpu, PS1Memory& mem, uint32_t addr) {
    if (addr == 0x80011000u) { fn_callee(cpu, mem); return true; }
    return false;
}

int main() {
    {
        PS1CpuState cpu{}; PS1Memory mem{};
        fn_alu(cpu, mem);
        assert(!cpu.halted);
        assert(cpu.r[8] == 21u);   // $t0 = 7*3
        assert(cpu.r[9] == 2u);    // $t1 = 7/3
        assert(cpu.r[10] == 1u);   // $t2 = 7%3
    }
    {
        PS1CpuState cpu{}; PS1Memory mem{};
        cpu.r[4] = 0x80020000u;    // $a0
        cpu.r[8] = 99u;            // $t0 antigo
        mem.write32(0x80020000u, 42u);
        fn_delay_load(cpu, mem);
        assert(cpu.r[9] == 99u);   // $t1 leu valor antigo durante load delay!
        assert(cpu.r[10] == 42u);  // $t2 leu valor carregado
    }
    {
        PS1CpuState cpu{}; PS1Memory mem{};
        fn_loop(cpu, mem);
        assert(cpu.r[2] == 10u);   // 4+3+2+1+0 = 10
        assert(cpu.r[8] == 0xFFFFFFFFu); // delay slot rodou na ultima iteracao
    }
    {
        PS1CpuState cpu{}; PS1Memory mem{};
        fn_unimpl(cpu, mem);
        assert(cpu.halted);
        assert(cpu.unimplemented_pc == 0x80010000u);
    }
    {
        PS1CpuState cpu{}; PS1Memory mem{};
        cpu.r[4] = 0x80020001u; // $a0 desalinhado (+1)
        fn_cop_gte(cpu, mem);
        assert(cpu.r[9] == 0x3Fu);         // $t1 = SR apos rfe
        assert(cpu.r[12] == 100u);         // $t4 = MAC0 de nclip
        assert(cpu.r[13] == 0x80020001u);  // $t5 = swl/swr + lwl/lwr roundtrip!
    }
    {
        PS1CpuState cpu{}; PS1Memory mem{};
        cpu.dispatch = test_dispatch;
        cpu.r[4] = 0x80011000u; // $a0 = endereco de fn_callee
        fn_caller(cpu, mem);
        assert(!cpu.halted);
        assert(cpu.r[2] == 15u); // 5 (delay slot) + 10 (fn_callee via jalr)
    }
    return 0;
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            (tdir / "ps1_gte.h").write_text(
                GTE_HEADER_PATH.read_text(encoding="utf-8"), encoding="utf-8"
            )
            (tdir / "ps1_recomp_runtime.h").write_text(
                RUNTIME_HEADER_PATH.read_text(encoding="utf-8"), encoding="utf-8"
            )
            cpp_p = tdir / "test_equiv.cpp"
            cpp_p.write_text(main_cpp, encoding="utf-8")
            bin_wsl = ps2recomp.to_wsl(tdir / "test_equiv")
            cpp_wsl = ps2recomp.to_wsl(cpp_p)
            rc, out = ps2recomp._bash(
                f"g++ -std=c++20 -O2 -Wall -Wextra {ps2recomp.shq(cpp_wsl)} -o {ps2recomp.shq(bin_wsl)} && {ps2recomp.shq(bin_wsl)}"
            )
            self.assertEqual(rc, 0, f"Falha na compilacao/execucao C++:\n{out}")


if __name__ == "__main__":
    unittest.main()
