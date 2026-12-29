#!/usr/bin/env python3
"""
emitter.py - recompilador estatico MIPS R3000A -> C++20 deterministico (Fase 3).

Emite codigo C++ para blocos/funcoes R3000A preservando:
  - registradores r[0..31], hi, lo, pc
  - delayed loads (1 ciclo)
  - delayed branches / jumps (avalia condicao antes do delay slot)
  - registro explicito de instrucoes ainda nao implementadas (nunca simula sucesso)
"""
from __future__ import annotations

import json
import struct
from collections import Counter
from pathlib import Path

from engine.ps1.executable.psx_exe import parse_psx_exe, read_payload, to_kseg0
from engine.ps1.mips_r3000a.decoder import R3000AInsn, decode_word

RUNTIME_HEADER_PATH = Path(__file__).resolve().parent / "ps1_recomp_runtime.h"
GTE_HEADER_PATH = Path(__file__).resolve().parent / "ps1_gte.h"

_SUPPORTED_RECOMP_MNEMONICS = frozenset({
    "nop",
    "add", "addu", "sub", "subu", "and", "or", "xor", "nor", "slt", "sltu",
    "sll", "srl", "sra", "sllv", "srlv", "srav",
    "mult", "multu", "div", "divu", "mfhi", "mthi", "mflo", "mtlo",
    "addi", "addiu", "slti", "sltiu", "andi", "ori", "xori", "lui",
    "lb", "lbu", "lh", "lhu", "lw", "lwl", "lwr",
    "sb", "sh", "sw", "swl", "swr",
    "beq", "bne", "blez", "bgtz", "bltz", "bgez", "bltzal", "bgezal",
    "j", "jal", "jr", "jalr",
    "syscall", "break",
    "mfc0", "mtc0", "rfe",
    "mfc2", "cfc2", "mtc2", "ctc2", "lwc2", "swc2",
    "nclip", "avsz3", "avsz4", "sqr", "gpf", "gpl", "mvmva",
    "rtps", "rtpt", "ncds", "nccs",
})


def _emit_non_control_insn(insn: R3000AInsn, lines: list[str], unimpl: Counter[str]) -> None:
    """Emite C++ para uma instrucao que nao e branch/jump, respeitando load-delay."""
    m = insn.mnemonic
    rs, rt, rd, sh, imm = insn.rs, insn.rt, insn.rd, insn.shamt, insn.imm

    if m not in _SUPPORTED_RECOMP_MNEMONICS:
        unimpl[m] += 1
        lines.append(f"    ps1_unimplemented(cpu, 0x{insn.addr:08x}u, 0x{insn.raw:08x}u); return; // {m}")
        return

    # Captura load delay pendente antes da instrucao; no R3000A a instrucao atual
    # le os registradores ANTES do commit do load anterior, e o novo valor fica
    # visivel apenas apos esta instrucao terminar.
    lines.append(f"    // 0x{insn.addr:08x}: {insn.mnemonic} {insn.op_str}".rstrip())
    lines.append("    {")
    lines.append("        const uint32_t _dl_reg = cpu.delay_reg; const uint32_t _dl_val = cpu.delay_val;")
    lines.append("        cpu.delay_reg = 0; cpu.delay_val = 0;")

    body: list[str] = []
    if m == "nop":
        pass
    elif m in ("add", "addu"):
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] + cpu.r[{rt}];")
    elif m in ("sub", "subu"):
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] - cpu.r[{rt}];")
    elif m == "and":
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] & cpu.r[{rt}];")
    elif m == "or":
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] | cpu.r[{rt}];")
    elif m == "xor":
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] ^ cpu.r[{rt}];")
    elif m == "nor":
        body.append(f"if ({rd}) cpu.r[{rd}] = ~(cpu.r[{rs}] | cpu.r[{rt}]);")
    elif m == "slt":
        body.append(f"if ({rd}) cpu.r[{rd}] = (static_cast<int32_t>(cpu.r[{rs}]) < static_cast<int32_t>(cpu.r[{rt}])) ? 1u : 0u;")
    elif m == "sltu":
        body.append(f"if ({rd}) cpu.r[{rd}] = (cpu.r[{rs}] < cpu.r[{rt}]) ? 1u : 0u;")
    elif m == "sll":
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rt}] << {sh}u;")
    elif m == "srl":
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rt}] >> {sh}u;")
    elif m == "sra":
        body.append(f"if ({rd}) cpu.r[{rd}] = static_cast<uint32_t>(static_cast<int32_t>(cpu.r[{rt}]) >> {sh}u);")
    elif m == "sllv":
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rt}] << (cpu.r[{rs}] & 31u);")
    elif m == "srlv":
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rt}] >> (cpu.r[{rs}] & 31u);")
    elif m == "srav":
        body.append(f"if ({rd}) cpu.r[{rd}] = static_cast<uint32_t>(static_cast<int32_t>(cpu.r[{rt}]) >> (cpu.r[{rs}] & 31u));")
    elif m == "mult":
        body.append(f"const int64_t _p = static_cast<int64_t>(static_cast<int32_t>(cpu.r[{rs}])) * static_cast<int64_t>(static_cast<int32_t>(cpu.r[{rt}]));")
        body.append("cpu.lo = static_cast<uint32_t>(_p & 0xFFFFFFFFu); cpu.hi = static_cast<uint32_t>((static_cast<uint64_t>(_p) >> 32) & 0xFFFFFFFFu);")
    elif m == "multu":
        body.append(f"const uint64_t _p = static_cast<uint64_t>(cpu.r[{rs}]) * static_cast<uint64_t>(cpu.r[{rt}]);")
        body.append("cpu.lo = static_cast<uint32_t>(_p & 0xFFFFFFFFu); cpu.hi = static_cast<uint32_t>((_p >> 32) & 0xFFFFFFFFu);")
    elif m == "div":
        body.append(f"const int32_t _n = static_cast<int32_t>(cpu.r[{rs}]); const int32_t _d = static_cast<int32_t>(cpu.r[{rt}]);")
        body.append("if (_d != 0) { cpu.lo = static_cast<uint32_t>(_n / _d); cpu.hi = static_cast<uint32_t>(_n % _d); }")
    elif m == "divu":
        body.append(f"if (cpu.r[{rt}] != 0) {{ cpu.lo = cpu.r[{rs}] / cpu.r[{rt}]; cpu.hi = cpu.r[{rs}] % cpu.r[{rt}]; }}")
    elif m == "mfhi":
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.hi;")
    elif m == "mthi":
        body.append(f"cpu.hi = cpu.r[{rs}];")
    elif m == "mflo":
        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.lo;")
    elif m == "mtlo":
        body.append(f"cpu.lo = cpu.r[{rs}];")
    elif m in ("addi", "addiu"):
        body.append(f"if ({rt}) cpu.r[{rt}] = cpu.r[{rs}] + static_cast<uint32_t>({imm}ll);")
    elif m == "slti":
        body.append(f"if ({rt}) cpu.r[{rt}] = (static_cast<int32_t>(cpu.r[{rs}]) < {imm}) ? 1u : 0u;")
    elif m == "sltiu":
        body.append(f"if ({rt}) cpu.r[{rt}] = (cpu.r[{rs}] < static_cast<uint32_t>({imm}ll)) ? 1u : 0u;")
    elif m == "andi":
        body.append(f"if ({rt}) cpu.r[{rt}] = cpu.r[{rs}] & 0x{imm & 0xFFFF:04x}u;")
    elif m == "ori":
        body.append(f"if ({rt}) cpu.r[{rt}] = cpu.r[{rs}] | 0x{imm & 0xFFFF:04x}u;")
    elif m == "xori":
        body.append(f"if ({rt}) cpu.r[{rt}] = cpu.r[{rs}] ^ 0x{imm & 0xFFFF:04x}u;")
    elif m == "lui":
        body.append(f"if ({rt}) cpu.r[{rt}] = 0x{(imm & 0xFFFF) << 16:08x}u;")
    elif m == "lb":
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, static_cast<uint32_t>(static_cast<int32_t>(static_cast<int8_t>(mem.read8(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll))))));")
    elif m == "lbu":
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, static_cast<uint32_t>(mem.read8(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll))));")
    elif m == "lh":
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, static_cast<uint32_t>(static_cast<int32_t>(static_cast<int16_t>(mem.read16(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll))))));")
    elif m == "lhu":
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, static_cast<uint32_t>(mem.read16(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll))));")
    elif m == "lw":
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, mem.read32(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll)));")
    elif m == "lwl":
        body.append(f"const uint32_t _cur = (_dl_reg == {rt}u) ? _dl_val : cpu.r[{rt}];")
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, ps1_lwl(mem, cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), _cur));")
    elif m == "lwr":
        body.append(f"const uint32_t _cur = (_dl_reg == {rt}u) ? _dl_val : cpu.r[{rt}];")
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, ps1_lwr(mem, cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), _cur));")
    elif m == "sb":
        body.append(f"mem.write8(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), static_cast<uint8_t>(cpu.r[{rt}] & 0xFFu));")
    elif m == "sh":
        body.append(f"mem.write16(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), static_cast<uint16_t>(cpu.r[{rt}] & 0xFFFFu));")
    elif m == "sw":
        body.append(f"mem.write32(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), cpu.r[{rt}]);")
    elif m == "swl":
        body.append(f"ps1_swl(mem, cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), cpu.r[{rt}]);")
    elif m == "swr":
        body.append(f"ps1_swr(mem, cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), cpu.r[{rt}]);")
    elif m == "mfc0":
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, cpu.cop0[{rd}]);")
    elif m == "mtc0":
        body.append(f"cpu.cop0[{rd}] = cpu.r[{rt}];")
    elif m == "rfe":
        body.append("ps1_rfe(cpu);")
    elif m == "mfc2":
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, cpu.gte.read_data({rd}u));")
    elif m == "cfc2":
        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, cpu.gte.read_ctrl({rd}u));")
    elif m == "mtc2":
        body.append(f"cpu.gte.write_data({rd}u, cpu.r[{rt}]);")
    elif m == "ctc2":
        body.append(f"cpu.gte.write_ctrl({rd}u, cpu.r[{rt}]);")
    elif m == "lwc2":
        body.append(f"cpu.gte.write_data({rt}u, mem.read32(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll)));")
    elif m == "swc2":
        body.append(f"mem.write32(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), cpu.gte.read_data({rt}u));")
    elif m == "nclip":
        body.append("cpu.gte.exec_nclip();")
    elif m == "avsz3":
        body.append("cpu.gte.exec_avsz3();")
    elif m == "avsz4":
        body.append("cpu.gte.exec_avsz4();")
    elif m == "sqr":
        body.append(f"cpu.gte.exec_sqr(0x{insn.raw:08x}u);")
    elif m == "gpf":
        body.append(f"cpu.gte.exec_gpf(0x{insn.raw:08x}u, false);")
    elif m == "gpl":
        body.append(f"cpu.gte.exec_gpf(0x{insn.raw:08x}u, true);")
    elif m == "mvmva":
        body.append(f"cpu.gte.exec_mvmva(0x{insn.raw:08x}u);")
    elif m == "rtps":
        body.append(f"cpu.gte.exec_rtps(0x{insn.raw:08x}u);")
    elif m == "rtpt":
        body.append(f"cpu.gte.exec_rtpt(0x{insn.raw:08x}u);")
    elif m in ("ncds", "nccs"):
        body.append(f"cpu.gte.exec_ncds(0x{insn.raw:08x}u, {'true' if m == 'nccs' else 'false'});")
    elif m == "syscall":
        body.append(f"ps1_syscall(cpu, mem, 0x{insn.addr:08x}u);")
    elif m == "break":
        body.append(f"cpu.last_break = 0x{imm:x}u; cpu.pc = 0x{insn.addr:08x}u; cpu.halted = true;")

    for b in body:
        lines.append(f"        {b}")
    # Se a instrucao atual escreveu no mesmo registrador do load delay anterior, a escrita atual prevalece.
    if insn.is_load_delay:
        lines.append(f"        if (_dl_reg != 0 && _dl_reg != {rt}u) cpu.r[_dl_reg] = _dl_val;")
    else:
        written_reg = rd if m in ("add", "addu", "sub", "subu", "and", "or", "xor", "nor", "slt", "sltu",
                                  "sll", "srl", "sra", "sllv", "srlv", "srav", "mfhi", "mflo") else (
                      rt if m in ("addi", "addiu", "slti", "sltiu", "andi", "ori", "xori", "lui") else 0)
        if written_reg:
            lines.append(f"        if (_dl_reg != 0 && _dl_reg != {written_reg}u) cpu.r[_dl_reg] = _dl_val;")
        else:
            lines.append("        if (_dl_reg != 0) cpu.r[_dl_reg] = _dl_val;")
    lines.append("        cpu.r[0] = 0;")
    lines.append("    }")


def _branch_cond_expr(insn: R3000AInsn) -> str:
    rs, rt, m = insn.rs, insn.rt, insn.mnemonic
    if m == "beq":
        return f"(cpu.r[{rs}] == cpu.r[{rt}])"
    if m == "bne":
        return f"(cpu.r[{rs}] != cpu.r[{rt}])"
    if m == "blez":
        return f"(static_cast<int32_t>(cpu.r[{rs}]) <= 0)"
    if m == "bgtz":
        return f"(static_cast<int32_t>(cpu.r[{rs}]) > 0)"
    if m in ("bltz", "bltzal"):
        return f"(static_cast<int32_t>(cpu.r[{rs}]) < 0)"
    if m in ("bgez", "bgezal"):
        return f"(static_cast<int32_t>(cpu.r[{rs}]) >= 0)"
    return "false"


def emit_function_cpp(
    fn_name: str,
    insns: dict[int, R3000AInsn],
    entry_addr: int,
    valid_labels: set[int] | None = None,
    callable_funcs: dict[int, str] | None = None,
) -> tuple[str, dict]:
    """Emite uma funcao C++20 deterministica a partir de um mapa addr->R3000AInsn."""
    sorted_addrs = sorted(insns)
    calls = callable_funcs or {}
    unimpl: Counter[str] = Counter()
    supported_count = 0

    # Descobre quais enderecos serao realmente emitidos no nivel principal (nao pulados como delay slot)
    top_level_addrs: set[int] = set()
    skip_tmp = False
    for addr in sorted_addrs:
        if skip_tmp:
            skip_tmp = False
            continue
        top_level_addrs.add(addr)
        if insns[addr].has_delay_slot and (addr + 4) in insns:
            skip_tmp = True

    allowed_labels = (valid_labels & top_level_addrs) if valid_labels is not None else top_level_addrs

    # Coleta apenas os labels realmente referenciados por goto ou switch (evita -Wunused-label)
    referenced_labels: set[int] = set()
    has_indirect_jr = False
    for addr in top_level_addrs:
        insn = insns[addr]
        if insn.has_delay_slot:
            if insn.mnemonic == "jr" and insn.rs != 31:
                has_indirect_jr = True
            elif insn.branch_target is not None and not insn.is_call:
                t = to_kseg0(insn.branch_target)
                if t in allowed_labels:
                    referenced_labels.add(t)
    if has_indirect_jr:
        referenced_labels |= (allowed_labels - {entry_addr})
    labels = referenced_labels

    lines = [
        f"void {fn_name}(PS1CpuState& cpu, PS1Memory& mem) {{",
    ]
    skip_next = False
    for idx, addr in enumerate(sorted_addrs):
        if skip_next:
            skip_next = False
            continue
        insn = insns[addr]
        if addr in labels:
            lines.append(f"label_{addr:08x}:")
            lines.append(
                f"    if (cpu.budget_limit && ++cpu.budget > cpu.budget_limit) "
                f"{{ cpu.halted = true; cpu.budget_exceeded = true; cpu.pc = 0x{addr:08x}u; return; }}"
            )
        if insn.mnemonic in _SUPPORTED_RECOMP_MNEMONICS:
            supported_count += 1

        if not insn.has_delay_slot:
            _emit_non_control_insn(insn, lines, unimpl)
            if insn.mnemonic in ("syscall", "break"):
                lines.append("    if (cpu.halted) return;")
            continue

        # Instrucao com delay slot
        ds_addr = addr + 4
        ds_insn = insns.get(ds_addr)
        if ds_insn is not None:
            if ds_insn.mnemonic in _SUPPORTED_RECOMP_MNEMONICS:
                supported_count += 1
            skip_next = True

        m = insn.mnemonic
        if m in ("beq", "bne", "blez", "bgtz", "bltz", "bgez", "bltzal", "bgezal"):
            cond = _branch_cond_expr(insn)
            target = to_kseg0(insn.branch_target or 0)
            lines.append(f"    // 0x{addr:08x}: {m} {insn.op_str}")
            lines.append(f"    {{ const bool _taken = {cond};")
            if m in ("bltzal", "bgezal"):
                lines.append(f"      cpu.r[31] = 0x{addr + 8:08x}u;")
            lines.append("      ps1_commit_load_delay(cpu);")
            if ds_insn is not None:
                _emit_non_control_insn(ds_insn, lines, unimpl)
            if target in labels:
                lines.append(f"      if (_taken) goto label_{target:08x};")
            else:
                lines.append(f"      if (_taken) {{ cpu.pc = 0x{target:08x}u; return; }}")
            lines.append("    }")
        elif m == "j":
            target = to_kseg0(insn.branch_target or 0)
            lines.append(f"    // 0x{addr:08x}: j 0x{target:08x}")
            lines.append("    ps1_commit_load_delay(cpu);")
            if ds_insn is not None:
                _emit_non_control_insn(ds_insn, lines, unimpl)
            if target in labels:
                lines.append(f"    goto label_{target:08x};")
            elif target in calls:
                lines.append(f"    {calls[target]}(cpu, mem); return;")
            else:
                lines.append(f"    cpu.pc = 0x{target:08x}u; return;")
        elif m == "jal":
            target = to_kseg0(insn.branch_target or 0)
            lines.append(f"    // 0x{addr:08x}: jal 0x{target:08x}")
            lines.append(f"    cpu.r[31] = 0x{addr + 8:08x}u;")
            lines.append("    ps1_commit_load_delay(cpu);")
            if ds_insn is not None:
                _emit_non_control_insn(ds_insn, lines, unimpl)
            if target in calls:
                lines.append(f"    {calls[target]}(cpu, mem);")
                lines.append("    if (cpu.halted) return;")
            elif target in labels:
                lines.append(f"    goto label_{target:08x};")
            else:
                lines.append(f"    ps1_dispatch_call(cpu, mem, 0x{target:08x}u);")
                lines.append("    if (cpu.halted) return;")
        elif m == "jr":
            lines.append(f"    // 0x{addr:08x}: jr {insn.op_str}")
            lines.append(f"    {{ const uint32_t _target = cpu.r[{insn.rs}];")
            lines.append("      ps1_commit_load_delay(cpu);")
            if ds_insn is not None:
                _emit_non_control_insn(ds_insn, lines, unimpl)
            if insn.rs == 31:
                lines.append("      cpu.pc = _target; return;")
            else:
                lines.append("      switch (_target) {")
                for lbl in sorted(labels):
                    if lbl != entry_addr:
                        lines.append(f"        case 0x{lbl:08x}u: goto label_{lbl:08x};")
                lines.append("        default: ps1_dispatch_call(cpu, mem, _target); return;")
                lines.append("      }")
            lines.append("    }")
        elif m == "jalr":
            rd_reg = insn.rd or 31
            lines.append(f"    // 0x{addr:08x}: jalr {insn.op_str}")
            lines.append(f"    {{ const uint32_t _target = cpu.r[{insn.rs}];")
            lines.append(f"      if ({rd_reg}) cpu.r[{rd_reg}] = 0x{addr + 8:08x}u;")
            lines.append("      ps1_commit_load_delay(cpu);")
            if ds_insn is not None:
                _emit_non_control_insn(ds_insn, lines, unimpl)
            lines.append("      ps1_dispatch_call(cpu, mem, _target);")
            lines.append("      if (cpu.halted) return;")
            lines.append("    }")

    lines.append("    ps1_commit_load_delay(cpu);")
    lines.append("}")
    stats = {
        "entry": f"0x{entry_addr:08x}",
        "total_insns": len(sorted_addrs),
        "supported_insns": supported_count,
        "unimplemented": dict(unimpl),
    }
    return "\n".join(lines), stats


def recompile_psx_full(
    exe_path: Path,
    out_dir: Path,
    max_functions: int | None = None,
    chunk_size: int = 100,
    extra_entries: list[int] | None = None,
) -> dict:
    """Recompila todas as funcoes descobertas (ou ate max_functions) em chunks C++20 + tabela de despacho."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    header = parse_psx_exe(exe_path)
    if not header.get("valid"):
        return {"valid": False, "error": header.get("error", "PS-X EXE invalido")}

    payload = read_payload(exe_path, header)
    base = header["t_addr_kseg0"]
    end = base + (len(payload) & ~3)
    entry = header["pc0_kseg0"]

    def read_insn(addr: int) -> R3000AInsn | None:
        if addr < base or addr + 4 > end or (addr & 3) != 0:
            return None
        w = struct.unpack_from("<I", payload, addr - base)[0]
        return decode_word(w, addr)

    # Passo 1: descobrir todas as entradas de funcao (pc0 + jal + extra_entries) e instrucoes alcancaveis
    visited: set[int] = set()
    func_entries: set[int] = {entry} if base <= entry < end else set()
    q = [entry] if base <= entry < end else []
    for ex in (extra_entries or []):
        ex_k = to_kseg0(ex)
        if base <= ex_k < end and ex_k not in func_entries:
            func_entries.add(ex_k)
            q.append(ex_k)
    while q:
        pc = q.pop(0)
        while base <= pc < end and pc not in visited:
            insn = read_insn(pc)
            if insn is None:
                break
            visited.add(pc)
            if insn.has_delay_slot:
                ds = read_insn(pc + 4)
                if ds is not None and (pc + 4) not in visited:
                    visited.add(pc + 4)
                    if ds.branch_target is not None:
                        t_ds = to_kseg0(ds.branch_target)
                        if base <= t_ds < end:
                            if ds.is_call:
                                func_entries.add(t_ds)
                            if t_ds not in visited:
                                q.append(t_ds)
                if insn.branch_target is not None:
                    t = to_kseg0(insn.branch_target)
                    if base <= t < end:
                        if insn.is_call:
                            func_entries.add(t)
                        if t not in visited:
                            q.append(t)
                if insn.is_unconditional_end:
                    break
                pc += 8
                continue
            if insn.is_unconditional_end:
                break
            pc += 4

    sorted_entries = sorted(func_entries)
    if max_functions is not None:
        sorted_entries = sorted_entries[:max_functions]
    entry_set = set(sorted_entries)

    # Passo 2: particionar instrucoes por funcao sem duplicacao excessiva
    funcs_to_emit: dict[int, dict[int, R3000AInsn]] = {}
    for idx, f_entry in enumerate(sorted_entries):
        f_limit = sorted_entries[idx + 1] if idx + 1 < len(sorted_entries) else end
        f_insns: dict[int, R3000AInsn] = {}
        b_q = [f_entry]
        while b_q:
            pc = b_q.pop(0)
            while f_entry <= pc < f_limit and pc not in f_insns:
                insn = read_insn(pc)
                if insn is None:
                    break
                f_insns[pc] = insn
                if insn.has_delay_slot:
                    ds = read_insn(pc + 4)
                    if ds is not None:
                        f_insns[pc + 4] = ds
                    if insn.branch_target is not None and not insn.is_call:
                        t = to_kseg0(insn.branch_target)
                        if f_entry <= t < f_limit and t not in f_insns:
                            b_q.append(t)
                    if insn.is_unconditional_end:
                        break
                    pc += 8
                    continue
                if insn.is_unconditional_end:
                    break
                pc += 4
        if f_insns:
            funcs_to_emit[f_entry] = f_insns

    callable_map = {addr: f"ps1_fn_{addr:08x}" for addr in funcs_to_emit}

    # Escrever headers comuns
    (out_dir / "ps1_gte.h").write_text(GTE_HEADER_PATH.read_text(encoding="utf-8"), encoding="utf-8")
    (out_dir / "ps1_recomp_runtime.h").write_text(RUNTIME_HEADER_PATH.read_text(encoding="utf-8"), encoding="utf-8")

    decl_lines = [
        "#pragma once",
        '#include "ps1_recomp_runtime.h"',
        "",
        "bool ps1_dispatch(PS1CpuState& cpu, PS1Memory& mem, uint32_t addr);",
        "",
    ]
    for name in callable_map.values():
        decl_lines.append(f"void {name}(PS1CpuState& cpu, PS1Memory& mem);")
    (out_dir / "ps1_recompiled.h").write_text("\n".join(decl_lines) + "\n", encoding="utf-8")

    # Limpar chunks antigos antes de emitir
    for old_cpp in out_dir.glob("ps1_funcs_*.cpp"):
        old_cpp.unlink()

    total_insns = 0
    total_supported = 0
    unimpl_total: Counter[str] = Counter()
    cpp_files: list[str] = []

    items = list(funcs_to_emit.items())
    for chunk_idx in range(0, len(items), chunk_size):
        chunk = items[chunk_idx:chunk_idx + chunk_size]
        lines = [
            "// Gerado automaticamente pelo Recomp360 (Engine PS1 - Fase 3)",
            '#include "ps1_recompiled.h"',
            "",
        ]
        for addr, f_insns in chunk:
            valid_labels = set(f_insns.keys())
            code, st = emit_function_cpp(callable_map[addr], f_insns, addr, valid_labels, callable_map)
            lines.append(code)
            lines.append("")
            total_insns += st["total_insns"]
            total_supported += st["supported_insns"]
            unimpl_total.update(st["unimplemented"])
        cpp_path = out_dir / f"ps1_funcs_{chunk_idx // chunk_size:02d}.cpp"
        cpp_path.write_text("\n".join(lines), encoding="utf-8")
        cpp_files.append(str(cpp_path))

    # Tabela de despacho por endereco (para jalr e jr indireto)
    disp_lines = [
        "// Tabela de despacho de funcoes PS1 (para jalr / jr indireto)",
        '#include "ps1_recompiled.h"',
        "",
        "bool ps1_dispatch(PS1CpuState& cpu, PS1Memory& mem, uint32_t addr) {",
        "    switch (addr) {",
    ]
    for addr, name in callable_map.items():
        disp_lines.append(f"        case 0x{addr:08x}u: {name}(cpu, mem); return true;")
    disp_lines.extend([
        "        default: return false;",
        "    }",
        "}",
        "",
    ])
    disp_path = out_dir / "ps1_dispatch.cpp"
    disp_path.write_text("\n".join(disp_lines), encoding="utf-8")
    cpp_files.append(str(disp_path))

    report = {
        "valid": True,
        "exe": str(exe_path),
        "entry": f"0x{entry:08x}",
        "functions_emitted": len(funcs_to_emit),
        "total_insns": total_insns,
        "supported_insns": total_supported,
        "supported_pct": round((100.0 * total_supported / total_insns) if total_insns else 0.0, 2),
        "unimplemented": dict(unimpl_total),
        "cpp_files": cpp_files,
        "cpp_file": cpp_files[0] if cpp_files else "",
    }
    (out_dir / "recomp_report.json").write_text(
        json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    return report


def recompile_psx_sample(exe_path: Path, out_dir: Path, max_functions: int = 8) -> dict:
    """Wrapper de compatibilidade: recompila um subconjunto ou todo o executavel."""
    return recompile_psx_full(exe_path, out_dir, max_functions=max_functions)
