#!/usr/bin/env python3
"""
router.py - roteador de plataformas/engines do Recomp360.

Encaminha cada jogo para o pipeline correspondente sem misturar arquiteturas:
  - ps1-exe -> engine.ps1 (MIPS R3000A / PS-X EXE)
  - ps2-elf -> engine PS2 existente (elf_report + ps2recomp)
  - futuro: ps3 (PKG / PARAM.SFO / ELF64 / SELF)
"""
from __future__ import annotations

from pathlib import Path

from engine.ps1.analyzer import cfg as ps1_cfg
from engine.ps1.executable import psx_exe
from engine.ps1.recompiler import emitter as ps1_emitter
from integrations.ps2recomp import ps2recomp


def classify_game(game: dict) -> dict:
    """Classifica a plataforma e os estagios suportados para o jogo."""
    kind = game.get("kind")
    platform = game.get("platform")
    if kind == "ps1-exe" or platform == "ps1":
        return {
            "platform": "ps1",
            "engine": "ps1",
            "label": "PlayStation 1 (MIPS R3000A / PS-X EXE)",
            "supported_stages": ["import", "disc_scan", "analyze", "recompile", "build-runtime", "run"],
            "unsupported_stages": ["xex"],
        }
    if kind == "ps2-elf" or platform == "ps2":
        return {
            "platform": "ps2",
            "engine": "ps2",
            "label": "PlayStation 2 (MIPS R5900 / ELF)",
            "supported_stages": ["import", "disc_scan", "analyze", "recompile", "build-runtime", "run", "ghidra"],
            "unsupported_stages": ["xex"],
        }
    return {
        "platform": "unknown",
        "engine": "none",
        "label": "Formato desconhecido",
        "supported_stages": ["import"],
        "unsupported_stages": ["analyze", "recompile", "build-runtime", "run", "xex"],
    }


def analyze_ps1(exe_path: Path, out_dir: Path) -> dict:
    """Executa a etapa de analise completa do pipeline PS1 (PS-X EXE + R3000A + CFG)."""
    exe_info = psx_exe.write_psx_reports(exe_path, out_dir)
    analysis = ps1_cfg.write_ps1_analysis(exe_path, out_dir)
    return {"psx_exe": exe_info, "analysis": analysis}


def recompile_ps1(exe_path: Path, out_dir: Path, max_functions: int | None = None) -> dict:
    """Gera C++ deterministico de todas as funcoes PS1 e compila com g++ no WSL."""
    out_dir = Path(out_dir)
    recomp_dir = out_dir / "recomp"
    extra_file = out_dir / "extra_entries.json"
    extra_entries: list[int] = []
    if extra_file.exists():
        import json
        try:
            raw = json.loads(extra_file.read_text(encoding="utf-8"))
            extra_entries = [int(x, 16) if isinstance(x, str) else int(x) for x in raw]
        except Exception:
            extra_entries = []
    else:
        # Semente inicial descoberta pelo runner diagnostico (jalr em SLUS_808.89)
        if exe_path.name.upper() == "SLUS_808.89":
            extra_entries = [0x800e1d00]
            extra_file.parent.mkdir(parents=True, exist_ok=True)
            extra_file.write_text('["0x800e1d00"]\n', encoding="utf-8")
    report = ps1_emitter.recompile_psx_full(
        exe_path, recomp_dir, max_functions=max_functions, extra_entries=extra_entries
    )
    if not report.get("valid"):
        return report
    recomp_wsl = ps2recomp.to_wsl(recomp_dir)
    script = f"""set -e
cd {ps2recomp.shq(recomp_wsl)}
rm -f *.o libps1_recomp.a
printf '%s\\n' ps1_funcs_*.cpp ps1_dispatch.cpp | xargs -P 6 -I{{}} g++ -std=c++20 -O2 -Wall -c "{{}}" -o "{{}}.o"
ar rcs libps1_recomp.a *.o
ls -lh libps1_recomp.a
"""
    rc, out = ps2recomp._bash(script)
    report["compile_ok"] = (rc == 0) and (recomp_dir / "libps1_recomp.a").exists()
    report["compile_output"] = out.strip()
    report["lib_file"] = str(recomp_dir / "libps1_recomp.a")
    return report


PS1_RUNNER_CPP = Path(__file__).resolve().parent / "ps1" / "runtime" / "ps1_pc_runner.cpp"


def build_ps1_runner(out_dir: Path) -> tuple[bool, str]:
    """Compila ps1_pc_runner.cpp ligado contra libps1_recomp.a no WSL."""
    recomp_dir = Path(out_dir) / "recomp"
    lib_path = recomp_dir / "libps1_recomp.a"
    if not lib_path.exists():
        return False, "ERRO: libps1_recomp.a ausente - rode 'recompile' primeiro."
    bin_dir = Path(out_dir) / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    runner_bin = bin_dir / "ps1_pc_runner"
    script = f"""set -e
g++ -std=c++20 -O2 -Wall -I {ps2recomp.shq(ps2recomp.to_wsl(recomp_dir))} \
  {ps2recomp.shq(ps2recomp.to_wsl(PS1_RUNNER_CPP))} \
  {ps2recomp.shq(ps2recomp.to_wsl(lib_path))} \
  -o {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))} 2>&1
ls -lh {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))}
"""
    rc, out = ps2recomp._bash(script)
    return (rc == 0) and runner_bin.exists(), out.strip()


def run_ps1_runner(exe_path: Path, out_dir: Path, seconds: int = 10) -> tuple[int, str]:
    """Executa o ps1_pc_runner no WSL e salva output/<slug>/runtime.log."""
    runner_bin = Path(out_dir) / "bin" / "ps1_pc_runner"
    if not runner_bin.exists():
        return 3, "ERRO: ps1_pc_runner nao compilado - rode 'build-runtime' primeiro."
    log_path = Path(out_dir) / "runtime.log"
    script = f"""set -u
chmod +x {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))}
timeout {int(seconds)} {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))} {ps2recomp.shq(ps2recomp.to_wsl(exe_path))} > {ps2recomp.shq(ps2recomp.to_wsl(log_path))} 2>&1
rc=$?
cat {ps2recomp.shq(ps2recomp.to_wsl(log_path))}
exit $rc
"""
    return ps2recomp._bash(script)
