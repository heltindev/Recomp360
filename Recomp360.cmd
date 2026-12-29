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
            prog = ps2recomp.to_wsl(PROG_DIR)
            script = (f"python3 {ps2recomp.shq(prog + '/x360_build.py')} && "
                      f"python3 {ps2recomp.shq(prog + '/x360_xex.py')}")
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
