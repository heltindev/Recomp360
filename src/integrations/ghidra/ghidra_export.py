#!/usr/bin/env python3
"""
ghidra_export.py - integracao com Ghidra (headless) + extensao EmotionEngine Reloaded.

Exporta a lista de funcoes do ELF para CSV (entry,size,name,thunk) usando o
script DumpInfo.java. Requer Ghidra instalado e JAVA_HOME apontando para o JDK 25+.

Uso: python ghidra_export.py <elf> <slug> <saida.csv> [--project P]
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
USERPROFILE = Path(os.environ.get("USERPROFILE", str(Path.home())))
GHIDRA_HOME = Path(os.environ.get("GHIDRA_HOME", USERPROFILE / "tools" / "ghidra_12.2_PUBLIC"))
JAVA_HOME = Path(os.environ.get("RECOMP360_JAVA_HOME", USERPROFILE / "tools" / "jdk-25.0.5.1+2"))
PROJECTS_DIR = Path(os.environ.get("GHIDRA_PROJECTS", USERPROFILE / "tools" / "ghidra-projects"))
SCRIPT_JAVA = HERE / "DumpInfo.java"


def available() -> dict:
    headless = GHIDRA_HOME / "support" / "analyzeHeadless.bat"
    return {
        "ghidra_home": str(GHIDRA_HOME),
        "headless": str(headless),
        "headless_ok": headless.exists(),
        "java_home": str(JAVA_HOME),
        "java_ok": (JAVA_HOME / "bin" / "java.exe").exists(),
        "script_ok": SCRIPT_JAVA.exists(),
        "projects_dir": str(PROJECTS_DIR),
        "projects_dir_exists": PROJECTS_DIR.exists(),
        "project_downhill": (PROJECTS_DIR / "DownhillDomination.gpr").exists()
        or (PROJECTS_DIR / "DownhillDomination").exists(),
    }


def export_functions(elf_path: Path, slug: str, out_csv: Path,
                     timeout: float | None = 1800) -> tuple[bool, str]:
    """Roda analyzeHeadless + DumpInfo.java e grava out_csv.

    Importa o ELF num projeto Ghidra 'Recomp360_<slug>' (sem espacos no caminho).
    Se o projeto ja existir, processa o programa existente sem reanalisar.
    """
    elf_path = Path(elf_path)
    out_csv = Path(out_csv)
    out_csv.parent.mkdir(parents=True, exist_ok=True)
    if not (elf_path.read_bytes()[:4] == b"\x7fELF"):
        return False, "ERRO: Ghidra R5900 espera um ELF de PS2 (este arquivo nao e ELF)."

    info = available()
    if not info["headless_ok"]:
        return False, f"ERRO: analyzeHeadless.bat nao encontrado em {GHIDRA_HOME}"
    if not info["java_ok"]:
        return False, f"ERRO: JAVA_HOME invalido (JDK 25+ necessario): {JAVA_HOME}"

    tmp_dir = Path(tempfile.gettempdir()) / "recomp360_ghidra"
    tmp_dir.mkdir(parents=True, exist_ok=True)
    tmp_elf = tmp_dir / f"{slug}.elf"
    shutil.copy2(elf_path, tmp_elf)
    shutil.copy2(SCRIPT_JAVA, tmp_dir / "DumpInfo.java")

    project_name = f"Recomp360_{slug}"
    project_gpr = PROJECTS_DIR / f"{project_name}.gpr"
    if project_gpr.exists():
        mode = ["-process", tmp_elf.name, "-noanalysis"]
    else:
        mode = ["-import", str(tmp_elf)]

    cmd = [
        info["headless"], str(PROJECTS_DIR), project_name, *mode,
        "-scriptPath", str(tmp_dir),
        "-postScript", "DumpInfo.java", str(out_csv),
    ]
    env = dict(os.environ)
    env["JAVA_HOME"] = str(JAVA_HOME)
    try:
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=timeout, env=env)
        out = proc.stdout.decode("utf-8", errors="replace")
    except subprocess.TimeoutExpired as exc:
        out = (exc.stdout or b"").decode("utf-8", errors="replace") if exc.stdout else ""
        return False, out + f"\n[timeout de {timeout}s]"
    ok = proc.returncode == 0 and out_csv.exists() and out_csv.stat().st_size > 0
    tail = "\n".join(out.splitlines()[-15:])
    return ok, tail


def main(argv=None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) < 3:
        print("uso: python ghidra_export.py <elf> <slug> <saida.csv>")
        return 2
    ok, out = export_functions(Path(argv[0]), argv[1], Path(argv[2]))
    print(out)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
