#!/usr/bin/env python3
"""Reescreve o C++ do PS2Recomp para o Xbox 360 e compila os objetos (xsdk).
Deterministico e offline. Uso (no WSL): python3 x360_build.py [limite_de_lotes]
Gera so os .o: ainda falta o runtime 360 para linkar o XEX."""
import re, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

R = Path("/root/PS2Recomp/ps2xRuntime")
W = Path("/root/x360probe")
SHIM, UNITY, OBJ = W / "shim", W / "unity", W / "obj"
CXX = "/root/xsdk-gcc/bin/powerpc-xsdk-elf-g++"
BATCH, JOBS = 32, 6

def write_if_changed(path, text):
    if not path.exists() or path.read_text() != text:
        path.write_text(text)

def rewrite_header():
    """PS2 e little-endian e o 360 big-endian.

    - Acessos de memoria 16/32/64 bits: byteswap.
    - 128 bits (LQ/SQ): monta/desmonta por metades de 64 bits little-endian.
    - Ps2ExtractEpi32: no AltiVec big-endian a palavra 0 e a mais significativa
      da metade baixa; o indice x86 i vira i^1 (provado no Xenia em 29/12/2026:
      extract32_0 de 0x1122334455667788 devolvia 0x11223344, nao 0x55667788).
    """
    src = (R / "include/ps2_runtime_macros.h").read_text()
    done = 0
    for bits in (16, 32, 64):
        pat = re.compile(r"static inline [\w ]+ Ps2Fast(?:Read|Write)%d\(.*?\n\}" % bits, re.S)
        def fix(m):
            nonlocal done
            done += 1
            body = m.group(0)
            if "Ps2FastRead" in body:
                return body.replace("return value;", "return std::byteswap(value);")
            return body.replace("{", "{\n    value = std::byteswap(value);", 1)
        src = pat.sub(fix, src)
    if done != 6:
        sys.exit(f"ERRO: esperava reescrever 6 funcoes de memoria, achei {done}")
    # Extract de 32 bits: troca o indice dentro de cada metade de 64 bits.
    src, n = re.subn(r"return _mm_extract_epi32\(v, (\d)\);",
                     lambda m: f"return _mm_extract_epi32(v, {int(m.group(1)) ^ 1});", src, count=4)
    if n != 4:
        sys.exit(f"ERRO: esperava reescrever 4 extracts de 32 bits, achei {n}")
    # 128 bits por metades de 64 little-endian (extract/set de 64 sao corretos).
    read128 = """static inline __m128i Ps2FastRead128(const uint8_t *rdram, uint32_t addr)
{
    const uint32_t offset = (addr & ~0xFu) & PS2_RAM_MASK;
    uint64_t lo, hi;
    std::memcpy(&lo, rdram + offset, 8);
    std::memcpy(&hi, rdram + ((offset + 8) & PS2_RAM_MASK), 8);
    return _mm_set_epi64x((int64_t)std::byteswap(hi), (int64_t)std::byteswap(lo));
}"""
    write128 = """static inline void Ps2FastWrite128(uint8_t *rdram, uint32_t addr, __m128i value)
{
    const uint32_t offset = (addr & ~0xFu) & PS2_RAM_MASK;
    uint64_t lo = std::byteswap((uint64_t)_mm_extract_epi64(value, 0));
    uint64_t hi = std::byteswap((uint64_t)_mm_extract_epi64(value, 1));
    std::memcpy(rdram + offset, &lo, 8);
    std::memcpy(rdram + ((offset + 8) & PS2_RAM_MASK), &hi, 8);
}"""
    src, n1 = re.subn(r"static inline __m128i Ps2FastRead128\(.*?\n\}", read128, src, count=1, flags=re.S)
    src, n2 = re.subn(r"static inline void Ps2FastWrite128\(.*?\n\}", write128, src, count=1, flags=re.S)
    if (n1, n2) != (1, 1):
        sys.exit(f"ERRO: reescrita 128 bits falhou ({n1}, {n2})")
    write_if_changed(SHIM / "ps2_runtime_macros.h", src)

def main():
    for d in (SHIM, UNITY, OBJ):
        d.mkdir(parents=True, exist_ok=True)
    write_if_changed(SHIM / "immintrin.h",
        "#pragma once\n#define SIMDE_ENABLE_NATIVE_ALIASES\n#include <simde/x86/sse4.1.h>\n")
    for h in ("mmintrin", "xmmintrin", "emmintrin", "pmmintrin", "tmmintrin", "smmintrin"):
        write_if_changed(SHIM / f"{h}.h", "#include <immintrin.h>\n")
    rewrite_header()

    runner = R / "src/runner"
    srcs = sorted(p for p in runner.glob("*.cpp") if p.name not in ("main.cpp", "register_functions.cpp"))
    units = []
    for i in range(0, len(srcs), BATCH):
        group = srcs[i:i + BATCH]
        u = UNITY / f"u{i // BATCH:04d}.cpp"
        write_if_changed(u, "".join(f'#include "{p}"\n' for p in group))
        units.append((u, group, "-O1"))
    units.append((runner / "register_functions.cpp", [runner / "register_functions.cpp"], "-O0"))
    if len(sys.argv) > 1:
        units = units[:int(sys.argv[1])]

    flags = ["-mcpu=cell", "-fno-pic", "-maltivec", "-std=gnu++23", f"-I{SHIM}", f"-I{W}/simde",
             "-I/root/xsdk/include", f"-I{R}/include", f"-I{R}/src/lib/Kernel",
             "-I/root/PS2Recomp/ps2xIOP/include"]
    header_time = (SHIM / "ps2_runtime_macros.h").stat().st_mtime

    def build(item):
        unit, group, opt = item
        obj, log = OBJ / (unit.stem + ".o"), OBJ / (unit.stem + ".log")
        newest = max([header_time, unit.stat().st_mtime] + [p.stat().st_mtime for p in group])
        if obj.exists() and obj.stat().st_mtime >= newest:
            return unit.name, True
        obj.unlink(missing_ok=True)
        with log.open("w") as f:
            rc = subprocess.run([CXX, *flags, opt, "-c", str(unit), "-o", str(obj)], stderr=f).returncode
        return unit.name, rc == 0

    start, bad = time.time(), []
    with ThreadPoolExecutor(JOBS) as pool:
        for n, (name, ok) in enumerate(pool.map(build, units), 1):
            if not ok:
                bad.append(name)
            print(f"[{n}/{len(units)}] {'ok   ' if ok else 'FALHA'} {name}", flush=True)
    print(f"FIM: {len(units) - len(bad)} ok, {len(bad)} com erro, {int(time.time() - start)} s; logs em {OBJ}")
    sys.exit(1 if bad else 0)

if __name__ == "__main__":
    main()
