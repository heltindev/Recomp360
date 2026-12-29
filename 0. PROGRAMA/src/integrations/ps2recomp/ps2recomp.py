#!/usr/bin/env python3
"""
ps2recomp.py - integracao do Recomp360 com o PS2Recomp (WSL/Debian).

O PS2Recomp (github.com/ran-j/PS2Recomp, GPL-3.0) roda no WSL em /root/PS2Recomp:
  - build/ps2xAnalyzer/ps2_analyzer   (analisa o ELF e gera config.toml)
  - build/ps2xRecomp/ps2_recomp       (recompila MIPS R5900 -> C++)
  - build_runtime/.../ps2EntryRunner  (runtime PC + codigo gerado)

Cada jogo tem sua pasta de trabalho no WSL: /root/recomp360/<slug>/
e seus artefatos sincronizados em output/<slug>/ no Windows.
"""
from __future__ import annotations

import os
import subprocess
from pathlib import Path

WSL_DISTRO = os.environ.get("RECOMP360_WSL_DISTRO", "Debian")
WSL_USER = "root"
WSL_ROOT = "/root/recomp360"
PS2RECOMP_DIR = "/root/PS2Recomp"
ANALYZER_BIN = f"{PS2RECOMP_DIR}/build/ps2xAnalyzer/ps2_analyzer"
RECOMP_BIN = f"{PS2RECOMP_DIR}/build/ps2xRecomp/ps2_recomp"
RUNTIME_BUILD_DIR = f"{PS2RECOMP_DIR}/build_runtime"
RUNNER_BIN = f"{RUNTIME_BUILD_DIR}/ps2xRuntime/ps2EntryRunner"
XSDK_HELLO = "/root/xsdk/build/samples/hello/hello.xex"
EXIT_MARK = "RECOMP360_EXIT="


def build_jobs() -> int:
    """Jobs de compilacao: RECOMP360_JOBS ou ate 8 (WSL tem pouca RAM p/ unity O3)."""
    try:
        return max(1, int(os.environ.get("RECOMP360_JOBS", "")))
    except ValueError:
        return max(1, min(8, os.cpu_count() or 4))


def to_wsl(path: Path | str) -> str:
    """Converte um caminho do Windows (C:\\...) para caminho WSL (/mnt/c/...)."""
    s = str(Path(path).resolve())
    if len(s) >= 2 and s[1] == ":":
        return "/mnt/" + s[0].lower() + s[2:].replace("\\", "/")
    return s.replace("\\", "/")


def shq(value: str) -> str:
    """Aspas simples seguras para shell."""
    return "'" + str(value).replace("'", "'\\''") + "'"


def _bash(script: str, timeout: float | None = None, on_line=None) -> tuple[int, str]:
    """Executa um script bash no WSL via stdin (sem problemas de quoting)."""
    script = script.replace("\r\n", "\n").replace("\r", "\n")
    cmd = ["wsl.exe", "-d", WSL_DISTRO, "-u", WSL_USER, "--exec", "bash", "-s"]
    if on_line is None:
        try:
            proc = subprocess.run(
                cmd, input=script.encode("utf-8"),
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout,
            )
            return proc.returncode, proc.stdout.decode("utf-8", errors="replace")
        except FileNotFoundError:
            return 127, "wsl.exe nao encontrado (WSL2 instalado?)"
        except subprocess.TimeoutExpired as exc:
            out = (exc.stdout or b"").decode("utf-8", errors="replace") if exc.stdout else ""
            return 124, out + f"\n[timeout de {timeout}s]"
    try:
        proc = subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
    except FileNotFoundError:
        return 127, "wsl.exe nao encontrado (WSL2 instalado?)"
    assert proc.stdin is not None and proc.stdout is not None
    proc.stdin.write(script.encode("utf-8"))
    proc.stdin.close()
    lines: list[str] = []
    for raw in iter(proc.stdout.readline, b""):
        text = raw.decode("utf-8", errors="replace").rstrip("\r\n")
        if text.startswith("@@PROG "):
            try:
                on_line(text[7:])
            except Exception:
                pass
        else:
            lines.append(text)
    rc = proc.wait(timeout=timeout)
    return rc, "\n".join(lines)


def probe(timeout: float = 15) -> dict:
    """Verifica o que existe no WSL (binarios do PS2Recomp, runtime, xsdk)."""
    script = f"""
for f in {shq(ANALYZER_BIN)} {shq(RECOMP_BIN)} {shq(RUNNER_BIN)} {shq(XSDK_HELLO)}; do
  if [ -s "$f" ]; then echo "OK $f"; elif [ -e "$f" ]; then echo "EMPTY $f"; else echo "NO $f"; fi
done
[ -d {shq(RUNTIME_BUILD_DIR)} ] && echo "DIR {RUNTIME_BUILD_DIR}"
[ -d {shq(WSL_ROOT)} ] && echo "DIR {WSL_ROOT}"
"""
    rc, out = _bash(script, timeout=timeout)
    res = {
        "wsl": rc == 0, "analyzer": False, "recompiler": False,
        "runner": False, "xsdk_hello": False, "runtime_configured": False,
        "output": out,
    }
    for line in out.splitlines():
        line = line.strip()
        if line.startswith("OK "):
            p = line[3:]
            if p == ANALYZER_BIN:
                res["analyzer"] = True
            elif p == RECOMP_BIN:
                res["recompiler"] = True
            elif p == RUNNER_BIN:
                res["runner"] = True
            elif p == XSDK_HELLO:
                res["xsdk_hello"] = True
        elif line.startswith("DIR ") and line[4:] == RUNTIME_BUILD_DIR:
            res["runtime_configured"] = True
    return res


def _split_exit(rc: int, out: str) -> tuple[bool, str]:
    ok = (rc == 0)
    return ok, out


def analyze(slug: str, elf_path: Path, out_dir: Path, timeout: float = 600,
            on_progress=None) -> tuple[bool, str]:
    """Roda ps2_analyzer: gera config.toml e analyzer.log (salvos em out_dir)."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    w = f"{WSL_ROOT}/{slug}"
    script = f"""set -u
W={shq(w)}
OUT={shq(to_wsl(out_dir))}
mkdir -p "$W" "$OUT" "$W/output" || {{ echo "ERRO: nao consegui criar pastas no WSL"; exit 2; }}
rm -f "$W/config.toml" "$W/analyzer.log"
{shq(ANALYZER_BIN)} {shq(to_wsl(elf_path))} "$W/config.toml" > "$W/analyzer.log" 2>&1 &
pid=$!
while kill -0 $pid 2>/dev/null; do
  n=$(wc -l < "$W/analyzer.log" 2>/dev/null || echo 0)
  last=$(tail -n 1 "$W/analyzer.log" 2>/dev/null | tr -d '\\r')
  echo "@@PROG $n $last"
  sleep 0.35
done
wait $pid
rc=$?
echo "{EXIT_MARK}$rc"
cp -f "$W/analyzer.log" "$OUT/analyzer.log" 2>/dev/null
cp -f "$W/config.toml" "$OUT/config.toml" 2>/dev/null
echo "--- resumo do analyzer ---"
grep -E "library functions|runtime handlers|potential patches|jump tables|Failed|Input ELF|Output TOML" "$W/analyzer.log" | tail -n 10
exit $rc
"""
    def _on_line(msg: str):
        if on_progress:
            parts = msg.split(" ", 1)
            n = int(parts[0]) if parts[0].isdigit() else 0
            detail = parts[1] if len(parts) > 1 else ""
            on_progress(n, 0, detail)
    rc, out = _bash(script, timeout=timeout, on_line=_on_line if on_progress else None)
    return _split_exit(rc, out)


def recompile(slug: str, out_dir: Path, timeout: float | None = None,
              on_progress=None) -> tuple[bool, str]:
    """Roda ps2_recomp com o config.toml do jogo; salva recomp.log e resumo."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    w = f"{WSL_ROOT}/{slug}"
    script = f"""set -u
W={shq(w)}
OUT={shq(to_wsl(out_dir))}
[ -s "$W/config.toml" ] || {{ echo "ERRO: config.toml ausente - rode a analise primeiro"; exit 2; }}
rm -rf "$W/output"; mkdir -p "$W/output" "$OUT" || exit 2
{shq(RECOMP_BIN)} "$W/config.toml" > "$W/recomp.log" 2>&1 &
pid=$!
while kill -0 $pid 2>/dev/null; do
  cnt=$(ls -1 "$W/output" 2>/dev/null | wc -l)
  last=$(ls -1t "$W/output" 2>/dev/null | head -n 1)
  echo "@@PROG $cnt $last"
  sleep 0.3
done
wait $pid
rc=$?
echo "{EXIT_MARK}$rc"
cp -f "$W/recomp.log" "$OUT/recomp.log" 2>/dev/null
cp -f "$W/config.toml" "$OUT/config.toml" 2>/dev/null
mkdir -p "$OUT/cpp"
cp -f "$W"/output/*.cpp "$W"/output/*.h "$OUT/cpp/" 2>/dev/null || true
echo "--- relatorio PS2Recomp ---"
sed -n '/PS2Recomp report/,/^Warnings:/p' "$W/recomp.log" | head -n 16
echo "--- arquivos gerados ---"
echo "TAMANHO: $(du -sh "$W/output" | cut -f1)"
echo "ARQUIVOS: $(find "$W/output" -type f | wc -l)"
exit $rc
"""
    def _on_line(msg: str):
        if on_progress:
            parts = msg.split(" ", 1)
            cnt = int(parts[0]) if parts[0].isdigit() else 0
            last = parts[1] if len(parts) > 1 else ""
            on_progress(cnt, 0, last)
    rc, out = _bash(script, timeout=timeout, on_line=_on_line if on_progress else None)
    return _split_exit(rc, out)


def build_runtime(slug: str, out_dir: Path, jobs: int | None = None,
                  timeout: float | None = None, on_progress=None) -> tuple[bool, str]:
    """Copia o C++ gerado do jogo para o runtime PC e compila (ps2EntryRunner)."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    jobs = jobs or build_jobs()
    w = f"{WSL_ROOT}/{slug}"
    script = f"""set -u
R={shq(PS2RECOMP_DIR)}
W={shq(w)}
OUT={shq(to_wsl(out_dir))}
[ -d "$W/output" ] || {{ echo "ERRO: C++ gerado ausente - rode a recompilacao primeiro"; exit 2; }}
ls "$W/output"/*.cpp >/dev/null 2>&1 || {{ echo "ERRO: nenhum .cpp em $W/output"; exit 2; }}
# copia so o que mudou, num processo so (bash+cmp por arquivo era lento com 3k arquivos;
# preservar mtime do que e igual -> ninja nao recompila a toa)
python3 - "$W/output" "$R/ps2xRuntime/src/runner" "$R/ps2xRuntime/include" <<'PYEOF'
import filecmp, os, shutil, sys
src, dst, inc = sys.argv[1], sys.argv[2], sys.argv[3]
names = set(n for n in os.listdir(src) if n.endswith(".cpp"))
for n in names:
    s_, d_ = os.path.join(src, n), os.path.join(dst, n)
    if not os.path.exists(d_) or os.path.getsize(s_) != os.path.getsize(d_) or not filecmp.cmp(s_, d_, shallow=False):
        shutil.copyfile(s_, d_)
for n in os.listdir(dst):
    if n.endswith(".cpp") and n not in names:
        os.remove(os.path.join(dst, n))
for h in ["ps2_recompiled_functions.h", "ps2_recompiled_stubs.h"]:
    s_, d_ = os.path.join(src, h), os.path.join(inc, h)
    if os.path.exists(s_) and (not os.path.exists(d_) or not filecmp.cmp(s_, d_, shallow=False)):
        shutil.copyfile(s_, d_)
PYEOF
cd "$R" || exit 2
# LTO (-flto=auto = 16 processos) estoura a RAM do WSL e o link falha; build de
# iteracao sem LTO compila/link muito mais rapido. So reconfigura se estiver ON.
if grep -q '^PS2X_ENABLE_LTO:BOOL=ON' build_runtime/CMakeCache.txt 2>/dev/null; then
  echo "@@PROG [0/1] desligando LTO (build de iteracao)..."
  cmake -S . -B build_runtime -DPS2X_ENABLE_LTO=OFF > "$W/cmake_reconf.log" 2>&1 || {{ tail -5 "$W/cmake_reconf.log"; exit 2; }}
fi
# register_functions.cpp = um construtor de ~60 mil linhas: em -O3 (dentro do
# unity_0) leva varios minutos. Compila separado e sem otimizacao (so preenche tabela).
if ! grep -q RECOMP360_FAST_REGISTER ps2xRuntime/CMakeLists.txt; then
  cat >> ps2xRuntime/CMakeLists.txt <<'CMEOF'

# RECOMP360_FAST_REGISTER
set_source_files_properties("${{CMAKE_CURRENT_SOURCE_DIR}}/src/runner/register_functions.cpp" PROPERTIES
    SKIP_UNITY_BUILD_INCLUSION TRUE
    SKIP_PRECOMPILE_HEADERS TRUE
    COMPILE_OPTIONS "-O0")
CMEOF
fi
cmake --build build_runtime -j {int(jobs)} > "$W/runtime_build.log" 2>&1 &
pid=$!
while kill -0 $pid 2>/dev/null; do
  line=$(grep -E '^\\[[0-9]+/[0-9]+\\]' "$W/runtime_build.log" 2>/dev/null | tail -n 1 | tr -d '\\r')
  if [ -n "$line" ]; then
    echo "@@PROG $line"
  else
    echo "@@PROG [0/1] preparando compilacao..."
  fi
  sleep 0.4
done
wait $pid
rc=$?
echo "{EXIT_MARK}$rc"
cp -f "$W/runtime_build.log" "$OUT/runtime_build.log" 2>/dev/null
if [ $rc -eq 0 ] && [ -s {shq(RUNNER_BIN)} ]; then
  mkdir -p "$OUT/bin"
  cp -f {shq(RUNNER_BIN)} "$OUT/bin/ps2EntryRunner"
  echo "BINARIO_OK: $OUT/bin/ps2EntryRunner ($(du -h "$OUT/bin/ps2EntryRunner" | cut -f1))"
fi
tail -n 8 "$W/runtime_build.log"
exit $rc
"""
    import re as _re
    def _on_line(msg: str):
        if on_progress:
            m = _re.match(r"\[(\d+)/(\d+)\]\s*(.*)", msg.strip())
            if m:
                done, total, rest = int(m.group(1)), int(m.group(2)), m.group(3)
                fname = rest.split("/")[-1].split("\\")[-1]
                on_progress(done, total, fname)
    rc, out = _bash(script, timeout=timeout, on_line=_on_line if on_progress else None)
    return _split_exit(rc, out)


def run_runner(slug: str, elf_path: Path, out_dir: Path, seconds: int = 20,
               timeout: float | None = None) -> tuple[int, str]:
    """Executa o ps2EntryRunner (WSLg) por N segundos; log em output/<slug>/runtime.log."""
    out_dir = Path(out_dir)
    w = f"{WSL_ROOT}/{slug}"
    script = f"""set -u
W={shq(w)}
OUT={shq(to_wsl(out_dir))}
BIN="$OUT/bin/ps2EntryRunner"
[ -s "$BIN" ] || {{ echo "ERRO: binario do runtime ausente - compile o runtime PC primeiro (opcao 5)"; exit 3; }}
chmod +x "$BIN"
export DISPLAY="${{DISPLAY:-:0}}"
export WAYLAND_DISPLAY="${{WAYLAND_DISPLAY:-wayland-0}}"
cd "$OUT/bin" || exit 3
timeout {int(seconds)} "$BIN" {shq(to_wsl(elf_path))} > "$OUT/runtime.log" 2>&1
rc=$?
echo "{EXIT_MARK}$rc"
if [ $rc -eq 124 ]; then echo "STATUS: continuou rodando ate {int(seconds)}s (encerrado pelo timeout)"; fi
echo "--- ultimas linhas do runtime.log ---"
tail -n 20 "$OUT/runtime.log"
exit 0
"""
    rc, out = _bash(script, timeout=timeout)
    return rc, out
