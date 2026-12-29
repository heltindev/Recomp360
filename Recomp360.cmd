@echo off
chcp 65001 >nul
cd /d "%~dp0"
set "PY=%LOCALAPPDATA%\Python\bin\python.exe"
if not exist "%PY%" set "PY=python"
"%PY%" -c "import sys; f=r'%~f0'; sys.argv=[f]+sys.argv[2:]; exec(compile(open(f,encoding='utf-8').read().split(chr(35)+'__PYTHON__',1)[1],f,'exec'),{'__file__':f,'__name__':'__main__'})" -- %*
if errorlevel 1 pause
exit /b %errorlevel%
#__PYTHON__
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Recomp360 - menu visual / CLI (PlayStation 2 -> C++ -> Xbox 360).

Uso:
    python recomp360.py                 abre o menu visual
    python recomp360.py --status        mostra o painel e sai
    python recomp360.py tools           lista ferramentas/ambiente
    python recomp360.py import <arq>    importa .iso/.cue/.zip ou ELF para games/<slug>/
    python recomp360.py analyze <slug>
    python recomp360.py recompile <slug>
    python recomp360.py build-runtime <slug>
    python recomp360.py build-xex <slug>   (PS1: gera output/<slug>/bin/<slug>.xex via xsdk)
    python recomp360.py run <slug> [--seconds N]
    python recomp360.py report <slug>
    python recomp360.py ghidra <slug>
    python recomp360.py xenia [arquivo.xex] [--seconds N]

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
SRC = ROOT / "src"
if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

from core.iso_manager import ps2disc            # noqa: E402
from core.elf_analyzer import elf_report        # noqa: E402
from engine import router as engine_router      # noqa: E402
from integrations.ps2recomp import ps2recomp    # noqa: E402
from integrations.ghidra import ghidra_export   # noqa: E402

GAMES_DIR = ROOT / "games"
PROFILES_DIR = ROOT / "profiles"
OUTPUT_DIR = ROOT / "output"
DOCS_DIR = ROOT / "docs"
DEPS_FILE = SRC / "external" / "dependencies.toml"
XSDK_SAMPLE = OUTPUT_DIR / "samples" / "hello.xex"
XENIA_DIR = Path(os.environ.get("TEMP", ".")) / "nuvio-decoder-smoke"
XENIA_EXE = Path(os.environ.get("XENIA_CANARY", XENIA_DIR / "xenia_canary.exe"))
PCSX2_EXE = Path(os.environ.get("PCSX2_EXE", r"C:\Users\hhhel.DESKTOP-3QIFGGI\tools\pcsx2\pcsx2-qt.exe"))

VERSION = "0.3.0"
COLOR = True

TIPS = [
    "Recompilação não é emulação: o código do jogo vira C++, mas o runtime precisa reproduzir GS, VU1, SPU2 e IOP.",
    "Cada jogo tem seu perfil em profiles/<slug>.toml — o núcleo não muda.",
    "A saída do recompilador é C++ literal e determinístico: o mesmo ELF sempre gera o mesmo resultado.",
    "Discos de PS1 usam PS-X EXE (R3000A). O Recomp360 recompila ELFs de PS2 (MIPS R5900).",
    "Tudo roda offline e sem IA: o menu só chama ferramentas locais (WSL, Python, Xenia, Ghidra, PCSX2).",
    "Xbox 360 é big-endian (PowerPC): o runtime final precisa cuidar de swap de memória e ABI Xenon.",
    "Não prometa compatibilidade universal: o marco real é um jogo executando de forma verificável.",
    "PS2Recomp é GPL-3.0: mantenha como dependência separada e respeite a licença.",
    "A ordem recomendada é: importar → analisar ELF → recompilar → runtime PC → (depois) XEX.",
]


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
    for gdir in sorted(GAMES_DIR.iterdir(), key=lambda p: p.name.lower()):
        if not gdir.is_dir() or gdir.name.startswith("."):
            continue
        slug = gdir.name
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
        kind = ps2disc.detect_kind(elf) if elf else None
        platform = prof.get("platform") or {"ps2-elf": "ps2", "ps1-exe": "ps1"}.get(kind, "?")
        out = OUTPUT_DIR / slug
        games.append({
            "slug": slug,
            "name": prof.get("name") or gdir.name.replace("_", " ").title(),
            "platform": platform, "kind": kind, "elf": elf, "dir": gdir,
            "disc": disc, "out": out, "profile": prof,
            "stage": compute_stage(kind, platform, out),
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
_BIG_LETTERS = {
    "R": ["██████╗ ", "██╔══██╗", "██████╔╝", "██╔══██╗", "██║  ██║", "╚═╝  ╚═╝"],
    "E": ["███████╗", "██╔════╝", "█████╗  ", "██╔══╝  ", "███████╗", "╚══════╝"],
    "C": [" ██████╗", "██╔════╝", "██║     ", "██║     ", "╚██████╗", " ╚═════╝"],
    "O": [" ██████╗ ", "██╔═══██╗", "██║   ██║", "██║   ██║", "╚██████╔╝", " ╚═════╝ "],
    "M": ["███╗   ███╗", "████╗ ████║", "██╔████╔██║", "██║╚██╔╝██║", "██║ ╚═╝ ██║", "╚═╝     ╚═╝"],
    "P": ["██████╗ ", "██╔══██╗", "██████╔╝", "██╔═══╝ ", "██║     ", "╚═╝     "],
    "3": ["██████╗ ", "╚════██╗", " █████╔╝", " ╚═══██╗", "██████╔╝", "╚═════╝ "],
    "6": [" ██████╗ ", "██╔════╝ ", "██████╗  ", "██╔══██╗ ", "╚██████╔╝", " ╚═════╝ "],
    "0": [" ██████╗ ", "██╔═████╗", "██║██╔██║", "████╔╝██║", "╚██████╔╝", " ╚═════╝ "],
}


def banner_lines(width: int) -> list[str]:
    word = "RECOMP360"
    rows = [""] * 6
    for ch in word:
        letter = _BIG_LETTERS[ch]
        for i in range(6):
            rows[i] += letter[i] + " "
    if max(vlen(r) for r in rows) + 4 > width:
        return [paint("  ▄▄▄  RECOMP360  ▄▄▄", Col.BOLD + Col.CYAN),
                paint("  PlayStation 2 → C++ → Xbox 360", Col.CYAN)]
    shades = [Col.CYAN, Col.CYAN, Col.BLUE, Col.BLUE, Col.MAGENTA, Col.MAGENTA]
    return [paint("  " + r.rstrip(), Col.BOLD + shades[i]) for i, r in enumerate(rows)]


def render_dashboard(games: list[dict], active: int, probe: dict, tip_index: int = 0) -> str:
    width = terminal_width()
    out: list[str] = [""]
    out += banner_lines(width)
    out.append("  " + paint("recompilador estático PS2 → Xbox 360", Col.BOLD + Col.WHITE)
               + paint("  ·  ", Col.GRAY) + paint(f"v{VERSION}", Col.GRAY)
               + paint("  ·  ", Col.GRAY) + paint(datetime.now().strftime("%d/%m/%Y %H:%M"), Col.GRAY))
    out.append("")

    def dot(ok: bool, label: str, pending=False) -> str:
        if ok:
            return paint("● ", Col.GREEN) + label
        if pending:
            return paint("● ", Col.YELLOW) + label
        return paint("● ", Col.RED) + paint(label, Col.GRAY)

    env = [
        dot(probe.get("wsl", False), "WSL"),
        dot(probe.get("analyzer", False), "PS2Recomp"),
        dot(probe.get("runner", False), "Runtime PC",
            pending=probe.get("runtime_configured", False) and not probe.get("runner", False)),
        dot(probe.get("xsdk_hello", False), "xsdk"),
        dot(XENIA_EXE.exists(), "Xenia"),
        dot(ghidra_export.available()["headless_ok"], "Ghidra"),
    ]
    out.append("  " + paint("AMBIENTE  ", Col.BOLD + Col.GRAY) + "   ".join(env))
    out.append("")
    out.append(header("JOGOS EM games/", width))

    if not games:
        out.append("  (nenhum jogo ainda — use [2] Importar jogo: .iso, .cue ou .zip)")
    else:
        name_w = max(22, width - 2 - 4 - 6 - 27 - 14 - 6)
        head = (pad("   #", 4) + " " + pad("Jogo", name_w) + " " + pad("Tipo", 6) + " "
                + pad("Etapa", 27) + " " + "Executável")
        out.append("  " + paint(head, Col.GRAY))
        out.append("  " + paint("─" * (width - 2), Col.GRAY))
        for i, g in enumerate(games):
            sel = i == active
            marker = paint(" ▶ ", Col.GREEN + Col.BOLD) if sel else "   "
            num = paint(str(i + 1), Col.BOLD) if sel else str(i + 1)
            name = trunc(g["name"], name_w)
            if sel:
                name = paint(pad(name, name_w), Col.BOLD + Col.WHITE)
            else:
                name = pad(name, name_w)
            if g["platform"] == "ps2":
                plat = paint("PS2", Col.GREEN)
            elif g["platform"] == "ps1":
                plat = paint("PS1", Col.CYAN)
            else:
                plat = paint("?", Col.YELLOW)
            stage = g["stage"]
            if stage in ("executado no PC", "runtime PC pronto", "recompilado", "analisado (PS1)", "recompilado (PS1)", "runtime PC pronto (PS1)", "executado no PC (PS1)"):
                stage_col = paint(pad(stage, 27), Col.GREEN)
            elif stage == "sem executavel":
                stage_col = paint(pad(stage, 27), Col.RED)
            else:
                stage_col = paint(pad(stage, 27), Col.YELLOW)
            exe = g["elf"].name if g["elf"] else "—"
            out.append("  " + marker + " " + pad(num, 2) + " " + name + " " + pad(plat, 6)
                       + " " + stage_col + " " + exe)
    out.append("")

    if games:
        g = games[active]
        if g["platform"] == "ps1":
            if g["stage"] == "analisado (PS1)":
                out.append("  " + paint("Pipeline PS1 (R3000A): análise concluída — use [7] Relatório para ver detalhes.", Col.CYAN))
            else:
                out.append("  " + paint("Pipeline PS1 (R3000A / PS-X EXE): use [3] Analisar executável para desmontar e mapear funções.", Col.CYAN))
            out.append("")
        elif g["runtime_bin"] and g["stage"] != "executado no PC":
            out.append("  " + paint("Runtime PC compilado para este jogo: use [6] Rodar no PC (WSLg).", Col.GREEN))
            out.append("")

    tip = TIPS[tip_index % len(TIPS)]
    out.append("  " + paint("DICA  ", Col.BOLD + Col.YELLOW) + paint(tip, Col.YELLOW))
    out.append("")
    out.append(paint("  ┌─ MENU " + "─" * max(0, width - 11) + "┐", Col.CYAN))
    menu = [
        ("1", "Selecionar jogo"), ("2", "Importar jogo (.iso/.cue/.zip/ELF)"),
        ("3", "Analisar executável (PS1/PS2)"), ("4", "Recompilar (MIPS → C++)"),
        ("5", "Compilar runtime PC"), ("6", "Rodar no PC (WSLg)"),
        ("7", "Relatório de compatibilidade"), ("8", "Ferramentas e licenças"),
        ("9", "Testar XEX de exemplo no Xenia"), ("g", "Exportar funções via Ghidra (CSV)"),
        ("o", "Abrir pasta do jogo"), ("d", "Próxima dica"), ("0", "Sair"),
    ]
    col_w = (width - 6) // 2
    for i in range(0, len(menu), 2):
        left = menu[i]
        right = menu[i + 1] if i + 1 < len(menu) else None
        def item(m):
            key, label = m
            return paint(f"[{key}]", Col.BOLD + Col.GREEN) + " " + label
        line = "  " + pad(item(left), col_w) + " " + (item(right) if right else "")
        out.append(paint("  │ ", Col.CYAN) + pad(line, width - 6) + paint(" │", Col.CYAN))
    out.append(paint("  └" + "─" * (width - 2) + "┘", Col.CYAN))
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
            out.append("  Análise R3000A ainda não executada — use [3] Analisar executável.")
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
            ("Runner diagnóstico PC", paint("compilado", Col.GREEN) if (game["out"] / "bin" / "ps1_pc_runner").exists() else "não compilado — opção [5]"),
            ("Execução no PC (boot)", "há log (runtime.log) — opção [6]" if (game["out"] / "runtime.log").exists() else "não executado — opção [6]"),
            ("XEX (Xbox 360)", "não implementado ainda"),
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
        out.append("  Use [2] Importar jogo com um .iso/.cue de PS1 ou PS2.")
        return "\n".join(out)

    out.append("  " + paint("Executável PS2 (ELF MIPS R5900) detectado.", Col.GREEN))
    out.append("")

    rows: list[tuple[str, str]] = []
    a = parse_analyzer_log(game["out"] / "analyzer.log")
    r = parse_recomp_log(game["out"] / "recomp.log")
    rows.append(("Extração / disco", f"{stats['files']} arquivos ({human_size(stats['bytes'])})"))
    if a is None:
        rows.append(("Análise ELF (PS2Recomp)", "não executada — opção [3]"))
    elif a["failed"]:
        rows.append(("Análise ELF (PS2Recomp)", paint("falhou (ver analyzer.log)", Col.RED)))
    else:
        rows.append(("Análise ELF (PS2Recomp)", paint("ok", Col.GREEN)
                     + f"  ({a['stubs']} stubs SCE; {a['no_handler']} sem handler no runtime; {a['jump_tables']} jump tables)"))
    if r is None:
        rows.append(("Recompilação MIPS → C++", "não executada — opção [4]"))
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
        rows.append(("Runtime PC (EE/memória)", "não compilado para este jogo — opção [5]"))
    if (game["out"] / "runtime.log").exists():
        rows.append(("Execução no PC", "há log de execução — opção [6] roda de novo"))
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
    out.append("  " + paint("Registro: src/external/dependencies.toml   ·   auditoria: docs/FERRAMENTAS.md", Col.GRAY))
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
        print(paint("  PS-X EXE (PlayStation 1, R3000A) detectado — use [3] Analisar executável (pipeline PS1).", Col.CYAN))
    elif res["platform"] == "ps2":
        print(paint("  ELF de PS2 detectado — agora use [3] Analisar executável (pipeline PS2).", Col.GREEN))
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
        return "não executada — opção [4]"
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


def interactive():
    global INTERACTIVE
    INTERACTIVE = True
    games = discover_games()
    active = 0
    for i, g in enumerate(games):
        if g["platform"] == "ps2":
            active = i
            break
    tip_index = datetime.now().toordinal()
    probe_cache = {"t": 0.0, "v": None}

    def get_probe(force=False):
        now = time.time()
        if force or probe_cache["v"] is None or now - probe_cache["t"] > 20:
            probe_cache["v"] = ps2recomp.probe()
            probe_cache["t"] = now
        return probe_cache["v"]

    while True:
        clear_screen()
        print(render_dashboard(games, active, get_probe(), tip_index))
        try:
            choice = input("\n  " + paint("▸ Escolha: ", Col.BOLD + Col.GREEN)).strip().lower()
        except (EOFError, KeyboardInterrupt):
            print()
            return

        if choice == "0":
            print("  Até mais!")
            return
        if choice not in ("1", "2", "3", "4", "5", "6", "7", "8", "9", "g", "o", "d"):
            continue
        if choice == "d":
            tip_index += 1
            continue
        if choice == "8":
            clear_screen()
            print(render_tools(get_probe(force=True)))
            pause(); continue
        if choice == "2":
            clear_screen()
            print(header("IMPORTAR JOGO"))
            print("  Aceita .iso, .cue (com .bin), .zip ou ELF avulso (ex.: SCUS_971.77 / *.elf).")
            print("  A imagem vai para games/<slug>/image e os arquivos para games/<slug>/disc.\n")
            action_import()
            games = discover_games()
            continue
        if choice == "1":
            clear_screen()
            active = action_select(games, active)
            continue
        if not games:
            print("  Nenhum jogo ainda — use [2] Importar jogo.")
            pause(); continue
        game = games[active]
        clear_screen()
        if choice == "3":
            print(header(f"ANALISAR ELF — {game['name']}"))
            action_analyze(game)
        elif choice == "4":
            print(header(f"RECOMPILAR — {game['name']}"))
            action_recompile(game)
        elif choice == "5":
            print(header(f"COMPILAR RUNTIME PC — {game['name']}"))
            action_build_runtime(game)
        elif choice == "6":
            print(header(f"RODAR NO PC — {game['name']}"))
            action_run(game)
        elif choice == "7":
            print(print_report(game))
            pause()
        elif choice == "9":
            print(header("TESTAR XEX NO XENIA"))
            action_xenia(games)
        elif choice == "g":
            print(header(f"EXPORTAR FUNÇÕES (GHIDRA) — {game['name']}"))
            action_ghidra(game)
        elif choice == "o":
            try:
                os.startfile(str(game["dir"]))  # type: ignore[attr-defined]
            except Exception:
                print(f"  pasta: {game['dir']}")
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
        print(render_dashboard(games, active, probe, datetime.now().toordinal()))
        return 0
    if cmd == "tools":
        print(render_tools(ps2recomp.probe()))
        return 0
    if cmd == "import":
        if len(args) < 2:
            print("uso: python recomp360.py import <arquivo.iso|.cue|.zip|elf> [slug]")
            return 2
        src = Path(args[1])
        slug = slugify(args[2]) if len(args) >= 3 else slugify(src.stem)
        res = import_game(src, slug)
        print(f"importado: {res['slug']}  arquivos={res['stats']['files']}  "
              f"executavel={res['elf'].name if res['elf'] else None}  tipo={res['kind']}  "
              f"plataforma={res['platform']}")
        return 0

    games = discover_games()
    if cmd in ("analyze", "recompile", "build-runtime", "build-xex", "run", "report", "ghidra"):
        if len(args) < 2:
            print(f"uso: python recomp360.py {cmd} <slug>")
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
                print(f"    Teste no Xenia: python recomp360.py xenia \"{xex}\"")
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
