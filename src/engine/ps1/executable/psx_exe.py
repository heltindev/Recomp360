#!/usr/bin/env python3
"""
psx_exe.py - leitor e analisador de executaveis PS-X EXE (PlayStation 1).

Formato do cabecalho (2048 bytes / 0x800):
  0x00..0x07  Magic ("PS-X EXE")
  0x10        pc0 (entry point)
  0x14        gp0 (global pointer)
  0x18        t_addr (endereco de carga em RAM)
  0x1C        t_size (tamanho do payload em bytes)
  0x20..0x2F  d_addr, d_size, b_addr, b_size
  0x30..0x37  s_addr, s_size (stack)
  0x38..0x4B  SavedSP, SavedFP, SavedGP, SavedRA, SavedS0
  0x4C..      Marcador ASCII de regiao/licenca
"""
from __future__ import annotations

import json
import struct
from pathlib import Path

PSX_HEADER_SIZE = 0x800
PSX_MAGIC = b"PS-X EXE"


def to_kseg0(addr: int) -> int:
    """Normaliza um endereco de RAM PS1 (2 MB) para KSEG0 (0x80000000..0x801FFFFF)."""
    return 0x80000000 | (addr & 0x1FFFFFFF)


def to_phys(addr: int) -> int:
    """Converte um endereco PS1 (KUSEG/KSEG0/KSEG1) para deslocamento fisico."""
    return addr & 0x1FFFFFFF


def parse_psx_exe(path: Path) -> dict:
    """Analisa um arquivo PS-X EXE e retorna metadados estruturados."""
    path = Path(path)
    data = path.read_bytes()
    if len(data) < PSX_HEADER_SIZE:
        return {"valid": False, "path": str(path), "size": len(data),
                "error": f"arquivo menor que o cabecalho PS-X EXE ({len(data)} < {PSX_HEADER_SIZE})"}
    if data[:8] != PSX_MAGIC:
        return {"valid": False, "path": str(path), "size": len(data),
                "error": f"magic invalido: {data[:8]!r} (esperado {PSX_MAGIC!r})"}

    (
        pc0, gp0, t_addr, t_size,
        d_addr, d_size, b_addr, b_size,
        s_addr, s_size,
        saved_sp, saved_fp, saved_gp, saved_ra, saved_s0,
    ) = struct.unpack_from("<15I", data, 0x10)

    marker_raw = data[0x4C:0x400].split(b"\x00", 1)[0]
    marker = marker_raw.decode("latin-1", errors="replace").strip()

    payload_available = max(0, len(data) - PSX_HEADER_SIZE)
    payload_actual = min(t_size, payload_available)
    extra_bytes = max(0, payload_available - t_size)

    return {
        "valid": True,
        "path": str(path),
        "file_size": len(data),
        "header_size": PSX_HEADER_SIZE,
        "magic": PSX_MAGIC.decode("ascii"),
        "arch": "MIPS R3000A (MIPS I little-endian)",
        "pc0": pc0,
        "pc0_kseg0": to_kseg0(pc0),
        "gp0": gp0,
        "t_addr": t_addr,
        "t_addr_kseg0": to_kseg0(t_addr),
        "t_size": t_size,
        "t_end_kseg0": to_kseg0(t_addr) + payload_actual,
        "d_addr": d_addr,
        "d_size": d_size,
        "b_addr": b_addr,
        "b_size": b_size,
        "s_addr": s_addr,
        "s_size": s_size,
        "saved_regs": {
            "sp": saved_sp, "fp": saved_fp, "gp": saved_gp,
            "ra": saved_ra, "s0": saved_s0,
        },
        "marker": marker,
        "payload_bytes": payload_actual,
        "extra_bytes": extra_bytes,
        "truncated": payload_available < t_size,
        "ram_kb": 2048,
    }


def read_payload(path: Path, header: dict | None = None) -> bytes:
    """Retorna os bytes do segmento carregado do PS-X EXE."""
    info = header or parse_psx_exe(path)
    if not info.get("valid"):
        raise ValueError(info.get("error", "PS-X EXE invalido"))
    data = Path(path).read_bytes()
    return data[PSX_HEADER_SIZE:PSX_HEADER_SIZE + info["payload_bytes"]]


def format_psx_report(info: dict) -> str:
    """Formata um relatorio tecnico legivel do PS-X EXE."""
    if not info.get("valid"):
        return f"PS-X EXE: {info.get('path')}\nERRO: {info.get('error')}\n"
    lines = [
        f"PS-X EXE: {info['path']}",
        f"tamanho do arquivo: {info['file_size']:,} bytes".replace(",", "."),
        f"arquitetura: {info['arch']}",
        f"magic: {info['magic']}  (cabecalho: {info['header_size']} bytes)",
        f"marcador: {info['marker'] or '(vazio)'}",
        "",
        "== enderecos e segmentos ==",
        f"  entry (pc0):  0x{info['pc0']:08x}  (KSEG0: 0x{info['pc0_kseg0']:08x})",
        f"  carga (t_addr): 0x{info['t_addr']:08x}  (KSEG0: 0x{info['t_addr_kseg0']:08x} .. 0x{info['t_end_kseg0']:08x})",
        f"  tamanho (t_size): 0x{info['t_size']:x} ({info['t_size']:,} bytes)".replace(",", "."),
        f"  gp0:          0x{info['gp0']:08x}",
        f"  stack (s_addr): 0x{info['s_addr']:08x}  (s_size: 0x{info['s_size']:x})",
        f"  data (d_addr):  0x{info['d_addr']:08x}  (d_size: 0x{info['d_size']:x})",
        f"  bss  (b_addr):  0x{info['b_addr']:08x}  (b_size: 0x{info['b_size']:x})",
        f"  payload real: {info['payload_bytes']:,} bytes  extras: {info['extra_bytes']} bytes  truncado: {'sim' if info['truncated'] else 'nao'}".replace(",", "."),
    ]
    return "\n".join(lines)


def write_psx_reports(path: Path, out_dir: Path) -> dict:
    """Analisa o PS-X EXE e grava psx_exe_report.json e psx_exe_report.txt."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    info = parse_psx_exe(path)
    (out_dir / "psx_exe_report.json").write_text(
        json.dumps(info, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    (out_dir / "psx_exe_report.txt").write_text(
        format_psx_report(info) + "\n", encoding="utf-8"
    )
    return info
