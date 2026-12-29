#!/usr/bin/env python3
"""
ps2disc.py - leitor/extraidor de discos PS2 (ISO 9660 ou BIN/CUE MODE1/MODE2 2352).

Uso:
    python ps2disc.py <imagem.cue|imagem.bin|imagem.iso> <pasta_destino> [--iso saida.iso]

- Se a entrada for .cue, converte a trilha de dados para um .iso 2048 e extrai os arquivos.
- Se for .bin de uma trilha de dados (2352), converte e extrai.
- Se for .iso, extrai direto.

Sem dependencias externas (so biblioteca padrao). Pensado para discos PS2/CD-ROM.
"""
from __future__ import annotations

import argparse
import os
import re
import struct
import sys
from pathlib import Path

SECTOR_ISO = 2048
SYNC = b"\x00" + b"\xff" * 10 + b"\x00"


def parse_cue(cue_path: Path):
    """Retorna (bin_path, setor_bytes, offset_dados) da primeira trilha de dados."""
    text = cue_path.read_text(encoding="latin-1", errors="replace")
    current_file = None
    track_type = None
    for raw in text.splitlines():
        line = raw.strip()
        m = re.match(r'FILE\s+"(.+?)"\s+BINARY', line, re.I)
        if m:
            current_file = m.group(1)
            continue
        m = re.match(r"TRACK\s+\d+\s+(\S+)", line, re.I)
        if m:
            track_type = m.group(1).upper()
            if track_type.startswith("MODE"):
                break
    if not current_file or not track_type:
        raise ValueError("cue sem trilha de dados reconhecida")
    bin_path = (cue_path.parent / current_file).resolve()
    if track_type == "MODE2/2352" or track_type == "CDI/2336":
        return bin_path, 2352, 24
    if track_type == "MODE1/2352":
        return bin_path, 2352, 16
    if track_type in ("MODE1/2048", "MODE2/2048"):
        return bin_path, 2048, 0
    raise ValueError(f"tipo de trilha nao suportado: {track_type}")


def _looks_like_iso(path: Path) -> bool:
    with open(path, "rb") as f:
        f.seek(0x8001)
        return f.read(5) == b"CD001"


def bin_to_iso(bin_path: Path, sector_size: int, data_offset: int, iso_path: Path) -> int:
    """Converte trilha crua (2352) para ISO 2048. Retorna numero de setores."""
    iso_path.parent.mkdir(parents=True, exist_ok=True)
    count = 0
    with open(bin_path, "rb") as src, open(iso_path, "wb") as dst:
        if sector_size == 2048:
            while True:
                chunk = src.read(2048)
                if not chunk:
                    break
                if len(chunk) < 2048:
                    chunk = chunk + b"\x00" * (2048 - len(chunk))
                dst.write(chunk)
                count += 1
            return count
        while True:
            sec = src.read(sector_size)
            if len(sec) < sector_size:
                break
            if sec[:12] == SYNC:
                mode = sec[15]
                if mode == 1:
                    user = sec[16:16 + 2048]
                elif mode == 2:
                    submode = sec[18]
                    # Form 2 (0x20) tem 2324 bytes de dados; em trilhas ISO9660 ainda extraímos 2048 a partir de +24
                    user = sec[24:24 + (2048 if not (submode & 0x20) else 2048)]
                else:
                    user = sec[data_offset:data_offset + 2048]
            else:
                user = sec[data_offset:data_offset + 2048]
            if len(user) < 2048:
                user = user + b"\x00" * (2048 - len(user))
            dst.write(user)
            count += 1
    return count


def _read_dir(iso, extent: int, size: int):
    """Le um diretorio ISO9660 e retorna lista de (nome, lba, tamanho, flags)."""
    iso.seek(extent * SECTOR_ISO)
    data = iso.read(size)
    pos = 0
    out = []
    while pos < len(data):
        rec_len = data[pos]
        if rec_len == 0:
            # avanca para o proximo setor
            pos = (pos // SECTOR_ISO + 1) * SECTOR_ISO
            continue
        if pos + rec_len > len(data):
            break
        rec = data[pos:pos + rec_len]
        flags = rec[25]
        lba = struct.unpack_from("<I", rec, 2)[0]
        length = struct.unpack_from("<I", rec, 10)[0]
        name_len = rec[32]
        name_raw = rec[33:33 + name_len]
        pos += rec_len
        if name_raw in (b"\x00", b"\x01"):
            continue  # "." e ".."
        name = name_raw.decode("latin-1", errors="replace")
        name = re.sub(r";\d+$", "", name)
        if name.endswith("."):
            name = name[:-1]
        out.append((name, lba, length, flags))
    return out


def list_tree(iso_path: Path):
    """Retorna lista de diretorios e arquivos: (relpath, lba, tamanho, eh_dir)."""
    items = []
    with open(iso_path, "rb") as iso:
        iso.seek(16 * SECTOR_ISO)
        pvd = iso.read(SECTOR_ISO)
        if pvd[1:6] != b"CD001":
            raise ValueError("imagem ISO invalida (sem CD001 no setor 16)")
        root = pvd[156:156 + 34]
        root_lba = struct.unpack_from("<I", root, 2)[0]
        root_size = struct.unpack_from("<I", root, 10)[0]

        def walk(lba, size, prefix):
            for name, child_lba, child_size, flags in _read_dir(iso, lba, size):
                rel = f"{prefix}{name}"
                is_dir = bool(flags & 0x02)
                items.append((rel, child_lba, child_size, is_dir))
                if is_dir:
                    walk(child_lba, child_size, rel + "/")

        walk(root_lba, root_size, "")
    return items


def extract_iso(iso_path: Path, dest_dir: Path, skip_system_areas: bool = True) -> dict:
    """Extrai todos os arquivos do ISO para dest_dir. Retorna estatisticas."""
    dest_dir.mkdir(parents=True, exist_ok=True)
    stats = {"dirs": 0, "files": 0, "bytes": 0, "system_files_skipped": 0}
    items = list_tree(iso_path)
    with open(iso_path, "rb") as iso:
        for rel, lba, size, is_dir in items:
            # nomes ISO9660 sao maiusculos; PS2 usa minusculas nos diretorios.
            # Mantemos o nome como esta no ISO, exceto se houver variante
            # minuscula ja existente no destino.
            target = dest_dir / rel
            if is_dir:
                target.mkdir(parents=True, exist_ok=True)
                stats["dirs"] += 1
                continue
            if skip_system_areas and rel.upper() in ("SYSTEM.CNF",):
                pass  # extrai tambem (util para achar o ELF)
            target.parent.mkdir(parents=True, exist_ok=True)
            iso.seek(lba * SECTOR_ISO)
            remaining = size
            with open(target, "wb") as out:
                while remaining > 0:
                    chunk = iso.read(min(1024 * 1024, remaining))
                    if not chunk:
                        break
                    out.write(chunk)
                    remaining -= len(chunk)
            stats["files"] += 1
            stats["bytes"] += size
    return stats


def _real_case(base: Path, parts: list[str]) -> Path | None:
    """Resolve um caminho relativo respeitando o nome real no disco (case-exact)."""
    cur = base
    for part in parts:
        if not cur.is_dir():
            return None
        found = None
        for entry in cur.iterdir():
            if entry.name.lower() == part.lower():
                found = entry
                break
        if found is None:
            return None
        cur = found
    return cur


def find_ps2_elf(disc_dir: Path) -> Path | None:
    """Le SYSTEM.CNF e retorna o caminho do executavel principal; fallback por magia.

    Funciona para ELF de PS2 e tambem acha PS-X EXE de PS1 (para diagnostico).
    """
    cnf = None
    for entry in disc_dir.iterdir():
        if entry.name.lower() == "system.cnf":
            cnf = entry
            break
    if cnf is not None:
        text = cnf.read_text(encoding="latin-1", errors="replace")
        m = re.search(r"BOOT2?\s*=\s*([^\r\n]+)", text, re.I)
        if m:
            boot = m.group(1).strip().strip('"').replace("\\", "/")
            boot = re.sub(r";\d+$", "", boot).split(";")[0].strip()
            parts = [p for p in boot.split("/") if p and not p.endswith(":")]
            if parts:
                cand = _real_case(disc_dir, parts) or _real_case(disc_dir, [parts[-1]])
                if cand and cand.is_file():
                    return cand
                low = parts[-1].lower()
                for p in disc_dir.rglob("*"):
                    if p.is_file() and p.name.lower() == low:
                        return p
    # fallback: primeiro arquivo > 100 KB com magia ELF ou PS-X EXE
    for min_size in (100_000, 0):
        for p in sorted(disc_dir.rglob("*")):
            if p.is_file() and p.suffix.lower() != ".irx" and p.stat().st_size > min_size:
                try:
                    with open(p, "rb") as f:
                        head = f.read(8)
                    if head[:4] == b"\x7fELF" or head == b"PS-X EXE":
                        return p
                except OSError:
                    pass
    return None


def detect_kind(path: Path) -> str:
    """Retorna 'ps2-elf', 'ps1-exe' ou 'desconhecido'."""
    try:
        with open(path, "rb") as f:
            head = f.read(8)
    except OSError:
        return "desconhecido"
    if head[:4] == b"\x7fELF":
        return "ps2-elf"
    if head == b"PS-X EXE":
        return "ps1-exe"
    return "desconhecido"


_REGION_PREFIXES = {
    "SCUS": "USA (NTSC-U)",
    "SLUS": "USA (NTSC-U)",
    "SCES": "Europe (PAL)",
    "SLES": "Europe (PAL)",
    "SCED": "Europe (PAL)",
    "SLED": "Europe (PAL)",
    "SCPS": "Japan (NTSC-J)",
    "SLPS": "Japan (NTSC-J)",
    "SLPM": "Japan (NTSC-J)",
    "PAPX": "Japan (NTSC-J)",
    "SCKA": "Korea (NTSC-J)",
    "SLKA": "Korea (NTSC-J)",
    "SCAJ": "Asia (NTSC-J)",
    "SLAJ": "Asia (NTSC-J)",
}


def extract_game_id(name: str | None) -> str | None:
    """Extrai Game ID padrao (ex: SCUS_971.77 -> SCUS-97177) de um nome ou caminho."""
    if not name:
        return None
    m = re.search(r"([A-Z]{4})[_-](\d{3})\.?(\d{2})", name.upper())
    if not m:
        return None
    return f"{m.group(1)}-{m.group(2)}{m.group(3)}"


def infer_region(game_id: str | None, vmode: str | None = None) -> str:
    """Infere a regiao a partir do prefixo do Game ID e/ou VMODE do SYSTEM.CNF."""
    if game_id:
        prefix = game_id.split("-")[0].upper()
        if prefix in _REGION_PREFIXES:
            return _REGION_PREFIXES[prefix]
    if vmode:
        vm = vmode.strip().upper()
        if vm in ("NTSC", "PAL"):
            return vm
    return "desconhecida"


def inspect_iso(iso_path: Path) -> dict:
    """Valida uma imagem ISO 9660 e extrai metadados do Primary Volume Descriptor."""
    iso_path = Path(iso_path)
    if not iso_path.is_file():
        return {"valid": False, "error": f"arquivo nao encontrado: {iso_path}"}
    file_size = iso_path.stat().st_size
    min_size = 17 * SECTOR_ISO
    if file_size < min_size:
        return {
            "valid": False,
            "file_size": file_size,
            "error": f"arquivo muito pequeno ({file_size} bytes) para conter PVD ISO 9660",
        }
    with open(iso_path, "rb") as iso:
        iso.seek(16 * SECTOR_ISO)
        pvd = iso.read(SECTOR_ISO)
    if len(pvd) < SECTOR_ISO or pvd[0] != 1 or pvd[1:6] != b"CD001":
        return {
            "valid": False,
            "file_size": file_size,
            "error": "assinatura ISO 9660 (CD001) ausente no setor 16",
        }
    volume_space_size = struct.unpack_from("<I", pvd, 80)[0]
    logical_block_size = struct.unpack_from("<H", pvd, 128)[0] or SECTOR_ISO
    expected_size = volume_space_size * logical_block_size
    return {
        "valid": True,
        "file_size": file_size,
        "volume_space_size": volume_space_size,
        "logical_block_size": logical_block_size,
        "expected_size": expected_size,
        "size_ok": file_size >= expected_size if expected_size else True,
        "system_id": pvd[8:40].decode("latin-1", errors="replace").strip(),
        "volume_id": pvd[40:72].decode("latin-1", errors="replace").strip(),
        "publisher_id": pvd[318:446].decode("latin-1", errors="replace").strip(),
        "application_id": pvd[574:702].decode("latin-1", errors="replace").strip(),
    }


def parse_system_cnf(disc_dir: Path) -> dict:
    """Le e interpreta o SYSTEM.CNF de um disco extraido."""
    disc_dir = Path(disc_dir)
    if not disc_dir.is_dir():
        return {"found": False}
    cnf = None
    for entry in disc_dir.iterdir():
        if entry.is_file() and entry.name.lower() == "system.cnf":
            cnf = entry
            break
    if cnf is None:
        return {"found": False}
    text = cnf.read_text(encoding="latin-1", errors="replace")
    parsed: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or "=" not in line:
            continue
        k, v = line.split("=", 1)
        parsed[k.strip().upper()] = v.strip()
    boot_raw = parsed.get("BOOT2") or parsed.get("BOOT") or ""
    boot_clean = re.sub(r";\d+$", "", boot_raw.strip().strip('"')).split(";")[0].strip()
    boot_name = Path(boot_clean.replace("\\", "/")).name if boot_clean else None
    game_id = extract_game_id(boot_name)
    vmode = parsed.get("VMODE")
    return {
        "found": True,
        "path": str(cnf),
        "boot_mode": "BOOT2" if "BOOT2" in parsed else ("BOOT" if "BOOT" in parsed else None),
        "boot_raw": boot_raw,
        "boot_exe": boot_name,
        "ver": parsed.get("VER"),
        "vmode": vmode,
        "game_id": game_id,
        "region": infer_region(game_id, vmode),
        "raw": parsed,
    }


def scan_disc(disc_dir: Path) -> dict:
    """Varre o diretorio extraido em busca de executaveis, modulos IRX e imagens IOP."""
    disc_dir = Path(disc_dir)
    main_elf = find_ps2_elf(disc_dir) if disc_dir.is_dir() else None
    main_kind = detect_kind(main_elf) if main_elf else None
    executables: list[dict] = []
    irx_modules: list[str] = []
    iop_images: list[str] = []
    total_files = total_bytes = 0

    if disc_dir.is_dir():
        for p in sorted(disc_dir.rglob("*")):
            if not p.is_file():
                continue
            total_files += 1
            try:
                sz = p.stat().st_size
            except OSError:
                sz = 0
            total_bytes += sz
            rel = p.relative_to(disc_dir).as_posix()
            low = p.name.lower()
            if low.endswith(".irx"):
                irx_modules.append(rel)
            elif low.startswith("ioprp") and low.endswith(".img"):
                iop_images.append(rel)
            if sz >= 8:
                k = detect_kind(p)
                if k in ("ps2-elf", "ps1-exe"):
                    executables.append({"path": rel, "size": sz, "kind": k})

    return {
        "total_files": total_files,
        "total_bytes": total_bytes,
        "main_elf": main_elf.relative_to(disc_dir).as_posix() if main_elf else None,
        "main_kind": main_kind,
        "executables": executables,
        "irx_modules": irx_modules,
        "iop_images": iop_images,
    }


def inspect_disc(disc_dir: Path, iso_path: Path | None = None) -> dict:
    """Retorna diagnostico completo do disco (ISO PVD + SYSTEM.CNF + arquivos)."""
    res: dict = {
        "iso": inspect_iso(iso_path) if iso_path else None,
        "system_cnf": parse_system_cnf(disc_dir),
        "scan": scan_disc(disc_dir),
    }
    cnf = res["system_cnf"]
    scan = res["scan"]
    game_id = cnf.get("game_id") or extract_game_id(scan.get("main_elf"))
    res["game_id"] = game_id
    res["region"] = cnf.get("region") if cnf.get("found") else infer_region(game_id, None)
    return res


def convert_and_extract(image: Path, dest_dir: Path, iso_out: Path | None = None,
                        quiet: bool = False):
    """Converte (se preciso) e extrai a imagem. Retorna (iso_path, stats)."""
    image = Path(image).resolve()
    suffix = image.suffix.lower()
    if suffix == ".cue":
        bin_path, sector_size, data_offset = parse_cue(image)
        if iso_out is None:
            iso_out = dest_dir.parent / "image" / (image.stem + ".iso")
        if not quiet:
            print(f"[disc] cue -> trilha de dados: {bin_path.name} "
                  f"(setor {sector_size}, dados em +{data_offset})")
        n = bin_to_iso(bin_path, sector_size, data_offset, iso_out)
        if not quiet:
            print(f"[disc] ISO gerado: {iso_out} ({n} setores)")
        iso_path = iso_out
    elif suffix == ".bin":
        if _looks_like_iso(image):
            iso_path = image
        else:
            if iso_out is None:
                iso_out = dest_dir.parent / "image" / (image.stem + ".iso")
            n = bin_to_iso(image, 2352, 24, iso_out)
            if not quiet:
                print(f"[disc] ISO gerado: {iso_out} ({n} setores)")
            iso_path = iso_out
    elif suffix == ".iso":
        iso_path = image
    else:
        raise ValueError(f"formato nao suportado: {image.suffix}")
    stats = extract_iso(iso_path, dest_dir)
    return iso_path, stats


def main(argv=None):
    ap = argparse.ArgumentParser(description="Extrai discos PS2 (ISO ou BIN/CUE).")
    ap.add_argument("image", type=Path)
    ap.add_argument("dest", type=Path)
    ap.add_argument("--iso", type=Path, default=None, help="caminho do .iso intermediario")
    ap.add_argument("--list", action="store_true", help="apenas listar o conteudo")
    args = ap.parse_args(argv)

    if args.list:
        iso = args.image
        for rel, lba, size, is_dir in list_tree(iso):
            print(("D" if is_dir else "F"), f"{size:>10}", rel)
        return 0
    iso_path, stats = convert_and_extract(args.image, args.dest, args.iso)
    print(f"[disc] extraido para {args.dest}: {stats['files']} arquivos, "
          f"{stats['dirs']} pastas, {stats['bytes']} bytes")
    elf = find_ps2_elf(args.dest)
    print(f"[disc] ELF principal: {elf}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
