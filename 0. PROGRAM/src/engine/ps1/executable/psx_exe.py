#!/usr/bin/env python3
"""
psx_exe.py - PS-X EXE executable reader and analyzer (PlayStation 1).

Header format (2048 bytes / 0x800):
  0x00..0x07  Magic ("PS-X EXE")
  0x10        pc0 (entry point)
  0x14        gp0 (global pointer)
  0x18        t_addr (RAM load address)
  0x1C        t_size (payload size in bytes)
  0x20..0x2F  d_addr, d_size, b_addr, b_size
  0x30..0x37  s_addr, s_size (stack)
  0x38..0x4B  SavedSP, SavedFP, SavedGP, SavedRA, SavedS0
  0x4C..      ASCII region/license marker
"""
from __future__ import annotations

import json
import struct
from pathlib import Path

PSX_HEADER_SIZE = 0x800
PSX_MAGIC = b"PS-X EXE"


def to_kseg0(addr: int) -> int:
    """Normalizes a PS1 RAM address (2 MB) to KSEG0 (0x80000000..0x801FFFFF)."""
    return 0x80000000 | (addr & 0x1FFFFFFF)


def to_phys(addr: int) -> int:
    """Converts a PS1 address (KUSEG/KSEG0/KSEG1) to a physical offset."""
    return addr & 0x1FFFFFFF


def parse_psx_exe(path: Path) -> dict:
    """Analyzes a PS-X EXE file and returns structured metadata."""
    path = Path(path)
    data = path.read_bytes()
    if len(data) < PSX_HEADER_SIZE:
        return {"valid": False, "path": str(path), "size": len(data),
                "error": f"file smaller than the PS-X EXE header ({len(data)} < {PSX_HEADER_SIZE})"}
    if data[:8] != PSX_MAGIC:
        return {"valid": False, "path": str(path), "size": len(data),
                "error": f"invalid magic: {data[:8]!r} (expected {PSX_MAGIC!r})"}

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
    """Returns the bytes of the loaded PS-X EXE segment."""
    info = header or parse_psx_exe(path)
    if not info.get("valid"):
        raise ValueError(info.get("error", "invalid PS-X EXE"))
    data = Path(path).read_bytes()
    return data[PSX_HEADER_SIZE:PSX_HEADER_SIZE + info["payload_bytes"]]


def format_psx_report(info: dict) -> str:
    """Formats a readable technical report of the PS-X EXE."""
    if not info.get("valid"):
        return f"PS-X EXE: {info.get('path')}\nERROR: {info.get('error')}\n"
    lines = [
        f"PS-X EXE: {info['path']}",
        f"file size: {info['file_size']:,} bytes".replace(",", "."),
        f"architecture: {info['arch']}",
        f"magic: {info['magic']}  (header: {info['header_size']} bytes)",
        f"marker: {info['marker'] or '(empty)'}",
        "",
        "== addresses and segments ==",
        f"  entry (pc0):  0x{info['pc0']:08x}  (KSEG0: 0x{info['pc0_kseg0']:08x})",
        f"  load (t_addr): 0x{info['t_addr']:08x}  (KSEG0: 0x{info['t_addr_kseg0']:08x} .. 0x{info['t_end_kseg0']:08x})",
        f"  size (t_size): 0x{info['t_size']:x} ({info['t_size']:,} bytes)".replace(",", "."),
        f"  gp0:          0x{info['gp0']:08x}",
        f"  stack (s_addr): 0x{info['s_addr']:08x}  (s_size: 0x{info['s_size']:x})",
        f"  data (d_addr):  0x{info['d_addr']:08x}  (d_size: 0x{info['d_size']:x})",
        f"  bss  (b_addr):  0x{info['b_addr']:08x}  (b_size: 0x{info['b_size']:x})",
        f"  actual payload: {info['payload_bytes']:,} bytes  extra: {info['extra_bytes']} bytes  truncated: {'yes' if info['truncated'] else 'no'}".replace(",", "."),
    ]
    return "\n".join(lines)


def write_psx_reports(path: Path, out_dir: Path) -> dict:
    """Analyzes the PS-X EXE and writes psx_exe_report.json and psx_exe_report.txt."""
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
