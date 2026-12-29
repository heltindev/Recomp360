#!/usr/bin/env python3
"""
elf_report.py - relatorio de executaveis PS2 (ELF32 MIPS little-endian).

Usa pyelftools (cabecalho/secoes/segmentos) e Capstone (desmontagem MIPS32)
quando instalados; se faltarem, cai para leitura binaria minima.

Uso: python elf_report.py <arquivo.elf> [relatorio.txt]
"""
from __future__ import annotations

import re
import struct
import sys
from collections import Counter
from pathlib import Path

try:
    from elftools.elf.elffile import ELFFile
    from elftools.elf.sections import SymbolTableSection
    HAVE_ELFTOOLS = True
except Exception:  # pragma: no cover
    HAVE_ELFTOOLS = False

try:
    from capstone import Cs, CS_ARCH_MIPS, CS_MODE_MIPS32, CS_MODE_LITTLE_ENDIAN
    HAVE_CAPSTONE = True
except Exception:  # pragma: no cover
    HAVE_CAPSTONE = False


_SDK_KEYWORDS = (
    b"ee-gcc", b"sce", b"libcdvd", b"libpad", b"libmc", b"libsd", b"989snd",
    b"renderware", b"criterion", b"kinetica", b"vif", b"gif", b"vu0", b"vu1",
    b"spu2", b"iop", b"dma",
)


def _detect_overlays_and_vu(sections: list[dict]) -> tuple[dict, dict]:
    """Identifica secoes de overlays DVP e microcodigo VU."""
    dvp_overlays = []
    ovly_tables = []
    vu_sections = []
    for s in sections:
        name = s.get("name", "")
        low = name.lower()
        if low.startswith(".dvp.overlay"):
            dvp_overlays.append(s)
        elif low in (".dvp.ovlytab", ".dvp.ovlystrtab"):
            ovly_tables.append(s)
        elif low.startswith(".vu"):
            vu_sections.append(s)
    overlays_info = {
        "count": len(dvp_overlays),
        "total_bytes": sum(s["size"] for s in dvp_overlays),
        "tables": [s["name"] for s in ovly_tables],
        "sample": [s["name"] for s in dvp_overlays[:8]],
    }
    vu_info = {
        "sections": [
            {"name": s["name"], "addr": s["addr"], "size": s["size"]}
            for s in vu_sections if s["size"] > 0
        ],
        "total_bytes": sum(s["size"] for s in vu_sections),
    }
    return overlays_info, vu_info


def _scan_sdk_hints(data: bytes) -> list[str]:
    """Procura strings indicativas de SDK/middleware/hardware no binario."""
    hits: Counter[str] = Counter()
    for m in re.finditer(rb"[\x20-\x7e]{4,120}", data):
        low = m.group(0).lower()
        for kw in _SDK_KEYWORDS:
            if kw in low:
                hits[kw.decode("ascii")] += 1
    return [f"{k} ({c})" for k, c in hits.most_common(12)]


MACHINE_NAMES = {8: "MIPS"}


def _basic_header(data: bytes) -> dict:
    if len(data) < 52 or data[:4] != b"\x7fELF":
        return {"error": "nao e um ELF"}
    ei_class = data[4]
    ei_data = data[5]
    endian = "<" if ei_data == 1 else ">"
    (e_type, e_machine, _ver, e_entry, e_phoff, e_shoff, e_flags,
     _ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from(
        endian + "HHIIIIIHHHHHH", data, 16)
    return {
        "class": {1: "ELF32", 2: "ELF64"}.get(ei_class, f"class {ei_class}"),
        "endian": "little" if ei_data == 1 else "big",
        "type": {2: "EXEC", 3: "DYN", 1: "REL"}.get(e_type, str(e_type)),
        "machine": MACHINE_NAMES.get(e_machine, f"0x{e_machine:x}"),
        "entry": e_entry,
        "flags": e_flags,
        "phnum": e_phnum,
        "shnum": e_shnum,
    }


def analyze_elf(path: Path) -> dict:
    """Analisa o ELF e retorna um dicionario com cabecalho, secoes e estatisticas."""
    path = Path(path)
    data = path.read_bytes()
    info: dict = {"path": str(path), "size": len(data), "sections": [], "segments": [],
                  "symbols": None, "insn": None, "have_elftools": HAVE_ELFTOOLS,
                  "have_capstone": HAVE_CAPSTONE}

    if not data.startswith(b"\x7fELF"):
        magic = data[:8]
        if magic == b"PS-X EXE":
            info["error"] = ("PS-X EXE (PlayStation 1, R3000A) - nao e ELF de PS2. "
                             "O Recomp360 recompila ELFs de PS2 (MIPS R5900).")
        else:
            info["error"] = "arquivo nao e ELF"
        return info

    info["header"] = _basic_header(data)
    code_bytes = b""
    code_base = 0
    call_targets: set[int] = set()

    if HAVE_ELFTOOLS:
        with open(path, "rb") as fh:
            elf = ELFFile(fh)
            hdr = elf.header
            info["header"].update({
                "class": hdr["e_ident"]["EI_CLASS"],
                "endian": hdr["e_ident"]["EI_DATA"],
                "type": hdr["e_type"],
                "machine": hdr["e_machine"],
                "entry": hdr["e_entry"],
                "flags": hdr["e_flags"],
            })
            for sec in elf.iter_sections():
                flags = sec["sh_flags"]
                info["sections"].append({
                    "name": sec.name,
                    "addr": sec["sh_addr"],
                    "offset": sec["sh_offset"],
                    "size": sec["sh_size"],
                    "exec": bool(flags & 0x4),
                    "bytes": bool(flags & 0x2),
                })
            for seg in elf.iter_segments():
                if seg["p_type"] == "PT_LOAD":
                    info["segments"].append({
                        "vaddr": seg["p_vaddr"], "paddr": seg["p_paddr"],
                        "memsz": seg["p_memsz"], "filesz": seg["p_filesz"],
                        "flags": seg["p_flags"],
                    })
            syms = 0
            for sec in elf.iter_sections():
                if isinstance(sec, SymbolTableSection):
                    syms += sec.num_symbols()
            info["symbols"] = syms
            for sec in info["sections"]:
                if sec["exec"] and sec["size"]:
                    code_bytes += data[sec["offset"]:sec["offset"] + sec["size"]]
                    if not code_base:
                        code_base = sec["addr"]
                    elif sec["addr"] < code_base:
                        # secoes executaveis nao contiguas: tratamos so a maior (.text)
                        pass
            # usa apenas a maior secao executavel para o histograma (normalmente .text)
            exec_secs = [s for s in info["sections"] if s["exec"] and s["size"]]
            if exec_secs:
                biggest = max(exec_secs, key=lambda s: s["size"])
                code_base = biggest["addr"]
                code_bytes = data[biggest["offset"]:biggest["offset"] + biggest["size"]]
                info["code_section"] = {"name": biggest["name"], "addr": biggest["addr"],
                                        "size": biggest["size"]}

    overlays_info, vu_info = _detect_overlays_and_vu(info["sections"])
    info["overlays"] = overlays_info
    info["vu"] = vu_info
    info["sdk_hints"] = _scan_sdk_hints(data)

    if HAVE_CAPSTONE and code_bytes:
        md = Cs(CS_ARCH_MIPS, CS_MODE_MIPS32 | CS_MODE_LITTLE_ENDIAN)
        md.skipdata = True
        mnemonics: Counter[str] = Counter()
        decoded = unknown = syscalls = jr = jalr = 0
        for insn in md.disasm(code_bytes, code_base):
            if insn.id == 0 or insn.mnemonic == ".byte":
                unknown += 1
                continue
            decoded += 1
            mnemonics[insn.mnemonic] += 1
            m = insn.mnemonic
            if m == "syscall":
                syscalls += 1
            elif m == "jal":
                jalr += 0
                try:
                    call_targets.add(int(insn.op_str, 16))
                except ValueError:
                    pass
            elif m == "jalr":
                jalr += 1
            elif m == "jr":
                jr += 1
        info["insn"] = {
            "decoded": decoded, "undecoded": unknown,
            "syscalls": syscalls, "jal_targets": len(call_targets),
            "jalr": jalr, "jr": jr,
            "top": mnemonics.most_common(12),
        }
    return info


def format_report(info: dict) -> str:
    out: list[str] = []
    out.append(f"ELF: {info.get('path')}")
    out.append(f"tamanho: {info.get('size', 0):,} bytes".replace(",", "."))
    if "error" in info:
        out.append(f"ERRO: {info['error']}")
        return "\n".join(out)
    h = info.get("header", {})
    out.append(f"cabecalho: {h.get('class')} {h.get('endian')}-endian  maquina: {h.get('machine')} "
               f"tipo: {h.get('type')}  entry: 0x{int(h.get('entry', 0)):08x}  flags: 0x{int(h.get('flags', 0)):08x}")
    if info.get("symbols") is not None:
        out.append(f"tabela de simbolos: {info['symbols']} simbolos"
                   + (" (stripped)" if info["symbols"] == 0 else ""))
    out.append("")
    out.append("== secoes ==")
    for s in info.get("sections", []):
        if not s["size"]:
            continue
        mark = " [X]" if s["exec"] else ""
        out.append(f"  {s['name']:<16} addr=0x{s['addr']:08x} off=0x{s['offset']:08x} "
                   f"size=0x{s['size']:x} ({s['size']:,}){mark}".replace(",", "."))
    out.append("")
    out.append("== segmentos PT_LOAD ==")
    for seg in info.get("segments", []):
        out.append(f"  vaddr=0x{seg['vaddr']:08x} paddr=0x{seg['paddr']:08x} "
                   f"filesz=0x{seg['filesz']:x} memsz=0x{seg['memsz']:x} flags={seg['flags']}")
    insn = info.get("insn")
    out.append("")
    out.append("== instrucoes (Capstone MIPS32, aproximado) ==")
    if not info.get("have_capstone"):
        out.append("  Capstone nao instalado - pule esta parte (pip install capstone)")
    elif not insn:
        out.append("  nenhuma secao executavel encontrada")
    else:
        total = insn["decoded"] + insn["undecoded"]
        pct = (100.0 * insn["decoded"] / total) if total else 0.0
        out.append(f"  secao analisada: {info.get('code_section', {}).get('name', '?')} "
                   f"(0x{info.get('code_section', {}).get('addr', 0):08x}, "
                   f"{(info.get('code_section', {}).get('size', 0)):,} bytes)".replace(",", "."))
        out.append(f"  palavras: {total:,}  decodificadas: {insn['decoded']:,} ({pct:.1f}%)  "
                   f"nao decodificadas (MMI/VU/dados): {insn['undecoded']:,}".replace(",", "."))
        out.append(f"  syscall: {insn['syscalls']}  jal (destinos unicos): {insn['jal_targets']}  "
                   f"jalr: {insn['jalr']}  jr: {insn['jr']}")
        out.append("  top mnemonicos: " + ", ".join(f"{m} {c}" for m, c in insn["top"]))

    ov = info.get("overlays") or {}
    vu = info.get("vu") or {}
    out.append("")
    out.append("== overlays e microcodigo VU ==")
    out.append(f"  overlays DVP: {ov.get('count', 0)} secoes ({ov.get('total_bytes', 0):,} bytes)".replace(",", "."))
    if ov.get("tables"):
        out.append("  tabelas overlay: " + ", ".join(ov["tables"]))
    vu_secs = vu.get("sections") or []
    if vu_secs:
        desc = ", ".join(f"{s['name']} (0x{s['addr']:08x}, {s['size']} B)" for s in vu_secs)
        out.append(f"  secoes VU: {desc}")
    else:
        out.append("  secoes VU: nenhuma secao .vu* dedicada encontrada")
    hints = info.get("sdk_hints") or []
    if hints:
        out.append("")
        out.append("== indicadores (strings no binario) ==")
        out.append("  " + ", ".join(hints))
    return "\n".join(out)


def main(argv=None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if not argv:
        print("uso: python elf_report.py <elf> [saida.txt]")
        return 2
    info = analyze_elf(Path(argv[0]))
    text = format_report(info)
    if len(argv) > 1:
        Path(argv[1]).write_text(text + "\n", encoding="utf-8")
        print(f"relatorio salvo em {argv[1]}")
    print(text)
    return 0 if "error" not in info else 1


if __name__ == "__main__":
    sys.exit(main())
