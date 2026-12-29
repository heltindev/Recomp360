@echo off
chcp 65001 >nul
if "%~1"=="" (
  net session >nul 2>&1
  if errorlevel 1 (
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
  )
)
title RECOMP360
cd /d "%~dp0"
set "PY=%LOCALAPPDATA%\Python\bin\python.exe"
if not exist "%PY%" set "PY=python"
"%PY%" -c "import sys; f=r'%~f0'; sys.argv=[f]+sys.argv[2:]; g=globals(); g['__file__']=f; exec(compile(open(f,encoding='utf-8').read().split(chr(35)+'__PYTHON__',1)[1],f,'exec'),g)" -- %*
if errorlevel 1 pause
exit /b %errorlevel%
#__PYTHON__
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Recomp360 - menu visual / CLI (PlayStation 2 -> C++ -> Xbox 360).

Uso:
    Recomp360.cmd                 abre o menu visual
    Recomp360.cmd x360 [build|link]   compila o XEX de diagnostico PS2
    Recomp360.cmd --status        mostra o painel e sai
    Recomp360.cmd tools           lista ferramentas/ambiente
    Recomp360.cmd import <arq>    importa .iso/.cue/.zip ou ELF para games/<slug>/
    Recomp360.cmd analyze <slug>
    Recomp360.cmd recompile <slug>
    Recomp360.cmd build-runtime <slug>
    Recomp360.cmd build-xex <slug>   (PS1: gera output/<slug>/bin/<slug>.xex via xsdk)
    Recomp360.cmd run <slug> [--seconds N]
    Recomp360.cmd report <slug>
    Recomp360.cmd ghidra <slug>
    Recomp360.cmd xenia [arquivo.xex] [--seconds N]
    Recomp360.cmd jogar <slug> [--sem-build]   gera o XEX e abre no Xenia (PS1)

Sem dependencias obrigatorias (stdlib). Capstone/pyelftools sao opcionais.
"""
from __future__ import annotations

import argparse
import ctypes
import json
import os
import re
import shutil
import subprocess
import sys
import time
import tomllib
import zipfile
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent
PROG_DIR = ROOT / "0. PROGRAMA"
SRC = PROG_DIR / "src"
if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

# --------------------------------------------------------------------------- #
# Modulos Python embutidos (antes eram arquivos .py soltos). __file__ continua
# apontando para o caminho antigo, entao headers e runners ao lado sao achados.
import importlib.abc
import importlib.util

EMBEDDED_PY = {
    '0. PROGRAMA/src/core/elf_analyzer/elf_report.py': '#!/usr/bin/env python3\n"""\nelf_report.py - relatorio de executaveis PS2 (ELF32 MIPS little-endian).\n\nUsa pyelftools (cabecalho/secoes/segmentos) e Capstone (desmontagem MIPS32)\nquando instalados; se faltarem, cai para leitura binaria minima.\n\nUso: python elf_report.py <arquivo.elf> [relatorio.txt]\n"""\nfrom __future__ import annotations\n\nimport re\nimport struct\nimport sys\nfrom collections import Counter\nfrom pathlib import Path\n\ntry:\n    from elftools.elf.elffile import ELFFile\n    from elftools.elf.sections import SymbolTableSection\n    HAVE_ELFTOOLS = True\nexcept Exception:  # pragma: no cover\n    HAVE_ELFTOOLS = False\n\ntry:\n    from capstone import Cs, CS_ARCH_MIPS, CS_MODE_MIPS32, CS_MODE_LITTLE_ENDIAN\n    HAVE_CAPSTONE = True\nexcept Exception:  # pragma: no cover\n    HAVE_CAPSTONE = False\n\n\n_SDK_KEYWORDS = (\n    b"ee-gcc", b"sce", b"libcdvd", b"libpad", b"libmc", b"libsd", b"989snd",\n    b"renderware", b"criterion", b"kinetica", b"vif", b"gif", b"vu0", b"vu1",\n    b"spu2", b"iop", b"dma",\n)\n\n\ndef _detect_overlays_and_vu(sections: list[dict]) -> tuple[dict, dict]:\n    """Identifica secoes de overlays DVP e microcodigo VU."""\n    dvp_overlays = []\n    ovly_tables = []\n    vu_sections = []\n    for s in sections:\n        name = s.get("name", "")\n        low = name.lower()\n        if low.startswith(".dvp.overlay"):\n            dvp_overlays.append(s)\n        elif low in (".dvp.ovlytab", ".dvp.ovlystrtab"):\n            ovly_tables.append(s)\n        elif low.startswith(".vu"):\n            vu_sections.append(s)\n    overlays_info = {\n        "count": len(dvp_overlays),\n        "total_bytes": sum(s["size"] for s in dvp_overlays),\n        "tables": [s["name"] for s in ovly_tables],\n        "sample": [s["name"] for s in dvp_overlays[:8]],\n    }\n    vu_info = {\n        "sections": [\n            {"name": s["name"], "addr": s["addr"], "size": s["size"]}\n            for s in vu_sections if s["size"] > 0\n        ],\n        "total_bytes": sum(s["size"] for s in vu_sections),\n    }\n    return overlays_info, vu_info\n\n\ndef _scan_sdk_hints(data: bytes) -> list[str]:\n    """Procura strings indicativas de SDK/middleware/hardware no binario."""\n    hits: Counter[str] = Counter()\n    for m in re.finditer(rb"[\\x20-\\x7e]{4,120}", data):\n        low = m.group(0).lower()\n        for kw in _SDK_KEYWORDS:\n            if kw in low:\n                hits[kw.decode("ascii")] += 1\n    return [f"{k} ({c})" for k, c in hits.most_common(12)]\n\n\nMACHINE_NAMES = {8: "MIPS"}\n\n\ndef _basic_header(data: bytes) -> dict:\n    if len(data) < 52 or data[:4] != b"\\x7fELF":\n        return {"error": "nao e um ELF"}\n    ei_class = data[4]\n    ei_data = data[5]\n    endian = "<" if ei_data == 1 else ">"\n    (e_type, e_machine, _ver, e_entry, e_phoff, e_shoff, e_flags,\n     _ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from(\n        endian + "HHIIIIIHHHHHH", data, 16)\n    return {\n        "class": {1: "ELF32", 2: "ELF64"}.get(ei_class, f"class {ei_class}"),\n        "endian": "little" if ei_data == 1 else "big",\n        "type": {2: "EXEC", 3: "DYN", 1: "REL"}.get(e_type, str(e_type)),\n        "machine": MACHINE_NAMES.get(e_machine, f"0x{e_machine:x}"),\n        "entry": e_entry,\n        "flags": e_flags,\n        "phnum": e_phnum,\n        "shnum": e_shnum,\n    }\n\n\ndef analyze_elf(path: Path) -> dict:\n    """Analisa o ELF e retorna um dicionario com cabecalho, secoes e estatisticas."""\n    path = Path(path)\n    data = path.read_bytes()\n    info: dict = {"path": str(path), "size": len(data), "sections": [], "segments": [],\n                  "symbols": None, "insn": None, "have_elftools": HAVE_ELFTOOLS,\n                  "have_capstone": HAVE_CAPSTONE}\n\n    if not data.startswith(b"\\x7fELF"):\n        magic = data[:8]\n        if magic == b"PS-X EXE":\n            info["error"] = ("PS-X EXE (PlayStation 1, R3000A) - nao e ELF de PS2. "\n                             "O Recomp360 recompila ELFs de PS2 (MIPS R5900).")\n        else:\n            info["error"] = "arquivo nao e ELF"\n        return info\n\n    info["header"] = _basic_header(data)\n    code_bytes = b""\n    code_base = 0\n    call_targets: set[int] = set()\n\n    if HAVE_ELFTOOLS:\n        with open(path, "rb") as fh:\n            elf = ELFFile(fh)\n            hdr = elf.header\n            info["header"].update({\n                "class": hdr["e_ident"]["EI_CLASS"],\n                "endian": hdr["e_ident"]["EI_DATA"],\n                "type": hdr["e_type"],\n                "machine": hdr["e_machine"],\n                "entry": hdr["e_entry"],\n                "flags": hdr["e_flags"],\n            })\n            for sec in elf.iter_sections():\n                flags = sec["sh_flags"]\n                info["sections"].append({\n                    "name": sec.name,\n                    "addr": sec["sh_addr"],\n                    "offset": sec["sh_offset"],\n                    "size": sec["sh_size"],\n                    "exec": bool(flags & 0x4),\n                    "bytes": bool(flags & 0x2),\n                })\n            for seg in elf.iter_segments():\n                if seg["p_type"] == "PT_LOAD":\n                    info["segments"].append({\n                        "vaddr": seg["p_vaddr"], "paddr": seg["p_paddr"],\n                        "memsz": seg["p_memsz"], "filesz": seg["p_filesz"],\n                        "flags": seg["p_flags"],\n                    })\n            syms = 0\n            for sec in elf.iter_sections():\n                if isinstance(sec, SymbolTableSection):\n                    syms += sec.num_symbols()\n            info["symbols"] = syms\n            for sec in info["sections"]:\n                if sec["exec"] and sec["size"]:\n                    code_bytes += data[sec["offset"]:sec["offset"] + sec["size"]]\n                    if not code_base:\n                        code_base = sec["addr"]\n                    elif sec["addr"] < code_base:\n                        # secoes executaveis nao contiguas: tratamos so a maior (.text)\n                        pass\n            # usa apenas a maior secao executavel para o histograma (normalmente .text)\n            exec_secs = [s for s in info["sections"] if s["exec"] and s["size"]]\n            if exec_secs:\n                biggest = max(exec_secs, key=lambda s: s["size"])\n                code_base = biggest["addr"]\n                code_bytes = data[biggest["offset"]:biggest["offset"] + biggest["size"]]\n                info["code_section"] = {"name": biggest["name"], "addr": biggest["addr"],\n                                        "size": biggest["size"]}\n\n    overlays_info, vu_info = _detect_overlays_and_vu(info["sections"])\n    info["overlays"] = overlays_info\n    info["vu"] = vu_info\n    info["sdk_hints"] = _scan_sdk_hints(data)\n\n    if HAVE_CAPSTONE and code_bytes:\n        md = Cs(CS_ARCH_MIPS, CS_MODE_MIPS32 | CS_MODE_LITTLE_ENDIAN)\n        md.skipdata = True\n        mnemonics: Counter[str] = Counter()\n        decoded = unknown = syscalls = jr = jalr = 0\n        for insn in md.disasm(code_bytes, code_base):\n            if insn.id == 0 or insn.mnemonic == ".byte":\n                unknown += 1\n                continue\n            decoded += 1\n            mnemonics[insn.mnemonic] += 1\n            m = insn.mnemonic\n            if m == "syscall":\n                syscalls += 1\n            elif m == "jal":\n                jalr += 0\n                try:\n                    call_targets.add(int(insn.op_str, 16))\n                except ValueError:\n                    pass\n            elif m == "jalr":\n                jalr += 1\n            elif m == "jr":\n                jr += 1\n        info["insn"] = {\n            "decoded": decoded, "undecoded": unknown,\n            "syscalls": syscalls, "jal_targets": len(call_targets),\n            "jalr": jalr, "jr": jr,\n            "top": mnemonics.most_common(12),\n        }\n    return info\n\n\ndef format_report(info: dict) -> str:\n    out: list[str] = []\n    out.append(f"ELF: {info.get(\'path\')}")\n    out.append(f"tamanho: {info.get(\'size\', 0):,} bytes".replace(",", "."))\n    if "error" in info:\n        out.append(f"ERRO: {info[\'error\']}")\n        return "\\n".join(out)\n    h = info.get("header", {})\n    out.append(f"cabecalho: {h.get(\'class\')} {h.get(\'endian\')}-endian  maquina: {h.get(\'machine\')} "\n               f"tipo: {h.get(\'type\')}  entry: 0x{int(h.get(\'entry\', 0)):08x}  flags: 0x{int(h.get(\'flags\', 0)):08x}")\n    if info.get("symbols") is not None:\n        out.append(f"tabela de simbolos: {info[\'symbols\']} simbolos"\n                   + (" (stripped)" if info["symbols"] == 0 else ""))\n    out.append("")\n    out.append("== secoes ==")\n    for s in info.get("sections", []):\n        if not s["size"]:\n            continue\n        mark = " [X]" if s["exec"] else ""\n        out.append(f"  {s[\'name\']:<16} addr=0x{s[\'addr\']:08x} off=0x{s[\'offset\']:08x} "\n                   f"size=0x{s[\'size\']:x} ({s[\'size\']:,}){mark}".replace(",", "."))\n    out.append("")\n    out.append("== segmentos PT_LOAD ==")\n    for seg in info.get("segments", []):\n        out.append(f"  vaddr=0x{seg[\'vaddr\']:08x} paddr=0x{seg[\'paddr\']:08x} "\n                   f"filesz=0x{seg[\'filesz\']:x} memsz=0x{seg[\'memsz\']:x} flags={seg[\'flags\']}")\n    insn = info.get("insn")\n    out.append("")\n    out.append("== instrucoes (Capstone MIPS32, aproximado) ==")\n    if not info.get("have_capstone"):\n        out.append("  Capstone nao instalado - pule esta parte (pip install capstone)")\n    elif not insn:\n        out.append("  nenhuma secao executavel encontrada")\n    else:\n        total = insn["decoded"] + insn["undecoded"]\n        pct = (100.0 * insn["decoded"] / total) if total else 0.0\n        out.append(f"  secao analisada: {info.get(\'code_section\', {}).get(\'name\', \'?\')} "\n                   f"(0x{info.get(\'code_section\', {}).get(\'addr\', 0):08x}, "\n                   f"{(info.get(\'code_section\', {}).get(\'size\', 0)):,} bytes)".replace(",", "."))\n        out.append(f"  palavras: {total:,}  decodificadas: {insn[\'decoded\']:,} ({pct:.1f}%)  "\n                   f"nao decodificadas (MMI/VU/dados): {insn[\'undecoded\']:,}".replace(",", "."))\n        out.append(f"  syscall: {insn[\'syscalls\']}  jal (destinos unicos): {insn[\'jal_targets\']}  "\n                   f"jalr: {insn[\'jalr\']}  jr: {insn[\'jr\']}")\n        out.append("  top mnemonicos: " + ", ".join(f"{m} {c}" for m, c in insn["top"]))\n\n    ov = info.get("overlays") or {}\n    vu = info.get("vu") or {}\n    out.append("")\n    out.append("== overlays e microcodigo VU ==")\n    out.append(f"  overlays DVP: {ov.get(\'count\', 0)} secoes ({ov.get(\'total_bytes\', 0):,} bytes)".replace(",", "."))\n    if ov.get("tables"):\n        out.append("  tabelas overlay: " + ", ".join(ov["tables"]))\n    vu_secs = vu.get("sections") or []\n    if vu_secs:\n        desc = ", ".join(f"{s[\'name\']} (0x{s[\'addr\']:08x}, {s[\'size\']} B)" for s in vu_secs)\n        out.append(f"  secoes VU: {desc}")\n    else:\n        out.append("  secoes VU: nenhuma secao .vu* dedicada encontrada")\n    hints = info.get("sdk_hints") or []\n    if hints:\n        out.append("")\n        out.append("== indicadores (strings no binario) ==")\n        out.append("  " + ", ".join(hints))\n    return "\\n".join(out)\n\n\ndef main(argv=None) -> int:\n    argv = sys.argv[1:] if argv is None else argv\n    if not argv:\n        print("uso: python elf_report.py <elf> [saida.txt]")\n        return 2\n    info = analyze_elf(Path(argv[0]))\n    text = format_report(info)\n    if len(argv) > 1:\n        Path(argv[1]).write_text(text + "\\n", encoding="utf-8")\n        print(f"relatorio salvo em {argv[1]}")\n    print(text)\n    return 0 if "error" not in info else 1\n\n\nif __name__ == "__main__":\n    sys.exit(main())\n',
    '0. PROGRAMA/src/core/elf_analyzer/recon_elf.py': '#!/usr/bin/env python3\n"""Parte 1: reconhecimento do ELF principal de PS2 (SCUS_971.77).\nUso: python recon_elf.py <caminho do ELF>\n"""\nimport struct\nimport sys\nimport re\nfrom collections import Counter\n\ndef main(path):\n    data = open(path, "rb").read()\n    print(f"arquivo: {path}  ({len(data):,} bytes)")\n    assert data[:4] == b"\\x7fELF", "nao e ELF"\n    ei_class, ei_data, ei_version = data[4], data[5], data[6]\n    print(f"ELF class={ei_class} (1=32bit) data={ei_data} (1=LE) version={ei_version}")\n    e_type, e_machine, e_version, e_entry, e_phoff, e_shoff, e_flags, e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHIIIIIHHHHHH", data, 16)\n    print(f"type={e_type} machine=0x{e_machine:04x} entry=0x{e_entry:08x} flags=0x{e_flags:08x}")\n    print(f"phoff=0x{e_phoff:x} phnum={e_phnum} shoff=0x{e_shoff:x} shnum={e_shnum} shstrndx={e_shstrndx}")\n\n    # section headers\n    sections = []\n    for i in range(e_shnum):\n        off = e_shoff + i * e_shentsize\n        if off + e_shentsize > len(data):\n            break\n        name, stype, flags, addr, offset, size, link, info, align, entsize = struct.unpack_from("<IIIIIIIIII", data, off)\n        sections.append(dict(name_off=name, type=stype, flags=flags, addr=addr, offset=offset, size=size, link=link, info=info, align=align, entsize=entsize))\n    shstr = sections[e_shstrndx] if e_shstrndx < len(sections) else None\n    def get_cstr(blob, off):\n        end = blob.find(b"\\0", off)\n        return blob[off:end].decode("latin-1", "replace")\n    for s in sections:\n        if shstr:\n            s["name"] = get_cstr(data[shstr["offset"]:shstr["offset"] + shstr["size"]], s["name_off"])\n        else:\n            s["name"] = f"sec{s[\'name_off\']}"\n    print("\\n== sections ==")\n    for s in sections:\n        print(f"  {s[\'name\']:<18} type={s[\'type\']:<3} addr=0x{s[\'addr\']:08x} off=0x{s[\'offset\']:08x} size=0x{s[\'size\']:x} ({s[\'size\']})")\n\n    # program headers\n    print("\\n== program headers ==")\n    for i in range(e_phnum):\n        off = e_phoff + i * e_phentsize\n        p_type, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_flags, p_align = struct.unpack_from("<IIIIIIII", data, off)\n        print(f"  type=0x{p_type:x} off=0x{p_offset:08x} vaddr=0x{p_vaddr:08x} filesz=0x{p_filesz:x} memsz=0x{p_memsz:x} flags=0x{p_flags:x}")\n\n    # symbol tables\n    print("\\n== symbols ==")\n    funcs = []\n    for s in sections:\n        if s["type"] in (2, 11):  # SYMTAB / DYNSYM\n            strs = sections[s["link"]]\n            strtab = data[strs["offset"]:strs["offset"] + strs["size"]]\n            n = s["size"] // 16 if s["entsize"] == 0 else s["size"] // s["entsize"]\n            for j in range(n):\n                o = s["offset"] + j * 16\n                st_name, st_value, st_size, st_info, st_other, st_shndx = struct.unpack_from("<IIIBBH", data, o)\n                nm = get_cstr(strtab, st_name) if st_name else ""\n                typ = st_info & 0xf\n                if typ == 2 and nm:  # STT_FUNC\n                    funcs.append((st_value, st_size, nm))\n    funcs.sort()\n    print(f"funcoes com simbolo: {len(funcs)}")\n    for v, sz, nm in funcs[:40]:\n        print(f"  0x{v:08x} size={sz:<6} {nm}")\n    if len(funcs) > 40:\n        print(f"  ... (+{len(funcs)-40})")\n\n    # strings\n    print("\\n== strings: palavras-chave ==")\n    kw = [b"renderware", b"criterion", b"incog", b"kinetica", b"sony", b"scea", b"sony computer", b"psy-q", b"prospero", b"ee-gcc", b"gcc", b"c++", b"adpcm", b"mpeg", b"vif", b"gif", b"vu0", b"vu1", b"mpeg", b"utilities", b"copyright", b"version", b"build", b"dev", b"rel", b"bank", b"stream", b"skx", b"ngp", b"nga", b"rtx", b"tex", b"ptr"]\n    found = Counter()\n    for m in re.finditer(rb"[\\x20-\\x7e]{5,}", data):\n        s = m.group(0)\n        low = s.lower()\n        for k in kw:\n            if k in low:\n                found[k.decode()] += 1\n    for k, c in found.most_common():\n        print(f"  {k}: {c}")\n\n    print("\\n== strings interessantes (amostra) ==")\n    shown = 0\n    seen = set()\n    pat = re.compile(rb"(?i)(renderware|criterion|incog|kinetica|psy-?q|ee-gcc|gcc version|slus|scus|sony computer|downhill|mountain|bike|biker|copyright|version|build|region|ntsc|pal)")\n    for m in re.finditer(rb"[\\x20-\\x7e]{6,}", data):\n        s = m.group(0)\n        if pat.search(s) and s not in seen:\n            seen.add(s)\n            print(f"  @0x{m.start():08x} {s.decode(\'latin-1\')[:140]}")\n            shown += 1\n            if shown >= 60:\n                break\n\nif __name__ == "__main__":\n    main(sys.argv[1] if len(sys.argv) > 1 else r"C:\\Users\\hhhel.DESKTOP-3QIFGGI\\Documents\\Downhill Domination\\Downhill Domination (USA)\\Downhill Domination (USA)\\SCUS_971.77")\n',
    '0. PROGRAMA/src/core/iso_manager/ps2disc.py': '#!/usr/bin/env python3\n"""\nps2disc.py - leitor/extraidor de discos PS2 (ISO 9660 ou BIN/CUE MODE1/MODE2 2352).\n\nUso:\n    python ps2disc.py <imagem.cue|imagem.bin|imagem.iso> <pasta_destino> [--iso saida.iso]\n\n- Se a entrada for .cue, converte a trilha de dados para um .iso 2048 e extrai os arquivos.\n- Se for .bin de uma trilha de dados (2352), converte e extrai.\n- Se for .iso, extrai direto.\n\nSem dependencias externas (so biblioteca padrao). Pensado para discos PS2/CD-ROM.\n"""\nfrom __future__ import annotations\n\nimport argparse\nimport os\nimport re\nimport struct\nimport sys\nfrom pathlib import Path\n\nSECTOR_ISO = 2048\nSYNC = b"\\x00" + b"\\xff" * 10 + b"\\x00"\n\n\ndef parse_cue(cue_path: Path):\n    """Retorna (bin_path, setor_bytes, offset_dados) da primeira trilha de dados."""\n    text = cue_path.read_text(encoding="latin-1", errors="replace")\n    current_file = None\n    track_type = None\n    for raw in text.splitlines():\n        line = raw.strip()\n        m = re.match(r\'FILE\\s+"(.+?)"\\s+BINARY\', line, re.I)\n        if m:\n            current_file = m.group(1)\n            continue\n        m = re.match(r"TRACK\\s+\\d+\\s+(\\S+)", line, re.I)\n        if m:\n            track_type = m.group(1).upper()\n            if track_type.startswith("MODE"):\n                break\n    if not current_file or not track_type:\n        raise ValueError("cue sem trilha de dados reconhecida")\n    bin_path = (cue_path.parent / current_file).resolve()\n    if track_type == "MODE2/2352" or track_type == "CDI/2336":\n        return bin_path, 2352, 24\n    if track_type == "MODE1/2352":\n        return bin_path, 2352, 16\n    if track_type in ("MODE1/2048", "MODE2/2048"):\n        return bin_path, 2048, 0\n    raise ValueError(f"tipo de trilha nao suportado: {track_type}")\n\n\ndef _looks_like_iso(path: Path) -> bool:\n    with open(path, "rb") as f:\n        f.seek(0x8001)\n        return f.read(5) == b"CD001"\n\n\ndef bin_to_iso(bin_path: Path, sector_size: int, data_offset: int, iso_path: Path) -> int:\n    """Converte trilha crua (2352) para ISO 2048. Retorna numero de setores."""\n    iso_path.parent.mkdir(parents=True, exist_ok=True)\n    count = 0\n    with open(bin_path, "rb") as src, open(iso_path, "wb") as dst:\n        if sector_size == 2048:\n            while True:\n                chunk = src.read(2048)\n                if not chunk:\n                    break\n                if len(chunk) < 2048:\n                    chunk = chunk + b"\\x00" * (2048 - len(chunk))\n                dst.write(chunk)\n                count += 1\n            return count\n        while True:\n            sec = src.read(sector_size)\n            if len(sec) < sector_size:\n                break\n            if sec[:12] == SYNC:\n                mode = sec[15]\n                if mode == 1:\n                    user = sec[16:16 + 2048]\n                elif mode == 2:\n                    submode = sec[18]\n                    # Form 2 (0x20) tem 2324 bytes de dados; em trilhas ISO9660 ainda extraímos 2048 a partir de +24\n                    user = sec[24:24 + (2048 if not (submode & 0x20) else 2048)]\n                else:\n                    user = sec[data_offset:data_offset + 2048]\n            else:\n                user = sec[data_offset:data_offset + 2048]\n            if len(user) < 2048:\n                user = user + b"\\x00" * (2048 - len(user))\n            dst.write(user)\n            count += 1\n    return count\n\n\ndef _read_dir(iso, extent: int, size: int):\n    """Le um diretorio ISO9660 e retorna lista de (nome, lba, tamanho, flags)."""\n    iso.seek(extent * SECTOR_ISO)\n    data = iso.read(size)\n    pos = 0\n    out = []\n    while pos < len(data):\n        rec_len = data[pos]\n        if rec_len == 0:\n            # avanca para o proximo setor\n            pos = (pos // SECTOR_ISO + 1) * SECTOR_ISO\n            continue\n        if pos + rec_len > len(data):\n            break\n        rec = data[pos:pos + rec_len]\n        flags = rec[25]\n        lba = struct.unpack_from("<I", rec, 2)[0]\n        length = struct.unpack_from("<I", rec, 10)[0]\n        name_len = rec[32]\n        name_raw = rec[33:33 + name_len]\n        pos += rec_len\n        if name_raw in (b"\\x00", b"\\x01"):\n            continue  # "." e ".."\n        name = name_raw.decode("latin-1", errors="replace")\n        name = re.sub(r";\\d+$", "", name)\n        if name.endswith("."):\n            name = name[:-1]\n        out.append((name, lba, length, flags))\n    return out\n\n\ndef list_tree(iso_path: Path):\n    """Retorna lista de diretorios e arquivos: (relpath, lba, tamanho, eh_dir)."""\n    items = []\n    with open(iso_path, "rb") as iso:\n        iso.seek(16 * SECTOR_ISO)\n        pvd = iso.read(SECTOR_ISO)\n        if pvd[1:6] != b"CD001":\n            raise ValueError("imagem ISO invalida (sem CD001 no setor 16)")\n        root = pvd[156:156 + 34]\n        root_lba = struct.unpack_from("<I", root, 2)[0]\n        root_size = struct.unpack_from("<I", root, 10)[0]\n\n        def walk(lba, size, prefix):\n            for name, child_lba, child_size, flags in _read_dir(iso, lba, size):\n                rel = f"{prefix}{name}"\n                is_dir = bool(flags & 0x02)\n                items.append((rel, child_lba, child_size, is_dir))\n                if is_dir:\n                    walk(child_lba, child_size, rel + "/")\n\n        walk(root_lba, root_size, "")\n    return items\n\n\ndef extract_iso(iso_path: Path, dest_dir: Path, skip_system_areas: bool = True) -> dict:\n    """Extrai todos os arquivos do ISO para dest_dir. Retorna estatisticas."""\n    dest_dir.mkdir(parents=True, exist_ok=True)\n    stats = {"dirs": 0, "files": 0, "bytes": 0, "system_files_skipped": 0}\n    items = list_tree(iso_path)\n    with open(iso_path, "rb") as iso:\n        for rel, lba, size, is_dir in items:\n            # nomes ISO9660 sao maiusculos; PS2 usa minusculas nos diretorios.\n            # Mantemos o nome como esta no ISO, exceto se houver variante\n            # minuscula ja existente no destino.\n            target = dest_dir / rel\n            if is_dir:\n                target.mkdir(parents=True, exist_ok=True)\n                stats["dirs"] += 1\n                continue\n            if skip_system_areas and rel.upper() in ("SYSTEM.CNF",):\n                pass  # extrai tambem (util para achar o ELF)\n            target.parent.mkdir(parents=True, exist_ok=True)\n            iso.seek(lba * SECTOR_ISO)\n            remaining = size\n            with open(target, "wb") as out:\n                while remaining > 0:\n                    chunk = iso.read(min(1024 * 1024, remaining))\n                    if not chunk:\n                        break\n                    out.write(chunk)\n                    remaining -= len(chunk)\n            stats["files"] += 1\n            stats["bytes"] += size\n    return stats\n\n\ndef _real_case(base: Path, parts: list[str]) -> Path | None:\n    """Resolve um caminho relativo respeitando o nome real no disco (case-exact)."""\n    cur = base\n    for part in parts:\n        if not cur.is_dir():\n            return None\n        found = None\n        for entry in cur.iterdir():\n            if entry.name.lower() == part.lower():\n                found = entry\n                break\n        if found is None:\n            return None\n        cur = found\n    return cur\n\n\ndef find_ps2_elf(disc_dir: Path) -> Path | None:\n    """Le SYSTEM.CNF e retorna o caminho do executavel principal; fallback por magia.\n\n    Funciona para ELF de PS2 e tambem acha PS-X EXE de PS1 (para diagnostico).\n    """\n    cnf = None\n    for entry in disc_dir.iterdir():\n        if entry.name.lower() == "system.cnf":\n            cnf = entry\n            break\n    if cnf is not None:\n        text = cnf.read_text(encoding="latin-1", errors="replace")\n        m = re.search(r"BOOT2?\\s*=\\s*([^\\r\\n]+)", text, re.I)\n        if m:\n            boot = m.group(1).strip().strip(\'"\').replace("\\\\", "/")\n            boot = re.sub(r";\\d+$", "", boot).split(";")[0].strip()\n            parts = [p for p in boot.split("/") if p and not p.endswith(":")]\n            if parts:\n                cand = _real_case(disc_dir, parts) or _real_case(disc_dir, [parts[-1]])\n                if cand and cand.is_file():\n                    return cand\n                low = parts[-1].lower()\n                for p in disc_dir.rglob("*"):\n                    if p.is_file() and p.name.lower() == low:\n                        return p\n    # fallback: primeiro arquivo > 100 KB com magia ELF ou PS-X EXE\n    for min_size in (100_000, 0):\n        for p in sorted(disc_dir.rglob("*")):\n            if p.is_file() and p.suffix.lower() != ".irx" and p.stat().st_size > min_size:\n                try:\n                    with open(p, "rb") as f:\n                        head = f.read(8)\n                    if head[:4] == b"\\x7fELF" or head == b"PS-X EXE":\n                        return p\n                except OSError:\n                    pass\n    return None\n\n\ndef detect_kind(path: Path) -> str:\n    """Retorna \'ps2-elf\', \'ps1-exe\' ou \'desconhecido\'."""\n    try:\n        with open(path, "rb") as f:\n            head = f.read(8)\n    except OSError:\n        return "desconhecido"\n    if head[:4] == b"\\x7fELF":\n        return "ps2-elf"\n    if head == b"PS-X EXE":\n        return "ps1-exe"\n    return "desconhecido"\n\n\n_REGION_PREFIXES = {\n    "SCUS": "USA (NTSC-U)",\n    "SLUS": "USA (NTSC-U)",\n    "SCES": "Europe (PAL)",\n    "SLES": "Europe (PAL)",\n    "SCED": "Europe (PAL)",\n    "SLED": "Europe (PAL)",\n    "SCPS": "Japan (NTSC-J)",\n    "SLPS": "Japan (NTSC-J)",\n    "SLPM": "Japan (NTSC-J)",\n    "PAPX": "Japan (NTSC-J)",\n    "SCKA": "Korea (NTSC-J)",\n    "SLKA": "Korea (NTSC-J)",\n    "SCAJ": "Asia (NTSC-J)",\n    "SLAJ": "Asia (NTSC-J)",\n}\n\n\ndef extract_game_id(name: str | None) -> str | None:\n    """Extrai Game ID padrao (ex: SCUS_971.77 -> SCUS-97177) de um nome ou caminho."""\n    if not name:\n        return None\n    m = re.search(r"([A-Z]{4})[_-](\\d{3})\\.?(\\d{2})", name.upper())\n    if not m:\n        return None\n    return f"{m.group(1)}-{m.group(2)}{m.group(3)}"\n\n\ndef infer_region(game_id: str | None, vmode: str | None = None) -> str:\n    """Infere a regiao a partir do prefixo do Game ID e/ou VMODE do SYSTEM.CNF."""\n    if game_id:\n        prefix = game_id.split("-")[0].upper()\n        if prefix in _REGION_PREFIXES:\n            return _REGION_PREFIXES[prefix]\n    if vmode:\n        vm = vmode.strip().upper()\n        if vm in ("NTSC", "PAL"):\n            return vm\n    return "desconhecida"\n\n\ndef inspect_iso(iso_path: Path) -> dict:\n    """Valida uma imagem ISO 9660 e extrai metadados do Primary Volume Descriptor."""\n    iso_path = Path(iso_path)\n    if not iso_path.is_file():\n        return {"valid": False, "error": f"arquivo nao encontrado: {iso_path}"}\n    file_size = iso_path.stat().st_size\n    min_size = 17 * SECTOR_ISO\n    if file_size < min_size:\n        return {\n            "valid": False,\n            "file_size": file_size,\n            "error": f"arquivo muito pequeno ({file_size} bytes) para conter PVD ISO 9660",\n        }\n    with open(iso_path, "rb") as iso:\n        iso.seek(16 * SECTOR_ISO)\n        pvd = iso.read(SECTOR_ISO)\n    if len(pvd) < SECTOR_ISO or pvd[0] != 1 or pvd[1:6] != b"CD001":\n        return {\n            "valid": False,\n            "file_size": file_size,\n            "error": "assinatura ISO 9660 (CD001) ausente no setor 16",\n        }\n    volume_space_size = struct.unpack_from("<I", pvd, 80)[0]\n    logical_block_size = struct.unpack_from("<H", pvd, 128)[0] or SECTOR_ISO\n    expected_size = volume_space_size * logical_block_size\n    return {\n        "valid": True,\n        "file_size": file_size,\n        "volume_space_size": volume_space_size,\n        "logical_block_size": logical_block_size,\n        "expected_size": expected_size,\n        "size_ok": file_size >= expected_size if expected_size else True,\n        "system_id": pvd[8:40].decode("latin-1", errors="replace").strip(),\n        "volume_id": pvd[40:72].decode("latin-1", errors="replace").strip(),\n        "publisher_id": pvd[318:446].decode("latin-1", errors="replace").strip(),\n        "application_id": pvd[574:702].decode("latin-1", errors="replace").strip(),\n    }\n\n\ndef parse_system_cnf(disc_dir: Path) -> dict:\n    """Le e interpreta o SYSTEM.CNF de um disco extraido."""\n    disc_dir = Path(disc_dir)\n    if not disc_dir.is_dir():\n        return {"found": False}\n    cnf = None\n    for entry in disc_dir.iterdir():\n        if entry.is_file() and entry.name.lower() == "system.cnf":\n            cnf = entry\n            break\n    if cnf is None:\n        return {"found": False}\n    text = cnf.read_text(encoding="latin-1", errors="replace")\n    parsed: dict[str, str] = {}\n    for line in text.splitlines():\n        line = line.strip()\n        if not line or "=" not in line:\n            continue\n        k, v = line.split("=", 1)\n        parsed[k.strip().upper()] = v.strip()\n    boot_raw = parsed.get("BOOT2") or parsed.get("BOOT") or ""\n    boot_clean = re.sub(r";\\d+$", "", boot_raw.strip().strip(\'"\')).split(";")[0].strip()\n    boot_name = Path(boot_clean.replace("\\\\", "/")).name if boot_clean else None\n    game_id = extract_game_id(boot_name)\n    vmode = parsed.get("VMODE")\n    return {\n        "found": True,\n        "path": str(cnf),\n        "boot_mode": "BOOT2" if "BOOT2" in parsed else ("BOOT" if "BOOT" in parsed else None),\n        "boot_raw": boot_raw,\n        "boot_exe": boot_name,\n        "ver": parsed.get("VER"),\n        "vmode": vmode,\n        "game_id": game_id,\n        "region": infer_region(game_id, vmode),\n        "raw": parsed,\n    }\n\n\ndef scan_disc(disc_dir: Path) -> dict:\n    """Varre o diretorio extraido em busca de executaveis, modulos IRX e imagens IOP."""\n    disc_dir = Path(disc_dir)\n    main_elf = find_ps2_elf(disc_dir) if disc_dir.is_dir() else None\n    main_kind = detect_kind(main_elf) if main_elf else None\n    executables: list[dict] = []\n    irx_modules: list[str] = []\n    iop_images: list[str] = []\n    total_files = total_bytes = 0\n\n    if disc_dir.is_dir():\n        for p in sorted(disc_dir.rglob("*")):\n            if not p.is_file():\n                continue\n            total_files += 1\n            try:\n                sz = p.stat().st_size\n            except OSError:\n                sz = 0\n            total_bytes += sz\n            rel = p.relative_to(disc_dir).as_posix()\n            low = p.name.lower()\n            if low.endswith(".irx"):\n                irx_modules.append(rel)\n            elif low.startswith("ioprp") and low.endswith(".img"):\n                iop_images.append(rel)\n            if sz >= 8:\n                k = detect_kind(p)\n                if k in ("ps2-elf", "ps1-exe"):\n                    executables.append({"path": rel, "size": sz, "kind": k})\n\n    return {\n        "total_files": total_files,\n        "total_bytes": total_bytes,\n        "main_elf": main_elf.relative_to(disc_dir).as_posix() if main_elf else None,\n        "main_kind": main_kind,\n        "executables": executables,\n        "irx_modules": irx_modules,\n        "iop_images": iop_images,\n    }\n\n\ndef inspect_disc(disc_dir: Path, iso_path: Path | None = None) -> dict:\n    """Retorna diagnostico completo do disco (ISO PVD + SYSTEM.CNF + arquivos)."""\n    res: dict = {\n        "iso": inspect_iso(iso_path) if iso_path else None,\n        "system_cnf": parse_system_cnf(disc_dir),\n        "scan": scan_disc(disc_dir),\n    }\n    cnf = res["system_cnf"]\n    scan = res["scan"]\n    game_id = cnf.get("game_id") or extract_game_id(scan.get("main_elf"))\n    res["game_id"] = game_id\n    res["region"] = cnf.get("region") if cnf.get("found") else infer_region(game_id, None)\n    return res\n\n\ndef convert_and_extract(image: Path, dest_dir: Path, iso_out: Path | None = None,\n                        quiet: bool = False):\n    """Converte (se preciso) e extrai a imagem. Retorna (iso_path, stats)."""\n    image = Path(image).resolve()\n    suffix = image.suffix.lower()\n    if suffix == ".cue":\n        bin_path, sector_size, data_offset = parse_cue(image)\n        if iso_out is None:\n            iso_out = dest_dir.parent / "image" / (image.stem + ".iso")\n        if not quiet:\n            print(f"[disc] cue -> trilha de dados: {bin_path.name} "\n                  f"(setor {sector_size}, dados em +{data_offset})")\n        n = bin_to_iso(bin_path, sector_size, data_offset, iso_out)\n        if not quiet:\n            print(f"[disc] ISO gerado: {iso_out} ({n} setores)")\n        iso_path = iso_out\n    elif suffix == ".bin":\n        if _looks_like_iso(image):\n            iso_path = image\n        else:\n            if iso_out is None:\n                iso_out = dest_dir.parent / "image" / (image.stem + ".iso")\n            n = bin_to_iso(image, 2352, 24, iso_out)\n            if not quiet:\n                print(f"[disc] ISO gerado: {iso_out} ({n} setores)")\n            iso_path = iso_out\n    elif suffix == ".iso":\n        iso_path = image\n    else:\n        raise ValueError(f"formato nao suportado: {image.suffix}")\n    stats = extract_iso(iso_path, dest_dir)\n    return iso_path, stats\n\n\ndef main(argv=None):\n    ap = argparse.ArgumentParser(description="Extrai discos PS2 (ISO ou BIN/CUE).")\n    ap.add_argument("image", type=Path)\n    ap.add_argument("dest", type=Path)\n    ap.add_argument("--iso", type=Path, default=None, help="caminho do .iso intermediario")\n    ap.add_argument("--list", action="store_true", help="apenas listar o conteudo")\n    args = ap.parse_args(argv)\n\n    if args.list:\n        iso = args.image\n        for rel, lba, size, is_dir in list_tree(iso):\n            print(("D" if is_dir else "F"), f"{size:>10}", rel)\n        return 0\n    iso_path, stats = convert_and_extract(args.image, args.dest, args.iso)\n    print(f"[disc] extraido para {args.dest}: {stats[\'files\']} arquivos, "\n          f"{stats[\'dirs\']} pastas, {stats[\'bytes\']} bytes")\n    elf = find_ps2_elf(args.dest)\n    print(f"[disc] ELF principal: {elf}")\n    return 0\n\n\nif __name__ == "__main__":\n    sys.exit(main())\n',
    '0. PROGRAMA/src/engine/ps1/analyzer/cfg.py': '#!/usr/bin/env python3\n"""\ncfg.py - analise de fluxo de controle e descoberta de funcoes MIPS R3000A (PS1).\n\nParte de pc0 e segue alvos estaticos de jal, j e branches dentro do segmento\ncarregado [t_addr_kseg0, t_end_kseg0), preservando delay slots e separando\ncodigo alcancavel de dados embutidos no PS-X EXE.\n"""\nfrom __future__ import annotations\n\nimport json\nimport struct\nfrom collections import Counter, deque\nfrom pathlib import Path\n\nfrom engine.ps1.executable.psx_exe import parse_psx_exe, read_payload, to_kseg0\nfrom engine.ps1.mips_r3000a.decoder import R3000AInsn, decode_word\n\n\ndef analyze_ps1_executable(path: Path) -> dict:\n    """Executa desmontagem alcancavel e descoberta de funcoes em um PS-X EXE."""\n    header = parse_psx_exe(path)\n    if not header.get("valid"):\n        return {"valid": False, "error": header.get("error", "PS-X EXE invalido"), "header": header}\n\n    payload = read_payload(path, header)\n    base = header["t_addr_kseg0"]\n    end = base + (len(payload) & ~3)\n    entry = header["pc0_kseg0"]\n\n    def read_insn(addr: int) -> R3000AInsn | None:\n        if addr < base or addr + 4 > end or (addr & 3) != 0:\n            return None\n        off = addr - base\n        word = struct.unpack_from("<I", payload, off)[0]\n        return decode_word(word, addr)\n\n    visited: dict[int, R3000AInsn] = {}\n    func_entries: set[int] = set()\n    if base <= entry < end:\n        func_entries.add(entry)\n    queue: deque[int] = deque([entry])\n\n    while queue:\n        pc = queue.popleft()\n        while base <= pc < end and pc not in visited:\n            insn = read_insn(pc)\n            if insn is None:\n                break\n            visited[pc] = insn\n\n            if insn.has_delay_slot:\n                ds_pc = pc + 4\n                ds_insn = read_insn(ds_pc)\n                if ds_insn is not None and ds_pc not in visited:\n                    visited[ds_pc] = ds_insn\n                    if ds_insn.branch_target is not None:\n                        t_ds = to_kseg0(ds_insn.branch_target)\n                        if base <= t_ds < end:\n                            if ds_insn.is_call:\n                                func_entries.add(t_ds)\n                            if t_ds not in visited:\n                                queue.append(t_ds)\n\n                if insn.branch_target is not None:\n                    t = to_kseg0(insn.branch_target)\n                    if base <= t < end:\n                        if insn.is_call:\n                            func_entries.add(t)\n                        if t not in visited:\n                            queue.append(t)\n\n                if insn.is_unconditional_end:\n                    break\n                pc += 8\n                continue\n\n            if insn.is_unconditional_end:\n                break\n            pc += 4\n\n    # Estatisticas sobre as instrucoes alcancaveis\n    mnemonics: Counter[str] = Counter()\n    categories: Counter[str] = Counter()\n    unsupported: list[dict] = []\n    gte_count = cop0_count = syscalls = breaks = jr_count = jalr_count = load_delays = delay_slots = 0\n\n    for addr in sorted(visited):\n        insn = visited[addr]\n        mnemonics[insn.mnemonic] += 1\n        categories[insn.category] += 1\n        if not insn.supported:\n            if len(unsupported) < 32:\n                unsupported.append({"addr": f"0x{addr:08x}", "raw": f"0x{insn.raw:08x}", "mnemonic": insn.mnemonic})\n        if insn.category == "gte":\n            gte_count += 1\n        elif insn.category == "cop0":\n            cop0_count += 1\n        if insn.mnemonic == "syscall":\n            syscalls += 1\n        elif insn.mnemonic == "break":\n            breaks += 1\n        elif insn.mnemonic == "jr":\n            jr_count += 1\n        elif insn.mnemonic == "jalr":\n            jalr_count += 1\n        if insn.is_load_delay:\n            load_delays += 1\n        if insn.has_delay_slot:\n            delay_slots += 1\n\n    # Agrupamento simples de funcoes (intervalo ate a proxima entrada ou fim de bloco)\n    sorted_funcs = sorted(func_entries)\n    functions_summary: list[dict] = []\n    for i, f_addr in enumerate(sorted_funcs):\n        next_f = sorted_funcs[i + 1] if i + 1 < len(sorted_funcs) else end\n        insns_in_fn = 0\n        has_gte = False\n        has_jalr = False\n        cur = f_addr\n        while cur < next_f and cur in visited:\n            insns_in_fn += 1\n            if visited[cur].category == "gte":\n                has_gte = True\n            if visited[cur].mnemonic == "jalr":\n                has_jalr = True\n            cur += 4\n        functions_summary.append({\n            "entry": f"0x{f_addr:08x}",\n            "insns": insns_in_fn,\n            "bytes": insns_in_fn * 4,\n            "uses_gte": has_gte,\n            "uses_jalr": has_jalr,\n        })\n\n    total_words = len(payload) // 4\n    reachable_n = len(visited)\n    supported_n = reachable_n - sum(1 for i in visited.values() if not i.supported)\n    coverage_pct = (100.0 * reachable_n / total_words) if total_words else 0.0\n    supported_pct = (100.0 * supported_n / reachable_n) if reachable_n else 0.0\n\n    return {\n        "valid": True,\n        "header": header,\n        "total_words": total_words,\n        "reachable_instructions": reachable_n,\n        "reachable_bytes": reachable_n * 4,\n        "code_coverage_pct": round(coverage_pct, 2),\n        "supported_instructions": supported_n,\n        "supported_pct": round(supported_pct, 2),\n        "unsupported_count": reachable_n - supported_n,\n        "unsupported_sample": unsupported,\n        "functions_discovered": len(sorted_funcs),\n        "functions_sample": sorted(functions_summary, key=lambda x: -x["insns"])[:25],\n        "stats": {\n            "gte": gte_count,\n            "cop0": cop0_count,\n            "syscalls": syscalls,\n            "breaks": breaks,\n            "jr": jr_count,\n            "jalr": jalr_count,\n            "load_delays": load_delays,\n            "delay_slots": delay_slots,\n        },\n        "categories": dict(categories.most_common()),\n        "top_mnemonics": mnemonics.most_common(15),\n    }\n\n\ndef format_ps1_analysis(analysis: dict) -> str:\n    """Formata o relatorio tecnico da analise MIPS R3000A."""\n    if not analysis.get("valid"):\n        return f"ANALISE PS1: ERRO - {analysis.get(\'error\')}\\n"\n    h = analysis["header"]\n    st = analysis["stats"]\n    lines = [\n        f"ANALISE MIPS R3000A — {Path(h[\'path\']).name}",\n        f"entry: 0x{h[\'pc0_kseg0\']:08x}  carga: 0x{h[\'t_addr_kseg0\']:08x}..0x{h[\'t_end_kseg0\']:08x} ({h[\'payload_bytes\']:,} bytes)".replace(",", "."),\n        f"codigo alcancavel (a partir de pc0/jal/j): {analysis[\'reachable_instructions\']:,} instrucoes "\n        f"({analysis[\'reachable_bytes\']:,} bytes, {analysis[\'code_coverage_pct\']:.1f}% do payload)".replace(",", "."),\n        f"instrucoes decodificadas/suportadas: {analysis[\'supported_instructions\']:,}/{analysis[\'reachable_instructions\']:,} "\n        f"({analysis[\'supported_pct\']:.1f}%)  nao suportadas: {analysis[\'unsupported_count\']}".replace(",", "."),\n        f"funcoes identificadas (pc0 + jal): {analysis[\'functions_discovered\']:,}".replace(",", "."),\n        "",\n        "== detalhes da arquitetura R3000A ==",\n        f"  delayed branches/jumps: {st[\'delay_slots\']:,}  delayed loads: {st[\'load_delays\']:,}".replace(",", "."),\n        f"  GTE (COP2/LWC2/SWC2): {st[\'gte\']}  COP0: {st[\'cop0\']}  syscall: {st[\'syscalls\']}  break: {st[\'breaks\']}",\n        f"  jr: {st[\'jr\']}  jalr (chamadas indiretas): {st[\'jalr\']}",\n        "  top mnemonicos: " + ", ".join(f"{m} {c}" for m, c in analysis["top_mnemonics"]),\n    ]\n    if analysis["unsupported_sample"]:\n        lines.append("")\n        lines.append("== amostra de instrucoes nao suportadas ==")\n        for u in analysis["unsupported_sample"][:10]:\n            lines.append(f"  {u[\'addr\']}: {u[\'raw\']} ({u[\'mnemonic\']})")\n    return "\\n".join(lines)\n\n\ndef write_ps1_analysis(path: Path, out_dir: Path) -> dict:\n    """Roda a analise R3000A e grava ps1_analysis.json e ps1_analysis.txt."""\n    out_dir = Path(out_dir)\n    out_dir.mkdir(parents=True, exist_ok=True)\n    res = analyze_ps1_executable(path)\n    (out_dir / "ps1_analysis.json").write_text(\n        json.dumps(res, indent=2, ensure_ascii=False) + "\\n", encoding="utf-8"\n    )\n    (out_dir / "ps1_analysis.txt").write_text(\n        format_ps1_analysis(res) + "\\n", encoding="utf-8"\n    )\n    return res\n',
    '0. PROGRAMA/src/engine/ps1/executable/psx_exe.py': '#!/usr/bin/env python3\n"""\npsx_exe.py - leitor e analisador de executaveis PS-X EXE (PlayStation 1).\n\nFormato do cabecalho (2048 bytes / 0x800):\n  0x00..0x07  Magic ("PS-X EXE")\n  0x10        pc0 (entry point)\n  0x14        gp0 (global pointer)\n  0x18        t_addr (endereco de carga em RAM)\n  0x1C        t_size (tamanho do payload em bytes)\n  0x20..0x2F  d_addr, d_size, b_addr, b_size\n  0x30..0x37  s_addr, s_size (stack)\n  0x38..0x4B  SavedSP, SavedFP, SavedGP, SavedRA, SavedS0\n  0x4C..      Marcador ASCII de regiao/licenca\n"""\nfrom __future__ import annotations\n\nimport json\nimport struct\nfrom pathlib import Path\n\nPSX_HEADER_SIZE = 0x800\nPSX_MAGIC = b"PS-X EXE"\n\n\ndef to_kseg0(addr: int) -> int:\n    """Normaliza um endereco de RAM PS1 (2 MB) para KSEG0 (0x80000000..0x801FFFFF)."""\n    return 0x80000000 | (addr & 0x1FFFFFFF)\n\n\ndef to_phys(addr: int) -> int:\n    """Converte um endereco PS1 (KUSEG/KSEG0/KSEG1) para deslocamento fisico."""\n    return addr & 0x1FFFFFFF\n\n\ndef parse_psx_exe(path: Path) -> dict:\n    """Analisa um arquivo PS-X EXE e retorna metadados estruturados."""\n    path = Path(path)\n    data = path.read_bytes()\n    if len(data) < PSX_HEADER_SIZE:\n        return {"valid": False, "path": str(path), "size": len(data),\n                "error": f"arquivo menor que o cabecalho PS-X EXE ({len(data)} < {PSX_HEADER_SIZE})"}\n    if data[:8] != PSX_MAGIC:\n        return {"valid": False, "path": str(path), "size": len(data),\n                "error": f"magic invalido: {data[:8]!r} (esperado {PSX_MAGIC!r})"}\n\n    (\n        pc0, gp0, t_addr, t_size,\n        d_addr, d_size, b_addr, b_size,\n        s_addr, s_size,\n        saved_sp, saved_fp, saved_gp, saved_ra, saved_s0,\n    ) = struct.unpack_from("<15I", data, 0x10)\n\n    marker_raw = data[0x4C:0x400].split(b"\\x00", 1)[0]\n    marker = marker_raw.decode("latin-1", errors="replace").strip()\n\n    payload_available = max(0, len(data) - PSX_HEADER_SIZE)\n    payload_actual = min(t_size, payload_available)\n    extra_bytes = max(0, payload_available - t_size)\n\n    return {\n        "valid": True,\n        "path": str(path),\n        "file_size": len(data),\n        "header_size": PSX_HEADER_SIZE,\n        "magic": PSX_MAGIC.decode("ascii"),\n        "arch": "MIPS R3000A (MIPS I little-endian)",\n        "pc0": pc0,\n        "pc0_kseg0": to_kseg0(pc0),\n        "gp0": gp0,\n        "t_addr": t_addr,\n        "t_addr_kseg0": to_kseg0(t_addr),\n        "t_size": t_size,\n        "t_end_kseg0": to_kseg0(t_addr) + payload_actual,\n        "d_addr": d_addr,\n        "d_size": d_size,\n        "b_addr": b_addr,\n        "b_size": b_size,\n        "s_addr": s_addr,\n        "s_size": s_size,\n        "saved_regs": {\n            "sp": saved_sp, "fp": saved_fp, "gp": saved_gp,\n            "ra": saved_ra, "s0": saved_s0,\n        },\n        "marker": marker,\n        "payload_bytes": payload_actual,\n        "extra_bytes": extra_bytes,\n        "truncated": payload_available < t_size,\n        "ram_kb": 2048,\n    }\n\n\ndef read_payload(path: Path, header: dict | None = None) -> bytes:\n    """Retorna os bytes do segmento carregado do PS-X EXE."""\n    info = header or parse_psx_exe(path)\n    if not info.get("valid"):\n        raise ValueError(info.get("error", "PS-X EXE invalido"))\n    data = Path(path).read_bytes()\n    return data[PSX_HEADER_SIZE:PSX_HEADER_SIZE + info["payload_bytes"]]\n\n\ndef format_psx_report(info: dict) -> str:\n    """Formata um relatorio tecnico legivel do PS-X EXE."""\n    if not info.get("valid"):\n        return f"PS-X EXE: {info.get(\'path\')}\\nERRO: {info.get(\'error\')}\\n"\n    lines = [\n        f"PS-X EXE: {info[\'path\']}",\n        f"tamanho do arquivo: {info[\'file_size\']:,} bytes".replace(",", "."),\n        f"arquitetura: {info[\'arch\']}",\n        f"magic: {info[\'magic\']}  (cabecalho: {info[\'header_size\']} bytes)",\n        f"marcador: {info[\'marker\'] or \'(vazio)\'}",\n        "",\n        "== enderecos e segmentos ==",\n        f"  entry (pc0):  0x{info[\'pc0\']:08x}  (KSEG0: 0x{info[\'pc0_kseg0\']:08x})",\n        f"  carga (t_addr): 0x{info[\'t_addr\']:08x}  (KSEG0: 0x{info[\'t_addr_kseg0\']:08x} .. 0x{info[\'t_end_kseg0\']:08x})",\n        f"  tamanho (t_size): 0x{info[\'t_size\']:x} ({info[\'t_size\']:,} bytes)".replace(",", "."),\n        f"  gp0:          0x{info[\'gp0\']:08x}",\n        f"  stack (s_addr): 0x{info[\'s_addr\']:08x}  (s_size: 0x{info[\'s_size\']:x})",\n        f"  data (d_addr):  0x{info[\'d_addr\']:08x}  (d_size: 0x{info[\'d_size\']:x})",\n        f"  bss  (b_addr):  0x{info[\'b_addr\']:08x}  (b_size: 0x{info[\'b_size\']:x})",\n        f"  payload real: {info[\'payload_bytes\']:,} bytes  extras: {info[\'extra_bytes\']} bytes  truncado: {\'sim\' if info[\'truncated\'] else \'nao\'}".replace(",", "."),\n    ]\n    return "\\n".join(lines)\n\n\ndef write_psx_reports(path: Path, out_dir: Path) -> dict:\n    """Analisa o PS-X EXE e grava psx_exe_report.json e psx_exe_report.txt."""\n    out_dir = Path(out_dir)\n    out_dir.mkdir(parents=True, exist_ok=True)\n    info = parse_psx_exe(path)\n    (out_dir / "psx_exe_report.json").write_text(\n        json.dumps(info, indent=2, ensure_ascii=False) + "\\n", encoding="utf-8"\n    )\n    (out_dir / "psx_exe_report.txt").write_text(\n        format_psx_report(info) + "\\n", encoding="utf-8"\n    )\n    return info\n',
    '0. PROGRAMA/src/engine/ps1/mips_r3000a/decoder.py': '#!/usr/bin/env python3\n"""\ndecoder.py - decodificador MIPS R3000A (MIPS I little-endian + COP0 + COP2/GTE).\n\nDecodifica instrucoes de 32 bits sem depender exclusivamente do Capstone,\npreservando metadados essenciais para recompilacao estatica:\n  - delayed branches / jumps (has_delay_slot)\n  - delayed loads (is_load_delay)\n  - alvos estaticos de branch/jump (branch_target)\n  - fim de bloco incondicional (is_unconditional_end)\n  - instrucoes GTE (COP2 / LWC2 / SWC2) e COP0\n"""\nfrom __future__ import annotations\n\nfrom dataclasses import dataclass\n\nGPR_NAMES = (\n    "$zero", "$at", "$v0", "$v1", "$a0", "$a1", "$a2", "$a3",\n    "$t0", "$t1", "$t2", "$t3", "$t4", "$t5", "$t6", "$t7",\n    "$s0", "$s1", "$s2", "$s3", "$s4", "$s5", "$s6", "$s7",\n    "$t8", "$t9", "$k0", "$k1", "$gp", "$sp", "$fp", "$ra",\n)\n\n_SPECIAL_R = {\n    0x00: "sll", 0x02: "srl", 0x03: "sra",\n    0x04: "sllv", 0x06: "srlv", 0x07: "srav",\n    0x08: "jr", 0x09: "jalr",\n    0x0C: "syscall", 0x0D: "break",\n    0x10: "mfhi", 0x11: "mthi", 0x12: "mflo", 0x13: "mtlo",\n    0x18: "mult", 0x19: "multu", 0x1A: "div", 0x1B: "divu",\n    0x20: "add", 0x21: "addu", 0x22: "sub", 0x23: "subu",\n    0x24: "and", 0x25: "or", 0x26: "xor", 0x27: "nor",\n    0x2A: "slt", 0x2B: "sltu",\n}\n\n_REGIMM_BRANCHES = {\n    0x00: "bltz", 0x01: "bgez",\n    0x10: "bltzal", 0x11: "bgezal",\n}\n\n_I_BRANCHES = {\n    0x04: "beq", 0x05: "bne", 0x06: "blez", 0x07: "bgtz",\n}\n\n_I_ALU = {\n    0x08: "addi", 0x09: "addiu", 0x0A: "slti", 0x0B: "sltiu",\n    0x0C: "andi", 0x0D: "ori", 0x0E: "xori", 0x0F: "lui",\n}\n\n_LOADS = {\n    0x20: "lb", 0x21: "lh", 0x22: "lwl", 0x23: "lw",\n    0x24: "lbu", 0x25: "lhu", 0x26: "lwr",\n}\n\n_STORES = {\n    0x28: "sb", 0x29: "sh", 0x2A: "swl", 0x2B: "sw", 0x2E: "swr",\n}\n\n_GTE_CMDS = {\n    0x01: "rtps", 0x06: "nclip", 0x0C: "op", 0x10: "dpcs",\n    0x11: "intpl", 0x12: "mvmva", 0x13: "ncds", 0x14: "cdp",\n    0x16: "ncdt", 0x1B: "nccs", 0x1C: "cc", 0x1E: "ncs",\n    0x20: "nct", 0x28: "sqr", 0x29: "dcpl", 0x2A: "dpct",\n    0x2D: "avsz3", 0x2E: "avsz4", 0x30: "rtpt", 0x3D: "gpf",\n    0x3E: "gpl", 0x3F: "ncct",\n}\n\n\ndef _sext16(val: int) -> int:\n    return val - 0x10000 if (val & 0x8000) else val\n\n\n@dataclass(frozen=True, slots=True)\nclass R3000AInsn:\n    addr: int\n    raw: int\n    mnemonic: str\n    op_str: str\n    category: str\n    rs: int = 0\n    rt: int = 0\n    rd: int = 0\n    shamt: int = 0\n    imm: int = 0\n    has_delay_slot: bool = False\n    is_load_delay: bool = False\n    branch_target: int | None = None\n    is_call: bool = False\n    is_unconditional_end: bool = False\n    supported: bool = True\n\n\ndef decode_word(word: int, addr: int) -> R3000AInsn:\n    """Decodifica uma palavra de 32 bits R3000A no endereco `addr`."""\n    op = (word >> 26) & 0x3F\n    rs = (word >> 21) & 0x1F\n    rt = (word >> 16) & 0x1F\n    rd = (word >> 11) & 0x1F\n    shamt = (word >> 6) & 0x1F\n    funct = word & 0x3F\n    imm_u = word & 0xFFFF\n    imm_s = _sext16(imm_u)\n\n    if word == 0:\n        return R3000AInsn(addr, word, "nop", "", "nop")\n\n    # SPECIAL (opcode 0x00)\n    if op == 0x00:\n        mnem = _SPECIAL_R.get(funct)\n        if mnem is None:\n            return R3000AInsn(addr, word, "unknown", f"0x{word:08x}", "unknown", supported=False)\n        if funct in (0x00, 0x02, 0x03):  # sll, srl, sra\n            return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rd]}, {GPR_NAMES[rt]}, {shamt}",\n                              "alu", rs=rs, rt=rt, rd=rd, shamt=shamt)\n        if funct in (0x04, 0x06, 0x07):  # sllv, srlv, srav\n            return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rd]}, {GPR_NAMES[rt]}, {GPR_NAMES[rs]}",\n                              "alu", rs=rs, rt=rt, rd=rd)\n        if funct == 0x08:  # jr\n            return R3000AInsn(addr, word, "jr", GPR_NAMES[rs], "jump", rs=rs,\n                              has_delay_slot=True, is_unconditional_end=True)\n        if funct == 0x09:  # jalr\n            op_s = GPR_NAMES[rs] if rd == 31 else f"{GPR_NAMES[rd]}, {GPR_NAMES[rs]}"\n            return R3000AInsn(addr, word, "jalr", op_s, "jump", rs=rs, rd=rd,\n                              has_delay_slot=True, is_call=True)\n        if funct in (0x0C, 0x0D):  # syscall, break\n            code = (word >> 6) & 0xFFFFF\n            return R3000AInsn(addr, word, mnem, f"0x{code:x}", "syscall", imm=code)\n        if funct in (0x10, 0x12):  # mfhi, mflo\n            return R3000AInsn(addr, word, mnem, GPR_NAMES[rd], "alu", rd=rd)\n        if funct in (0x11, 0x13):  # mthi, mtlo\n            return R3000AInsn(addr, word, mnem, GPR_NAMES[rs], "alu", rs=rs)\n        if funct in (0x18, 0x19, 0x1A, 0x1B):  # mult/div\n            return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rs]}, {GPR_NAMES[rt]}",\n                              "alu", rs=rs, rt=rt)\n        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rd]}, {GPR_NAMES[rs]}, {GPR_NAMES[rt]}",\n                          "alu", rs=rs, rt=rt, rd=rd)\n\n    # REGIMM (opcode 0x01)\n    if op == 0x01:\n        mnem = _REGIMM_BRANCHES.get(rt)\n        if mnem is None:\n            return R3000AInsn(addr, word, "unknown", f"0x{word:08x}", "unknown", supported=False)\n        target = (addr + 4 + (imm_s << 2)) & 0xFFFFFFFF\n        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rs]}, 0x{target:08x}", "branch",\n                          rs=rs, rt=rt, imm=imm_s, has_delay_slot=True,\n                          branch_target=target, is_call=(rt in (0x10, 0x11)))\n\n    # J / JAL (opcodes 0x02, 0x03)\n    if op in (0x02, 0x03):\n        mnem = "j" if op == 0x02 else "jal"\n        target = ((addr + 4) & 0xF0000000) | ((word & 0x03FFFFFF) << 2)\n        return R3000AInsn(addr, word, mnem, f"0x{target:08x}", "jump",\n                          has_delay_slot=True, branch_target=target,\n                          is_call=(op == 0x03), is_unconditional_end=(op == 0x02))\n\n    # I-type branches\n    if op in _I_BRANCHES:\n        mnem = _I_BRANCHES[op]\n        target = (addr + 4 + (imm_s << 2)) & 0xFFFFFFFF\n        ops = (f"{GPR_NAMES[rs]}, {GPR_NAMES[rt]}, 0x{target:08x}" if op in (0x04, 0x05)\n               else f"{GPR_NAMES[rs]}, 0x{target:08x}")\n        return R3000AInsn(addr, word, mnem, ops, "branch", rs=rs, rt=rt, imm=imm_s,\n                          has_delay_slot=True, branch_target=target)\n\n    # I-type ALU\n    if op in _I_ALU:\n        mnem = _I_ALU[op]\n        if op == 0x0F:  # lui\n            return R3000AInsn(addr, word, "lui", f"{GPR_NAMES[rt]}, 0x{imm_u:x}",\n                              "alu", rt=rt, imm=imm_u)\n        imm_val = imm_u if op in (0x0C, 0x0D, 0x0E) else imm_s\n        imm_fmt = f"0x{imm_u:x}" if op in (0x0C, 0x0D, 0x0E) else str(imm_s)\n        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rt]}, {GPR_NAMES[rs]}, {imm_fmt}",\n                          "alu", rs=rs, rt=rt, imm=imm_val)\n\n    # Loads (todos tem 1 ciclo de load delay no R3000A)\n    if op in _LOADS:\n        mnem = _LOADS[op]\n        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rt]}, {imm_s}({GPR_NAMES[rs]})",\n                          "load", rs=rs, rt=rt, imm=imm_s, is_load_delay=True)\n\n    # Stores\n    if op in _STORES:\n        mnem = _STORES[op]\n        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rt]}, {imm_s}({GPR_NAMES[rs]})",\n                          "store", rs=rs, rt=rt, imm=imm_s)\n\n    # COP0 (opcode 0x10)\n    if op == 0x10:\n        if rs == 0x00:\n            return R3000AInsn(addr, word, "mfc0", f"{GPR_NAMES[rt]}, $cop0_{rd}",\n                              "cop0", rs=rs, rt=rt, rd=rd, is_load_delay=True)\n        if rs == 0x04:\n            return R3000AInsn(addr, word, "mtc0", f"{GPR_NAMES[rt]}, $cop0_{rd}",\n                              "cop0", rs=rs, rt=rt, rd=rd)\n        if rs >= 0x10 and funct == 0x10:\n            return R3000AInsn(addr, word, "rfe", "", "cop0", is_unconditional_end=True)\n        return R3000AInsn(addr, word, "cop0", f"0x{word:08x}", "cop0", supported=False)\n\n    # COP2 / GTE (opcode 0x12) + LWC2 (0x32) + SWC2 (0x3A)\n    if op == 0x12:\n        if rs == 0x00:\n            return R3000AInsn(addr, word, "mfc2", f"{GPR_NAMES[rt]}, $gte_d{rd}",\n                              "gte", rs=rs, rt=rt, rd=rd, is_load_delay=True)\n        if rs == 0x02:\n            return R3000AInsn(addr, word, "cfc2", f"{GPR_NAMES[rt]}, $gte_c{rd}",\n                              "gte", rs=rs, rt=rt, rd=rd, is_load_delay=True)\n        if rs == 0x04:\n            return R3000AInsn(addr, word, "mtc2", f"{GPR_NAMES[rt]}, $gte_d{rd}",\n                              "gte", rs=rs, rt=rt, rd=rd)\n        if rs == 0x06:\n            return R3000AInsn(addr, word, "ctc2", f"{GPR_NAMES[rt]}, $gte_c{rd}",\n                              "gte", rs=rs, rt=rt, rd=rd)\n        if word & 0x02000000:\n            cmd = word & 0x3F\n            mnem = _GTE_CMDS.get(cmd, f"gte_0x{cmd:02x}")\n            return R3000AInsn(addr, word, mnem, f"0x{word & 0x01FFFFFF:x}",\n                              "gte", imm=word & 0x01FFFFFF, supported=(cmd in _GTE_CMDS))\n        return R3000AInsn(addr, word, "cop2", f"0x{word:08x}", "gte", supported=False)\n\n    if op == 0x32:\n        return R3000AInsn(addr, word, "lwc2", f"$gte_d{rt}, {imm_s}({GPR_NAMES[rs]})",\n                          "gte", rs=rs, rt=rt, imm=imm_s, is_load_delay=True)\n    if op == 0x3A:\n        return R3000AInsn(addr, word, "swc2", f"$gte_d{rt}, {imm_s}({GPR_NAMES[rs]})",\n                          "gte", rs=rs, rt=rt, imm=imm_s)\n\n    return R3000AInsn(addr, word, "unknown", f"0x{word:08x}", "unknown", supported=False)\n',
    '0. PROGRAMA/src/engine/ps1/recompiler/emitter.py': '#!/usr/bin/env python3\n"""\nemitter.py - recompilador estatico MIPS R3000A -> C++20 deterministico (Fase 3).\n\nEmite codigo C++ para blocos/funcoes R3000A preservando:\n  - registradores r[0..31], hi, lo, pc\n  - delayed loads (1 ciclo)\n  - delayed branches / jumps (avalia condicao antes do delay slot)\n  - registro explicito de instrucoes ainda nao implementadas (nunca simula sucesso)\n"""\nfrom __future__ import annotations\n\nimport json\nimport struct\nfrom collections import Counter\nfrom pathlib import Path\n\nfrom engine.ps1.executable.psx_exe import parse_psx_exe, read_payload, to_kseg0\nfrom engine.ps1.mips_r3000a.decoder import R3000AInsn, decode_word\n\nRUNTIME_HEADER_PATH = Path(__file__).resolve().parent / "ps1_recomp_runtime.h"\nGTE_HEADER_PATH = Path(__file__).resolve().parent / "ps1_gte.h"\n\n_SUPPORTED_RECOMP_MNEMONICS = frozenset({\n    "nop",\n    "add", "addu", "sub", "subu", "and", "or", "xor", "nor", "slt", "sltu",\n    "sll", "srl", "sra", "sllv", "srlv", "srav",\n    "mult", "multu", "div", "divu", "mfhi", "mthi", "mflo", "mtlo",\n    "addi", "addiu", "slti", "sltiu", "andi", "ori", "xori", "lui",\n    "lb", "lbu", "lh", "lhu", "lw", "lwl", "lwr",\n    "sb", "sh", "sw", "swl", "swr",\n    "beq", "bne", "blez", "bgtz", "bltz", "bgez", "bltzal", "bgezal",\n    "j", "jal", "jr", "jalr",\n    "syscall", "break",\n    "mfc0", "mtc0", "rfe",\n    "mfc2", "cfc2", "mtc2", "ctc2", "lwc2", "swc2",\n    "nclip", "avsz3", "avsz4", "sqr", "gpf", "gpl", "mvmva",\n    "rtps", "rtpt", "ncds", "nccs",\n})\n\n\ndef _emit_non_control_insn(insn: R3000AInsn, lines: list[str], unimpl: Counter[str]) -> None:\n    """Emite C++ para uma instrucao que nao e branch/jump, respeitando load-delay."""\n    m = insn.mnemonic\n    rs, rt, rd, sh, imm = insn.rs, insn.rt, insn.rd, insn.shamt, insn.imm\n\n    if m not in _SUPPORTED_RECOMP_MNEMONICS:\n        unimpl[m] += 1\n        lines.append(f"    ps1_unimplemented(cpu, 0x{insn.addr:08x}u, 0x{insn.raw:08x}u); return; // {m}")\n        return\n\n    # Captura load delay pendente antes da instrucao; no R3000A a instrucao atual\n    # le os registradores ANTES do commit do load anterior, e o novo valor fica\n    # visivel apenas apos esta instrucao terminar.\n    lines.append(f"    // 0x{insn.addr:08x}: {insn.mnemonic} {insn.op_str}".rstrip())\n    lines.append("    {")\n    lines.append("        const uint32_t _dl_reg = cpu.delay_reg; const uint32_t _dl_val = cpu.delay_val;")\n    lines.append("        cpu.delay_reg = 0; cpu.delay_val = 0;")\n\n    body: list[str] = []\n    if m == "nop":\n        pass\n    elif m in ("add", "addu"):\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] + cpu.r[{rt}];")\n    elif m in ("sub", "subu"):\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] - cpu.r[{rt}];")\n    elif m == "and":\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] & cpu.r[{rt}];")\n    elif m == "or":\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] | cpu.r[{rt}];")\n    elif m == "xor":\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rs}] ^ cpu.r[{rt}];")\n    elif m == "nor":\n        body.append(f"if ({rd}) cpu.r[{rd}] = ~(cpu.r[{rs}] | cpu.r[{rt}]);")\n    elif m == "slt":\n        body.append(f"if ({rd}) cpu.r[{rd}] = (static_cast<int32_t>(cpu.r[{rs}]) < static_cast<int32_t>(cpu.r[{rt}])) ? 1u : 0u;")\n    elif m == "sltu":\n        body.append(f"if ({rd}) cpu.r[{rd}] = (cpu.r[{rs}] < cpu.r[{rt}]) ? 1u : 0u;")\n    elif m == "sll":\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rt}] << {sh}u;")\n    elif m == "srl":\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rt}] >> {sh}u;")\n    elif m == "sra":\n        body.append(f"if ({rd}) cpu.r[{rd}] = static_cast<uint32_t>(static_cast<int32_t>(cpu.r[{rt}]) >> {sh}u);")\n    elif m == "sllv":\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rt}] << (cpu.r[{rs}] & 31u);")\n    elif m == "srlv":\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.r[{rt}] >> (cpu.r[{rs}] & 31u);")\n    elif m == "srav":\n        body.append(f"if ({rd}) cpu.r[{rd}] = static_cast<uint32_t>(static_cast<int32_t>(cpu.r[{rt}]) >> (cpu.r[{rs}] & 31u));")\n    elif m == "mult":\n        body.append(f"const int64_t _p = static_cast<int64_t>(static_cast<int32_t>(cpu.r[{rs}])) * static_cast<int64_t>(static_cast<int32_t>(cpu.r[{rt}]));")\n        body.append("cpu.lo = static_cast<uint32_t>(_p & 0xFFFFFFFFu); cpu.hi = static_cast<uint32_t>((static_cast<uint64_t>(_p) >> 32) & 0xFFFFFFFFu);")\n    elif m == "multu":\n        body.append(f"const uint64_t _p = static_cast<uint64_t>(cpu.r[{rs}]) * static_cast<uint64_t>(cpu.r[{rt}]);")\n        body.append("cpu.lo = static_cast<uint32_t>(_p & 0xFFFFFFFFu); cpu.hi = static_cast<uint32_t>((_p >> 32) & 0xFFFFFFFFu);")\n    elif m == "div":\n        body.append(f"const int32_t _n = static_cast<int32_t>(cpu.r[{rs}]); const int32_t _d = static_cast<int32_t>(cpu.r[{rt}]);")\n        body.append("if (_d != 0) { cpu.lo = static_cast<uint32_t>(_n / _d); cpu.hi = static_cast<uint32_t>(_n % _d); }")\n    elif m == "divu":\n        body.append(f"if (cpu.r[{rt}] != 0) {{ cpu.lo = cpu.r[{rs}] / cpu.r[{rt}]; cpu.hi = cpu.r[{rs}] % cpu.r[{rt}]; }}")\n    elif m == "mfhi":\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.hi;")\n    elif m == "mthi":\n        body.append(f"cpu.hi = cpu.r[{rs}];")\n    elif m == "mflo":\n        body.append(f"if ({rd}) cpu.r[{rd}] = cpu.lo;")\n    elif m == "mtlo":\n        body.append(f"cpu.lo = cpu.r[{rs}];")\n    elif m in ("addi", "addiu"):\n        body.append(f"if ({rt}) cpu.r[{rt}] = cpu.r[{rs}] + static_cast<uint32_t>({imm}ll);")\n    elif m == "slti":\n        body.append(f"if ({rt}) cpu.r[{rt}] = (static_cast<int32_t>(cpu.r[{rs}]) < {imm}) ? 1u : 0u;")\n    elif m == "sltiu":\n        body.append(f"if ({rt}) cpu.r[{rt}] = (cpu.r[{rs}] < static_cast<uint32_t>({imm}ll)) ? 1u : 0u;")\n    elif m == "andi":\n        body.append(f"if ({rt}) cpu.r[{rt}] = cpu.r[{rs}] & 0x{imm & 0xFFFF:04x}u;")\n    elif m == "ori":\n        body.append(f"if ({rt}) cpu.r[{rt}] = cpu.r[{rs}] | 0x{imm & 0xFFFF:04x}u;")\n    elif m == "xori":\n        body.append(f"if ({rt}) cpu.r[{rt}] = cpu.r[{rs}] ^ 0x{imm & 0xFFFF:04x}u;")\n    elif m == "lui":\n        body.append(f"if ({rt}) cpu.r[{rt}] = 0x{(imm & 0xFFFF) << 16:08x}u;")\n    elif m == "lb":\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, static_cast<uint32_t>(static_cast<int32_t>(static_cast<int8_t>(mem.read8(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll))))));")\n    elif m == "lbu":\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, static_cast<uint32_t>(mem.read8(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll))));")\n    elif m == "lh":\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, static_cast<uint32_t>(static_cast<int32_t>(static_cast<int16_t>(mem.read16(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll))))));")\n    elif m == "lhu":\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, static_cast<uint32_t>(mem.read16(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll))));")\n    elif m == "lw":\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, mem.read32(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll)));")\n    elif m == "lwl":\n        body.append(f"const uint32_t _cur = (_dl_reg == {rt}u) ? _dl_val : cpu.r[{rt}];")\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, ps1_lwl(mem, cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), _cur));")\n    elif m == "lwr":\n        body.append(f"const uint32_t _cur = (_dl_reg == {rt}u) ? _dl_val : cpu.r[{rt}];")\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, ps1_lwr(mem, cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), _cur));")\n    elif m == "sb":\n        body.append(f"mem.write8(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), static_cast<uint8_t>(cpu.r[{rt}] & 0xFFu));")\n    elif m == "sh":\n        body.append(f"mem.write16(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), static_cast<uint16_t>(cpu.r[{rt}] & 0xFFFFu));")\n    elif m == "sw":\n        body.append(f"mem.write32(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), cpu.r[{rt}]);")\n    elif m == "swl":\n        body.append(f"ps1_swl(mem, cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), cpu.r[{rt}]);")\n    elif m == "swr":\n        body.append(f"ps1_swr(mem, cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), cpu.r[{rt}]);")\n    elif m == "mfc0":\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, cpu.cop0[{rd}]);")\n    elif m == "mtc0":\n        body.append(f"cpu.cop0[{rd}] = cpu.r[{rt}];")\n    elif m == "rfe":\n        body.append("ps1_rfe(cpu);")\n    elif m == "mfc2":\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, cpu.gte.read_data({rd}u));")\n    elif m == "cfc2":\n        body.append(f"ps1_schedule_load_delay(cpu, {rt}u, cpu.gte.read_ctrl({rd}u));")\n    elif m == "mtc2":\n        body.append(f"cpu.gte.write_data({rd}u, cpu.r[{rt}]);")\n    elif m == "ctc2":\n        body.append(f"cpu.gte.write_ctrl({rd}u, cpu.r[{rt}]);")\n    elif m == "lwc2":\n        body.append(f"cpu.gte.write_data({rt}u, mem.read32(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll)));")\n    elif m == "swc2":\n        body.append(f"mem.write32(cpu.r[{rs}] + static_cast<uint32_t>({imm}ll), cpu.gte.read_data({rt}u));")\n    elif m == "nclip":\n        body.append("cpu.gte.exec_nclip();")\n    elif m == "avsz3":\n        body.append("cpu.gte.exec_avsz3();")\n    elif m == "avsz4":\n        body.append("cpu.gte.exec_avsz4();")\n    elif m == "sqr":\n        body.append(f"cpu.gte.exec_sqr(0x{insn.raw:08x}u);")\n    elif m == "gpf":\n        body.append(f"cpu.gte.exec_gpf(0x{insn.raw:08x}u, false);")\n    elif m == "gpl":\n        body.append(f"cpu.gte.exec_gpf(0x{insn.raw:08x}u, true);")\n    elif m == "mvmva":\n        body.append(f"cpu.gte.exec_mvmva(0x{insn.raw:08x}u);")\n    elif m == "rtps":\n        body.append(f"cpu.gte.exec_rtps(0x{insn.raw:08x}u);")\n    elif m == "rtpt":\n        body.append(f"cpu.gte.exec_rtpt(0x{insn.raw:08x}u);")\n    elif m in ("ncds", "nccs"):\n        body.append(f"cpu.gte.exec_ncds(0x{insn.raw:08x}u, {\'true\' if m == \'nccs\' else \'false\'});")\n    elif m == "syscall":\n        body.append(f"ps1_syscall(cpu, mem, 0x{insn.addr:08x}u);")\n    elif m == "break":\n        body.append(f"cpu.last_break = 0x{imm:x}u; cpu.pc = 0x{insn.addr:08x}u; cpu.halted = true;")\n\n    for b in body:\n        lines.append(f"        {b}")\n    # Se a instrucao atual escreveu no mesmo registrador do load delay anterior, a escrita atual prevalece.\n    if insn.is_load_delay:\n        lines.append(f"        if (_dl_reg != 0 && _dl_reg != {rt}u) cpu.r[_dl_reg] = _dl_val;")\n    else:\n        written_reg = rd if m in ("add", "addu", "sub", "subu", "and", "or", "xor", "nor", "slt", "sltu",\n                                  "sll", "srl", "sra", "sllv", "srlv", "srav", "mfhi", "mflo") else (\n                      rt if m in ("addi", "addiu", "slti", "sltiu", "andi", "ori", "xori", "lui") else 0)\n        if written_reg:\n            lines.append(f"        if (_dl_reg != 0 && _dl_reg != {written_reg}u) cpu.r[_dl_reg] = _dl_val;")\n        else:\n            lines.append("        if (_dl_reg != 0) cpu.r[_dl_reg] = _dl_val;")\n    lines.append("        cpu.r[0] = 0;")\n    lines.append("    }")\n\n\ndef _branch_cond_expr(insn: R3000AInsn) -> str:\n    rs, rt, m = insn.rs, insn.rt, insn.mnemonic\n    if m == "beq":\n        return f"(cpu.r[{rs}] == cpu.r[{rt}])"\n    if m == "bne":\n        return f"(cpu.r[{rs}] != cpu.r[{rt}])"\n    if m == "blez":\n        return f"(static_cast<int32_t>(cpu.r[{rs}]) <= 0)"\n    if m == "bgtz":\n        return f"(static_cast<int32_t>(cpu.r[{rs}]) > 0)"\n    if m in ("bltz", "bltzal"):\n        return f"(static_cast<int32_t>(cpu.r[{rs}]) < 0)"\n    if m in ("bgez", "bgezal"):\n        return f"(static_cast<int32_t>(cpu.r[{rs}]) >= 0)"\n    return "false"\n\n\ndef emit_function_cpp(\n    fn_name: str,\n    insns: dict[int, R3000AInsn],\n    entry_addr: int,\n    valid_labels: set[int] | None = None,\n    callable_funcs: dict[int, str] | None = None,\n) -> tuple[str, dict]:\n    """Emite uma funcao C++20 deterministica a partir de um mapa addr->R3000AInsn."""\n    sorted_addrs = sorted(insns)\n    calls = callable_funcs or {}\n    unimpl: Counter[str] = Counter()\n    supported_count = 0\n\n    # Descobre quais enderecos serao realmente emitidos no nivel principal (nao pulados como delay slot)\n    top_level_addrs: set[int] = set()\n    skip_tmp = False\n    for addr in sorted_addrs:\n        if skip_tmp:\n            skip_tmp = False\n            continue\n        top_level_addrs.add(addr)\n        if insns[addr].has_delay_slot and (addr + 4) in insns:\n            skip_tmp = True\n\n    allowed_labels = (valid_labels & top_level_addrs) if valid_labels is not None else top_level_addrs\n\n    # Coleta apenas os labels realmente referenciados por goto ou switch (evita -Wunused-label)\n    referenced_labels: set[int] = set()\n    has_indirect_jr = False\n    for addr in top_level_addrs:\n        insn = insns[addr]\n        if insn.has_delay_slot:\n            if insn.mnemonic == "jr" and insn.rs != 31:\n                has_indirect_jr = True\n            elif insn.branch_target is not None and not insn.is_call:\n                t = to_kseg0(insn.branch_target)\n                if t in allowed_labels:\n                    referenced_labels.add(t)\n    if has_indirect_jr:\n        referenced_labels |= (allowed_labels - {entry_addr})\n    labels = referenced_labels\n\n    lines = [\n        f"void {fn_name}(PS1CpuState& cpu, PS1Memory& mem) {{",\n    ]\n    skip_next = False\n    for idx, addr in enumerate(sorted_addrs):\n        if skip_next:\n            skip_next = False\n            continue\n        insn = insns[addr]\n        if addr in labels:\n            lines.append(f"label_{addr:08x}:")\n            lines.append(\n                f"    if (cpu.budget_limit && ++cpu.budget > cpu.budget_limit) "\n                f"{{ cpu.halted = true; cpu.budget_exceeded = true; cpu.pc = 0x{addr:08x}u; return; }}"\n            )\n        if insn.mnemonic in _SUPPORTED_RECOMP_MNEMONICS:\n            supported_count += 1\n\n        if not insn.has_delay_slot:\n            _emit_non_control_insn(insn, lines, unimpl)\n            if insn.mnemonic in ("syscall", "break"):\n                lines.append("    if (cpu.halted) return;")\n            continue\n\n        # Instrucao com delay slot\n        ds_addr = addr + 4\n        ds_insn = insns.get(ds_addr)\n        if ds_insn is not None:\n            if ds_insn.mnemonic in _SUPPORTED_RECOMP_MNEMONICS:\n                supported_count += 1\n            skip_next = True\n\n        m = insn.mnemonic\n        if m in ("beq", "bne", "blez", "bgtz", "bltz", "bgez", "bltzal", "bgezal"):\n            cond = _branch_cond_expr(insn)\n            target = to_kseg0(insn.branch_target or 0)\n            lines.append(f"    // 0x{addr:08x}: {m} {insn.op_str}")\n            lines.append(f"    {{ const bool _taken = {cond};")\n            if m in ("bltzal", "bgezal"):\n                lines.append(f"      cpu.r[31] = 0x{addr + 8:08x}u;")\n            lines.append("      ps1_commit_load_delay(cpu);")\n            if ds_insn is not None:\n                _emit_non_control_insn(ds_insn, lines, unimpl)\n            if target in labels:\n                lines.append(f"      if (_taken) goto label_{target:08x};")\n            else:\n                lines.append(f"      if (_taken) {{ cpu.pc = 0x{target:08x}u; return; }}")\n            lines.append("    }")\n        elif m == "j":\n            target = to_kseg0(insn.branch_target or 0)\n            lines.append(f"    // 0x{addr:08x}: j 0x{target:08x}")\n            lines.append("    ps1_commit_load_delay(cpu);")\n            if ds_insn is not None:\n                _emit_non_control_insn(ds_insn, lines, unimpl)\n            if target in labels:\n                lines.append(f"    goto label_{target:08x};")\n            elif target in calls:\n                lines.append(f"    {calls[target]}(cpu, mem); return;")\n            else:\n                lines.append(f"    cpu.pc = 0x{target:08x}u; return;")\n        elif m == "jal":\n            target = to_kseg0(insn.branch_target or 0)\n            lines.append(f"    // 0x{addr:08x}: jal 0x{target:08x}")\n            lines.append(f"    cpu.r[31] = 0x{addr + 8:08x}u;")\n            lines.append("    ps1_commit_load_delay(cpu);")\n            if ds_insn is not None:\n                _emit_non_control_insn(ds_insn, lines, unimpl)\n            if target in calls:\n                lines.append(f"    {calls[target]}(cpu, mem);")\n                lines.append("    if (cpu.halted) return;")\n            elif target in labels:\n                lines.append(f"    goto label_{target:08x};")\n            else:\n                lines.append(f"    ps1_dispatch_call(cpu, mem, 0x{target:08x}u);")\n                lines.append("    if (cpu.halted) return;")\n        elif m == "jr":\n            lines.append(f"    // 0x{addr:08x}: jr {insn.op_str}")\n            lines.append(f"    {{ const uint32_t _target = cpu.r[{insn.rs}];")\n            lines.append("      ps1_commit_load_delay(cpu);")\n            if ds_insn is not None:\n                _emit_non_control_insn(ds_insn, lines, unimpl)\n            if insn.rs == 31:\n                lines.append("      cpu.pc = _target; return;")\n            else:\n                lines.append("      switch (_target) {")\n                for lbl in sorted(labels):\n                    if lbl != entry_addr:\n                        lines.append(f"        case 0x{lbl:08x}u: goto label_{lbl:08x};")\n                lines.append("        default: ps1_dispatch_call(cpu, mem, _target); return;")\n                lines.append("      }")\n            lines.append("    }")\n        elif m == "jalr":\n            rd_reg = insn.rd or 31\n            lines.append(f"    // 0x{addr:08x}: jalr {insn.op_str}")\n            lines.append(f"    {{ const uint32_t _target = cpu.r[{insn.rs}];")\n            lines.append(f"      if ({rd_reg}) cpu.r[{rd_reg}] = 0x{addr + 8:08x}u;")\n            lines.append("      ps1_commit_load_delay(cpu);")\n            if ds_insn is not None:\n                _emit_non_control_insn(ds_insn, lines, unimpl)\n            lines.append("      ps1_dispatch_call(cpu, mem, _target);")\n            lines.append("      if (cpu.halted) return;")\n            lines.append("    }")\n\n    lines.append("    ps1_commit_load_delay(cpu);")\n    lines.append("}")\n    stats = {\n        "entry": f"0x{entry_addr:08x}",\n        "total_insns": len(sorted_addrs),\n        "supported_insns": supported_count,\n        "unimplemented": dict(unimpl),\n    }\n    return "\\n".join(lines), stats\n\n\ndef recompile_psx_full(\n    exe_path: Path,\n    out_dir: Path,\n    max_functions: int | None = None,\n    chunk_size: int = 100,\n    extra_entries: list[int] | None = None,\n) -> dict:\n    """Recompila todas as funcoes descobertas (ou ate max_functions) em chunks C++20 + tabela de despacho."""\n    out_dir = Path(out_dir)\n    out_dir.mkdir(parents=True, exist_ok=True)\n    header = parse_psx_exe(exe_path)\n    if not header.get("valid"):\n        return {"valid": False, "error": header.get("error", "PS-X EXE invalido")}\n\n    payload = read_payload(exe_path, header)\n    base = header["t_addr_kseg0"]\n    end = base + (len(payload) & ~3)\n    entry = header["pc0_kseg0"]\n\n    def read_insn(addr: int) -> R3000AInsn | None:\n        if addr < base or addr + 4 > end or (addr & 3) != 0:\n            return None\n        w = struct.unpack_from("<I", payload, addr - base)[0]\n        return decode_word(w, addr)\n\n    # Passo 1: descobrir todas as entradas de funcao (pc0 + jal + extra_entries) e instrucoes alcancaveis\n    visited: set[int] = set()\n    func_entries: set[int] = {entry} if base <= entry < end else set()\n    q = [entry] if base <= entry < end else []\n    for ex in (extra_entries or []):\n        ex_k = to_kseg0(ex)\n        if base <= ex_k < end and ex_k not in func_entries:\n            func_entries.add(ex_k)\n            q.append(ex_k)\n    while q:\n        pc = q.pop(0)\n        while base <= pc < end and pc not in visited:\n            insn = read_insn(pc)\n            if insn is None:\n                break\n            visited.add(pc)\n            if insn.has_delay_slot:\n                ds = read_insn(pc + 4)\n                if ds is not None and (pc + 4) not in visited:\n                    visited.add(pc + 4)\n                    if ds.branch_target is not None:\n                        t_ds = to_kseg0(ds.branch_target)\n                        if base <= t_ds < end:\n                            if ds.is_call:\n                                func_entries.add(t_ds)\n                            if t_ds not in visited:\n                                q.append(t_ds)\n                if insn.branch_target is not None:\n                    t = to_kseg0(insn.branch_target)\n                    if base <= t < end:\n                        if insn.is_call:\n                            func_entries.add(t)\n                        if t not in visited:\n                            q.append(t)\n                if insn.is_unconditional_end:\n                    break\n                pc += 8\n                continue\n            if insn.is_unconditional_end:\n                break\n            pc += 4\n\n    sorted_entries = sorted(func_entries)\n    if max_functions is not None:\n        sorted_entries = sorted_entries[:max_functions]\n    entry_set = set(sorted_entries)\n\n    # Passo 2: particionar instrucoes por funcao sem duplicacao excessiva\n    funcs_to_emit: dict[int, dict[int, R3000AInsn]] = {}\n    for idx, f_entry in enumerate(sorted_entries):\n        f_limit = sorted_entries[idx + 1] if idx + 1 < len(sorted_entries) else end\n        f_insns: dict[int, R3000AInsn] = {}\n        b_q = [f_entry]\n        while b_q:\n            pc = b_q.pop(0)\n            while f_entry <= pc < f_limit and pc not in f_insns:\n                insn = read_insn(pc)\n                if insn is None:\n                    break\n                f_insns[pc] = insn\n                if insn.has_delay_slot:\n                    ds = read_insn(pc + 4)\n                    if ds is not None:\n                        f_insns[pc + 4] = ds\n                    if insn.branch_target is not None and not insn.is_call:\n                        t = to_kseg0(insn.branch_target)\n                        if f_entry <= t < f_limit and t not in f_insns:\n                            b_q.append(t)\n                    if insn.is_unconditional_end:\n                        break\n                    pc += 8\n                    continue\n                if insn.is_unconditional_end:\n                    break\n                pc += 4\n        if f_insns:\n            funcs_to_emit[f_entry] = f_insns\n\n    callable_map = {addr: f"ps1_fn_{addr:08x}" for addr in funcs_to_emit}\n\n    # Escrever headers comuns\n    (out_dir / "ps1_gte.h").write_text(GTE_HEADER_PATH.read_text(encoding="utf-8"), encoding="utf-8")\n    (out_dir / "ps1_recomp_runtime.h").write_text(RUNTIME_HEADER_PATH.read_text(encoding="utf-8"), encoding="utf-8")\n\n    decl_lines = [\n        "#pragma once",\n        \'#include "ps1_recomp_runtime.h"\',\n        "",\n        "bool ps1_dispatch(PS1CpuState& cpu, PS1Memory& mem, uint32_t addr);",\n        "",\n    ]\n    for name in callable_map.values():\n        decl_lines.append(f"void {name}(PS1CpuState& cpu, PS1Memory& mem);")\n    (out_dir / "ps1_recompiled.h").write_text("\\n".join(decl_lines) + "\\n", encoding="utf-8")\n\n    # Limpar chunks antigos antes de emitir\n    for old_cpp in out_dir.glob("ps1_funcs_*.cpp"):\n        old_cpp.unlink()\n\n    total_insns = 0\n    total_supported = 0\n    unimpl_total: Counter[str] = Counter()\n    cpp_files: list[str] = []\n\n    items = list(funcs_to_emit.items())\n    for chunk_idx in range(0, len(items), chunk_size):\n        chunk = items[chunk_idx:chunk_idx + chunk_size]\n        lines = [\n            "// Gerado automaticamente pelo Recomp360 (Engine PS1 - Fase 3)",\n            \'#include "ps1_recompiled.h"\',\n            "",\n        ]\n        for addr, f_insns in chunk:\n            valid_labels = set(f_insns.keys())\n            code, st = emit_function_cpp(callable_map[addr], f_insns, addr, valid_labels, callable_map)\n            lines.append(code)\n            lines.append("")\n            total_insns += st["total_insns"]\n            total_supported += st["supported_insns"]\n            unimpl_total.update(st["unimplemented"])\n        cpp_path = out_dir / f"ps1_funcs_{chunk_idx // chunk_size:02d}.cpp"\n        cpp_path.write_text("\\n".join(lines), encoding="utf-8")\n        cpp_files.append(str(cpp_path))\n\n    # Tabela de despacho por endereco (para jalr e jr indireto)\n    disp_lines = [\n        "// Tabela de despacho de funcoes PS1 (para jalr / jr indireto)",\n        \'#include "ps1_recompiled.h"\',\n        "",\n        "bool ps1_dispatch(PS1CpuState& cpu, PS1Memory& mem, uint32_t addr) {",\n        "    switch (addr) {",\n    ]\n    for addr, name in callable_map.items():\n        disp_lines.append(f"        case 0x{addr:08x}u: {name}(cpu, mem); return true;")\n    disp_lines.extend([\n        "        default: return false;",\n        "    }",\n        "}",\n        "",\n    ])\n    disp_path = out_dir / "ps1_dispatch.cpp"\n    disp_path.write_text("\\n".join(disp_lines), encoding="utf-8")\n    cpp_files.append(str(disp_path))\n\n    report = {\n        "valid": True,\n        "exe": str(exe_path),\n        "entry": f"0x{entry:08x}",\n        "functions_emitted": len(funcs_to_emit),\n        "total_insns": total_insns,\n        "supported_insns": total_supported,\n        "supported_pct": round((100.0 * total_supported / total_insns) if total_insns else 0.0, 2),\n        "unimplemented": dict(unimpl_total),\n        "cpp_files": cpp_files,\n        "cpp_file": cpp_files[0] if cpp_files else "",\n    }\n    (out_dir / "recomp_report.json").write_text(\n        json.dumps(report, indent=2, ensure_ascii=False) + "\\n", encoding="utf-8"\n    )\n    return report\n\n\ndef recompile_psx_sample(exe_path: Path, out_dir: Path, max_functions: int = 8) -> dict:\n    """Wrapper de compatibilidade: recompila um subconjunto ou todo o executavel."""\n    return recompile_psx_full(exe_path, out_dir, max_functions=max_functions)\n',
    '0. PROGRAMA/src/engine/router.py': '#!/usr/bin/env python3\n"""\nrouter.py - roteador de plataformas/engines do Recomp360.\n\nEncaminha cada jogo para o pipeline correspondente sem misturar arquiteturas:\n  - ps1-exe -> engine.ps1 (MIPS R3000A / PS-X EXE)\n  - ps2-elf -> engine PS2 existente (elf_report + ps2recomp)\n  - futuro: ps3 (PKG / PARAM.SFO / ELF64 / SELF)\n"""\nfrom __future__ import annotations\n\nfrom pathlib import Path\n\nfrom engine.ps1.analyzer import cfg as ps1_cfg\nfrom engine.ps1.executable import psx_exe\nfrom engine.ps1.recompiler import emitter as ps1_emitter\nfrom integrations.ps2recomp import ps2recomp\n\n\ndef classify_game(game: dict) -> dict:\n    """Classifica a plataforma e os estagios suportados para o jogo."""\n    kind = game.get("kind")\n    platform = game.get("platform")\n    if kind == "ps1-exe" or platform == "ps1":\n        return {\n            "platform": "ps1",\n            "engine": "ps1",\n            "label": "PlayStation 1 (MIPS R3000A / PS-X EXE)",\n            "supported_stages": ["import", "disc_scan", "analyze", "recompile", "build-runtime", "run", "build-xex"],\n            "unsupported_stages": [],\n        }\n    if kind == "ps2-elf" or platform == "ps2":\n        return {\n            "platform": "ps2",\n            "engine": "ps2",\n            "label": "PlayStation 2 (MIPS R5900 / ELF)",\n            "supported_stages": ["import", "disc_scan", "analyze", "recompile", "build-runtime", "run", "ghidra"],\n            "unsupported_stages": ["xex"],\n        }\n    return {\n        "platform": "unknown",\n        "engine": "none",\n        "label": "Formato desconhecido",\n        "supported_stages": ["import"],\n        "unsupported_stages": ["analyze", "recompile", "build-runtime", "run", "xex"],\n    }\n\n\ndef analyze_ps1(exe_path: Path, out_dir: Path) -> dict:\n    """Executa a etapa de analise completa do pipeline PS1 (PS-X EXE + R3000A + CFG)."""\n    exe_info = psx_exe.write_psx_reports(exe_path, out_dir)\n    analysis = ps1_cfg.write_ps1_analysis(exe_path, out_dir)\n    return {"psx_exe": exe_info, "analysis": analysis}\n\n\ndef recompile_ps1(exe_path: Path, out_dir: Path, max_functions: int | None = None,\n                  on_progress=None) -> dict:\n    """Gera C++ deterministico de todas as funcoes PS1 e compila com g++ no WSL."""\n    out_dir = Path(out_dir)\n    recomp_dir = out_dir / "recomp"\n    extra_file = out_dir / "extra_entries.json"\n    extra_entries: list[int] = []\n    if extra_file.exists():\n        import json\n        try:\n            raw = json.loads(extra_file.read_text(encoding="utf-8"))\n            extra_entries = [int(x, 16) if isinstance(x, str) else int(x) for x in raw]\n        except Exception:\n            extra_entries = []\n    else:\n        # Semente inicial descoberta pelo runner diagnostico (jalr em SLUS_808.89)\n        if exe_path.name.upper() == "SLUS_808.89":\n            extra_entries = [0x800e1d00]\n            extra_file.parent.mkdir(parents=True, exist_ok=True)\n            extra_file.write_text(\'["0x800e1d00"]\\n\', encoding="utf-8")\n    if on_progress:\n        on_progress(1, 3, "gerando fontes C++ (ps1_funcs_*.cpp)...")\n    report = ps1_emitter.recompile_psx_full(\n        exe_path, recomp_dir, max_functions=max_functions, extra_entries=extra_entries\n    )\n    if not report.get("valid"):\n        return report\n    recomp_wsl = ps2recomp.to_wsl(recomp_dir)\n    cpp_files = sorted(recomp_dir.glob("ps1_funcs_*.cpp")) + [recomp_dir / "ps1_dispatch.cpp"]\n    total_cpp = max(1, len(cpp_files))\n    jobs = ps2recomp.build_jobs()\n    script = f"""set -e\ncd {ps2recomp.shq(recomp_wsl)}\n# compilacao em paralelo (antes era serial, arquivo por arquivo), mantendo o\n# cache incremental: .o mais novo que o .cpp nao recompila.\nprintf \'%s\\n\' ps1_funcs_*.cpp ps1_dispatch.cpp | xargs -P {jobs} -I{{}} sh -c \'\n  f="$1"\n  if [ -f "$f.o" ] && [ "$f.o" -nt "$f" ]; then\n    echo "@@PROG 0/{total_cpp} $f (ja compilado)"\n  else\n    g++ -std=c++20 -O2 -Wall -c "$f" -o "$f.o" && echo "@@PROG 0/{total_cpp} $f -> $f.o"\n  fi\n\' _ {{}}\necho "@@PROG {total_cpp}/{total_cpp} empacotando libps1_recomp.a"\nar rcs libps1_recomp.a *.o\nls -lh libps1_recomp.a\n"""\n    done_count = [0]\n    def _on_line(msg: str):\n        if on_progress:\n            parts = msg.split(" ", 1)\n            done_count[0] += 1\n            on_progress(min(done_count[0], total_cpp), total_cpp,\n                        parts[1] if len(parts) > 1 else "")\n    rc, out = ps2recomp._bash(script, on_line=_on_line if on_progress else None)\n    report["compile_ok"] = (rc == 0) and (recomp_dir / "libps1_recomp.a").exists()\n    report["compile_output"] = out.strip()\n    report["lib_file"] = str(recomp_dir / "libps1_recomp.a")\n    return report\n\n\nPS1_RUNTIME_HEADERS = [\n    Path(__file__).resolve().parent / "ps1" / "recompiler" / "ps1_recomp_runtime.h",\n    Path(__file__).resolve().parent / "ps1" / "recompiler" / "ps1_gte.h",\n]\n\n\ndef _refresh_ps1_runtime_headers(recomp_dir: Path) -> bool:\n    """Copia os headers do runtime p/ recomp/ se mudaram. Retorna True se mudou.\n\n    Sem isso, build-runtime/build-xex compilam contra a copia velha que o\n    \'recompile\' deixou em recomp/ (layout de PS1Memory divergente = ABI quebrada).\n    """\n    changed = False\n    for src in PS1_RUNTIME_HEADERS:\n        dst = recomp_dir / src.name\n        data = src.read_bytes()\n        if not dst.exists() or dst.read_bytes() != data:\n            dst.write_bytes(data)\n            changed = True\n    return changed\n\n\ndef _write_if_changed(path: Path, text: str) -> None:\n    """Escreve so se mudou: mtime preservado = ninja nao recompila a toa."""\n    if not path.exists() or path.read_text(encoding="utf-8", errors="replace") != text:\n        path.write_text(text, encoding="utf-8")\n\n\nPS1_RUNNER_CPP = Path(__file__).resolve().parent / "ps1" / "runtime" / "ps1_pc_runner.cpp"\n\n\ndef build_ps1_runner(out_dir: Path) -> tuple[bool, str]:\n    """Compila ps1_pc_runner.cpp ligado contra libps1_recomp.a no WSL."""\n    recomp_dir = Path(out_dir) / "recomp"\n    lib_path = recomp_dir / "libps1_recomp.a"\n    if not lib_path.exists():\n        return False, "ERRO: libps1_recomp.a ausente - rode \'recompile\' primeiro."\n    bin_dir = Path(out_dir) / "bin"\n    bin_dir.mkdir(parents=True, exist_ok=True)\n    runner_bin = bin_dir / "ps1_pc_runner"\n    rebuild_lib = ""\n    if _refresh_ps1_runtime_headers(recomp_dir):\n        # Header mudou: a lib recompilada precisa ser refeita (layout/ABI).\n        recomp_wsl = ps2recomp.to_wsl(recomp_dir)\n        rebuild_lib = f"""cd {ps2recomp.shq(recomp_wsl)}\nrm -f *.o libps1_recomp.a\nprintf \'%s\\\\n\' ps1_funcs_*.cpp ps1_dispatch.cpp | xargs -P {ps2recomp.build_jobs()} -I{{}} g++ -std=c++20 -O2 -Wall -c "{{}}" -o "{{}}.o"\nar rcs libps1_recomp.a *.o\n"""\n    script = f"""set -e\n{rebuild_lib}g++ -std=c++20 -O2 -Wall -I {ps2recomp.shq(ps2recomp.to_wsl(recomp_dir))} \\\n  {ps2recomp.shq(ps2recomp.to_wsl(PS1_RUNNER_CPP))} \\\n  {ps2recomp.shq(ps2recomp.to_wsl(lib_path))} \\\n  -o {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))} 2>&1\nls -lh {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))}\n"""\n    rc, out = ps2recomp._bash(script)\n    return (rc == 0) and runner_bin.exists(), out.strip()\n\n\ndef run_ps1_runner(exe_path: Path, out_dir: Path, seconds: int = 10) -> tuple[int, str]:\n    """Executa o ps1_pc_runner no WSL e salva output/<slug>/runtime.log."""\n    runner_bin = Path(out_dir) / "bin" / "ps1_pc_runner"\n    if not runner_bin.exists():\n        return 3, "ERRO: ps1_pc_runner nao compilado - rode \'build-runtime\' primeiro."\n    log_path = Path(out_dir) / "runtime.log"\n    script = f"""set -u\nchmod +x {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))}\ntimeout {int(seconds)} {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))} {ps2recomp.shq(ps2recomp.to_wsl(exe_path))} > {ps2recomp.shq(ps2recomp.to_wsl(log_path))} 2>&1\nrc=$?\ncat {ps2recomp.shq(ps2recomp.to_wsl(log_path))}\nexit $rc\n"""\n    return ps2recomp._bash(script)\n\n\nPS1_X360_RUNNER_CPP = Path(__file__).resolve().parent / "ps1" / "runtime" / "ps1_x360_runner.cpp"\nXSDK_CMAKE_TOOLCHAIN = "/root/xsdk/cmake/xsdk.cmake"\n\n\ndef build_xex_ps1(exe_path: Path, out_dir: Path, slug: str, on_progress=None,\n                  x360_dir: Path | None = None) -> tuple[bool, str, Path | None]:\n    """Compila o codigo PS1 recompilado + runner Xbox 360 com o xsdk (WSL) e gera o .xex.\n\n    O codigo adaptado para Xbox 360 fica em x360_dir (ou out_dir/xex_build) e o .xex\n    final vai para out_dir/bin/<slug>.xex (copiado pelo caller para 4. XEX_GAMES).\n    """\n    out_dir = Path(out_dir)\n    recomp_dir = out_dir / "recomp"\n    if not (recomp_dir / "ps1_dispatch.cpp").exists():\n        return False, "ERRO: fontes recompilados ausentes - rode \'recompile\' primeiro.", None\n    if not Path(exe_path).exists():\n        return False, f"ERRO: executavel PS1 nao encontrado: {exe_path}", None\n\n    _refresh_ps1_runtime_headers(recomp_dir)\n    build_dir = Path(x360_dir) if x360_dir else (out_dir / "xex_build")\n    build_dir.mkdir(parents=True, exist_ok=True)\n    bin_dir = out_dir / "bin"\n    bin_dir.mkdir(parents=True, exist_ok=True)\n    xex_path = bin_dir / f"{slug}.xex"\n\n    # Header com o PS-X EXE embutido (derivado do jogo: fica so em output/).\n    data = Path(exe_path).read_bytes()\n    lines = [\n        "#pragma once",\n        "// Gerado pelo Recomp360 (build-xex): PS-X EXE embutido. Nao commitar.",\n        "#include <cstddef>",\n        "#include <cstdint>",\n        f"static const uint8_t PS1_EMBEDDED_EXE[{len(data)}] = {{",\n    ]\n    for i in range(0, len(data), 16):\n        lines.append("    " + ",".join(str(b) for b in data[i:i + 16]) + ",")\n    lines.append("};")\n    lines.append(f"static const size_t PS1_EMBEDDED_EXE_SIZE = {len(data)};")\n    _write_if_changed(build_dir / "ps1_embedded_exe.h", "\\n".join(lines) + "\\n")\n\n    recomp_wsl = ps2recomp.to_wsl(recomp_dir)\n    build_wsl = ps2recomp.to_wsl(build_dir)\n    runner_wsl = ps2recomp.to_wsl(PS1_X360_RUNNER_CPP)\n    runtime_dir_wsl = ps2recomp.to_wsl(PS1_X360_RUNNER_CPP.parent)\n    cmakelists = f"""cmake_minimum_required(VERSION 3.25)\nproject({slug} CXX)\nfile(GLOB RECOMP_SOURCES "{recomp_wsl}/ps1_funcs_*.cpp" "{recomp_wsl}/ps1_dispatch.cpp")\nadd_executable({slug} "{runner_wsl}" ${{RECOMP_SOURCES}})\nset_target_properties({slug} PROPERTIES CXX_STANDARD 20 CXX_EXTENSIONS ON)\ntarget_compile_options({slug} PRIVATE -O2 -fsigned-char -fno-strict-aliasing -fno-branch-count-reg -fno-exceptions -fno-rtti)\ntarget_include_directories({slug} PRIVATE "{recomp_wsl}" "{build_wsl}" "{runtime_dir_wsl}")\nxsdk_add_xex({slug} TITLE_ID 0x52433630 NAME "Recomp360 {slug}")\n"""\n    _write_if_changed(build_dir / "CMakeLists.txt", cmakelists)\n\n    script = f"""set -e\ncmake -S {ps2recomp.shq(build_wsl)} -B {ps2recomp.shq(build_wsl + \'/build\')} -G Ninja \\\\\n  -DCMAKE_TOOLCHAIN_FILE={XSDK_CMAKE_TOOLCHAIN} 2>&1 | tail -5\ncmake --build {ps2recomp.shq(build_wsl + \'/build\')} -j {ps2recomp.build_jobs()} 2>&1 | while IFS= read -r line; do\n  echo "$line"\n  case "$line" in \\\\[*/*\\\\]*) echo "@@PROG $line" ;; esac\ndone\nls -lh {ps2recomp.shq(build_wsl + \'/build/\' + slug + \'.xex\')}\ncp {ps2recomp.shq(build_wsl + \'/build/\' + slug + \'.xex\')} {ps2recomp.shq(ps2recomp.to_wsl(xex_path))}\nls -lh {ps2recomp.shq(ps2recomp.to_wsl(xex_path))}\n"""\n    import re as _re\n    def _on_line(msg: str):\n        if on_progress:\n            m = _re.match(r"\\[(\\d+)/(\\d+)\\]\\s*(.*)", msg.strip())\n            if m:\n                done, total, rest = int(m.group(1)), int(m.group(2)), m.group(3)\n                fname = rest.split("/")[-1].split("\\\\")[-1]\n                on_progress(done, total, fname)\n    rc, out = ps2recomp._bash(script, timeout=900, on_line=_on_line if on_progress else None)\n    ok = (rc == 0) and xex_path.exists()\n    return ok, out.strip(), xex_path if ok else None\n',
    '0. PROGRAMA/src/integrations/ghidra/ghidra_export.py': '#!/usr/bin/env python3\n"""\nghidra_export.py - integracao com Ghidra (headless) + extensao EmotionEngine Reloaded.\n\nExporta a lista de funcoes do ELF para CSV (entry,size,name,thunk) usando o\nscript DumpInfo.java. Requer Ghidra instalado e JAVA_HOME apontando para o JDK 25+.\n\nUso: python ghidra_export.py <elf> <slug> <saida.csv> [--project P]\n"""\nfrom __future__ import annotations\n\nimport os\nimport shutil\nimport subprocess\nimport sys\nimport tempfile\nfrom pathlib import Path\n\nHERE = Path(__file__).resolve().parent\nUSERPROFILE = Path(os.environ.get("USERPROFILE", str(Path.home())))\nGHIDRA_HOME = Path(os.environ.get("GHIDRA_HOME", USERPROFILE / "tools" / "ghidra_12.2_PUBLIC"))\nJAVA_HOME = Path(os.environ.get("RECOMP360_JAVA_HOME", USERPROFILE / "tools" / "jdk-25.0.5.1+2"))\nPROJECTS_DIR = Path(os.environ.get("GHIDRA_PROJECTS", USERPROFILE / "tools" / "ghidra-projects"))\nSCRIPT_JAVA = HERE / "DumpInfo.java"\n\n\ndef available() -> dict:\n    headless = GHIDRA_HOME / "support" / "analyzeHeadless.bat"\n    return {\n        "ghidra_home": str(GHIDRA_HOME),\n        "headless": str(headless),\n        "headless_ok": headless.exists(),\n        "java_home": str(JAVA_HOME),\n        "java_ok": (JAVA_HOME / "bin" / "java.exe").exists(),\n        "script_ok": SCRIPT_JAVA.exists(),\n        "projects_dir": str(PROJECTS_DIR),\n        "projects_dir_exists": PROJECTS_DIR.exists(),\n        "project_downhill": (PROJECTS_DIR / "DownhillDomination.gpr").exists()\n        or (PROJECTS_DIR / "DownhillDomination").exists(),\n    }\n\n\ndef export_functions(elf_path: Path, slug: str, out_csv: Path,\n                     timeout: float | None = 1800) -> tuple[bool, str]:\n    """Roda analyzeHeadless + DumpInfo.java e grava out_csv.\n\n    Importa o ELF num projeto Ghidra \'Recomp360_<slug>\' (sem espacos no caminho).\n    Se o projeto ja existir, processa o programa existente sem reanalisar.\n    """\n    elf_path = Path(elf_path)\n    out_csv = Path(out_csv)\n    out_csv.parent.mkdir(parents=True, exist_ok=True)\n    if not (elf_path.read_bytes()[:4] == b"\\x7fELF"):\n        return False, "ERRO: Ghidra R5900 espera um ELF de PS2 (este arquivo nao e ELF)."\n\n    info = available()\n    if not info["headless_ok"]:\n        return False, f"ERRO: analyzeHeadless.bat nao encontrado em {GHIDRA_HOME}"\n    if not info["java_ok"]:\n        return False, f"ERRO: JAVA_HOME invalido (JDK 25+ necessario): {JAVA_HOME}"\n\n    tmp_dir = Path(tempfile.gettempdir()) / "recomp360_ghidra"\n    tmp_dir.mkdir(parents=True, exist_ok=True)\n    tmp_elf = tmp_dir / f"{slug}.elf"\n    shutil.copy2(elf_path, tmp_elf)\n    shutil.copy2(SCRIPT_JAVA, tmp_dir / "DumpInfo.java")\n\n    project_name = f"Recomp360_{slug}"\n    project_gpr = PROJECTS_DIR / f"{project_name}.gpr"\n    if project_gpr.exists():\n        mode = ["-process", tmp_elf.name, "-noanalysis"]\n    else:\n        mode = ["-import", str(tmp_elf)]\n\n    cmd = [\n        info["headless"], str(PROJECTS_DIR), project_name, *mode,\n        "-scriptPath", str(tmp_dir),\n        "-postScript", "DumpInfo.java", str(out_csv),\n    ]\n    env = dict(os.environ)\n    env["JAVA_HOME"] = str(JAVA_HOME)\n    try:\n        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,\n                              timeout=timeout, env=env)\n        out = proc.stdout.decode("utf-8", errors="replace")\n    except subprocess.TimeoutExpired as exc:\n        out = (exc.stdout or b"").decode("utf-8", errors="replace") if exc.stdout else ""\n        return False, out + f"\\n[timeout de {timeout}s]"\n    ok = proc.returncode == 0 and out_csv.exists() and out_csv.stat().st_size > 0\n    tail = "\\n".join(out.splitlines()[-15:])\n    return ok, tail\n\n\ndef main(argv=None) -> int:\n    argv = sys.argv[1:] if argv is None else argv\n    if len(argv) < 3:\n        print("uso: python ghidra_export.py <elf> <slug> <saida.csv>")\n        return 2\n    ok, out = export_functions(Path(argv[0]), argv[1], Path(argv[2]))\n    print(out)\n    return 0 if ok else 1\n\n\nif __name__ == "__main__":\n    sys.exit(main())\n',
    '0. PROGRAMA/src/integrations/ps2recomp/ps2recomp.py': '#!/usr/bin/env python3\n"""\nps2recomp.py - integracao do Recomp360 com o PS2Recomp (WSL/Debian).\n\nO PS2Recomp (github.com/ran-j/PS2Recomp, GPL-3.0) roda no WSL em /root/PS2Recomp:\n  - build/ps2xAnalyzer/ps2_analyzer   (analisa o ELF e gera config.toml)\n  - build/ps2xRecomp/ps2_recomp       (recompila MIPS R5900 -> C++)\n  - build_runtime/.../ps2EntryRunner  (runtime PC + codigo gerado)\n\nCada jogo tem sua pasta de trabalho no WSL: /root/recomp360/<slug>/\ne seus artefatos sincronizados em output/<slug>/ no Windows.\n"""\nfrom __future__ import annotations\n\nimport os\nimport subprocess\nfrom pathlib import Path\n\nWSL_DISTRO = os.environ.get("RECOMP360_WSL_DISTRO", "Debian")\nWSL_USER = "root"\nWSL_ROOT = "/root/recomp360"\nPS2RECOMP_DIR = "/root/PS2Recomp"\nANALYZER_BIN = f"{PS2RECOMP_DIR}/build/ps2xAnalyzer/ps2_analyzer"\nRECOMP_BIN = f"{PS2RECOMP_DIR}/build/ps2xRecomp/ps2_recomp"\nRUNTIME_BUILD_DIR = f"{PS2RECOMP_DIR}/build_runtime"\nRUNNER_BIN = f"{RUNTIME_BUILD_DIR}/ps2xRuntime/ps2EntryRunner"\nXSDK_HELLO = "/root/xsdk/build/samples/hello/hello.xex"\nEXIT_MARK = "RECOMP360_EXIT="\n\n\ndef build_jobs() -> int:\n    """Jobs de compilacao: RECOMP360_JOBS ou ate 8 (WSL tem pouca RAM p/ unity O3)."""\n    try:\n        return max(1, int(os.environ.get("RECOMP360_JOBS", "")))\n    except ValueError:\n        return max(1, min(8, os.cpu_count() or 4))\n\n\ndef to_wsl(path: Path | str) -> str:\n    """Converte um caminho do Windows (C:\\\\...) para caminho WSL (/mnt/c/...)."""\n    s = str(Path(path).resolve())\n    if len(s) >= 2 and s[1] == ":":\n        return "/mnt/" + s[0].lower() + s[2:].replace("\\\\", "/")\n    return s.replace("\\\\", "/")\n\n\ndef shq(value: str) -> str:\n    """Aspas simples seguras para shell."""\n    return "\'" + str(value).replace("\'", "\'\\\\\'\'") + "\'"\n\n\ndef _bash(script: str, timeout: float | None = None, on_line=None) -> tuple[int, str]:\n    """Executa um script bash no WSL via stdin (sem problemas de quoting)."""\n    script = script.replace("\\r\\n", "\\n").replace("\\r", "\\n")\n    cmd = ["wsl.exe", "-d", WSL_DISTRO, "-u", WSL_USER, "--exec", "bash", "-s"]\n    if on_line is None:\n        try:\n            proc = subprocess.run(\n                cmd, input=script.encode("utf-8"),\n                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout,\n            )\n            return proc.returncode, proc.stdout.decode("utf-8", errors="replace")\n        except FileNotFoundError:\n            return 127, "wsl.exe nao encontrado (WSL2 instalado?)"\n        except subprocess.TimeoutExpired as exc:\n            out = (exc.stdout or b"").decode("utf-8", errors="replace") if exc.stdout else ""\n            return 124, out + f"\\n[timeout de {timeout}s]"\n    try:\n        proc = subprocess.Popen(\n            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,\n        )\n    except FileNotFoundError:\n        return 127, "wsl.exe nao encontrado (WSL2 instalado?)"\n    assert proc.stdin is not None and proc.stdout is not None\n    proc.stdin.write(script.encode("utf-8"))\n    proc.stdin.close()\n    lines: list[str] = []\n    for raw in iter(proc.stdout.readline, b""):\n        text = raw.decode("utf-8", errors="replace").rstrip("\\r\\n")\n        if text.startswith("@@PROG "):\n            try:\n                on_line(text[7:])\n            except Exception:\n                pass\n        else:\n            lines.append(text)\n    rc = proc.wait(timeout=timeout)\n    return rc, "\\n".join(lines)\n\n\ndef probe(timeout: float = 15) -> dict:\n    """Verifica o que existe no WSL (binarios do PS2Recomp, runtime, xsdk)."""\n    script = f"""\nfor f in {shq(ANALYZER_BIN)} {shq(RECOMP_BIN)} {shq(RUNNER_BIN)} {shq(XSDK_HELLO)}; do\n  if [ -s "$f" ]; then echo "OK $f"; elif [ -e "$f" ]; then echo "EMPTY $f"; else echo "NO $f"; fi\ndone\n[ -d {shq(RUNTIME_BUILD_DIR)} ] && echo "DIR {RUNTIME_BUILD_DIR}"\n[ -d {shq(WSL_ROOT)} ] && echo "DIR {WSL_ROOT}"\n"""\n    rc, out = _bash(script, timeout=timeout)\n    res = {\n        "wsl": rc == 0, "analyzer": False, "recompiler": False,\n        "runner": False, "xsdk_hello": False, "runtime_configured": False,\n        "output": out,\n    }\n    for line in out.splitlines():\n        line = line.strip()\n        if line.startswith("OK "):\n            p = line[3:]\n            if p == ANALYZER_BIN:\n                res["analyzer"] = True\n            elif p == RECOMP_BIN:\n                res["recompiler"] = True\n            elif p == RUNNER_BIN:\n                res["runner"] = True\n            elif p == XSDK_HELLO:\n                res["xsdk_hello"] = True\n        elif line.startswith("DIR ") and line[4:] == RUNTIME_BUILD_DIR:\n            res["runtime_configured"] = True\n    return res\n\n\ndef _split_exit(rc: int, out: str) -> tuple[bool, str]:\n    ok = (rc == 0)\n    return ok, out\n\n\ndef analyze(slug: str, elf_path: Path, out_dir: Path, timeout: float = 600,\n            on_progress=None) -> tuple[bool, str]:\n    """Roda ps2_analyzer: gera config.toml e analyzer.log (salvos em out_dir)."""\n    out_dir = Path(out_dir)\n    out_dir.mkdir(parents=True, exist_ok=True)\n    w = f"{WSL_ROOT}/{slug}"\n    script = f"""set -u\nW={shq(w)}\nOUT={shq(to_wsl(out_dir))}\nmkdir -p "$W" "$OUT" "$W/output" || {{ echo "ERRO: nao consegui criar pastas no WSL"; exit 2; }}\nrm -f "$W/config.toml" "$W/analyzer.log"\n{shq(ANALYZER_BIN)} {shq(to_wsl(elf_path))} "$W/config.toml" > "$W/analyzer.log" 2>&1 &\npid=$!\nwhile kill -0 $pid 2>/dev/null; do\n  n=$(wc -l < "$W/analyzer.log" 2>/dev/null || echo 0)\n  last=$(tail -n 1 "$W/analyzer.log" 2>/dev/null | tr -d \'\\\\r\')\n  echo "@@PROG $n $last"\n  sleep 0.35\ndone\nwait $pid\nrc=$?\necho "{EXIT_MARK}$rc"\ncp -f "$W/analyzer.log" "$OUT/analyzer.log" 2>/dev/null\ncp -f "$W/config.toml" "$OUT/config.toml" 2>/dev/null\necho "--- resumo do analyzer ---"\ngrep -E "library functions|runtime handlers|potential patches|jump tables|Failed|Input ELF|Output TOML" "$W/analyzer.log" | tail -n 10\nexit $rc\n"""\n    def _on_line(msg: str):\n        if on_progress:\n            parts = msg.split(" ", 1)\n            n = int(parts[0]) if parts[0].isdigit() else 0\n            detail = parts[1] if len(parts) > 1 else ""\n            on_progress(n, 0, detail)\n    rc, out = _bash(script, timeout=timeout, on_line=_on_line if on_progress else None)\n    return _split_exit(rc, out)\n\n\ndef recompile(slug: str, out_dir: Path, timeout: float | None = None,\n              on_progress=None) -> tuple[bool, str]:\n    """Roda ps2_recomp com o config.toml do jogo; salva recomp.log e resumo."""\n    out_dir = Path(out_dir)\n    out_dir.mkdir(parents=True, exist_ok=True)\n    w = f"{WSL_ROOT}/{slug}"\n    script = f"""set -u\nW={shq(w)}\nOUT={shq(to_wsl(out_dir))}\n[ -s "$W/config.toml" ] || {{ echo "ERRO: config.toml ausente - rode a analise primeiro"; exit 2; }}\nrm -rf "$W/output"; mkdir -p "$W/output" "$OUT" || exit 2\n{shq(RECOMP_BIN)} "$W/config.toml" > "$W/recomp.log" 2>&1 &\npid=$!\nwhile kill -0 $pid 2>/dev/null; do\n  cnt=$(ls -1 "$W/output" 2>/dev/null | wc -l)\n  last=$(ls -1t "$W/output" 2>/dev/null | head -n 1)\n  echo "@@PROG $cnt $last"\n  sleep 0.3\ndone\nwait $pid\nrc=$?\necho "{EXIT_MARK}$rc"\ncp -f "$W/recomp.log" "$OUT/recomp.log" 2>/dev/null\ncp -f "$W/config.toml" "$OUT/config.toml" 2>/dev/null\nmkdir -p "$OUT/cpp"\ncp -f "$W"/output/*.cpp "$W"/output/*.h "$OUT/cpp/" 2>/dev/null || true\necho "--- relatorio PS2Recomp ---"\nsed -n \'/PS2Recomp report/,/^Warnings:/p\' "$W/recomp.log" | head -n 16\necho "--- arquivos gerados ---"\necho "TAMANHO: $(du -sh "$W/output" | cut -f1)"\necho "ARQUIVOS: $(find "$W/output" -type f | wc -l)"\nexit $rc\n"""\n    def _on_line(msg: str):\n        if on_progress:\n            parts = msg.split(" ", 1)\n            cnt = int(parts[0]) if parts[0].isdigit() else 0\n            last = parts[1] if len(parts) > 1 else ""\n            on_progress(cnt, 0, last)\n    rc, out = _bash(script, timeout=timeout, on_line=_on_line if on_progress else None)\n    return _split_exit(rc, out)\n\n\ndef build_runtime(slug: str, out_dir: Path, jobs: int | None = None,\n                  timeout: float | None = None, on_progress=None) -> tuple[bool, str]:\n    """Copia o C++ gerado do jogo para o runtime PC e compila (ps2EntryRunner)."""\n    out_dir = Path(out_dir)\n    out_dir.mkdir(parents=True, exist_ok=True)\n    jobs = jobs or build_jobs()\n    w = f"{WSL_ROOT}/{slug}"\n    script = f"""set -u\nR={shq(PS2RECOMP_DIR)}\nW={shq(w)}\nOUT={shq(to_wsl(out_dir))}\n[ -d "$W/output" ] || {{ echo "ERRO: C++ gerado ausente - rode a recompilacao primeiro"; exit 2; }}\nls "$W/output"/*.cpp >/dev/null 2>&1 || {{ echo "ERRO: nenhum .cpp em $W/output"; exit 2; }}\n# copia so o que mudou, num processo so (bash+cmp por arquivo era lento com 3k arquivos;\n# preservar mtime do que e igual -> ninja nao recompila a toa)\npython3 - "$W/output" "$R/ps2xRuntime/src/runner" "$R/ps2xRuntime/include" <<\'PYEOF\'\nimport filecmp, os, shutil, sys\nsrc, dst, inc = sys.argv[1], sys.argv[2], sys.argv[3]\nnames = set(n for n in os.listdir(src) if n.endswith(".cpp"))\nfor n in names:\n    s_, d_ = os.path.join(src, n), os.path.join(dst, n)\n    if not os.path.exists(d_) or os.path.getsize(s_) != os.path.getsize(d_) or not filecmp.cmp(s_, d_, shallow=False):\n        shutil.copyfile(s_, d_)\nfor n in os.listdir(dst):\n    if n.endswith(".cpp") and n not in names:\n        os.remove(os.path.join(dst, n))\nfor h in ["ps2_recompiled_functions.h", "ps2_recompiled_stubs.h"]:\n    s_, d_ = os.path.join(src, h), os.path.join(inc, h)\n    if os.path.exists(s_) and (not os.path.exists(d_) or not filecmp.cmp(s_, d_, shallow=False)):\n        shutil.copyfile(s_, d_)\nPYEOF\ncd "$R" || exit 2\n# LTO (-flto=auto = 16 processos) estoura a RAM do WSL e o link falha; build de\n# iteracao sem LTO compila/link muito mais rapido. So reconfigura se estiver ON.\nif grep -q \'^PS2X_ENABLE_LTO:BOOL=ON\' build_runtime/CMakeCache.txt 2>/dev/null; then\n  echo "@@PROG [0/1] desligando LTO (build de iteracao)..."\n  cmake -S . -B build_runtime -DPS2X_ENABLE_LTO=OFF > "$W/cmake_reconf.log" 2>&1 || {{ tail -5 "$W/cmake_reconf.log"; exit 2; }}\nfi\n# register_functions.cpp = um construtor de ~60 mil linhas: em -O3 (dentro do\n# unity_0) leva varios minutos. Compila separado e sem otimizacao (so preenche tabela).\nif ! grep -q RECOMP360_FAST_REGISTER ps2xRuntime/CMakeLists.txt; then\n  cat >> ps2xRuntime/CMakeLists.txt <<\'CMEOF\'\n\n# RECOMP360_FAST_REGISTER\nset_source_files_properties("${{CMAKE_CURRENT_SOURCE_DIR}}/src/runner/register_functions.cpp" PROPERTIES\n    SKIP_UNITY_BUILD_INCLUSION TRUE\n    SKIP_PRECOMPILE_HEADERS TRUE\n    COMPILE_OPTIONS "-O0")\nCMEOF\nfi\ncmake --build build_runtime -j {int(jobs)} > "$W/runtime_build.log" 2>&1 &\npid=$!\nwhile kill -0 $pid 2>/dev/null; do\n  line=$(grep -E \'^\\\\[[0-9]+/[0-9]+\\\\]\' "$W/runtime_build.log" 2>/dev/null | tail -n 1 | tr -d \'\\\\r\')\n  if [ -n "$line" ]; then\n    echo "@@PROG $line"\n  else\n    echo "@@PROG [0/1] preparando compilacao..."\n  fi\n  sleep 0.4\ndone\nwait $pid\nrc=$?\necho "{EXIT_MARK}$rc"\ncp -f "$W/runtime_build.log" "$OUT/runtime_build.log" 2>/dev/null\nif [ $rc -eq 0 ] && [ -s {shq(RUNNER_BIN)} ]; then\n  mkdir -p "$OUT/bin"\n  cp -f {shq(RUNNER_BIN)} "$OUT/bin/ps2EntryRunner"\n  echo "BINARIO_OK: $OUT/bin/ps2EntryRunner ($(du -h "$OUT/bin/ps2EntryRunner" | cut -f1))"\nfi\ntail -n 8 "$W/runtime_build.log"\nexit $rc\n"""\n    import re as _re\n    def _on_line(msg: str):\n        if on_progress:\n            m = _re.match(r"\\[(\\d+)/(\\d+)\\]\\s*(.*)", msg.strip())\n            if m:\n                done, total, rest = int(m.group(1)), int(m.group(2)), m.group(3)\n                fname = rest.split("/")[-1].split("\\\\")[-1]\n                on_progress(done, total, fname)\n    rc, out = _bash(script, timeout=timeout, on_line=_on_line if on_progress else None)\n    return _split_exit(rc, out)\n\n\ndef run_runner(slug: str, elf_path: Path, out_dir: Path, seconds: int = 20,\n               timeout: float | None = None) -> tuple[int, str]:\n    """Executa o ps2EntryRunner (WSLg) por N segundos; log em output/<slug>/runtime.log."""\n    out_dir = Path(out_dir)\n    w = f"{WSL_ROOT}/{slug}"\n    script = f"""set -u\nW={shq(w)}\nOUT={shq(to_wsl(out_dir))}\nBIN="$OUT/bin/ps2EntryRunner"\n[ -s "$BIN" ] || {{ echo "ERRO: binario do runtime ausente - compile o runtime PC primeiro (opcao 5)"; exit 3; }}\nchmod +x "$BIN"\nexport DISPLAY="${{DISPLAY:-:0}}"\nexport WAYLAND_DISPLAY="${{WAYLAND_DISPLAY:-wayland-0}}"\ncd "$OUT/bin" || exit 3\ntimeout {int(seconds)} "$BIN" {shq(to_wsl(elf_path))} > "$OUT/runtime.log" 2>&1\nrc=$?\necho "{EXIT_MARK}$rc"\nif [ $rc -eq 124 ]; then echo "STATUS: continuou rodando ate {int(seconds)}s (encerrado pelo timeout)"; fi\necho "--- ultimas linhas do runtime.log ---"\ntail -n 20 "$OUT/runtime.log"\nexit 0\n"""\n    rc, out = _bash(script, timeout=timeout)\n    return rc, out\n',
    '0. PROGRAMA/x360_build.py': '#!/usr/bin/env python3\n"""Reescreve o C++ do PS2Recomp para o Xbox 360 e compila os objetos (xsdk).\nDeterministico e offline. Uso (no WSL): python3 x360_build.py [limite_de_lotes]\nGera so os .o: ainda falta o runtime 360 para linkar o XEX."""\nimport re, subprocess, sys, time\nfrom concurrent.futures import ThreadPoolExecutor\nfrom pathlib import Path\n\nR = Path("/root/PS2Recomp/ps2xRuntime")\nW = Path("/root/x360probe")\nSHIM, UNITY, OBJ = W / "shim", W / "unity", W / "obj"\nCXX = "/root/xsdk-gcc/bin/powerpc-xsdk-elf-g++"\nBATCH, JOBS = 32, 6\n\ndef write_if_changed(path, text):\n    if not path.exists() or path.read_text() != text:\n        path.write_text(text)\n\ndef rewrite_header():\n    """PS2 e little-endian e o 360 big-endian.\n\n    - Acessos de memoria 16/32/64 bits: byteswap.\n    - 128 bits (LQ/SQ): monta/desmonta por metades de 64 bits little-endian.\n    - Ps2ExtractEpi32: no AltiVec big-endian a palavra 0 e a mais significativa\n      da metade baixa; o indice x86 i vira i^1 (provado no Xenia em 29/12/2026:\n      extract32_0 de 0x1122334455667788 devolvia 0x11223344, nao 0x55667788).\n    """\n    src = (R / "include/ps2_runtime_macros.h").read_text()\n    done = 0\n    for bits in (16, 32, 64):\n        pat = re.compile(r"static inline [\\w ]+ Ps2Fast(?:Read|Write)%d\\(.*?\\n\\}" % bits, re.S)\n        def fix(m):\n            nonlocal done\n            done += 1\n            body = m.group(0)\n            if "Ps2FastRead" in body:\n                return body.replace("return value;", "return std::byteswap(value);")\n            return body.replace("{", "{\\n    value = std::byteswap(value);", 1)\n        src = pat.sub(fix, src)\n    if done != 6:\n        sys.exit(f"ERRO: esperava reescrever 6 funcoes de memoria, achei {done}")\n    # 128 bits por metades de 64 little-endian (extract/set de 64 sao corretos).\n    read128 = """static inline __m128i Ps2FastRead128(const uint8_t *rdram, uint32_t addr)\n{\n    const uint32_t offset = (addr & ~0xFu) & PS2_RAM_MASK;\n    uint64_t lo, hi;\n    std::memcpy(&lo, rdram + offset, 8);\n    std::memcpy(&hi, rdram + ((offset + 8) & PS2_RAM_MASK), 8);\n    return _mm_set_epi64x((int64_t)std::byteswap(hi), (int64_t)std::byteswap(lo));\n}"""\n    write128 = """static inline void Ps2FastWrite128(uint8_t *rdram, uint32_t addr, __m128i value)\n{\n    const uint32_t offset = (addr & ~0xFu) & PS2_RAM_MASK;\n    uint64_t lo = std::byteswap((uint64_t)_mm_extract_epi64(value, 0));\n    uint64_t hi = std::byteswap((uint64_t)_mm_extract_epi64(value, 1));\n    std::memcpy(rdram + offset, &lo, 8);\n    std::memcpy(rdram + ((offset + 8) & PS2_RAM_MASK), &hi, 8);\n}"""\n    src, n1 = re.subn(r"static inline __m128i Ps2FastRead128\\(.*?\\n\\}", read128, src, count=1, flags=re.S)\n    src, n2 = re.subn(r"static inline void Ps2FastWrite128\\(.*?\\n\\}", write128, src, count=1, flags=re.S)\n    if (n1, n2) != (1, 1):\n        sys.exit(f"ERRO: reescrita 128 bits falhou ({n1}, {n2})")\n    write_if_changed(SHIM / "ps2_runtime_macros.h", src)\n\ndef main():\n    for d in (SHIM, UNITY, OBJ):\n        d.mkdir(parents=True, exist_ok=True)\n    write_if_changed(SHIM / "immintrin.h",\n        "#pragma once\\n#define SIMDE_ENABLE_NATIVE_ALIASES\\n#include <simde/x86/sse4.1.h>\\n"\n        "#undef _mm_extract_epi32\\n#define _mm_extract_epi32(v, i) simde_mm_extract_epi32((v), (i) ^ 1)\\n"\n        "#undef _mm_cvtsi128_si32\\n#define _mm_cvtsi128_si32(v) simde_mm_extract_epi32((v), 1)\\n")\n    for h in ("mmintrin", "xmmintrin", "emmintrin", "pmmintrin", "tmmintrin", "smmintrin"):\n        write_if_changed(SHIM / f"{h}.h", "#include <immintrin.h>\\n")\n    rewrite_header()\n\n    runner = R / "src/runner"\n    srcs = sorted(p for p in runner.glob("*.cpp") if p.name not in ("main.cpp", "register_functions.cpp"))\n    units = []\n    for i in range(0, len(srcs), BATCH):\n        group = srcs[i:i + BATCH]\n        u = UNITY / f"u{i // BATCH:04d}.cpp"\n        write_if_changed(u, "".join(f\'#include "{p}"\\n\' for p in group))\n        units.append((u, group, "-O1"))\n    units.append((runner / "register_functions.cpp", [runner / "register_functions.cpp"], "-O0"))\n    if len(sys.argv) > 1:\n        units = units[:int(sys.argv[1])]\n\n    flags = ["-mcpu=cell", "-fno-pic", "-maltivec", "-std=gnu++23", f"-I{SHIM}", f"-I{W}/simde",\n             "-I/root/xsdk/include", f"-I{R}/include", f"-I{R}/src/lib/Kernel",\n             "-I/root/PS2Recomp/ps2xIOP/include"]\n    header_time = (SHIM / "ps2_runtime_macros.h").stat().st_mtime\n\n    def build(item):\n        unit, group, opt = item\n        obj, log = OBJ / (unit.stem + ".o"), OBJ / (unit.stem + ".log")\n        newest = max([header_time, unit.stat().st_mtime] + [p.stat().st_mtime for p in group])\n        if obj.exists() and obj.stat().st_mtime >= newest:\n            return unit.name, True\n        obj.unlink(missing_ok=True)\n        with log.open("w") as f:\n            rc = subprocess.run([CXX, *flags, opt, "-c", str(unit), "-o", str(obj)], stderr=f).returncode\n        return unit.name, rc == 0\n\n    start, bad = time.time(), []\n    with ThreadPoolExecutor(JOBS) as pool:\n        for n, (name, ok) in enumerate(pool.map(build, units), 1):\n            if not ok:\n                bad.append(name)\n            print(f"[{n}/{len(units)}] {\'ok   \' if ok else \'FALHA\'} {name}", flush=True)\n    print(f"FIM: {len(units) - len(bad)} ok, {len(bad)} com erro, {int(time.time() - start)} s; logs em {OBJ}")\n    sys.exit(1 if bad else 0)\n\nif __name__ == "__main__":\n    main()\n',
    '0. PROGRAMA/x360_xex.py': '#!/usr/bin/env python3\n"""Gera stubs, embute o ELF e linka o XEX de diagnostico. Rodar depois do x360_build.py."""\nimport re, shutil, subprocess, sys\nfrom pathlib import Path\n\nHERE = Path(__file__).resolve().parent\nPROJ = HERE.parent\nW = Path("/root/x360probe")\nR = "/root/PS2Recomp/ps2xRuntime"\nRT = W / "rt"\nRT.mkdir(exist_ok=True)\n\nelfs = [p for p in PROJ.glob("*PS2_GAMES/Downhill*/disc/**/SCUS_*") if p.is_file()]\nif not elfs:\n    sys.exit("ERRO: executavel SCUS_* do Downhill nao encontrado")\n\nneed = (W / "need.txt")\nobjs = sorted((W / "obj").glob("*.o"))\nnm = "/root/xsdk-gcc/bin/powerpc-xsdk-elf-nm"\nout = subprocess.run([nm, "-C", *map(str, objs)], capture_output=True, text=True, check=True).stdout\npat = re.compile(r"^\\s+U (ps2_stubs|ps2_syscalls)::(\\w+)\\(unsigned char\\*, R5900Context\\*, PS2Runtime\\*\\)$", re.M)\nstubs = sorted(set(pat.findall(out)))\ncode = [\'#include "ps2_runtime.h"\', "void r360_stub(const char *, R5900Context *);"]\nfor ns, name in stubs:\n    code.append(f\'namespace {ns} {{ void {name}(uint8_t *, R5900Context *c, PS2Runtime *) {{ r360_stub("{name}", c); }} }}\')\n(RT / "stubs.cpp").write_text("\\n".join(code) + "\\n")\n(RT / "elf.S").write_text(f\'.section .rodata\\n.balign 16\\n.globl game_elf\\ngame_elf:\\n.incbin "{elfs[0]}"\\n\')\nshutil.copy(HERE / "x360_runtime.cpp", RT / "runtime.cpp")\n\ninc = [W / "shim", W / "simde", "/root/xsdk/include", f"{R}/include", f"{R}/src/lib/Kernel",\n       "/root/PS2Recomp/ps2xIOP/include"]\n(RT / "CMakeLists.txt").write_text(f"""cmake_minimum_required(VERSION 3.25)\nproject(downhill C CXX ASM)\nadd_executable(downhill runtime.cpp stubs.cpp elf.S)\nset_target_properties(downhill PROPERTIES CXX_STANDARD 23 CXX_EXTENSIONS ON)\ntarget_include_directories(downhill PRIVATE {\' \'.join(map(str, inc))})\ntarget_compile_options(downhill PRIVATE -maltivec -O1)\ntarget_link_libraries(downhill PRIVATE {\' \'.join(map(str, objs))})\nxsdk_add_xex(downhill)\n""")\nfor cmd in (["cmake", "-S", str(RT), "-B", str(RT / "build"), "-G", "Ninja",\n             "-DCMAKE_TOOLCHAIN_FILE=/root/xsdk/cmake/xsdk.cmake"],\n            ["cmake", "--build", str(RT / "build")]):\n    r = subprocess.run(cmd, capture_output=True, text=True)\n    if r.returncode:\n        log = r.stdout + r.stderr\n        (W / "link.log").write_text(log)\n        errors = [l[-250:] for l in log.splitlines() if re.search("error|undefined|truncated|overflow", l, re.I)]\n        sys.exit("\\n".join(errors[:20] or log.splitlines()[-20:]) + f"\\nFALHOU; log: {W / \'link.log\'}")\nxex = next((RT / "build").rglob("downhill.xex"))\ndest = next(PROJ.glob("*XEX_GAMES")) / "downhill_diagnostico.xex"\nshutil.copy(xex, dest)\nprint(f"XEX: {dest} ({dest.stat().st_size} bytes)")\n',
    '2. REVERSE_ENGINEERING/patch_async.py': 'import pathlib\np=pathlib.Path(\'/root/PS2Recomp/ps2xRuntime/src/lib/ps2_runtime.cpp\'); s=p.read_text()\nold="""    uint32_t base = top - allocSize;\n    base &= ~(normalizedAlignment - 1u);\n    if (base < m_asyncCallbackStackFloor || base >= top)\n    {\n        return 0u;\n    }\n"""\nnew="""    uint32_t base = top - allocSize;\n    base &= ~(normalizedAlignment - 1u);\n    if (base >= top)\n    {\n        return 0u;\n    }\n    if (base < m_asyncCallbackStackFloor)\n    {\n        // A pilha principal do jogo pode cobrir toda a janela de callbacks\n        // (ex.: stack de 1 MB no topo da RAM -> top == floor). Estende a\n        // janela para baixo, sem invadir o heap configurado, em vez de falhar.\n        const uint32_t heapLimit = guestHeapLimit();\n        const uint32_t newFloor = (top > 0x00100000u) ? (top - 0x00100000u) : 0u;\n        if (base < heapLimit || newFloor < heapLimit)\n        {\n            std::cerr << "[asyncstack] exhausted top=0x" << std::hex << top\n                      << " floor=0x" << m_asyncCallbackStackFloor\n                      << " heapLimit=0x" << heapLimit << std::dec << std::endl;\n            return 0u;\n        }\n        std::cerr << "[asyncstack] extending floor 0x" << std::hex\n                  << m_asyncCallbackStackFloor << " -> 0x" << newFloor\n                  << " top=0x" << top << std::dec << std::endl;\n        m_asyncCallbackStackFloor = newFloor;\n    }\n"""\nassert old in s, "trecho nao encontrado"\np.write_text(s.replace(old,new))\nprint("patched")\n',
}
_SRC_KEY = "0. PROGRAMA/src/"


class _EmbeddedImporter(importlib.abc.MetaPathFinder, importlib.abc.Loader):
    def find_spec(self, name, path=None, target=None):
        base = _SRC_KEY + name.replace(".", "/")
        if base + ".py" in EMBEDDED_PY:
            return importlib.util.spec_from_loader(name, self, origin=str(ROOT / (base + ".py")))
        if any(k.startswith(base + "/") for k in EMBEDDED_PY):
            spec = importlib.util.spec_from_loader(name, self, is_package=True)
            spec.submodule_search_locations = [str(ROOT / base)]
            return spec
        return None

    def exec_module(self, module):
        key = _SRC_KEY + module.__name__.replace(".", "/") + ".py"
        if key in EMBEDDED_PY:
            module.__file__ = str(ROOT / key)
            exec(compile(EMBEDDED_PY[key], module.__file__, "exec"), module.__dict__)


sys.meta_path.insert(0, _EmbeddedImporter())


def run_script(key: str, argv: list[str]) -> int:
    """Executa um script embutido como __main__."""
    fake = str(ROOT / key)
    old = sys.argv
    sys.argv = [fake] + argv
    try:
        exec(compile(EMBEDDED_PY[key], fake, "exec"), {"__name__": "__main__", "__file__": fake})
    except SystemExit as e:
        if isinstance(e.code, str):
            print(e.code)
            return 1
        return e.code or 0
    finally:
        sys.argv = old
    return 0


_WSL_BOOT = ("import sys;f=sys.argv[1];sys.argv=[f]+sys.argv[2:];g=globals();g['__file__']=f;"
             "exec(compile(open(f,encoding='utf-8').read().split(chr(35)+'__PYTHON__',1)[1],f,'exec'),g)")


def x360_command() -> str:
    """Linha de shell (WSL) que compila e linka o XEX de diagnostico."""
    me = ps2recomp.to_wsl(ROOT / "Recomp360.cmd")
    return f"python3 -c {ps2recomp.shq(_WSL_BOOT)} {ps2recomp.shq(me)} x360"


def cmd_x360(args: list[str]) -> int:
    """x360 [build|link|patch-async]; sem argumento faz build + link."""
    if sys.platform == "win32":
        script = x360_command() + "".join(" " + ps2recomp.shq(a) for a in args)
        rc, _ = ps2recomp._bash(script, timeout=3600, on_line=lambda line: print(line.rstrip(), flush=True))
        return rc
    scripts = {"build": "0. PROGRAMA/x360_build.py", "link": "0. PROGRAMA/x360_xex.py",
               "patch-async": "2. REVERSE_ENGINEERING/patch_async.py"}
    for step in args[:1] or ["build", "link"]:
        if step not in scripts:
            print(cmd_x360.__doc__)
            return 2
        rc = run_script(scripts[step], args[1:])
        if rc:
            return rc
    return 0

from core.iso_manager import ps2disc            # noqa: E402
from core.elf_analyzer import elf_report        # noqa: E402
from engine import router as engine_router      # noqa: E402
from integrations.ps2recomp import ps2recomp    # noqa: E402
from integrations.ghidra import ghidra_export   # noqa: E402

GAMES_DIR = ROOT / "1. PS2_GAMES"
PROFILES_DIR = PROG_DIR / "profiles"
OUTPUT_DIR = ROOT / "2. REVERSE_ENGINEERING"
X360_DIR = ROOT / "3. XBOX360_CODE"
XEX_DIR = ROOT / "4. XEX_GAMES"
DOCS_DIR = PROG_DIR / "docs"
DEPS_FILE = SRC / "external" / "dependencies.toml"
XSDK_SAMPLE = XEX_DIR / "hello.xex"
XENIA_DIR = Path(os.environ.get("TEMP", ".")) / "nuvio-decoder-smoke"
XENIA_EXE = Path(os.environ.get("XENIA_CANARY", XENIA_DIR / "xenia_canary.exe"))
PCSX2_EXE = Path(os.environ.get("PCSX2_EXE", r"C:\Users\hhhel.DESKTOP-3QIFGGI\tools\pcsx2\pcsx2-qt.exe"))

VERSION = "0.3.0"
COLOR = True

# --------------------------------------------------------------------------- #
# Cores / utilitarios de terminal
# --------------------------------------------------------------------------- #
class Col:
    RESET = "\033[0m"
    BOLD = "\033[1m"
    DIM = "\033[2m"
    RED = "\033[38;5;203m"
    GREEN = "\033[38;5;114m"
    YELLOW = "\033[38;5;221m"
    BLUE = "\033[38;5;75m"
    MAGENTA = "\033[38;5;176m"
    CYAN = "\033[38;5;80m"
    GRAY = "\033[38;5;245m"
    WHITE = "\033[97m"


ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")


def paint(text, *codes):
    if not COLOR or not codes:
        return text
    return "".join(codes) + text + Col.RESET


def vlen(text: str) -> int:
    return len(ANSI_RE.sub("", text))


def pad(text: str, width: int) -> str:
    return text + " " * max(0, width - vlen(text))


def trunc(text: str, width: int) -> str:
    if vlen(text) <= width:
        return text
    plain = ANSI_RE.sub("", text)
    return plain[: max(0, width - 1)] + "…"


def enable_ansi():
    if os.name == "nt":
        try:
            kernel32 = ctypes.windll.kernel32
            handle = kernel32.GetStdHandle(-11)
            mode = ctypes.c_uint32()
            if kernel32.GetConsoleMode(handle, ctypes.byref(mode)):
                kernel32.SetConsoleMode(handle, mode.value | 0x0004)
        except Exception:
            pass


def terminal_width(default: int = 96) -> int:
    try:
        cols = shutil.get_terminal_size((default, 30)).columns
    except Exception:
        cols = default
    return max(66, min(cols - 1, 100))


def clear_screen():
    if os.name == "nt":
        os.system("cls")
    else:
        print("\033[2J\033[H", end="")


def human_size(num: float) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if abs(num) < 1024.0 or unit == "TB":
            return f"{num:.1f} {unit}" if unit != "B" else f"{int(num)} B"
        num /= 1024.0
    return f"{num:.1f} TB"


def header(title: str, width: int | None = None) -> str:
    width = width or terminal_width()
    return paint("── " + title + " " + "─" * max(0, width - vlen(title) - 4), Col.CYAN)


def box(title: str, lines: list[str], width: int | None = None, color=Col.CYAN) -> str:
    width = width or terminal_width()
    out = [paint("┌─ " + title + " " + "─" * max(0, width - vlen(title) - 4) + "┐", color)]
    for line in lines:
        out.append(paint("│ ", color) + pad(line, width - 4) + paint(" │", color))
    out.append(paint("└" + "─" * (width - 2) + "┘", color))
    return "\n".join(out)


def print_block(text: str, indent: str = "    ", max_lines: int | None = None, dim=True):
    lines = text.rstrip("\n").splitlines() or [""]
    if max_lines and len(lines) > max_lines:
        lines = lines[:max_lines] + [f"... ({len(lines) - max_lines} linhas omitidas)"]
    for line in lines:
        print(indent + (paint(line, Col.GRAY) if dim else line))


INTERACTIVE = False


def pause():
    if not INTERACTIVE:
        return
    try:
        input("\n  " + paint("Enter para voltar...", Col.GRAY))
    except (EOFError, KeyboardInterrupt):
        pass


# --------------------------------------------------------------------------- #
# Perfis e descoberta de jogos
# --------------------------------------------------------------------------- #
def load_profile(slug: str) -> dict:
    path = PROFILES_DIR / f"{slug}.toml"
    if not path.exists():
        return {}
    try:
        return tomllib.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return {}


def _toml_str(value) -> str:
    return json.dumps(str(value), ensure_ascii=False)


def save_profile(slug: str, data: dict):
    PROFILES_DIR.mkdir(parents=True, exist_ok=True)
    lines = ["# Perfil do jogo (gerado pelo Recomp360; pode editar)", ""]
    keys = (
        "name", "slug", "platform", "kind", "game_id", "region",
        "vmode", "volume_id", "executable", "image", "irx_count", "note",
    )
    for key in keys:
        if data.get(key) is not None:
            val = data[key]
            if isinstance(val, int):
                lines.append(f"{key} = {val}")
            else:
                lines.append(f"{key} = {_toml_str(val)}")
    (PROFILES_DIR / f"{slug}.toml").write_text("\n".join(lines) + "\n", encoding="utf-8")


def slugify(name: str) -> str:
    s = re.sub(r"[\(\[].*?[\)\]]", " ", name)
    s = re.sub(r"\b(usa|europe|japan|asia|korea|pal|ntsc|ntsc-u|en|fr|es|pt|br)\b", " ", s, flags=re.I)
    s = re.sub(r"[^A-Za-z0-9]+", "_", s).strip("_").lower()
    return s or "jogo"


def parse_analyzer_log(path: Path) -> dict | None:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    res = {"failed": ("Failed to" in text and "Analysis complete" not in text)}
    m = re.search(r"-\s*(\d+)\s+library functions to stub", text)
    res["stubs"] = int(m.group(1)) if m else None
    m = re.search(r"-\s*(\d+)\s+detected library functions without runtime handlers", text)
    res["no_handler"] = int(m.group(1)) if m else None
    m = re.search(r"-\s*(\d+)\s+jump tables detected", text)
    res["jump_tables"] = int(m.group(1)) if m else None
    return res


def parse_recomp_log(path: Path) -> dict | None:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    if "PS2Recomp report" not in text:
        return None
    res = {}
    m = re.search(r"Functions discovered:\s*(\d+)", text)
    if m:
        res["discovered"] = int(m.group(1))
    m = re.search(r"Functions processed:\s*(\d+),\s*recompiled:\s*(\d+),\s*stubs:\s*(\d+),"
                  r"\s*skipped:\s*(\d+),\s*decode failures:\s*(\d+)", text)
    if m:
        res["processed"], res["recompiled"], res["stubs"], res["skipped"], res["decode_failures"] = map(int, m.groups())
    m = re.search(r"Additional entrypoints:\s*(\d+)", text)
    if m:
        res["entrypoints"] = int(m.group(1))
    m = re.search(r"Unhandled instructions:\s*(\d+)", text)
    if m:
        res["unhandled"] = int(m.group(1))
    m = re.search(r"Warnings:\s*(\d+),\s*errors:\s*(\d+)", text)
    if m:
        res["warnings"], res["errors"] = int(m.group(1)), int(m.group(2))
    m = re.search(r"ELF entry point:\s*(0x[0-9a-fA-F]+)", text)
    if m:
        res["entry"] = m.group(1)
    return res


def compute_stage(kind: str | None, platform: str, out: Path) -> str:
    if kind is None:
        return "sem executavel"
    if kind == "ps1-exe" or platform == "ps1":
        if (out / "bin" / f"{out.name}.xex").exists():
            return "XEX gerado (PS1)"
        if (out / "runtime.log").exists():
            return "executado no PC (PS1)"
        if (out / "bin" / "ps1_pc_runner").exists():
            return "runtime PC pronto (PS1)"
        if (out / "recomp" / "libps1_recomp.a").exists() or (out / "recomp" / "recomp_report.json").exists():
            return "recompilado (PS1)"
        if (out / "ps1_analysis.json").exists():
            return "analisado (PS1)"
        return "PS1 (PS-X EXE)"
    if kind != "ps2-elf":
        return "executavel nao reconhecido"
    if parse_recomp_log(out / "recomp.log"):
        if (out / "runtime.log").exists():
            return "executado no PC"
        if (out / "bin" / "ps2EntryRunner").exists():
            return "runtime PC pronto"
        return "recompilado"
    if (out / "analyzer.log").exists():
        return "analisado"
    return "ELF detectado"


def discover_games() -> list[dict]:
    games: list[dict] = []
    if not GAMES_DIR.is_dir():
        return games
    slugs = {d.name for d in GAMES_DIR.iterdir() if d.is_dir() and not d.name.startswith(".")}
    if PROFILES_DIR.is_dir():
        slugs |= {f.stem for f in PROFILES_DIR.glob("*.toml")}

    loose_by_slug: dict[str, Path] = {}
    for ext in ("*.iso", "*.cue", "*.zip"):
        for f in sorted(GAMES_DIR.glob(ext), key=lambda p: p.name.lower()):
            clean = re.sub(r"[\(\[].*?[\)\]]", " ", f.stem)
            s = slugify(clean) if clean.strip() else slugify(f.stem)
            if s not in loose_by_slug:
                loose_by_slug[s] = f

    for slug in sorted(slugs | set(loose_by_slug), key=str.lower):
        gdir = GAMES_DIR / slug
        prof = load_profile(slug)
        disc = gdir / "disc"
        elf = None
        if disc.is_dir():
            exe = prof.get("executable")
            if exe:
                cand = disc / exe
                if cand.exists():
                    elf = cand
            if elf is None:
                elf = ps2disc.find_ps2_elf(disc)
        source_file = loose_by_slug.get(slug)
        if source_file is None:
            for folder in (gdir / "image", gdir):
                if folder.is_dir():
                    cues = sorted(folder.glob("*.cue"))
                    isos = sorted(folder.glob("*.iso"), key=lambda p: -p.stat().st_size)
                    zips = sorted(folder.glob("*.zip"))
                    cands = cues or isos or zips
                    if cands:
                        source_file = cands[0]
                        break
        kind = ps2disc.detect_kind(elf) if elf else prof.get("kind")
        platform = prof.get("platform") or {"ps2-elf": "ps2", "ps1-exe": "ps1"}.get(kind, "?")
        if platform == "?" and source_file and source_file.suffix.lower() == ".iso":
            meta = ps2disc.inspect_iso(source_file)
            if meta.get("valid") and meta.get("system_id") == "PLAYSTATION":
                platform = "ps2"
        out = OUTPUT_DIR / slug
        if not elf and source_file is None:
            continue
        if elf:
            stage = compute_stage(kind, platform, out)
        else:
            stage = "imagem pronta (falta extrair)"
        raw_name = prof.get("name") or (
            re.sub(r"[\(\[].*?[\)\]]", " ", source_file.stem).strip(" -_")
            if source_file else gdir.name.replace("_", " ").title()
        )
        games.append({
            "slug": slug,
            "name": raw_name or slug,
            "platform": platform, "kind": kind, "elf": elf, "dir": gdir,
            "disc": disc, "out": out, "profile": prof,
            "source_file": source_file,
            "stage": stage,
            "runtime_bin": (
                (out / "bin" / "ps1_pc_runner").exists()
                if kind == "ps1-exe" or platform == "ps1"
                else (out / "bin" / "ps2EntryRunner").exists()
            ),
        })
    return games


def find_game(games: list[dict], slug: str) -> dict:
    for g in games:
        if g["slug"] == slug:
            return g
    raise SystemExit(f"jogo nao encontrado: {slug} (disponiveis: {', '.join(g['slug'] for g in games)})")


def dir_stats(path: Path) -> dict:
    files = total = 0
    if path.is_dir():
        for p in path.rglob("*"):
            if p.is_file():
                try:
                    total += p.stat().st_size
                except OSError:
                    pass
                files += 1
    return {"files": files, "bytes": total}


# --------------------------------------------------------------------------- #
# Banner / painel
# --------------------------------------------------------------------------- #
def render_dashboard(games: list[dict], active: int, probe: dict) -> str:
    w = min(68, max(54, terminal_width() - 4))
    title_txt = (
        paint("RECOMP360", Col.BOLD + Col.WHITE) + "   "
        + paint("PS1 / PS2", Col.BOLD + Col.BLUE) + " "
        + paint("──▶", Col.BOLD + Col.CYAN) + " "
        + paint("XBOX 360 (.XEX)", Col.BOLD + Col.GREEN)
    )
    pad_top = " " * max(0, w - vlen(title_txt) - 2)
    out = [
        "",
        "  " + paint("╔" + "═" * w + "╗", Col.CYAN),
        "  " + paint("║", Col.CYAN) + "  " + title_txt + pad_top + paint("║", Col.CYAN),
        "  " + paint("╚" + "═" * w + "╝", Col.CYAN),
        "  " + paint("1. PS2_GAMES ──▶ 2. REVERSE_ENGINEERING ──▶ 3. XBOX360_CODE ──▶ 4. XEX_GAMES", Col.GRAY),
        "",
    ]
    if not games:
        out.append("  " + paint("Nenhum jogo em 1. PS2_GAMES/. Coloque um .iso/.cue/.zip lá.", Col.YELLOW))
    for i, g in enumerate(games):
        plat = {"ps1": "PS1", "ps2": "PS2"}.get(g["platform"], "?")
        plat_col = Col.MAGENTA if plat == "PS1" else Col.BLUE
        num = paint(f"[{i + 1}]", Col.BOLD + Col.GREEN)
        tag = paint(plat, Col.BOLD + plat_col) + paint(f" · {g['stage'].replace(' (PS1)', '')}", Col.GRAY)
        out.append(f"  {num} {pad(g['name'], 24)} {tag}")
    missing = [label for label, ok in (
        ("WSL", probe.get("wsl", False)),
        ("PS2Recomp", probe.get("analyzer", False)),
        ("Xenia", XENIA_EXE.exists()),
    ) if not ok]
    if missing:
        out.append("")
        out.append("  " + paint("Não encontrado: " + ", ".join(missing), Col.YELLOW))
    out.append("")
    out.append("  " + paint("[0]", Col.BOLD + Col.GRAY) + " Sair")
    return "\n".join(out)


# --------------------------------------------------------------------------- #
# Acoes: importar / analisar / recompilar / runtime / relatorio
# --------------------------------------------------------------------------- #
def _cue_bins(cue_path: Path) -> list[str]:
    text = cue_path.read_text(encoding="latin-1", errors="replace")
    return re.findall(r'FILE\s+"(.+?)"\s+BINARY', text, re.I)


def import_game(src: Path, slug: str) -> dict:
    """Copia a imagem (ou ELF avulso) para games/<slug>/, extrai para disc/ e cria o perfil."""
    src = Path(src).expanduser().resolve()
    if not src.exists():
        raise FileNotFoundError(f"arquivo nao encontrado: {src}")
    gdir = GAMES_DIR / slug
    img = gdir / "image"
    disc = gdir / "disc"
    out = OUTPUT_DIR / slug
    img.mkdir(parents=True, exist_ok=True)
    disc.mkdir(parents=True, exist_ok=True)
    out.mkdir(parents=True, exist_ok=True)
    suffix = src.suffix.lower()
    image = None
    iso_path: Path | None = None

    direct_kind = ps2disc.detect_kind(src) if src.is_file() else "desconhecido"
    if suffix == ".elf" or (suffix not in (".zip", ".cue", ".iso", ".bin") and direct_kind in ("ps2-elf", "ps1-exe")):
        if direct_kind == "desconhecido":
            raise ValueError(f"arquivo {src.name} nao e um ELF de PS2 nem PS-X EXE valido")
        dst_elf = disc / src.name
        if src != dst_elf.resolve():
            shutil.copy2(src, dst_elf)
        stats = {"dirs": 0, "files": 1, "bytes": dst_elf.stat().st_size, "system_files_skipped": 0}
        elf = dst_elf
        kind = direct_kind
    else:
        if suffix == ".zip":
            with zipfile.ZipFile(src) as zf:
                for member in zf.infolist():
                    if member.is_dir():
                        continue
                    if Path(member.filename).suffix.lower() not in (".iso", ".cue", ".bin"):
                        continue
                    target = img / Path(member.filename).name
                    if target.exists() and target.stat().st_size == member.file_size:
                        continue
                    with zf.open(member) as fsrc, open(target, "wb") as fdst:
                        shutil.copyfileobj(fsrc, fdst, 1024 * 1024)
            cues = sorted(img.glob("*.cue"))
            isos = sorted(img.glob("*.iso"), key=lambda p: -p.stat().st_size)
            image = cues[0] if cues else (isos[0] if isos else None)
        elif suffix == ".cue":
            cue_dst = img / src.name
            if src != cue_dst.resolve():
                shutil.copy2(src, cue_dst)
            for name in _cue_bins(src):
                bsrc = src.parent / name
                bdst = img / name
                if bsrc.exists() and (not bdst.exists() or bdst.stat().st_size != bsrc.stat().st_size):
                    shutil.copy2(bsrc, bdst)
            image = cue_dst
        elif suffix in (".iso", ".bin"):
            dst = img / src.name
            if src != dst.resolve():
                shutil.copy2(src, dst)
            image = dst
        else:
            raise ValueError(f"formato nao suportado: {src.suffix} (use .iso, .cue, .zip ou ELF)")

        if image is None:
            raise ValueError("nenhuma imagem .iso/.cue encontrada")

        iso_path, stats = ps2disc.convert_and_extract(image, disc)
        elf = ps2disc.find_ps2_elf(disc)
        kind = ps2disc.detect_kind(elf) if elf else None

    disc_info = ps2disc.inspect_disc(disc, iso_path)
    (out / "disc_info.json").write_text(json.dumps(disc_info, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    platform = {"ps2-elf": "ps2", "ps1-exe": "ps1"}.get(kind, "?")
    name = re.sub(r"[\(\[].*?[\)\]]", " ", src.stem).strip(" -_") or slug
    cnf = disc_info.get("system_cnf") or {}
    iso_meta = disc_info.get("iso") or {}
    scan = disc_info.get("scan") or {}
    game_id = disc_info.get("game_id")
    region = disc_info.get("region")
    vmode = cnf.get("vmode")
    volume_id = iso_meta.get("volume_id") or None
    irx_count = len(scan.get("irx_modules") or [])

    note = ""
    if platform == "ps1":
        note = "PS-X EXE (PlayStation 1, R3000A) - fora do escopo do Recomp360 (PS2/R5900)."
    data = {
        "name": name, "slug": slug, "platform": platform, "kind": kind,
        "game_id": game_id, "region": region, "vmode": vmode, "volume_id": volume_id,
        "executable": elf.name if elf else None,
        "image": ("image/" + iso_path.name) if iso_path else None,
        "irx_count": irx_count,
        "note": note,
    }
    save_profile(slug, data)
    return {
        "slug": slug, "name": name, "image": iso_path, "stats": stats,
        "elf": elf, "kind": kind, "platform": platform, "game_id": game_id,
        "region": region, "irx_count": irx_count, "disc_info": disc_info, "note": note,
    }


def print_report(game: dict) -> str:
    width = terminal_width()
    out: list[str] = []
    name = game["name"]
    stats = dir_stats(game["disc"])
    out.append("")
    out.append(header(f"RELATÓRIO DE COMPATIBILIDADE — {name}", width))
    out.append("")
    out.append("  " + paint("Jogo      ", Col.GRAY) + f"{name}  ({game['slug']})")
    prof = game.get("profile") or {}
    gid = prof.get("game_id") or (ps2disc.extract_game_id(game["elf"].name) if game["elf"] else None)
    reg = prof.get("region") or (ps2disc.infer_region(gid, None) if gid else None)
    if gid or reg:
        out.append("  " + paint("ID/Região ", Col.GRAY) + f"{gid or '?'}  ({reg or 'desconhecida'})")
    out.append("  " + paint("Disco     ", Col.GRAY) + f"{stats['files']} arquivos extraídos, {human_size(stats['bytes'])}")
    if game["elf"]:
        out.append("  " + paint("Executável", Col.GRAY) + f" {game['elf'].name}  ({game['kind']})")
    out.append("")

    def bar(pct: float, width_bar: int = 20) -> str:
        filled = int(round(pct / 100.0 * width_bar))
        color = Col.GREEN if pct >= 90 else Col.YELLOW if pct >= 50 else Col.RED
        return paint("█" * filled, color) + paint("░" * (width_bar - filled), Col.GRAY) + f" {pct:5.1f}%"

    kind = game["kind"]
    if kind == "ps1-exe":
        out.append("  " + paint("Executável PS1 (PS-X EXE / MIPS R3000A) detectado — Pipeline PS1.", Col.CYAN))
        out.append("")
        ps1_path = game["out"] / "ps1_analysis.json"
        if not ps1_path.exists():
            out.append("  Análise R3000A ainda não executada — use Avançado [1] Analisar.")
            xex = game["out"] / "bin" / f"{game['slug']}.xex"
            out.append("  " + pad("XEX (Xbox 360)", 26) + " "
                       + ("gerado" if xex.exists() else "não gerado — use [1] Jogar (build-xex implementado)"))
            return "\n".join(out)
        a1 = json.loads(ps1_path.read_text(encoding="utf-8"))
        h = a1.get("header", {})
        st = a1.get("stats", {})
        rows_ps1 = [
            ("Extração / disco", f"{stats['files']} arquivos ({human_size(stats['bytes'])})"),
            ("PS-X EXE", f"pc0=0x{h.get('pc0_kseg0', 0):08x}  carga=0x{h.get('t_addr_kseg0', 0):08x}  t_size={human_size(h.get('t_size', 0))}"),
            ("Código alcançável", f"{a1.get('reachable_instructions', 0):,} instruções ({a1.get('code_coverage_pct', 0):.1f}% do payload)"),
            ("Decodificação R3000A", bar(a1.get("supported_pct", 0.0))
             + f"  {a1.get('supported_instructions', 0)}/{a1.get('reachable_instructions', 0)} suportadas; "
               f"não suportadas {a1.get('unsupported_count', 0)}"),
            ("Funções (pc0 + jal)", f"{a1.get('functions_discovered', 0):,} identificadas"),
            ("R3000A (detalhes)", f"delayed branches {st.get('delay_slots', 0)}, delayed loads {st.get('load_delays', 0)}, "
                                  f"GTE {st.get('gte', 0)}, COP0 {st.get('cop0', 0)}, syscall {st.get('syscalls', 0)}"),
            ("Recompilação R3000A→C++", _ps1_recomp_status(game["out"])),
            ("Runner diagnóstico PC", paint("compilado", Col.GREEN) if (game["out"] / "bin" / "ps1_pc_runner").exists() else "não compilado — Avançado [3]"),
            ("Execução no PC (boot)", "há log (runtime.log) — Avançado [4]" if (game["out"] / "runtime.log").exists() else "não executado — Avançado [4]"),
            ("XEX (Xbox 360)", "gerado" if (game["out"] / "bin" / f"{game['slug']}.xex").exists() else "não gerado — use Jogar"),
        ]
        for label, value in rows_ps1:
            out.append("  " + pad(label, 26) + " " + value)
        out.append("")
        out.append("  " + paint("Observação: métricas acima vêm da análise real em ps1_analysis.json.", Col.GRAY))
        return "\n".join(out)

    if kind != "ps2-elf":
        out.append("  " + paint("Resultado: NÃO SUPORTADO", Col.BOLD + Col.RED))
        out.append("  Executável não reconhecido (não é ELF de PS2 nem PS-X EXE).")
        out.append("")
        out.append("  Use [2] Adicionar jogo com um .iso/.cue de PS1 ou PS2.")
        return "\n".join(out)

    out.append("  " + paint("Executável PS2 (ELF MIPS R5900) detectado.", Col.GREEN))
    out.append("")

    rows: list[tuple[str, str]] = []
    a = parse_analyzer_log(game["out"] / "analyzer.log")
    r = parse_recomp_log(game["out"] / "recomp.log")
    rows.append(("Extração / disco", f"{stats['files']} arquivos ({human_size(stats['bytes'])})"))
    if a is None:
        rows.append(("Análise ELF (PS2Recomp)", "não executada — Avançado [1]"))
    elif a["failed"]:
        rows.append(("Análise ELF (PS2Recomp)", paint("falhou (ver analyzer.log)", Col.RED)))
    else:
        rows.append(("Análise ELF (PS2Recomp)", paint("ok", Col.GREEN)
                     + f"  ({a['stubs']} stubs SCE; {a['no_handler']} sem handler no runtime; {a['jump_tables']} jump tables)"))
    if r is None:
        rows.append(("Recompilação MIPS → C++", "não executada — Avançado [2]"))
    else:
        disc_n = r.get("discovered") or 0
        rec_n = r.get("recompiled") or 0
        pct = (100.0 * rec_n / disc_n) if disc_n else 0.0
        rows.append(("Recompilação MIPS → C++", bar(pct)
                     + f"  {rec_n}/{disc_n} funções; stubs {r.get('stubs', '?')}; "
                       f"decode failures {r.get('decode_failures', '?')}; não tratadas {r.get('unhandled', '?')}"))
        rows.append(("  avisos do recompilador", f"{r.get('warnings', '?')} warnings (JR/JALR não resolvidos → fallback entries)"))
    if game["runtime_bin"]:
        rows.append(("Runtime PC (EE/memória)", paint("binário compilado", Col.GREEN)))
    else:
        rows.append(("Runtime PC (EE/memória)", "não compilado para este jogo — Avançado [3]"))
    if (game["out"] / "runtime.log").exists():
        rows.append(("Execução no PC", "há log de execução — Avançado [4] roda de novo"))
    rows.append(("Gráficos GS", "runtime básico do PS2Recomp; não validado neste jogo"))
    rows.append(("VU1 / SPU2 / IOP", "não validado / pendente"))
    if (game["out"] / "functions.csv").exists():
        rows.append(("Funções (Ghidra)", "functions.csv exportado"))
    rows.append(("XEX do jogo", "não gerado — falta runtime/ABI Xbox 360 (xsdk validado só com hello.xex)"))

    label_w = 26
    for label, value in rows:
        out.append("  " + pad(label, label_w) + " " + value)
    out.append("")
    out.append("  " + paint("Observação: percentuais acima vêm dos logs; itens 'não validado' não têm medição.", Col.GRAY))
    return "\n".join(out)


def load_dependencies() -> list[dict]:
    try:
        data = tomllib.loads(DEPS_FILE.read_text(encoding="utf-8"))
        return data.get("tool", [])
    except Exception:
        return []


def python_module_status() -> list[tuple[str, bool, str]]:
    res = []
    for mod, label in (("capstone", "Capstone"), ("elftools", "pyelftools"),
                       ("lief", "LIEF"), ("unicorn", "Unicorn")):
        try:
            m = __import__(mod)
            res.append((label, True, getattr(m, "__version__", "")))
        except Exception:
            res.append((label, False, ""))
    return res


def render_tools(probe: dict) -> str:
    width = terminal_width()
    out = ["", header("FERRAMENTAS E LICENÇAS", width), ""]
    out.append("  " + paint("Registro: 0. PROGRAMA/src/external/dependencies.toml   ·   auditoria: 0. PROGRAMA/docs/FERRAMENTAS.md", Col.GRAY))
    out.append("")
    status_color = {
        "integrado": Col.GREEN, "instalado": Col.CYAN, "referencia": Col.CYAN,
        "avaliado": Col.YELLOW, "plano": Col.MAGENTA,
    }
    name_w = 26
    lic_w = 24
    for tool in load_dependencies():
        status = tool.get("status", "?")
        col = status_color.get(status, Col.GRAY)
        tname = pad(trunc(tool.get("name", "?"), name_w - 1), name_w)
        tlic = trunc(tool.get("license", "?"), lic_w - 1)
        out.append("  " + paint("● ", col) + paint(tname, Col.BOLD)
                   + pad(paint(status, col), lic_w) + paint(tlic, Col.GRAY))
        out.append("      " + paint(tool.get("role", ""), Col.WHITE))
        loc = tool.get("location", "")
        if loc:
            out.append("      " + paint(loc, Col.GRAY))
        out.append("")
    out.append(header("AMBIENTE AO VIVO", width))
    g = ghidra_export.available()
    live = [
        ("WSL (" + ps2recomp.WSL_DISTRO + ")", probe.get("wsl", False)),
        ("ps2_analyzer (PS2Recomp)", probe.get("analyzer", False)),
        ("ps2_recomp (PS2Recomp)", probe.get("recompiler", False)),
        ("Runtime PC (build configurado / runner compilado)",
         probe.get("runner", False) or probe.get("runtime_configured", False)),
        ("xsdk hello.xex", probe.get("xsdk_hello", False)),
        ("Xenia Canary", XENIA_EXE.exists()),
        ("Ghidra analyzeHeadless", g["headless_ok"] and g["java_ok"]),
        ("PCSX2 (referência)", PCSX2_EXE.exists()),
    ]
    for label, ok in live:
        out.append("  " + (paint("✔ ", Col.GREEN) if ok else paint("✘ ", Col.RED)) + label)
    out.append("")
    out.append("  " + paint("Módulos Python (opcionais): ", Col.GRAY)
               + "   ".join(("✔ " if ok else "✘ ") + label + (f" {ver}" if ver else "")
                            for label, ok, ver in python_module_status()))
    return "\n".join(out)


# --------------------------------------------------------------------------- #
# Acoes interativas
# --------------------------------------------------------------------------- #
def action_select(games, active):
    if not games:
        print("  nenhum jogo cadastrado")
        pause(); return active
    raw = input(f"  Número do jogo [Enter = {active + 1}]: ").strip()
    if raw.isdigit() and 1 <= int(raw) <= len(games):
        return int(raw) - 1
    if not raw:
        return active
    print("  número inválido")
    pause()
    return active


def action_import():
    raw = input("  Caminho (.iso, .cue, .zip ou ELF) — arraste aqui: ").strip().strip('"').strip("'")
    if not raw:
        return
    src = Path(raw)
    if not src.exists():
        print(f"  arquivo não encontrado: {src}")
        pause(); return
    default_slug = slugify(src.stem)
    raw_slug = input(f"  Nome curto do jogo (slug) [Enter = {default_slug}]: ").strip()
    slug = slugify(raw_slug or default_slug)
    if (GAMES_DIR / slug).exists():
        confirm = input(f"  games/{slug} já existe. Continuar e extrair por cima? [s/N]: ").strip().lower()
        if confirm != "s":
            return
    print(f"\n  Importando {src.name} como '{slug}' ...")
    try:
        res = import_game(src, slug)
    except Exception as exc:  # noqa: BLE001
        print(f"  ERRO: {exc}")
        pause(); return
    print(f"  Imagem    : {res['image'] or '(importação direta de ELF)'}")
    print(f"  Extraído  : {res['stats']['files']} arquivos, {res['stats']['dirs']} pastas, {human_size(res['stats']['bytes'])}")
    print(f"  Executável: {res['elf'].name if res['elf'] else 'nenhum'}  ({res['kind']})")
    if res.get("game_id") or res.get("region"):
        print(f"  ID/Região : {res.get('game_id') or '?'}  ({res.get('region') or 'desconhecida'})")
    if res.get("irx_count"):
        print(f"  Módulos   : {res['irx_count']} arquivo(s) .irx (IOP)")
    if res["platform"] == "ps1":
        print(paint("  PS-X EXE (PlayStation 1, R3000A) detectado — use Avançado [1] Analisar (pipeline PS1).", Col.CYAN))
    elif res["platform"] == "ps2":
        print(paint("  ELF de PS2 detectado — agora use Avançado [1] Analisar (pipeline PS2).", Col.GREEN))
    else:
        print(paint("  Executável não reconhecido.", Col.YELLOW))
    pause()


def action_analyze(game: dict):
    route = engine_router.classify_game(game)
    if route["engine"] == "ps1":
        out = game["out"]
        out.mkdir(parents=True, exist_ok=True)
        print("  [Pipeline PS1] Analisando PS-X EXE + MIPS R3000A + fluxo de controle...")
        res = engine_router.analyze_ps1(game["elf"], out)
        a1 = res["analysis"]
        txt = (out / "ps1_analysis.txt").read_text(encoding="utf-8", errors="replace")
        print_block(txt, "    ", max_lines=20)
        if a1.get("valid"):
            print(paint(f"\n  ✔ Análise PS1 concluída: {a1['functions_discovered']} funções, "
                        f"{a1['reachable_instructions']} instruções alcançáveis ({a1['supported_pct']:.1f}% suportadas).", Col.GREEN))
            print(f"    relatórios: {out / 'psx_exe_report.txt'}  |  {out / 'ps1_analysis.txt'}")
        else:
            print(paint(f"  ✘ Análise PS1 falhou: {a1.get('error')}", Col.RED))
        pause(); return

    if route["engine"] != "ps2":
        print("  Executável não reconhecido (nem PS1 PS-X EXE, nem PS2 ELF). Nada a analisar.")
        pause(); return
    out = game["out"]
    out.mkdir(parents=True, exist_ok=True)
    print("  [1/2] Relatório local do ELF (pyelftools + Capstone)...")
    info = elf_report.analyze_elf(game["elf"])
    text = elf_report.format_report(info)
    (out / "elf_report.txt").write_text(text + "\n", encoding="utf-8")
    print_block(text, "    ", max_lines=14)
    print(f"    -> salvo em {out / 'elf_report.txt'}\n")
    print("  [2/2] ps2_analyzer no WSL (gera config.toml e detecta stubs SCE)...")
    ok, output = ps2recomp.analyze(game["slug"], game["elf"], out)
    print_block(output, "    ", max_lines=14)
    if ok:
        a = parse_analyzer_log(out / "analyzer.log") or {}
        print(paint(f"\n  ✔ Análise concluída: {a.get('stubs', '?')} stubs SCE, "
                    f"{a.get('no_handler', '?')} funções de biblioteca sem handler, "
                    f"{a.get('jump_tables', '?')} jump tables.", Col.GREEN))
        print(f"    config: {out / 'config.toml'}")
    else:
        print(paint("  ✘ A análise falhou — veja analyzer.log.", Col.RED))
    pause()


def _ps1_recomp_status(out: Path) -> str:
    rep = out / "recomp" / "recomp_report.json"
    if not rep.exists():
        return "não executada — Avançado [2]"
    try:
        r = json.loads(rep.read_text(encoding="utf-8"))
    except Exception:
        return "erro ao ler recomp_report.json"
    unimpl = r.get("unimplemented") or {}
    unimpl_s = ", ".join(f"{k}({v})" for k, v in unimpl.items()) if unimpl else "nenhuma"
    comp = "compila C++20 (libps1_recomp.a)" if (out / "recomp" / "libps1_recomp.a").exists() else "não compilado"
    return (f"{r.get('functions_emitted', 0)} funções ({r.get('supported_insns', 0)}/{r.get('total_insns', 0)} "
            f"instruções, {r.get('supported_pct', 0):.1f}%, {comp}; não impl.: {unimpl_s})")


def action_recompile(game: dict):
    route = engine_router.classify_game(game)
    if route["engine"] == "ps1":
        print("  [Pipeline PS1] Gerando C++ determinístico de todas as funções e compilando com g++...")
        res = engine_router.recompile_ps1(game["elf"], game["out"])
        if not res.get("valid"):
            print(paint(f"  ✘ Falhou: {res.get('error')}", Col.RED))
            pause(); return
        print(f"    Funções emitidas : {res['functions_emitted']}")
        print(f"    Instruções       : {res['supported_insns']}/{res['total_insns']} ({res['supported_pct']:.1f}%)")
        if res.get("unimplemented"):
            print(f"    Não implementadas: {res['unimplemented']}")
        if res.get("compile_ok"):
            print(paint(f"  ✔ C++ gerado e compilado: {res.get('lib_file', res['cpp_file'])}", Col.GREEN))
        else:
            print(paint(f"  ✘ Erro de compilação C++:\n{res.get('compile_output', '')}", Col.RED))
        pause(); return
    if route["engine"] != "ps2":
        print("  Este jogo não tem executável suportado para recompilação.")
        pause(); return
    if not (game["out"] / "config.toml").exists():
        print("  Rode primeiro [3] Analisar ELF (precisa do config.toml).")
        pause(); return
    print("  Rodando ps2_recomp (MIPS R5900 -> C++) no WSL...")
    ok, output = ps2recomp.recompile(game["slug"], game["out"])
    print_block(output, "    ", max_lines=18)
    r = parse_recomp_log(game["out"] / "recomp.log")
    if ok and r:
        pct = (100.0 * r["recompiled"] / r["discovered"]) if r.get("discovered") else 0
        print(paint(f"\n  ✔ Recompilação concluída: {r['recompiled']}/{r['discovered']} funções ({pct:.1f}%), "
                    f"{r['stubs']} stubs, {r['decode_failures']} falhas de decodificação.", Col.GREEN))
        print("    C++ gerado fica no WSL (/root/recomp360/<slug>/output). Próximo: [5] Compilar runtime PC.")
    else:
        print(paint("  ✘ A recompilação falhou — veja recomp.log.", Col.RED))
    pause()


def action_build_runtime(game: dict):
    route = engine_router.classify_game(game)
    if route["engine"] == "ps1":
        print("  [Pipeline PS1] Compilando ps1_pc_runner + libps1_recomp.a...")
        ok, output = engine_router.build_ps1_runner(game["out"])
        print_block(output, "    ", max_lines=14)
        if ok:
            print(paint(f"\n  ✔ Runner PS1 pronto: {game['out'] / 'bin' / 'ps1_pc_runner'}", Col.GREEN))
            print("    Agora use [6] Rodar no PC.")
        else:
            print(paint("  ✘ Falhou ao compilar runner PS1.", Col.RED))
        pause(); return
    if route["engine"] != "ps2":
        print("  Este jogo não tem executável suportado.")
        pause(); return
    if not (game["out"] / "recomp.log").exists():
        print("  Rode primeiro [3] Analisar e [4] Recompilar.")
        pause(); return
    print("  Compilando runtime PC + C++ gerado (pode levar vários minutos; link LTO é pesado)...")
    ok, output = ps2recomp.build_runtime(game["slug"], game["out"])
    print_block(output, "    ", max_lines=14)
    if ok:
        print(paint(f"\n  ✔ Runtime PC pronto: {game['out'] / 'bin' / 'ps2EntryRunner'}", Col.GREEN))
        print("    Agora use [6] Rodar no PC (WSLg).")
    else:
        print(paint("  ✘ Build falhou — veja runtime_build.log.", Col.RED))
    pause()


def action_run(game: dict):
    route = engine_router.classify_game(game)
    if route["engine"] == "ps1":
        if not game["runtime_bin"]:
            print("  Runner PS1 ainda não compilado. Use [5] primeiro.")
            pause(); return
        print("  Executando ps1_pc_runner (diagnóstico de boot PS1)...")
        rc, output = engine_router.run_ps1_runner(game["elf"], game["out"], seconds=10)
        print_block(output, "    ", max_lines=40)
        print(f"\n  Log completo: {game['out'] / 'runtime.log'}")
        pause(); return
    if route["engine"] != "ps2":
        print("  Este jogo não tem executável suportado.")
        pause(); return
    if not game["runtime_bin"]:
        print("  Runtime PC ainda não compilado para este jogo. Use [5] primeiro.")
        pause(); return
    raw = input("  Segundos de execução [20]: ").strip()
    seconds = int(raw) if raw.isdigit() and int(raw) > 0 else 20
    print(f"  Executando ps2EntryRunner no WSLg por até {seconds}s (uma janela pode abrir)...")
    rc, output = ps2recomp.run_runner(game["slug"], game["elf"], game["out"], seconds=seconds)
    print_block(output, "    ", max_lines=24)
    print(f"\n  Log completo: {game['out'] / 'runtime.log'}")
    pause()


def xenia_test(xex: Path, seconds: int = 12) -> dict:
    xex = Path(xex).resolve()
    if not XENIA_EXE.exists():
        raise FileNotFoundError(f"Xenia Canary nao encontrado em {XENIA_EXE}")
    log_path = xex.with_suffix(xex.suffix + ".xenia.log")
    # redireciona para arquivo (nao pipe): o Xenia escreve muito no stdout e
    # travaria se o buffer do pipe enchesse enquanto esperamos.
    with open(log_path, "wb") as logf:
        proc = subprocess.Popen([str(XENIA_EXE), str(xex)], cwd=str(XENIA_EXE.parent),
                                stdin=subprocess.DEVNULL, stdout=logf, stderr=subprocess.STDOUT)
        time.sleep(seconds)
        alive = proc.poll() is None
        if alive:
            proc.kill()
        try:
            proc.wait(timeout=5)
        except Exception:
            pass
    output = log_path.read_text(encoding="utf-8", errors="replace")
    interesting = [ln for ln in output.splitlines()
                   if re.match(r"^[iweK!]>", ln) and "unknown register" not in ln
                   and "CONFIG DUMP" not in ln]
    return {
        "xex": str(xex), "alive": alive, "exit_code": proc.returncode,
        "loaded": "Loading module" in output,
        "main_thread": "Main XThread" in output or "XThread::Execute" in output,
        "log": str(log_path), "tail": "\n".join(interesting[-12:]),
    }


def action_xenia(games: list[dict], default_xex: Path | None = None):
    default = default_xex or XSDK_SAMPLE
    raw = input(f"  Caminho do XEX [Enter = {default}]: ").strip().strip('"').strip("'")
    xex = Path(raw) if raw else default
    if not xex.exists():
        print(f"  XEX não encontrado: {xex}")
        pause(); return
    raw_s = input("  Segundos de teste [12]: ").strip()
    seconds = int(raw_s) if raw_s.isdigit() and int(raw_s) > 0 else 12
    print(f"  Abrindo Xenia Canary com {xex.name} por {seconds}s...")
    try:
        res = xenia_test(xex, seconds)
    except Exception as exc:  # noqa: BLE001
        print(f"  ERRO: {exc}")
        pause(); return
    print(f"\n  Módulo carregado : {'sim' if res['loaded'] else 'NÃO'}")
    print(f"  Thread principal : {'sim' if res['main_thread'] else 'NÃO'}")
    print(f"  Processo         : {'seguiu vivo até o fim do teste' if res['alive'] else 'terminou antes'}")
    print(f"  Log              : {res['log']}\n")
    print_block(res["tail"], "    ", max_lines=12)
    pause()


def open_in_xenia(xex: Path) -> Path:
    """Abre o XEX no Xenia e deixa a janela aberta. Devolve o caminho do log."""
    xex = Path(xex).resolve()
    if not XENIA_EXE.exists():
        raise FileNotFoundError(
            f"Xenia Canary não encontrado em {XENIA_EXE} "
            "(defina a variável XENIA_CANARY com o caminho do xenia_canary.exe)")
    log_path = xex.with_suffix(xex.suffix + ".xenia.log")
    # processo separado: o Xenia continua aberto mesmo fechando este terminal
    flags = (getattr(subprocess, "DETACHED_PROCESS", 0)
             | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0))
    with open(log_path, "wb") as logf:
        proc = subprocess.Popen([str(XENIA_EXE), str(xex)], cwd=str(XENIA_EXE.parent),
                                stdin=subprocess.DEVNULL, stdout=logf,
                                stderr=subprocess.STDOUT, creationflags=flags)
    time.sleep(3)
    if proc.poll() is not None:
        raise RuntimeError(f"o Xenia fechou logo ao abrir (código {proc.returncode}); veja {log_path}")
    return log_path


def play_game(slug: str, game: dict | None = None, build: bool = True) -> bool:
    """Recompila, gera o XEX e abre no Xenia. Sem o disco, abre o XEX já existente."""
    xex = OUTPUT_DIR / slug / "bin" / f"{slug}.xex"
    if game and game["platform"] == "ps2":
        print("  Este jogo é de PS2 e ainda não gera XEX. Selecione um jogo de PS1.")
        return False
    if build and game and game["elf"] and game["platform"] == "ps1":
        print("  [1/3] Recompilando R3000A → C++...")
        res = engine_router.recompile_ps1(game["elf"], game["out"])
        if not res.get("valid") or not res.get("compile_ok"):
            print(paint(f"  ✘ Recompilação falhou: {res.get('error') or res.get('compile_output', '')}", Col.RED))
            return False
        print("  [2/3] Gerando o XEX com o xsdk...")
        ok, output, built = engine_router.build_xex_ps1(game["elf"], game["out"], slug)
        print_block(output, "    ", max_lines=14)
        if not ok:
            print(paint("  ✘ Falhou ao gerar o XEX.", Col.RED))
            return False
        xex = Path(built)
    elif not xex.exists():
        print("  Falta a imagem do jogo para gerar o XEX.")
        prof = (game or {}).get("profile") or {}
        img = prof.get("image") or "image/<imagem do jogo>.iso"
        print(f"  Coloque o disco em games/{slug}/{img}")
        print("  ou use [2] Adicionar jogo e aponte para o .iso/.cue/.zip dele.")
        return False
    elif build:
        print(paint("  Disco do jogo não encontrado: abrindo o XEX já gerado (pode estar desatualizado).", Col.YELLOW))
    print(f"  [3/3] Abrindo {xex.name} no Xenia Canary...")
    try:
        log_path = open_in_xenia(xex)
    except (OSError, RuntimeError) as exc:
        print(paint(f"  ✘ {exc}", Col.RED))
        return False
    print(paint("  ✔ Xenia aberto.", Col.GREEN))
    print(f"    Log: {log_path}")
    print("    Aviso: o PS1 ainda não tem GPU emulada, então a tela do jogo não aparece.")
    return True


def action_ghidra(game: dict):
    if game["kind"] != "ps2-elf":
        print("  Ghidra R5900 espera um ELF de PS2 (este jogo é PS1 ou não tem executável).")
        pause(); return
    out_csv = game["out"] / "functions.csv"
    print("  Rodando Ghidra headless (analyzeHeadless + DumpInfo.java).")
    print("  A primeira análise de um ELF pode levar alguns minutos...")
    ok, output = ghidra_export.export_functions(game["elf"], game["slug"], out_csv)
    print_block(output, "    ", max_lines=14)
    if ok:
        print(paint(f"\n  ✔ Funções exportadas: {out_csv}", Col.GREEN))
    else:
        print(paint("  ✘ Exportação falhou.", Col.RED))
    pause()


def run_ps2(game: dict) -> bool:
    """Faz só as etapas que faltam (analisar, recompilar, compilar) e roda no PC."""
    slug, out = game["slug"], game["out"]
    out.mkdir(parents=True, exist_ok=True)

    def fail(step: str, output: str) -> bool:
        print_block(output, "    ", max_lines=14)
        print(paint(f"  ✘ Parou em: {step}", Col.RED))
        return False

    analysis = parse_analyzer_log(out / "analyzer.log")
    if not (out / "config.toml").exists() or not analysis or analysis["failed"]:
        print("  [1/4] Analisando...")
        ok, output = ps2recomp.analyze(slug, game["elf"], out)
        if not ok:
            return fail("análise", output)
    if not parse_recomp_log(out / "recomp.log"):
        print("  [2/4] Recompilando...")
        ok, output = ps2recomp.recompile(slug, out)
        if not ok:
            return fail("recompilação", output)
    if not game["runtime_bin"]:
        print("  [3/4] Compilando o runtime (pode levar vários minutos)...")
        ok, output = ps2recomp.build_runtime(slug, out)
        if not ok:
            return fail("compilação do runtime", output)
    print("  [4/4] Rodando no PC por 20 s...")
    rc, output = ps2recomp.run_runner(slug, game["elf"], out, seconds=20)
    print_block(output, "    ", max_lines=24)
    print(f"  Log: {out / 'runtime.log'}")
    return True


_PROG_STATE = {"phase": None, "last_det": None, "start": 0.0, "spin": 0}
SPINNER = ("|", "/", "-", "\\")


def _fmt_eta(seconds: int) -> str:
    seconds = max(0, int(seconds))
    if seconds < 60:
        return f"{seconds}s"
    m, s = divmod(seconds, 60)
    if m < 60:
        return f"{m:02d}:{s:02d}"
    h, m = divmod(m, 60)
    return f"{h}h{m:02d}m"


def show_progress(phase: str, pct: int, detail: str = ""):
    """Mostra progresso com spinner, % e ETA, rolando para baixo a cada arquivo editado."""
    pct = max(0, min(100, int(pct)))
    now = time.monotonic()
    if _PROG_STATE["phase"] != phase:
        if _PROG_STATE["last_det"] is not None:
            sys.stdout.write("\n")
        _PROG_STATE["phase"] = phase
        _PROG_STATE["last_det"] = None
        _PROG_STATE["start"] = now
        _PROG_STATE["spin"] = 0

    _PROG_STATE["spin"] = (_PROG_STATE["spin"] + 1) % len(SPINNER)
    spin_ch = paint("✔", Col.GREEN) if pct >= 100 else paint(SPINNER[_PROG_STATE["spin"]], Col.CYAN + Col.BOLD)

    elapsed = now - _PROG_STATE["start"]
    if pct >= 100:
        eta_txt = f"({_fmt_eta(int(round(elapsed)))})"
    elif pct >= 5 and elapsed >= 1.0:
        rem = int(round(elapsed * (100 - pct) / pct))
        eta_txt = f"~{_fmt_eta(rem)}"
    else:
        eta_txt = "~..."

    clean_det = " ".join(detail.replace("\r", " ").replace("\n", " ").split())
    width = 16
    filled = (width * pct) // 100
    bar = paint("█" * filled, Col.GREEN) + paint("░" * (width - filled), Col.GRAY)
    max_w = max(72, terminal_width() - 4)
    prefix = f"  {spin_ch} {phase:<19} [{bar}] {pct:3d}% {eta_txt:<7} "
    avail = max(12, max_w - vlen(prefix))
    clr = "\033[K" if COLOR else ""
    line = prefix + trunc(clean_det, avail) + clr

    # Se mudou o arquivo/detalhe, confirma a linha anterior (\n) e rola para baixo
    if _PROG_STATE["last_det"] is not None and clean_det != _PROG_STATE["last_det"]:
        sys.stdout.write("\n")
    elif _PROG_STATE["last_det"] is not None:
        sys.stdout.write("\r")

    sys.stdout.write(line)
    if pct >= 100:
        sys.stdout.write("\n")
        _PROG_STATE["phase"] = None
        _PROG_STATE["last_det"] = None
    else:
        _PROG_STATE["last_det"] = clean_det
    sys.stdout.flush()


def _ensure_extracted(game: dict) -> dict:
    """Se o jogo ainda for uma imagem solta/não extraída, move/importa mostrando progresso."""
    if game.get("elf"):
        return game
    src = game.get("source_file")
    if not src or not Path(src).exists():
        return game
    src = Path(src)
    slug = game["slug"]
    img_dir = GAMES_DIR / slug / "image"
    disc_dir = GAMES_DIR / slug / "disc"
    img_dir.mkdir(parents=True, exist_ok=True)
    if src.parent.resolve() == GAMES_DIR.resolve():
        dst = img_dir / src.name
        if not dst.exists():
            shutil.move(str(src), str(dst))
        src = dst

    import contextlib, io, threading
    err: list[BaseException] = []

    def _worker():
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                import_game(src, slug)
        except BaseException as exc:
            err.append(exc)

    t = threading.Thread(target=_worker, daemon=True)
    t.start()
    tick = 0
    while t.is_alive():
        cnt = 0
        latest = ""
        if disc_dir.is_dir():
            files = [p for p in disc_dir.rglob("*") if p.is_file()]
            cnt = len(files)
            if files:
                latest = max(files, key=lambda p: p.stat().st_mtime).name
        pct = min(45, 10 + (tick % 35)) if cnt == 0 else min(48, 15 + min(33, cnt // 4))
        msg = f"extraindo {cnt} arqs" + (f" ({latest})" if latest else f" ({src.name})...")
        show_progress("Engenharia reversa", pct, msg)
        tick += 1
        t.join(0.25)
    if err:
        raise err[0]
    refreshed = discover_games()
    return next((g for g in refreshed if g["slug"] == slug), game)


def action_play(game: dict):
    try:
        _action_play_inner(game)
    except KeyboardInterrupt:
        _PROG_STATE["last_det"] = None
        _PROG_STATE["phase"] = None
        print("\n" + paint("  ⚠ Processo cancelado. Na próxima execução ele continua de onde parou.", Col.YELLOW))
        pause()


def prepare_x360_code(game: dict, engine: str) -> Path:
    """Etapa 3: prepara a pasta 3. XBOX360_CODE/<slug>/ com o codigo adaptado para Xbox 360."""
    slug = game["slug"]
    x360_game_dir = X360_DIR / slug
    x360_game_dir.mkdir(parents=True, exist_ok=True)
    if engine == "ps1":
        recomp_dir = game["out"] / "recomp"
        if recomp_dir.is_dir():
            for pat in ("ps1_funcs_*.cpp", "ps1_dispatch.cpp", "ps1_recomp_runtime.h", "ps1_gte.h"):
                for f in sorted(recomp_dir.glob(pat)):
                    dst = x360_game_dir / f.name
                    if not dst.exists() or dst.read_bytes() != f.read_bytes():
                        shutil.copy2(f, dst)
        runner_src = SRC / "engine" / "ps1" / "runtime" / "ps1_x360_runner.cpp"
        if runner_src.exists():
            dst = x360_game_dir / runner_src.name
            if not dst.exists() or dst.read_bytes() != runner_src.read_bytes():
                shutil.copy2(runner_src, dst)
    elif engine == "ps2":
        cpp_src = game["out"] / "cpp"
        cpp_dst = x360_game_dir / "cpp"
        if cpp_src.is_dir():
            cpp_dst.mkdir(parents=True, exist_ok=True)
            for f in sorted(cpp_src.glob("*")):
                if f.is_file():
                    target = cpp_dst / f.name
                    if not target.exists() or target.read_bytes() != f.read_bytes():
                        shutil.copy2(f, target)
        (x360_game_dir / "CMakeLists.txt").write_text(
            f"# Projeto Xbox 360 (xsdk / PowerPC Xenon) para {game['name']}\n"
            f"# Etapa 3 (3. XBOX360_CODE) -> Etapa 4 (4. XEX_GAMES/{slug}.xex)\n"
            "cmake_minimum_required(VERSION 3.25)\n"
            f"project({slug}_x360 CXX)\n"
            "# Requer portar o ps2xRuntime (EE/GS/VU/SPU2/IOP) para PowerPC big-endian (xsdk).\n"
            "file(GLOB GAME_CPP \"cpp/*.cpp\")\n",
            encoding="utf-8",
        )
        (x360_game_dir / "README_XBOX360.txt").write_text(
            f"Jogo: {game['name']} ({slug})\n"
            "Fluxo:\n"
            "  1. PS2_GAMES           -> ISO/BIN original e arquivos extraidos\n"
            "  2. REVERSE_ENGINEERING -> ELF analisado e C++ MIPS R5900 recompilado\n"
            "  3. XBOX360_CODE        -> Codigo preparado para adaptar ao PowerPC/Xenon (xsdk)\n"
            "  4. XEX_GAMES           -> Binario final .xex compilado para Xenia / Xbox 360\n\n"
            "Status PS2: o C++ do jogo esta pronto em cpp/, mas o runtime ps2xRuntime\n"
            "(EE, GS, VU1, SPU2, IOP) ainda precisa ser portado para xsdk antes de gerar o .xex.\n",
            encoding="utf-8",
        )
    return x360_game_dir


def _action_play_inner(game: dict):
    if not game["elf"] and not game.get("source_file"):
        prof = game.get("profile") or {}
        img = prof.get("image") or "image/<imagem do jogo>.iso"
        print("  Falta a imagem deste jogo em 1. PS2_GAMES/.")
        print(f"  Coloque o disco em 1. PS2_GAMES/{game['slug']}/{img}")
        pause(); return

    # Etapa 1 -> 2: Engenharia reversa (1. PS2_GAMES -> 2. REVERSE_ENGINEERING)
    show_progress("Engenharia reversa", 10, "preparando imagem...")
    game = _ensure_extracted(game)
    if not game.get("elf"):
        show_progress("Engenharia reversa", 100, "executável não encontrado")
        print(paint("  ✘ Nenhum executável PS1/PS2 encontrado na imagem.", Col.RED))
        pause(); return

    show_progress("Engenharia reversa", 50, f"executável: {game['elf'].name}")
    engine = engine_router.classify_game(game)["engine"]
    game["out"].mkdir(parents=True, exist_ok=True)
    if engine == "ps1":
        show_progress("Engenharia reversa", 75, f"analisando {game['elf'].name} (R3000A)...")
        info = engine_router.analyze_ps1(game["elf"], game["out"])
        if not info.get("valid"):
            show_progress("Engenharia reversa", 100, "falhou")
            print(paint(f"  ✘ Falha na análise PS1: {info.get('error', '')}", Col.RED))
            pause(); return
        show_progress("Engenharia reversa", 100,
                      f"{info.get('functions_discovered', 0)} funções, {info.get('reachable_instructions', 0)} instruções")
    elif engine == "ps2":
        show_progress("Engenharia reversa", 60, f"analisando {game['elf'].name} (MIPS R5900)...")
        analysis = parse_analyzer_log(game["out"] / "analyzer.log")
        if not (game["out"] / "config.toml").exists() or not analysis or analysis["failed"]:
            def _on_an(n, _tot, detail):
                pct = min(95, 60 + min(35, n // 2))
                show_progress("Engenharia reversa", pct, detail or f"analisando ({n} linhas)...")
            ok, output = ps2recomp.analyze(game["slug"], game["elf"], game["out"], on_progress=_on_an)
            if not ok:
                show_progress("Engenharia reversa", 100, "falhou")
                print_block(output, "    ", max_lines=14)
                pause(); return
            analysis = parse_analyzer_log(game["out"] / "analyzer.log")
        stubs = analysis["stubs"] if analysis else 0
        show_progress("Engenharia reversa", 100, f"config.toml pronto ({stubs} stubs SCE)")
    else:
        show_progress("Engenharia reversa", 100, "formato desconhecido")
        print("  Este jogo não tem um executável PS1/PS2 reconhecido.")
        pause(); return

    # Etapa 2 -> 3 -> 4: Reescrita Xbox 360 (3. XBOX360_CODE) -> Compilação .XEX (4. XEX_GAMES)
    if engine == "ps1":
        def _on_ps1_recomp(done, tot, detail):
            pct = 5 + int(45 * done / max(1, tot))
            show_progress("Codigo Xbox 360", pct, detail)
        res = engine_router.recompile_ps1(game["elf"], game["out"], on_progress=_on_ps1_recomp)
        if not res.get("valid") or not res.get("compile_ok"):
            show_progress("Codigo Xbox 360", 100, "falhou")
            print(paint(f"  ✘ Recompilação falhou: {res.get('error') or res.get('compile_output', '')}", Col.RED))
            pause(); return

        x360_game_dir = prepare_x360_code(game, engine)
        show_progress("Codigo Xbox 360", 100, f"pronto em 3. XBOX360_CODE/{game['slug']}")

        def _on_ps1_xex(done, tot, detail):
            pct = 10 + int(80 * done / max(1, tot))
            show_progress("Compilando -> XEX", pct, f"XEX [{done}/{tot}] {detail}")
        show_progress("Compilando -> XEX", 10, "compilando 3. XBOX360_CODE -> 4. XEX_GAMES...")
        ok, output, built = engine_router.build_xex_ps1(
            game["elf"], game["out"], game["slug"], on_progress=_on_ps1_xex, x360_dir=x360_game_dir
        )
        if not ok:
            show_progress("Compilando -> XEX", 100, "falhou ao gerar XEX")
            print_block(output, "    ", max_lines=14)
            pause(); return
        XEX_DIR.mkdir(parents=True, exist_ok=True)
        final_xex = XEX_DIR / Path(built).name
        shutil.copy2(built, final_xex)
        show_progress("Compilando -> XEX", 95, f"abrindo {final_xex.name} no Xenia...")
        print(paint(f"  ✔ XEX gerado em 4. XEX_GAMES: {final_xex}", Col.GREEN))
        try:
            log_path = open_in_xenia(final_xex)
            show_progress("Compilando -> XEX", 100, f"Xenia aberto com {final_xex.name}")
            print(f"    Log: {log_path}")
        except (OSError, RuntimeError) as exc:
            show_progress("Compilando -> XEX", 100, "XEX gerado (erro ao abrir Xenia)")
            print(paint(f"  ✘ {exc}", Col.RED))
    elif engine == "ps2":
        if not parse_recomp_log(game["out"] / "recomp.log"):
            show_progress("Codigo Xbox 360", 5, "reescrevendo MIPS R5900 -> C++...")
            def _on_ps2_recomp(cnt, _tot, last):
                pct = min(70, 5 + min(65, cnt // 60))
                show_progress("Codigo Xbox 360", pct, f"{cnt} arquivos · {last}")
            ok, output = ps2recomp.recompile(game["slug"], game["out"], on_progress=_on_ps2_recomp)
            if not ok:
                show_progress("Codigo Xbox 360", 100, "falhou na recompilação")
                print_block(output, "    ", max_lines=14)
                pause(); return
        else:
            show_progress("Codigo Xbox 360", 70, "C++ já recompilado em 2. REVERSE_ENGINEERING")

        show_progress("Codigo Xbox 360", 85, f"preparando 3. XBOX360_CODE/{game['slug']}...")
        x360_game_dir = prepare_x360_code(game, engine)
        show_progress("Codigo Xbox 360", 100, f"fontes prontos em 3. XBOX360_CODE/{game['slug']}")

        if not game["runtime_bin"]:
            show_progress("Compilando -> XEX", 15, "compilando runtime PC (WSL)...")
            def _on_ps2_build(done, tot, detail):
                pct = 15 + int(70 * done / max(1, tot))
                show_progress("Compilando -> XEX", pct, f"[{done}/{tot}] {detail}")
            ok, output = ps2recomp.build_runtime(game["slug"], game["out"], on_progress=_on_ps2_build)
            if not ok:
                show_progress("Compilando -> XEX", 100, "falhou ao compilar runtime")
                print_block(output, "    ", max_lines=14)
                pause(); return
        show_progress("Compilando -> XEX", 88, "testando runtime no PC (20 s)...")
        rc, output = ps2recomp.run_runner(game["slug"], game["elf"], game["out"], seconds=20)
        print_block(output, "    ", max_lines=18)
        print(f"    Código X360: {x360_game_dir}")
        print(f"    Log PC:      {game['out'] / 'runtime.log'}")
        # XEX de diagnostico PS2 (runtime minimo, sem imagem/som/controle):
        # o PC reescreve (SIMDe + byteswap) e compila com xsdk, sem IA.
        if "downhill" in game["slug"]:
            show_progress("Compilando -> XEX", 90, "compilando objetos PowerPC (xsdk)...")
            def _on_x360_line(line):
                m = re.match(r"\[(\d+)/(\d+)\]\s*(.*)", line.strip())
                if m:
                    done, tot = int(m.group(1)), int(m.group(2))
                    show_progress("Compilando -> XEX", 90 + int(7 * done / max(1, tot)),
                                  f"PowerPC [{done}/{tot}] {m.group(3)}")
            script = x360_command()
            rc2, out2 = ps2recomp._bash(script, timeout=1800, on_line=_on_x360_line)
            diag_xex = XEX_DIR / "downhill_diagnostico.xex"
            if rc2 != 0 or not diag_xex.exists():
                show_progress("Compilando -> XEX", 100, "falhou ao gerar XEX de diagnostico")
                print_block(out2, "    ", max_lines=14)
            else:
                show_progress("Compilando -> XEX", 98, f"abrindo {diag_xex.name} no Xenia...")
                print(paint(f"  ✔ XEX de diagnostico em 4. XEX_GAMES: {diag_xex}", Col.GREEN))
                print("    Sem imagem/som/controle ainda; o log mostra ate onde executou. Back sai.")
                try:
                    log_path = open_in_xenia(diag_xex)
                    show_progress("Compilando -> XEX", 100, "Xenia aberto com XEX de diagnostico")
                    print(f"    Log: {log_path}")
                except (OSError, RuntimeError) as exc:
                    show_progress("Compilando -> XEX", 100, "XEX gerado (erro ao abrir Xenia)")
                    print(paint(f"  ✘ {exc}", Col.RED))
        else:
            show_progress("Compilando -> XEX", 100,
                          "testado no PC (XEX diagnostico PS2: so Downhill por enquanto)")
    pause()


def action_advanced(game: dict | None, games: list[dict], probe: dict):
    print(header("AVANÇADO"))
    for key, label in (("1", "Analisar"), ("2", "Recompilar"), ("3", "Compilar runtime PC"),
                       ("4", "Rodar no PC"), ("5", "Testar um XEX no Xenia"),
                       ("6", "Exportar funções (Ghidra)"), ("7", "Abrir pasta do jogo"),
                       ("8", "Ferramentas e licenças"), ("0", "Voltar")):
        print("  " + paint(f"[{key}]", Col.BOLD + Col.GREEN) + " " + label)
    choice = input("\n  ▸ Escolha: ").strip()
    if choice == "5":
        action_xenia(games)
    elif choice == "8":
        print(render_tools(probe))
        pause()
    elif choice in ("1", "2", "3", "4", "6", "7"):
        if not game:
            print("  Adicione um jogo primeiro.")
            pause()
        elif choice == "7":
            try:
                os.startfile(str(game["dir"]))  # type: ignore[attr-defined]
            except Exception:
                print(f"  pasta: {game['dir']}")
                pause()
        else:
            {"1": action_analyze, "2": action_recompile, "3": action_build_runtime,
             "4": action_run, "6": action_ghidra}[choice](game)


def interactive():
    global INTERACTIVE
    INTERACTIVE = True
    games = discover_games()
    active = next((i for i, g in enumerate(games) if g["platform"] == "ps2"), 0)
    probe = ps2recomp.probe()

    while True:
        clear_screen()
        print(render_dashboard(games, active, probe))
        try:
            choice = input("\n  " + paint("▸ Escolha o jogo: ", Col.BOLD + Col.GREEN)).strip()
            if choice == "0":
                return
            maybe_path = Path(choice.strip('"').strip("'"))
            if not choice.isdigit() and maybe_path.exists() and maybe_path.is_file():
                clear_screen()
                print(header(f"IMPORTAR & RECOMPILAR — {maybe_path.name}"))
                res = import_game(maybe_path, slugify(re.sub(r"[\(\[].*?[\)\]]", " ", maybe_path.stem) or maybe_path.stem))
                games = discover_games()
                game = next((g for g in games if g["slug"] == res["slug"]), None)
                if game:
                    action_play(game)
                continue
            if not choice.isdigit():
                continue
            idx = int(choice) - 1
            if not (0 <= idx < len(games)):
                continue
            game = games[idx]
            clear_screen()
            print(header(f"RECOMPILAR & XEX — {game['name']}"))
            action_play(game)
        except (EOFError, KeyboardInterrupt):
            print()
            return
        games = discover_games()
        if active >= len(games):
            active = 0


# --------------------------------------------------------------------------- #
# CLI
# --------------------------------------------------------------------------- #
def _strip_flags(argv):
    global COLOR
    seconds = None
    rest = []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--no-color":
            COLOR = False
        elif a == "--seconds" and i + 1 < len(argv):
            try:
                seconds = int(argv[i + 1])
            except ValueError:
                pass
            i += 1
        elif a.startswith("--seconds="):
            try:
                seconds = int(a.split("=", 1)[1])
            except ValueError:
                pass
        else:
            rest.append(a)
        i += 1
    return rest, seconds


# ---------------------------------------------------------------------------
# Testes e utilitarios embutidos (antes viviam em tests/ e tools/, removidas
# para deixar o minimo de pastas). Uso:
#   Recomp360.cmd test              roda os unittests embutidos
#   Recomp360.cmd tool <nome> [args]  roda um utilitario embutido
# Nomes: tests/test_disc_and_elf.py, tests/test_ps1_pipeline.py, tests/test_ps1_recompiler.py, tools/disasm_test.py, tools/recon_assets.py, tools/vag2wav.py, tools/wsl_build_bg.sh, tools/wsl_eerecomp_clone.sh, tools/wsl_status_check.sh
EMBEDDED_FILES = {
    'tests/test_disc_and_elf.py': '#!/usr/bin/env python3\n"""Testes automatizados com arquivos sinteticos (sem depender de jogos comerciais)."""\nfrom __future__ import annotations\n\nimport json\nimport struct\nimport sys\nimport tempfile\nimport unittest\nfrom pathlib import Path\n\nROOT = Path(__file__).resolve().parent.parent\nSRC = ROOT / "0. PROGRAMA" / "src"\nif str(ROOT) not in sys.path:\n    sys.path.insert(0, str(ROOT))\nif str(SRC) not in sys.path:\n    sys.path.insert(0, str(SRC))\n\nimport recomp360  # noqa: E402\nfrom core.iso_manager import ps2disc  # noqa: E402\nfrom core.elf_analyzer import elf_report  # noqa: E402\n\n\ndef build_synthetic_elf() -> bytes:\n    """Cria um ELF32 MIPS little-endian minimo com .text, .vutext e .DVP.overlay."""\n    # MIPS LE: addiu $sp, $sp, -16; syscall; jr $ra; nop\n    text_bytes = struct.pack("<IIII", 0x27BDFFF0, 0x0000000C, 0x03E00008, 0x00000000)\n    vutext_bytes = b"\\x00" * 16\n    overlay_bytes = b"\\x00" * 16\n    rodata_bytes = b"libcdvd\\x00"\n\n    shstr_items = [b"", b".text", b".vutext", b".DVP.overlay..0x0.1.0", b".DVP.ovlytab", b".rodata", b".shstrtab"]\n    shstrtab = b""\n    shstr_offs = []\n    for item in shstr_items:\n        shstr_offs.append(len(shstrtab))\n        shstrtab += item + b"\\x00"\n\n    ehdr_size = 52\n    phdr_size = 32\n    data_start = ehdr_size + phdr_size\n\n    text_off = data_start\n    vutext_off = text_off + len(text_bytes)\n    overlay_off = vutext_off + len(vutext_bytes)\n    rodata_off = overlay_off + len(overlay_bytes)\n    shstr_off = rodata_off + len(rodata_bytes)\n    shoff = (shstr_off + len(shstrtab) + 3) & ~3\n    pad_before_sh = shoff - (shstr_off + len(shstrtab))\n\n    e_ident = b"\\x7fELF\\x01\\x01\\x01" + b"\\x00" * 9\n    ehdr = e_ident + struct.pack(\n        "<HHIIIIIHHHHHH",\n        2,          # ET_EXEC\n        8,          # EM_MIPS\n        1,          # EV_CURRENT\n        0x00100000, # e_entry\n        ehdr_size,  # e_phoff\n        shoff,      # e_shoff\n        0x20924001, # e_flags\n        ehdr_size,\n        phdr_size,\n        1,          # e_phnum\n        40,         # e_shentsize\n        7,          # e_shnum\n        6,          # e_shstrndx\n    )\n    phdr = struct.pack(\n        "<IIIIIIII",\n        1,          # PT_LOAD\n        text_off,\n        0x00100000,\n        0x00100000,\n        len(text_bytes) + len(vutext_bytes),\n        len(text_bytes) + len(vutext_bytes),\n        7,\n        0x1000,\n    )\n\n    def shdr(name_off, stype, flags, addr, off, sz):\n        return struct.pack("<IIIIIIIIII", name_off, stype, flags, addr, off, sz, 0, 0, 4, 0)\n\n    sections = b"".join([\n        shdr(shstr_offs[0], 0, 0, 0, 0, 0),\n        shdr(shstr_offs[1], 1, 0x6, 0x00100000, text_off, len(text_bytes)),\n        shdr(shstr_offs[2], 1, 0x6, 0x00100010, vutext_off, len(vutext_bytes)),\n        shdr(shstr_offs[3], 1, 0x6, 0x00000000, overlay_off, len(overlay_bytes)),\n        shdr(shstr_offs[4], 1, 0x2, 0x00000000, overlay_off, 0),\n        shdr(shstr_offs[5], 1, 0x2, 0x00100020, rodata_off, len(rodata_bytes)),\n        shdr(shstr_offs[6], 3, 0x0, 0, shstr_off, len(shstrtab)),\n    ])\n    return (\n        ehdr + phdr + text_bytes + vutext_bytes + overlay_bytes\n        + rodata_bytes + shstrtab + (b"\\x00" * pad_before_sh) + sections\n    )\n\n\ndef _dir_record(name: bytes, lba: int, size: int, flags: int) -> bytes:\n    rec_len = 33 + len(name)\n    if rec_len % 2:\n        rec_len += 1\n    buf = bytearray(rec_len)\n    buf[0] = rec_len\n    struct.pack_into("<I", buf, 2, lba)\n    struct.pack_into(">I", buf, 6, lba)\n    struct.pack_into("<I", buf, 10, size)\n    struct.pack_into(">I", buf, 14, size)\n    buf[25] = flags\n    buf[32] = len(name)\n    buf[33:33 + len(name)] = name\n    return bytes(buf)\n\n\ndef build_synthetic_iso(elf_bytes: bytes) -> bytes:\n    """Cria uma imagem ISO 9660 minima com SYSTEM.CNF, ELF e LIBSD.IRX."""\n    sec_sz = 2048\n    cnf_bytes = b"BOOT2 = cdrom0:\\\\SCUS_999.01;1\\r\\nVER = 1.00\\r\\nVMODE = NTSC\\r\\n"\n    irx_bytes = b"IOP_IRX_DUMMY"\n\n    # Layout de setores:\n    # 0..15: area de sistema\n    # 16: PVD\n    # 17: Volume Descriptor Set Terminator\n    # 18: Diretorio raiz\n    # 19: SYSTEM.CNF\n    # 20: SCUS_999.01\n    # 21: LIBSD.IRX\n    total_sectors = 22\n    img = bytearray(total_sectors * sec_sz)\n\n    root_entries = b"".join([\n        _dir_record(b"\\x00", 18, sec_sz, 0x02),\n        _dir_record(b"\\x01", 18, sec_sz, 0x02),\n        _dir_record(b"SYSTEM.CNF;1", 19, len(cnf_bytes), 0x00),\n        _dir_record(b"SCUS_999.01;1", 20, len(elf_bytes), 0x00),\n        _dir_record(b"LIBSD.IRX;1", 21, len(irx_bytes), 0x00),\n    ])\n    img[18 * sec_sz:18 * sec_sz + len(root_entries)] = root_entries\n    img[19 * sec_sz:19 * sec_sz + len(cnf_bytes)] = cnf_bytes\n    img[20 * sec_sz:20 * sec_sz + len(elf_bytes)] = elf_bytes\n    img[21 * sec_sz:21 * sec_sz + len(irx_bytes)] = irx_bytes\n\n    pvd = bytearray(sec_sz)\n    pvd[0] = 1\n    pvd[1:6] = b"CD001"\n    pvd[6] = 1\n    pvd[8:40] = b"PLAYSTATION".ljust(32, b" ")\n    pvd[40:72] = b"TEST_PS2_DISC".ljust(32, b" ")\n    struct.pack_into("<I", pvd, 80, total_sectors)\n    struct.pack_into(">I", pvd, 84, total_sectors)\n    struct.pack_into("<H", pvd, 128, sec_sz)\n    struct.pack_into(">H", pvd, 130, sec_sz)\n    root_rec = _dir_record(b"\\x00", 18, sec_sz, 0x02)\n    pvd[156:156 + len(root_rec)] = root_rec\n    img[16 * sec_sz:17 * sec_sz] = pvd\n\n    term = bytearray(sec_sz)\n    term[0] = 255\n    term[1:6] = b"CD001"\n    term[6] = 1\n    img[17 * sec_sz:18 * sec_sz] = term\n    return bytes(img)\n\n\nclass TestDiscAndElf(unittest.TestCase):\n    def setUp(self):\n        self.tmp = tempfile.TemporaryDirectory()\n        self.root = Path(self.tmp.name)\n        self.elf_bytes = build_synthetic_elf()\n        self.iso_bytes = build_synthetic_iso(self.elf_bytes)\n\n    def tearDown(self):\n        self.tmp.cleanup()\n\n    def test_inspect_and_extract_synthetic_iso(self):\n        iso_path = self.root / "Test Game (USA).iso"\n        iso_path.write_bytes(self.iso_bytes)\n\n        meta = ps2disc.inspect_iso(iso_path)\n        self.assertTrue(meta["valid"])\n        self.assertTrue(meta["size_ok"])\n        self.assertEqual(meta["volume_id"], "TEST_PS2_DISC")\n        self.assertEqual(meta["system_id"], "PLAYSTATION")\n\n        disc_dir = self.root / "disc"\n        stats = ps2disc.extract_iso(iso_path, disc_dir)\n        self.assertEqual(stats["files"], 3)\n\n        info = ps2disc.inspect_disc(disc_dir, iso_path)\n        self.assertEqual(info["game_id"], "SCUS-99901")\n        self.assertEqual(info["region"], "USA (NTSC-U)")\n        self.assertEqual(info["scan"]["main_elf"], "SCUS_999.01")\n        self.assertEqual(info["scan"]["main_kind"], "ps2-elf")\n        self.assertEqual(info["scan"]["irx_modules"], ["LIBSD.IRX"])\n\n    def test_invalid_iso_rejected(self):\n        bad = self.root / "bad.iso"\n        bad.write_bytes(b"not an iso")\n        meta = ps2disc.inspect_iso(bad)\n        self.assertFalse(meta["valid"])\n\n    def test_elf_report_detects_overlays_vu_and_instructions(self):\n        elf_path = self.root / "SCUS_999.01"\n        elf_path.write_bytes(self.elf_bytes)\n\n        info = elf_report.analyze_elf(elf_path)\n        self.assertNotIn("error", info)\n        self.assertEqual(info["overlays"]["count"], 1)\n        self.assertEqual(info["overlays"]["total_bytes"], 16)\n        self.assertIn(".DVP.ovlytab", info["overlays"]["tables"])\n        self.assertEqual(info["vu"]["total_bytes"], 16)\n        self.assertEqual(info["vu"]["sections"][0]["name"], ".vutext")\n        self.assertTrue(any("libcdvd" in h for h in info["sdk_hints"]))\n        if info["have_capstone"]:\n            self.assertEqual(info["insn"]["syscalls"], 1)\n            self.assertEqual(info["insn"]["jr"], 1)\n\n        text = elf_report.format_report(info)\n        self.assertIn("overlays DVP: 1 secoes", text)\n        self.assertIn(".vutext", text)\n\n    def test_import_game_iso_and_direct_elf(self):\n        orig_games, orig_prof, orig_out = (\n            recomp360.GAMES_DIR, recomp360.PROFILES_DIR, recomp360.OUTPUT_DIR\n        )\n        try:\n            recomp360.GAMES_DIR = self.root / "games"\n            recomp360.PROFILES_DIR = self.root / "profiles"\n            recomp360.OUTPUT_DIR = self.root / "output"\n\n            iso_src = self.root / "Test Game (USA).iso"\n            iso_src.write_bytes(self.iso_bytes)\n            res_iso = recomp360.import_game(iso_src, "test_iso")\n            self.assertEqual(res_iso["platform"], "ps2")\n            self.assertEqual(res_iso["game_id"], "SCUS-99901")\n            self.assertEqual(res_iso["region"], "USA (NTSC-U)")\n            self.assertEqual(res_iso["irx_count"], 1)\n            disc_json = recomp360.OUTPUT_DIR / "test_iso" / "disc_info.json"\n            self.assertTrue(disc_json.exists())\n            parsed_json = json.loads(disc_json.read_text(encoding="utf-8"))\n            self.assertEqual(parsed_json["game_id"], "SCUS-99901")\n\n            elf_src = self.root / "SCUS_999.01"\n            elf_src.write_bytes(self.elf_bytes)\n            res_elf = recomp360.import_game(elf_src, "test_elf")\n            self.assertIsNone(res_elf["image"])\n            self.assertEqual(res_elf["platform"], "ps2")\n            self.assertEqual(res_elf["game_id"], "SCUS-99901")\n            self.assertTrue((recomp360.GAMES_DIR / "test_elf" / "disc" / "SCUS_999.01").exists())\n        finally:\n            recomp360.GAMES_DIR, recomp360.PROFILES_DIR, recomp360.OUTPUT_DIR = (\n                orig_games, orig_prof, orig_out\n            )\n\n\nif __name__ == "__main__":\n    unittest.main()\n',
    'tests/test_ps1_pipeline.py': '#!/usr/bin/env python3\n"""Testes unitarios independentes para o pipeline PS1 (PS-X EXE, R3000A, CFG, Router)."""\nfrom __future__ import annotations\n\nimport struct\nimport sys\nimport tempfile\nimport unittest\nfrom pathlib import Path\n\nROOT = Path(__file__).resolve().parent.parent\nSRC = ROOT / "0. PROGRAMA" / "src"\nfor p in (ROOT, SRC):\n    if str(p) not in sys.path:\n        sys.path.insert(0, str(p))\n\nfrom engine import router as engine_router  # noqa: E402\nfrom engine.ps1.analyzer.cfg import analyze_ps1_executable  # noqa: E402\nfrom engine.ps1.executable.psx_exe import PSX_HEADER_SIZE, parse_psx_exe, to_kseg0  # noqa: E402\nfrom engine.ps1.mips_r3000a.decoder import decode_word  # noqa: E402\n\n\ndef build_synthetic_psx_exe(words: list[int], t_addr: int = 0x80010000, pc0: int = 0x80010000) -> bytes:\n    """Gera um PS-X EXE valido de 2048 + 4*N bytes."""\n    hdr = bytearray(PSX_HEADER_SIZE)\n    hdr[0:8] = b"PS-X EXE"\n    payload = b"".join(struct.pack("<I", w) for w in words)\n    struct.pack_into("<10I", hdr, 0x10, pc0, 0x80020000, t_addr, len(payload), 0, 0, 0, 0, 0x801FFFF0, 0)\n    marker = b"Sony Computer Entertainment Inc. for North America area"\n    hdr[0x4C:0x4C + len(marker)] = marker\n    return bytes(hdr) + payload\n\n\nclass TestPS1Pipeline(unittest.TestCase):\n    def test_psx_exe_header_parsing(self):\n        with tempfile.TemporaryDirectory() as tmp:\n            exe = Path(tmp) / "SLUS_000.01"\n            exe.write_bytes(build_synthetic_psx_exe([0x00000000], t_addr=0x00010000, pc0=0x00010000))\n            info = parse_psx_exe(exe)\n            self.assertTrue(info["valid"])\n            self.assertEqual(info["pc0_kseg0"], 0x80010000)\n            self.assertEqual(info["t_addr_kseg0"], 0x80010000)\n            self.assertEqual(info["t_size"], 4)\n            self.assertEqual(info["s_addr"], 0x801FFFF0)\n            self.assertIn("North America", info["marker"])\n\n    def test_r3000a_decoder_instructions_and_delays(self):\n        # addiu $sp, $sp, -16\n        i_addiu = decode_word(0x27BDFFF0, 0x80010000)\n        self.assertEqual(i_addiu.mnemonic, "addiu")\n        self.assertFalse(i_addiu.has_delay_slot)\n\n        # lw $v0, 4($sp) -> delayed load!\n        i_lw = decode_word(0x8FA20004, 0x80010004)\n        self.assertEqual(i_lw.mnemonic, "lw")\n        self.assertTrue(i_lw.is_load_delay)\n\n        # beq $v0, $zero, +8 -> target = 0x80010008 + 4 + 8 = 0x80010014\n        i_beq = decode_word(0x10400002, 0x80010008)\n        self.assertEqual(i_beq.mnemonic, "beq")\n        self.assertTrue(i_beq.has_delay_slot)\n        self.assertEqual(i_beq.branch_target, 0x80010014)\n\n        # jal 0x80010020 -> ((0x8001000C+4)&0xF0000000) | (0x00010020)\n        i_jal = decode_word(0x0C004008, 0x8001000C)\n        self.assertEqual(i_jal.mnemonic, "jal")\n        self.assertTrue(i_jal.is_call)\n        self.assertTrue(i_jal.has_delay_slot)\n        self.assertEqual(i_jal.branch_target, 0x80010020)\n\n        # jr $ra\n        i_jr = decode_word(0x03E00008, 0x80010010)\n        self.assertEqual(i_jr.mnemonic, "jr")\n        self.assertTrue(i_jr.has_delay_slot)\n        self.assertTrue(i_jr.is_unconditional_end)\n\n        # COP0: mfc0 $t0, $cop0_12  |  rfe\n        i_mfc0 = decode_word(0x40086000, 0x80010014)\n        self.assertEqual(i_mfc0.mnemonic, "mfc0")\n        self.assertTrue(i_mfc0.is_load_delay)\n        i_rfe = decode_word(0x42000010, 0x80010018)\n        self.assertEqual(i_rfe.mnemonic, "rfe")\n\n        # COP2 / GTE: lwc2, swc2, rtps (0x4A180001)\n        i_lwc2 = decode_word(0xC8800000, 0x8001001C)\n        self.assertEqual(i_lwc2.mnemonic, "lwc2")\n        self.assertTrue(i_lwc2.is_load_delay)\n        i_swc2 = decode_word(0xE8800000, 0x80010020)\n        self.assertEqual(i_swc2.mnemonic, "swc2")\n        i_rtps = decode_word(0x4A180001, 0x80010024)\n        self.assertEqual(i_rtps.mnemonic, "rtps")\n        self.assertTrue(i_rtps.supported)\n\n        # syscall\n        i_sys = decode_word(0x0000000C, 0x80010028)\n        self.assertEqual(i_sys.mnemonic, "syscall")\n\n    def test_cfg_separates_reachable_code_from_embedded_data(self):\n        # 0x80010000: jal 0x80010010\n        # 0x80010004: nop (delay slot)\n        # 0x80010008: jr $ra\n        # 0x8001000C: nop (delay slot)\n        # 0x80010010: rtps (funcao chamada por jal)\n        # 0x80010014: jr $ra\n        # 0x80010018: nop (delay slot)\n        # 0x8001001C: 0xDEADBEEF (dados embutidos inalcancaveis!)\n        words = [\n            0x0C004004,  # jal 0x80010010\n            0x00000000,  # nop\n            0x03E00008,  # jr $ra\n            0x00000000,  # nop\n            0x4A180001,  # rtps\n            0x03E00008,  # jr $ra\n            0x00000000,  # nop\n            0xDEADBEEF,  # data\n        ]\n        with tempfile.TemporaryDirectory() as tmp:\n            exe = Path(tmp) / "TEST.EXE"\n            exe.write_bytes(build_synthetic_psx_exe(words))\n            res = analyze_ps1_executable(exe)\n            self.assertTrue(res["valid"])\n            self.assertEqual(res["reachable_instructions"], 7)\n            self.assertEqual(res["unsupported_count"], 0)\n            self.assertEqual(res["functions_discovered"], 2)\n            self.assertEqual(res["stats"]["gte"], 1)\n            self.assertEqual(res["stats"]["delay_slots"], 3)\n\n    def test_engine_router_separates_ps1_and_ps2(self):\n        r1 = engine_router.classify_game({"kind": "ps1-exe", "platform": "ps1"})\n        r2 = engine_router.classify_game({"kind": "ps2-elf", "platform": "ps2"})\n        self.assertEqual(r1["engine"], "ps1")\n        self.assertEqual(r2["engine"], "ps2")\n        self.assertIn("analyze", r1["supported_stages"])\n        self.assertIn("recompile", r1["supported_stages"])\n        self.assertNotIn("xex", r1["supported_stages"])\n\n\nif __name__ == "__main__":\n    unittest.main()\n',
    'tests/test_ps1_recompiler.py': '#!/usr/bin/env python3\n"""Testes de equivalencia e compilacao C++20 do recompilador estatico PS1 (Fase 3)."""\nfrom __future__ import annotations\n\nimport sys\nimport tempfile\nimport unittest\nfrom pathlib import Path\n\nROOT = Path(__file__).resolve().parent.parent\nSRC = ROOT / "0. PROGRAMA" / "src"\nfor p in (ROOT, SRC):\n    if str(p) not in sys.path:\n        sys.path.insert(0, str(p))\n\nfrom engine.ps1.mips_r3000a.decoder import decode_word  # noqa: E402\nfrom engine.ps1.recompiler.emitter import GTE_HEADER_PATH, RUNTIME_HEADER_PATH, emit_function_cpp  # noqa: E402\nfrom integrations.ps2recomp import ps2recomp  # noqa: E402\n\n\ndef _decode_seq(words: list[int], base: int = 0x80010000):\n    return {base + 4 * i: decode_word(w, base + 4 * i) for i, w in enumerate(words)}\n\n\nclass TestPS1Recompiler(unittest.TestCase):\n    def test_deterministic_emission_and_unimplemented_reporting(self):\n        words = [\n            0x24040005,  # addiu $a0, $zero, 5\n            0x4A18001E,  # ncs (GTE ainda nao implementado no emitter)\n        ]\n        insns = _decode_seq(words)\n        c1, s1 = emit_function_cpp("fn_test", insns, 0x80010000)\n        c2, s2 = emit_function_cpp("fn_test", insns, 0x80010000)\n        self.assertEqual(c1, c2)\n        self.assertEqual(s1, s2)\n        self.assertEqual(s1["unimplemented"], {"ncs": 1})\n        self.assertIn("ps1_unimplemented", c1)\n\n    def test_compile_and_run_equivalence_suite(self):\n        # 1) ALU + mult/div + mfhi/mflo\n        #    $a0 = 7, $a1 = 3 -> mult ($lo=21, $hi=0), div ($lo=2, $hi=1)\n        alu_insns = _decode_seq([\n            0x24040007,  # addiu $a0, $zero, 7\n            0x24050003,  # addiu $a1, $zero, 3\n            0x00850018,  # mult $a0, $a1\n            0x00004012,  # mflo $t0 (21)\n            0x0085001A,  # div $a0, $a1\n            0x00004812,  # mflo $t1 (2)\n            0x00005010,  # mfhi $t2 (1)\n            0x03E00008,  # jr $ra\n            0x00000000,  # nop\n        ])\n        alu_cpp, _ = emit_function_cpp("fn_alu", alu_insns, 0x80010000)\n\n        # 2) Delayed load: $t0 inicial = 99; mem[0x80020000] = 42\n        #    lw $t0, 0($a0)\n        #    addu $t1, $t0, $zero   -> DEVE ler 99 (valor antigo!)\n        #    addu $t2, $t0, $zero   -> DEVE ler 42 (valor carregado!)\n        dl_insns = _decode_seq([\n            0x8C880000,  # lw $t0, 0($a0)\n            0x01004821,  # addu $t1, $t0, $zero\n            0x01005021,  # addu $t2, $t0, $zero\n            0x03E00008,  # jr $ra\n            0x00000000,  # nop\n        ])\n        dl_cpp, _ = emit_function_cpp("fn_delay_load", dl_insns, 0x80010000)\n\n        # 3) Delayed branch + loop: soma 1+2+3+4 = 10\n        #    0x80010000: addiu $v0, $zero, 0\n        #    0x80010004: addiu $t0, $zero, 4\n        #    0x80010008: addu  $v0, $v0, $t0\n        #    0x8001000C: bne   $t0, $zero, 0x80010008\n        #    0x80010010: addiu $t0, $t0, -1   (delay slot! avalia $t0!=0 antes de decrementar)\n        #    0x80010014: jr $ra\n        #    0x80010018: nop\n        loop_insns = _decode_seq([\n            0x24020000,  # addiu $v0, $zero, 0\n            0x24080004,  # addiu $t0, $zero, 4\n            0x00481021,  # addu $v0, $v0, $t0\n            0x1500FFFE,  # bne $t0, $zero, 0x80010008\n            0x2508FFFF,  # addiu $t0, $t0, -1\n            0x03E00008,  # jr $ra\n            0x00000000,  # nop\n        ])\n        loop_cpp, _ = emit_function_cpp("fn_loop", loop_insns, 0x80010000)\n\n        # 4) Unimplemented instruction halts cleanly\n        unimpl_insns = _decode_seq([0x4A18001E])  # ncs\n        unimpl_cpp, _ = emit_function_cpp("fn_unimpl", unimpl_insns, 0x80010000)\n\n        # 5) COP0 (mtc0/mfc0/rfe), LWL/LWR/SWL/SWR e GTE (mtc2/mfc2/nclip/sqr)\n        #    SXY0=(0,0), SXY1=(10,0), SXY2=(0,10) -> NCLIP = 10*10 - 0 = 100\n        cop_gte_insns = _decode_seq([\n            0x2408003C,  # addiu $t0, $zero, 0x3C (SR com bits de modo)\n            0x40886000,  # mtc0 $t0, $cop0_12\n            0x42000010,  # rfe -> SR = 0x3F (0x30 | (0x3C >> 2))\n            0x40096000,  # mfc0 $t1, $cop0_12 (load delay)\n            0x00000000,  # nop\n            0x48806000,  # mtc2 $zero, SXY0 (reg 12) = (0,0)\n            0x240A000A,  # addiu $t2, $zero, 10\n            0x488A6800,  # mtc2 $t2, SXY1 (reg 13) = (10,0)\n            0x3C0B000A,  # lui $t3, 10 -> (0, 10)\n            0x488B7000,  # mtc2 $t3, SXY2 (reg 14) = (0,10)\n            0x4A000006,  # nclip -> MAC0 (reg 24) = 100\n            0x480CC000,  # mfc2 $t4, MAC0 (reg 24, load delay)\n            0x00000000,  # nop\n            0xA8840003,  # swl $a0, 3($a0) -> grava 0x11223344 desalinhado\n            0xB8840000,  # swr $a0, 0($a0)\n            0x888D0003,  # lwl $t5, 3($a0)\n            0x988D0000,  # lwr $t5, 0($a0)\n            0x03E00008,  # jr $ra\n            0x00000000,  # nop\n        ])\n        cop_gte_cpp, _ = emit_function_cpp("fn_cop_gte", cop_gte_insns, 0x80010000)\n\n        # 6) Despacho indireto via jalr e jr (tail call)\n        callee_insns = _decode_seq([\n            0x2482000A,  # addiu $v0, $a0, 10\n            0x03E00008,  # jr $ra\n            0x00000000,  # nop\n        ], base=0x80011000)\n        callee_cpp, _ = emit_function_cpp("fn_callee", callee_insns, 0x80011000)\n\n        caller_insns = _decode_seq([\n            0x0080F809,  # jalr $ra, $a0 (chama 0x80011000)\n            0x24040005,  # addiu $a0, $zero, 5 (delay slot)\n            0x03E00008,  # jr $ra\n            0x00000000,  # nop\n        ], base=0x80012000)\n        caller_cpp, _ = emit_function_cpp("fn_caller", caller_insns, 0x80012000)\n\n        main_cpp = """\n#include <cassert>\n#include "ps1_recomp_runtime.h"\n\n""" + "\\n\\n".join([alu_cpp, dl_cpp, loop_cpp, unimpl_cpp, cop_gte_cpp, callee_cpp, caller_cpp]) + """\n\nstatic bool test_dispatch(PS1CpuState& cpu, PS1Memory& mem, uint32_t addr) {\n    if (addr == 0x80011000u) { fn_callee(cpu, mem); return true; }\n    return false;\n}\n\nint main() {\n    {\n        PS1CpuState cpu{}; PS1Memory mem{};\n        fn_alu(cpu, mem);\n        assert(!cpu.halted);\n        assert(cpu.r[8] == 21u);   // $t0 = 7*3\n        assert(cpu.r[9] == 2u);    // $t1 = 7/3\n        assert(cpu.r[10] == 1u);   // $t2 = 7%3\n    }\n    {\n        PS1CpuState cpu{}; PS1Memory mem{};\n        cpu.r[4] = 0x80020000u;    // $a0\n        cpu.r[8] = 99u;            // $t0 antigo\n        mem.write32(0x80020000u, 42u);\n        fn_delay_load(cpu, mem);\n        assert(cpu.r[9] == 99u);   // $t1 leu valor antigo durante load delay!\n        assert(cpu.r[10] == 42u);  // $t2 leu valor carregado\n    }\n    {\n        PS1CpuState cpu{}; PS1Memory mem{};\n        fn_loop(cpu, mem);\n        assert(cpu.r[2] == 10u);   // 4+3+2+1+0 = 10\n        assert(cpu.r[8] == 0xFFFFFFFFu); // delay slot rodou na ultima iteracao\n    }\n    {\n        PS1CpuState cpu{}; PS1Memory mem{};\n        fn_unimpl(cpu, mem);\n        assert(cpu.halted);\n        assert(cpu.unimplemented_pc == 0x80010000u);\n    }\n    {\n        PS1CpuState cpu{}; PS1Memory mem{};\n        cpu.r[4] = 0x80020001u; // $a0 desalinhado (+1)\n        fn_cop_gte(cpu, mem);\n        assert(cpu.r[9] == 0x3Fu);         // $t1 = SR apos rfe\n        assert(cpu.r[12] == 100u);         // $t4 = MAC0 de nclip\n        assert(cpu.r[13] == 0x80020001u);  // $t5 = swl/swr + lwl/lwr roundtrip!\n    }\n    {\n        PS1CpuState cpu{}; PS1Memory mem{};\n        cpu.dispatch = test_dispatch;\n        cpu.r[4] = 0x80011000u; // $a0 = endereco de fn_callee\n        fn_caller(cpu, mem);\n        assert(!cpu.halted);\n        assert(cpu.r[2] == 15u); // 5 (delay slot) + 10 (fn_callee via jalr)\n    }\n    return 0;\n}\n"""\n        with tempfile.TemporaryDirectory() as tmp:\n            tdir = Path(tmp)\n            (tdir / "ps1_gte.h").write_text(\n                GTE_HEADER_PATH.read_text(encoding="utf-8"), encoding="utf-8"\n            )\n            (tdir / "ps1_recomp_runtime.h").write_text(\n                RUNTIME_HEADER_PATH.read_text(encoding="utf-8"), encoding="utf-8"\n            )\n            cpp_p = tdir / "test_equiv.cpp"\n            cpp_p.write_text(main_cpp, encoding="utf-8")\n            bin_wsl = ps2recomp.to_wsl(tdir / "test_equiv")\n            cpp_wsl = ps2recomp.to_wsl(cpp_p)\n            rc, out = ps2recomp._bash(\n                f"g++ -std=c++20 -O2 -Wall -Wextra {ps2recomp.shq(cpp_wsl)} -o {ps2recomp.shq(bin_wsl)} && {ps2recomp.shq(bin_wsl)}"\n            )\n            self.assertEqual(rc, 0, f"Falha na compilacao/execucao C++:\\n{out}")\n\n\nif __name__ == "__main__":\n    unittest.main()\n',
    'tools/disasm_test.py': '#!/usr/bin/env python3\n"""Parte 2 (inicio): desmonta o entry point do ELF com capstone."""\nimport sys\nfrom capstone import Cs, CS_ARCH_MIPS, CS_MODE_MIPS32, CS_MODE_LITTLE_ENDIAN\n\nELF = r"C:\\Users\\hhhel.DESKTOP-3QIFGGI\\Documents\\Downhill Domination\\Downhill Domination (USA)\\Downhill Domination (USA)\\SCUS_971.77"\n# .text: addr 0x10a000, file off 0x1000, size 0x159bc0 ; entry 0x10a008\nTEXT_VA, TEXT_OFF, TEXT_SIZE = 0x10a000, 0x1000, 0x159bc0\nENTRY = 0x10a008\n\ndef main(n=90):\n    data = open(ELF, "rb").read()\n    md = Cs(CS_ARCH_MIPS, CS_MODE_MIPS32 | CS_MODE_LITTLE_ENDIAN)\n    md.detail = False\n    off = TEXT_OFF + (ENTRY - TEXT_VA)\n    for i, insn in enumerate(md.disasm(data[off:off + n * 4], ENTRY)):\n        print(f"0x{insn.address:08x}:  {insn.mnemonic:<8} {insn.op_str}")\n        if i >= n - 1:\n            break\n\nif __name__ == "__main__":\n    main(int(sys.argv[1]) if len(sys.argv) > 1 else 90)\n',
    'tools/recon_assets.py': '#!/usr/bin/env python3\n"""Parte 1: reconhecimento dos assets de Downhill Domination (USA).\nLista extensoes, exemplos, magic bytes mais comuns e tamanhos.\n"""\nimport os, collections, binascii, sys\n\nROOT = r"C:\\Users\\hhhel.DESKTOP-3QIFGGI\\Documents\\Downhill Domination\\Downhill Domination (USA)\\Downhill Domination (USA)"\n\ndef main():\n    by = collections.defaultdict(list)\n    for dp, dn, fn in os.walk(ROOT):\n        for f in fn:\n            p = os.path.join(dp, f)\n            ext = os.path.splitext(f)[1].lower() or "(none)"\n            by[ext].append(p)\n\n    for ext in sorted(by, key=lambda e: -len(by[e])):\n        fs = by[ext]\n        sizes = sorted(os.path.getsize(p) for p in fs)\n        print(f"\\n=== {ext}  n={len(fs)}  total={sum(sizes)/1048576:.1f} MB  min={sizes[0]}  max={sizes[-1]}")\n        print("   ex:", "; ".join(os.path.relpath(p, ROOT) for p in fs[:4]))\n        c = collections.Counter()\n        for p in fs:\n            try:\n                with open(p, "rb") as fh:\n                    b = fh.read(24)\n                c[b[:16]] += 1\n            except Exception:\n                pass\n        for b, n in c.most_common(4):\n            asc = "".join(chr(x) if 32 <= x < 127 else "." for x in b)\n            print(f"   {n:5d}x {binascii.hexlify(b).decode()}  |{asc}|")\n\nif __name__ == "__main__":\n    main()\n',
    'tools/vag2wav.py': '#!/usr/bin/env python3\n"""Converte arquivos .vag (PS2 VAG / PS-ADPCM) para .wav.\nUso: python vag2wav.py <entrada.vag> <saida.wav>\n"""\nimport struct, sys, wave\n\nK0 = [0, 60, 115, 98, 122]\nK1 = [0, 0, -52, -55, -60]\n\ndef decode_psadpcm(data, start, step=16):\n    """Decodifica frames de 16 bytes (PS-ADPCM) a partir de start."""\n    out = []\n    h1 = h2 = 0\n    n = len(data)\n    for off in range(start, n - 15, 16):\n        frame = data[off:off + 16]\n        pred = frame[0] & 0x0F\n        shift = frame[0] >> 4\n        flags = frame[1]\n        if flags == 7:  # fim da stream\n            break\n        if pred > 4:\n            pred = 4\n        f0, f1 = K0[pred], K1[pred]\n        for i in range(2, 16):\n            b = frame[i]\n            for nib in (b & 0x0F, b >> 4):\n                if nib >= 8:\n                    nib -= 16\n                sample = nib << 12\n                if shift <= 12:\n                    sample >>= shift\n                else:\n                    sample <<= (shift - 12)\n                s = sample + ((h1 * f0 + h2 * f1 + 32) >> 6)\n                if s > 32767:\n                    s = 32767\n                elif s < -32768:\n                    s = -32768\n                h2 = h1\n                h1 = s\n                out.append(s)\n    return out\n\ndef convert(src, dst, verbose=True):\n    data = open(src, "rb").read()\n    if data[:4] != b"VAGp":\n        raise SystemExit(f"{src}: nao e VAG (magic={data[:4]!r})")\n    version = struct.unpack_from("<I", data, 4)[0]\n    data_size = struct.unpack_from("<I", data, 12)[0]\n    sample_rate = struct.unpack_from("<I", data, 16)[0]\n    # header tipico: 0x30 (PS2) ou 0x40 (PS1). Se data_size + hdr == len, usa.\n    hdr = 0x30\n    if 0x40 + data_size == len(data) and 0x30 + data_size != len(data):\n        hdr = 0x40\n    elif 0x30 + data_size != len(data) and 0x40 + data_size != len(data):\n        # heuristica: procura primeira frame plausivel\n        hdr = 0x30\n    pcm = decode_psadpcm(data, hdr)\n    if sample_rate <= 0 or sample_rate > 192000:\n        sample_rate = 44100\n    with wave.open(dst, "wb") as w:\n        w.setnchannels(1)\n        w.setsampwidth(2)\n        w.setframerate(sample_rate)\n        w.writeframes(struct.pack(f"<{len(pcm)}h", *pcm))\n    if verbose:\n        print(f"ok: {src} -> {dst}  version={version} rate={sample_rate} hdr=0x{hdr:x} samples={len(pcm)} ({len(pcm)/sample_rate:.2f}s)")\n    return sample_rate, len(pcm)\n\nif __name__ == "__main__":\n    if len(sys.argv) != 3:\n        print(__doc__); sys.exit(1)\n    convert(sys.argv[1], sys.argv[2])\n',
    'tools/wsl_build_bg.sh': "#!/bin/bash\n# Relanca o link do runtime PC em background no WSL (setsid: sobrevive ao fim do wsl.exe).\ncd /root/PS2Recomp || exit 1\nsetsid bash -c 'cd /root/PS2Recomp && cmake --build build_runtime -j 6 > /root/runtime_build2.log 2>&1; echo EXIT=$? >> /root/runtime_build2.log' < /dev/null > /dev/null 2>&1 &\nsleep 2\nls -la /root/runtime_build2.log 2>&1\npgrep -c ninja\n",
    'tools/wsl_eerecomp_clone.sh': '#!/bin/bash\n# Auditoria do EERecomp: clone raso em background (blobless) para ler licenca/README.\nrm -rf /root/eerecomp_audit /root/eerecomp_clone.log\nsetsid bash -c \'git clone --depth 1 --filter=blob:none https://github.com/PS2-Recomp-Tool/EERecomp /root/eerecomp_audit > /root/eerecomp_clone.log 2>&1; echo EXIT=$? >> /root/eerecomp_clone.log\' < /dev/null > /dev/null 2>&1 &\nsleep 1\necho "clone iniciado"\n',
    'tools/wsl_status_check.sh': '#!/bin/bash\necho "=== runtime build (log 2)"\ntail -4 /root/runtime_build2.log 2>/dev/null\necho "=== binario"\nls -la /root/PS2Recomp/build_runtime/ps2xRuntime/ps2EntryRunner 2>/dev/null || echo SEM_BINARIO\necho "procs: lto=$(pgrep -c lto1) cc1plus=$(pgrep -c cc1plus) ninja=$(pgrep -c ninja) c++=$(pgrep -c -f \'/usr/bin/c\\+\\+\')"\necho "=== eerecomp"\nls -la /root/eerecomp_audit 2>&1 | head -8\n',
}


def _run_embedded(name: str, argv: list[str]) -> int:
    """Executa um arquivo embutido como __main__, com __file__ na raiz do projeto."""
    src = EMBEDDED_FILES.get(name)
    if src is None:
        print(f"arquivo embutido nao encontrado: {name}")
        print("disponiveis: " + ", ".join(sorted(EMBEDDED_FILES)))
        return 2
    # Os testes importam 'recomp360': o CLI vive neste .cmd, entao o modulo
    # principal e registrado com esse nome.
    sys.modules.setdefault("recomp360", sys.modules["__main__"])
    fake_file = ROOT / name
    g = {"__name__": "__main__", "__file__": str(fake_file)}
    old_argv = sys.argv
    sys.argv = [str(fake_file)] + argv
    try:
        exec(compile(src, str(fake_file), "exec"), g)
    except SystemExit as e:
        return int(e.code or 0)
    finally:
        sys.argv = old_argv
    return 0


def run_embedded_tests() -> int:
    import unittest
    sys.modules.setdefault("recomp360", sys.modules["__main__"])
    suite = unittest.TestSuite()
    loader = unittest.TestLoader()
    for name in sorted(EMBEDDED_FILES):
        if not (name.startswith("tests/test_") and name.endswith(".py")):
            continue
        mod_name = name[:-3].replace("/", ".")
        mod = type(sys)(mod_name)
        mod.__file__ = str(ROOT / name)
        sys.modules[mod_name] = mod
        exec(compile(EMBEDDED_FILES[name], str(ROOT / name), "exec"), mod.__dict__)
        suite.addTests(loader.loadTestsFromModule(mod))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() else 1


def main(argv=None) -> int:
    global COLOR
    if hasattr(sys.stdout, "reconfigure"):
        try:
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass
    enable_ansi()
    args, seconds = _strip_flags(sys.argv[1:] if argv is None else argv)
    cmd = args[0].lower() if args else "ui"

    if cmd == "x360":
        return cmd_x360(args[1:])
    if cmd == "ui":
        interactive()
        return 0
    if cmd in ("--status", "status"):
        games = discover_games()
        probe = ps2recomp.probe()
        active = 0
        for i, g in enumerate(games):
            if g["platform"] == "ps2":
                active = i
                break
        print(render_dashboard(games, active, probe))
        return 0
    if cmd == "tools":
        print(render_tools(ps2recomp.probe()))
        return 0
    if cmd == "test":
        return run_embedded_tests()
    if cmd == "tool":
        if len(args) < 2:
            print("uso: Recomp360.cmd tool <nome> [args]")
            print("disponiveis: " + ", ".join(sorted(EMBEDDED_FILES)))
            return 2
        name = args[1]
        if "/" not in name:
            for cand in (f"tools/{name}", f"tools/{name}.py", f"tools/{name}.sh"):
                if cand in EMBEDDED_FILES:
                    name = cand
                    break
        if name.endswith(".sh"):
            print(EMBEDDED_FILES.get(name, "nao encontrado"))
            print("(script WSL embutido: rode o conteudo acima no WSL)")
            return 0
        return _run_embedded(name, args[2:])
    if cmd == "import":
        if len(args) < 2:
            print("uso: Recomp360.cmd import <arquivo.iso|.cue|.zip|elf> [slug]")
            return 2
        src = Path(args[1])
        slug = slugify(args[2]) if len(args) >= 3 else slugify(src.stem)
        res = import_game(src, slug)
        print(f"importado: {res['slug']}  arquivos={res['stats']['files']}  "
              f"executavel={res['elf'].name if res['elf'] else None}  tipo={res['kind']}  "
              f"plataforma={res['platform']}")
        return 0

    games = discover_games()
    if cmd in ("jogar", "play"):
        rest = [a for a in args[1:] if a != "--sem-build"]
        if not rest:
            print(f"uso: Recomp360.cmd {cmd} <slug> [--sem-build]")
            return 2
        game = next((g for g in games if g["slug"] == rest[0]), None)
        return 0 if play_game(rest[0], game, build="--sem-build" not in args) else 1
    if cmd in ("analyze", "recompile", "build-runtime", "build-xex", "run", "report", "ghidra"):
        if len(args) < 2:
            print(f"uso: Recomp360.cmd {cmd} <slug>")
            return 2
        game = find_game(games, args[1])
        if cmd == "report":
            print(print_report(game))
        elif cmd == "analyze":
            action_analyze(game)
        elif cmd == "recompile":
            action_recompile(game)
        elif cmd == "build-runtime":
            action_build_runtime(game)
        elif cmd == "build-xex":
            if engine_router.classify_game(game)["engine"] != "ps1":
                print("build-xex: por enquanto so PS1 (PS2 ainda sem runtime Xbox 360).")
                return 2
            print("  [Pipeline PS1] Compilando XEX com xsdk (PowerPC/Xenon)...")
            ok, output, xex = engine_router.build_xex_ps1(game["elf"], game["out"], game["slug"])
            print_block(output, "    ", max_lines=30)
            if ok:
                print(paint(f"\n  ✔ XEX pronto: {xex} ({xex.stat().st_size} bytes)", Col.GREEN))
                print(f"    Teste no Xenia: Recomp360.cmd xenia \"{xex}\"")
            else:
                print(paint("  ✘ Falhou ao gerar o XEX.", Col.RED))
                return 1
        elif cmd == "run":
            if engine_router.classify_game(game)["engine"] == "ps1":
                rc, output = engine_router.run_ps1_runner(game["elf"], game["out"], seconds=seconds or 10)
            else:
                rc, output = ps2recomp.run_runner(game["slug"], game["elf"], game["out"],
                                                   seconds=seconds or 20)
            print(output)
        elif cmd == "ghidra":
            ok, output = ghidra_export.export_functions(game["elf"], game["slug"],
                                                         game["out"] / "functions.csv")
            print(output)
            print("OK" if ok else "FALHOU")
            return 0 if ok else 1
        return 0
    if cmd == "xenia":
        xex = Path(args[1]) if len(args) >= 2 else XSDK_SAMPLE
        res = xenia_test(xex, seconds or 12)
        print(f"xex={res['xex']} carregado={res['loaded']} thread_principal={res['main_thread']} "
              f"vivo_ate_fim={res['alive']} log={res['log']}")
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
