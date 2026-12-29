#!/usr/bin/env python3
"""
cfg.py - control-flow analysis and function discovery for MIPS R3000A (PS1).

Starts at pc0 and follows static jal, j and branch targets inside the loaded
segment [t_addr_kseg0, t_end_kseg0), preserving delay slots and separating
reachable code from data embedded in the PS-X EXE.
"""
from __future__ import annotations

import json
import struct
from collections import Counter, deque
from pathlib import Path

from engine.ps1.executable.psx_exe import parse_psx_exe, read_payload, to_kseg0
from engine.ps1.mips_r3000a.decoder import R3000AInsn, decode_word


def analyze_ps1_executable(path: Path) -> dict:
    """Runs reachable disassembly and function discovery on a PS-X EXE."""
    header = parse_psx_exe(path)
    if not header.get("valid"):
        return {"valid": False, "error": header.get("error", "invalid PS-X EXE"), "header": header}

    payload = read_payload(path, header)
    base = header["t_addr_kseg0"]
    end = base + (len(payload) & ~3)
    entry = header["pc0_kseg0"]

    def read_insn(addr: int) -> R3000AInsn | None:
        if addr < base or addr + 4 > end or (addr & 3) != 0:
            return None
        off = addr - base
        word = struct.unpack_from("<I", payload, off)[0]
        return decode_word(word, addr)

    visited: dict[int, R3000AInsn] = {}
    func_entries: set[int] = set()
    if base <= entry < end:
        func_entries.add(entry)
    queue: deque[int] = deque([entry])

    while queue:
        pc = queue.popleft()
        while base <= pc < end and pc not in visited:
            insn = read_insn(pc)
            if insn is None:
                break
            visited[pc] = insn

            if insn.has_delay_slot:
                ds_pc = pc + 4
                ds_insn = read_insn(ds_pc)
                if ds_insn is not None and ds_pc not in visited:
                    visited[ds_pc] = ds_insn
                    if ds_insn.branch_target is not None:
                        t_ds = to_kseg0(ds_insn.branch_target)
                        if base <= t_ds < end:
                            if ds_insn.is_call:
                                func_entries.add(t_ds)
                            if t_ds not in visited:
                                queue.append(t_ds)

                if insn.branch_target is not None:
                    t = to_kseg0(insn.branch_target)
                    if base <= t < end:
                        if insn.is_call:
                            func_entries.add(t)
                        if t not in visited:
                            queue.append(t)

                if insn.is_unconditional_end:
                    break
                pc += 8
                continue

            if insn.is_unconditional_end:
                break
            pc += 4

    # Statistics over the reachable instructions
    mnemonics: Counter[str] = Counter()
    categories: Counter[str] = Counter()
    unsupported: list[dict] = []
    gte_count = cop0_count = syscalls = breaks = jr_count = jalr_count = load_delays = delay_slots = 0

    for addr in sorted(visited):
        insn = visited[addr]
        mnemonics[insn.mnemonic] += 1
        categories[insn.category] += 1
        if not insn.supported:
            if len(unsupported) < 32:
                unsupported.append({"addr": f"0x{addr:08x}", "raw": f"0x{insn.raw:08x}", "mnemonic": insn.mnemonic})
        if insn.category == "gte":
            gte_count += 1
        elif insn.category == "cop0":
            cop0_count += 1
        if insn.mnemonic == "syscall":
            syscalls += 1
        elif insn.mnemonic == "break":
            breaks += 1
        elif insn.mnemonic == "jr":
            jr_count += 1
        elif insn.mnemonic == "jalr":
            jalr_count += 1
        if insn.is_load_delay:
            load_delays += 1
        if insn.has_delay_slot:
            delay_slots += 1

    # Simple function grouping (range up to the next entry or block end)
    sorted_funcs = sorted(func_entries)
    functions_summary: list[dict] = []
    for i, f_addr in enumerate(sorted_funcs):
        next_f = sorted_funcs[i + 1] if i + 1 < len(sorted_funcs) else end
        insns_in_fn = 0
        has_gte = False
        has_jalr = False
        cur = f_addr
        while cur < next_f and cur in visited:
            insns_in_fn += 1
            if visited[cur].category == "gte":
                has_gte = True
            if visited[cur].mnemonic == "jalr":
                has_jalr = True
            cur += 4
        functions_summary.append({
            "entry": f"0x{f_addr:08x}",
            "insns": insns_in_fn,
            "bytes": insns_in_fn * 4,
            "uses_gte": has_gte,
            "uses_jalr": has_jalr,
        })

    total_words = len(payload) // 4
    reachable_n = len(visited)
    supported_n = reachable_n - sum(1 for i in visited.values() if not i.supported)
    coverage_pct = (100.0 * reachable_n / total_words) if total_words else 0.0
    supported_pct = (100.0 * supported_n / reachable_n) if reachable_n else 0.0

    return {
        "valid": True,
        "header": header,
        "total_words": total_words,
        "reachable_instructions": reachable_n,
        "reachable_bytes": reachable_n * 4,
        "code_coverage_pct": round(coverage_pct, 2),
        "supported_instructions": supported_n,
        "supported_pct": round(supported_pct, 2),
        "unsupported_count": reachable_n - supported_n,
        "unsupported_sample": unsupported,
        "functions_discovered": len(sorted_funcs),
        "functions_sample": sorted(functions_summary, key=lambda x: -x["insns"])[:25],
        "stats": {
            "gte": gte_count,
            "cop0": cop0_count,
            "syscalls": syscalls,
            "breaks": breaks,
            "jr": jr_count,
            "jalr": jalr_count,
            "load_delays": load_delays,
            "delay_slots": delay_slots,
        },
        "categories": dict(categories.most_common()),
        "top_mnemonics": mnemonics.most_common(15),
    }


def format_ps1_analysis(analysis: dict) -> str:
    """Formats the technical report of the MIPS R3000A analysis."""
    if not analysis.get("valid"):
        return f"PS1 ANALYSIS: ERROR - {analysis.get('error')}\n"
    h = analysis["header"]
    st = analysis["stats"]
    lines = [
        f"MIPS R3000A ANALYSIS — {Path(h['path']).name}",
        f"entry: 0x{h['pc0_kseg0']:08x}  load: 0x{h['t_addr_kseg0']:08x}..0x{h['t_end_kseg0']:08x} ({h['payload_bytes']:,} bytes)".replace(",", "."),
        f"reachable code (from pc0/jal/j): {analysis['reachable_instructions']:,} instructions "
        f"({analysis['reachable_bytes']:,} bytes, {analysis['code_coverage_pct']:.1f}% of the payload)".replace(",", "."),
        f"decoded/supported instructions: {analysis['supported_instructions']:,}/{analysis['reachable_instructions']:,} "
        f"({analysis['supported_pct']:.1f}%)  unsupported: {analysis['unsupported_count']}".replace(",", "."),
        f"identified functions (pc0 + jal): {analysis['functions_discovered']:,}".replace(",", "."),
        "",
        "== R3000A architecture details ==",
        f"  delayed branches/jumps: {st['delay_slots']:,}  delayed loads: {st['load_delays']:,}".replace(",", "."),
        f"  GTE (COP2/LWC2/SWC2): {st['gte']}  COP0: {st['cop0']}  syscall: {st['syscalls']}  break: {st['breaks']}",
        f"  jr: {st['jr']}  jalr (indirect calls): {st['jalr']}",
        "  top mnemonics: " + ", ".join(f"{m} {c}" for m, c in analysis["top_mnemonics"]),
    ]
    if analysis["unsupported_sample"]:
        lines.append("")
        lines.append("== unsupported instruction sample ==")
        for u in analysis["unsupported_sample"][:10]:
            lines.append(f"  {u['addr']}: {u['raw']} ({u['mnemonic']})")
    return "\n".join(lines)


def write_ps1_analysis(path: Path, out_dir: Path) -> dict:
    """Runs the R3000A analysis and writes ps1_analysis.json and ps1_analysis.txt."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    res = analyze_ps1_executable(path)
    (out_dir / "ps1_analysis.json").write_text(
        json.dumps(res, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    (out_dir / "ps1_analysis.txt").write_text(
        format_ps1_analysis(res) + "\n", encoding="utf-8"
    )
    return res
