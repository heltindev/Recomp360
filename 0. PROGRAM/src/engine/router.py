#!/usr/bin/env python3
"""
router.py - Recomp360 platform/engine router.

Routes each game to the matching pipeline without mixing architectures:
  - ps1-exe -> engine.ps1 (MIPS R3000A / PS-X EXE)
  - ps2-elf -> existing PS2 engine (elf_report + ps2recomp)
  - future: ps3 (PKG / PARAM.SFO / ELF64 / SELF)
"""
from __future__ import annotations

from pathlib import Path

from engine.ps1.analyzer import cfg as ps1_cfg
from engine.ps1.executable import psx_exe
from engine.ps1.recompiler import emitter as ps1_emitter
from integrations.ps2recomp import ps2recomp


def classify_game(game: dict) -> dict:
    """Classifies the platform and the supported stages for the game."""
    kind = game.get("kind")
    platform = game.get("platform")
    if kind == "ps1-exe" or platform == "ps1":
        return {
            "platform": "ps1",
            "engine": "ps1",
            "label": "PlayStation 1 (MIPS R3000A / PS-X EXE)",
            "supported_stages": ["import", "disc_scan", "analyze", "recompile", "build-runtime", "run", "build-xex"],
            "unsupported_stages": [],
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
        "label": "Unknown format",
        "supported_stages": ["import"],
        "unsupported_stages": ["analyze", "recompile", "build-runtime", "run", "xex"],
    }


def analyze_ps1(exe_path: Path, out_dir: Path) -> dict:
    """Runs the full analysis stage of the PS1 pipeline (PS-X EXE + R3000A + CFG)."""
    exe_info = psx_exe.write_psx_reports(exe_path, out_dir)
    analysis = ps1_cfg.write_ps1_analysis(exe_path, out_dir)
    return {"psx_exe": exe_info, "analysis": analysis}


def recompile_ps1(exe_path: Path, out_dir: Path, max_functions: int | None = None,
                  on_progress=None) -> dict:
    """Generates deterministic C++ for all PS1 functions and compiles it with g++ in WSL."""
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
        # Initial seed discovered by the diagnostic runner (jalr in SLUS_808.89)
        if exe_path.name.upper() == "SLUS_808.89":
            extra_entries = [0x800e1d00]
            extra_file.parent.mkdir(parents=True, exist_ok=True)
            extra_file.write_text('["0x800e1d00"]\n', encoding="utf-8")
    if on_progress:
        on_progress(1, 3, "generating C++ sources (ps1_funcs_*.cpp)...")
    report = ps1_emitter.recompile_psx_full(
        exe_path, recomp_dir, max_functions=max_functions, extra_entries=extra_entries
    )
    if not report.get("valid"):
        return report
    recomp_wsl = ps2recomp.to_wsl(recomp_dir)
    cpp_files = sorted(recomp_dir.glob("ps1_funcs_*.cpp")) + [recomp_dir / "ps1_dispatch.cpp"]
    total_cpp = max(1, len(cpp_files))
    jobs = ps2recomp.build_jobs()
    script = f"""set -e
cd {ps2recomp.shq(recomp_wsl)}
# parallel compilation (it used to be serial, file by file), keeping the
# incremental cache: a .o newer than the .cpp is not recompiled.
printf '%s\n' ps1_funcs_*.cpp ps1_dispatch.cpp | xargs -P {jobs} -I{{}} sh -c '
  f="$1"
  if [ -f "$f.o" ] && [ "$f.o" -nt "$f" ]; then
    echo "@@PROG 0/{total_cpp} $f (already compiled)"
  else
    g++ -std=c++20 -O2 -Wall -c "$f" -o "$f.o" && echo "@@PROG 0/{total_cpp} $f -> $f.o"
  fi
' _ {{}}
echo "@@PROG {total_cpp}/{total_cpp} packaging libps1_recomp.a"
ar rcs libps1_recomp.a *.o
ls -lh libps1_recomp.a
"""
    done_count = [0]
    def _on_line(msg: str):
        if on_progress:
            parts = msg.split(" ", 1)
            done_count[0] += 1
            on_progress(min(done_count[0], total_cpp), total_cpp,
                        parts[1] if len(parts) > 1 else "")
    rc, out = ps2recomp._bash(script, on_line=_on_line if on_progress else None)
    report["compile_ok"] = (rc == 0) and (recomp_dir / "libps1_recomp.a").exists()
    report["compile_output"] = out.strip()
    report["lib_file"] = str(recomp_dir / "libps1_recomp.a")
    return report


PS1_RUNTIME_HEADERS = [
    Path(__file__).resolve().parent / "ps1" / "recompiler" / "ps1_recomp_runtime.h",
    Path(__file__).resolve().parent / "ps1" / "recompiler" / "ps1_gte.h",
]


def _refresh_ps1_runtime_headers(recomp_dir: Path) -> bool:
    """Copies the runtime headers to recomp/ if they changed. Returns True if changed.

    Without this, build-runtime/build-xex compile against the stale copy that
    'recompile' left in recomp/ (divergent PS1Memory layout = broken ABI).
    """
    changed = False
    for src in PS1_RUNTIME_HEADERS:
        dst = recomp_dir / src.name
        data = src.read_bytes()
        if not dst.exists() or dst.read_bytes() != data:
            dst.write_bytes(data)
            changed = True
    return changed


def _write_if_changed(path: Path, text: str) -> None:
    """Writes only if changed: preserved mtime = ninja does not rebuild needlessly."""
    if not path.exists() or path.read_text(encoding="utf-8", errors="replace") != text:
        path.write_text(text, encoding="utf-8")


PS1_RUNNER_CPP = Path(__file__).resolve().parent / "ps1" / "runtime" / "ps1_pc_runner.cpp"


def build_ps1_runner(out_dir: Path) -> tuple[bool, str]:
    """Compiles ps1_pc_runner.cpp linked against libps1_recomp.a in WSL."""
    recomp_dir = Path(out_dir) / "recomp"
    lib_path = recomp_dir / "libps1_recomp.a"
    if not lib_path.exists():
        return False, "ERROR: libps1_recomp.a missing - run 'recompile' first."
    bin_dir = Path(out_dir) / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    runner_bin = bin_dir / "ps1_pc_runner"
    rebuild_lib = ""
    if _refresh_ps1_runtime_headers(recomp_dir):
        # Header changed: the recompiled lib must be rebuilt (layout/ABI).
        recomp_wsl = ps2recomp.to_wsl(recomp_dir)
        rebuild_lib = f"""cd {ps2recomp.shq(recomp_wsl)}
rm -f *.o libps1_recomp.a
printf '%s\\n' ps1_funcs_*.cpp ps1_dispatch.cpp | xargs -P {ps2recomp.build_jobs()} -I{{}} g++ -std=c++20 -O2 -Wall -c "{{}}" -o "{{}}.o"
ar rcs libps1_recomp.a *.o
"""
    script = f"""set -e
{rebuild_lib}g++ -std=c++20 -O2 -Wall -I {ps2recomp.shq(ps2recomp.to_wsl(recomp_dir))} \
  {ps2recomp.shq(ps2recomp.to_wsl(PS1_RUNNER_CPP))} \
  {ps2recomp.shq(ps2recomp.to_wsl(lib_path))} \
  -o {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))} 2>&1
ls -lh {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))}
"""
    rc, out = ps2recomp._bash(script)
    return (rc == 0) and runner_bin.exists(), out.strip()


def run_ps1_runner(exe_path: Path, out_dir: Path, seconds: int = 10) -> tuple[int, str]:
    """Runs ps1_pc_runner in WSL and saves output/<slug>/runtime.log."""
    runner_bin = Path(out_dir) / "bin" / "ps1_pc_runner"
    if not runner_bin.exists():
        return 3, "ERROR: ps1_pc_runner not compiled - run 'build-runtime' first."
    log_path = Path(out_dir) / "runtime.log"
    script = f"""set -u
chmod +x {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))}
timeout {int(seconds)} {ps2recomp.shq(ps2recomp.to_wsl(runner_bin))} {ps2recomp.shq(ps2recomp.to_wsl(exe_path))} > {ps2recomp.shq(ps2recomp.to_wsl(log_path))} 2>&1
rc=$?
cat {ps2recomp.shq(ps2recomp.to_wsl(log_path))}
exit $rc
"""
    return ps2recomp._bash(script)


PS1_X360_RUNNER_CPP = Path(__file__).resolve().parent / "ps1" / "runtime" / "ps1_x360_runner.cpp"
XSDK_CMAKE_TOOLCHAIN = "/root/xsdk/cmake/xsdk.cmake"


def build_xex_ps1(exe_path: Path, out_dir: Path, slug: str, on_progress=None,
                  x360_dir: Path | None = None) -> tuple[bool, str, Path | None]:
    """Compiles the recompiled PS1 code + Xbox 360 runner with xsdk (WSL) and generates the .xex.

    The Xbox 360-adapted code goes in x360_dir (or out_dir/xex_build) and the final .xex
    goes to out_dir/bin/<slug>.xex (copied by the caller to 4. XEX_GAMES).
    """
    out_dir = Path(out_dir)
    recomp_dir = out_dir / "recomp"
    if not (recomp_dir / "ps1_dispatch.cpp").exists():
        return False, "ERROR: recompiled sources missing - run 'recompile' first.", None
    if not Path(exe_path).exists():
        return False, f"ERROR: PS1 executable not found: {exe_path}", None

    _refresh_ps1_runtime_headers(recomp_dir)
    build_dir = Path(x360_dir) if x360_dir else (out_dir / "xex_build")
    build_dir.mkdir(parents=True, exist_ok=True)
    bin_dir = out_dir / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    xex_path = bin_dir / f"{slug}.xex"

    # Header with the embedded PS-X EXE (derived from the game: stays only in output/).
    data = Path(exe_path).read_bytes()
    lines = [
        "#pragma once",
        "// Generated by Recomp360 (build-xex): embedded PS-X EXE. Do not commit.",
        "#include <cstddef>",
        "#include <cstdint>",
        f"static const uint8_t PS1_EMBEDDED_EXE[{len(data)}] = {{",
    ]
    for i in range(0, len(data), 16):
        lines.append("    " + ",".join(str(b) for b in data[i:i + 16]) + ",")
    lines.append("};")
    lines.append(f"static const size_t PS1_EMBEDDED_EXE_SIZE = {len(data)};")
    _write_if_changed(build_dir / "ps1_embedded_exe.h", "\n".join(lines) + "\n")

    recomp_wsl = ps2recomp.to_wsl(recomp_dir)
    build_wsl = ps2recomp.to_wsl(build_dir)
    runner_wsl = ps2recomp.to_wsl(PS1_X360_RUNNER_CPP)
    runtime_dir_wsl = ps2recomp.to_wsl(PS1_X360_RUNNER_CPP.parent)
    cmakelists = f"""cmake_minimum_required(VERSION 3.25)
project({slug} CXX)
file(GLOB RECOMP_SOURCES "{recomp_wsl}/ps1_funcs_*.cpp" "{recomp_wsl}/ps1_dispatch.cpp")
add_executable({slug} "{runner_wsl}" ${{RECOMP_SOURCES}})
set_target_properties({slug} PROPERTIES CXX_STANDARD 20 CXX_EXTENSIONS ON)
target_compile_options({slug} PRIVATE -O2 -fsigned-char -fno-strict-aliasing -fno-branch-count-reg -fno-exceptions -fno-rtti)
target_include_directories({slug} PRIVATE "{recomp_wsl}" "{build_wsl}" "{runtime_dir_wsl}")
xsdk_add_xex({slug} TITLE_ID 0x52433630 NAME "Recomp360 {slug}")
"""
    _write_if_changed(build_dir / "CMakeLists.txt", cmakelists)

    script = f"""set -e
cmake -S {ps2recomp.shq(build_wsl)} -B {ps2recomp.shq(build_wsl + '/build')} -G Ninja \\
  -DCMAKE_TOOLCHAIN_FILE={XSDK_CMAKE_TOOLCHAIN} 2>&1 | tail -5
cmake --build {ps2recomp.shq(build_wsl + '/build')} -j {ps2recomp.build_jobs()} 2>&1 | while IFS= read -r line; do
  echo "$line"
  case "$line" in \\[*/*\\]*) echo "@@PROG $line" ;; esac
done
ls -lh {ps2recomp.shq(build_wsl + '/build/' + slug + '.xex')}
cp {ps2recomp.shq(build_wsl + '/build/' + slug + '.xex')} {ps2recomp.shq(ps2recomp.to_wsl(xex_path))}
ls -lh {ps2recomp.shq(ps2recomp.to_wsl(xex_path))}
"""
    import re as _re
    def _on_line(msg: str):
        if on_progress:
            m = _re.match(r"\[(\d+)/(\d+)\]\s*(.*)", msg.strip())
            if m:
                done, total, rest = int(m.group(1)), int(m.group(2)), m.group(3)
                fname = rest.split("/")[-1].split("\\")[-1]
                on_progress(done, total, fname)
    rc, out = ps2recomp._bash(script, timeout=900, on_line=_on_line if on_progress else None)
    ok = (rc == 0) and xex_path.exists()
    return ok, out.strip(), xex_path if ok else None
