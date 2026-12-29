#!/usr/bin/env python3
"""Rewrites the PS2Recomp C++ for the Xbox 360 and compiles the objects (xsdk).
Deterministic and offline. Usage (in WSL): python3 x360_build.py [batch_limit]
Only generates the .o files: the 360 runtime is still needed to link the XEX."""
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
    """The PS2 is little-endian and the 360 is big-endian.

    - 16/32/64-bit memory accesses: byteswap.
    - 128 bits (LQ/SQ): assembled/disassembled as little-endian 64-bit halves.
    - Ps2ExtractEpi32: on big-endian AltiVec, word 0 is the most significant
      word of the low half; the x86 index i becomes i^1 (proven on Xenia on 2026-12-29:
      extract32_0 of 0x1122334455667788 returned 0x11223344, not 0x55667788).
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
        sys.exit(f"ERROR: expected to rewrite 6 memory functions, found {done}")
    # 128 bits as little-endian 64-bit halves (64-bit extract/set are correct).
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
        sys.exit(f"ERROR: 128-bit rewrite failed ({n1}, {n2})")
    write_if_changed(SHIM / "ps2_runtime_macros.h", src)

def main():
    for d in (SHIM, UNITY, OBJ):
        d.mkdir(parents=True, exist_ok=True)
    write_if_changed(SHIM / "immintrin.h",
        "#pragma once\n#define SIMDE_ENABLE_NATIVE_ALIASES\n#include <simde/x86/sse4.1.h>\n"
        "#undef _mm_extract_epi32\n#define _mm_extract_epi32(v, i) simde_mm_extract_epi32((v), (i) ^ 1)\n"
        "#undef _mm_cvtsi128_si32\n#define _mm_cvtsi128_si32(v) simde_mm_extract_epi32((v), 1)\n")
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
            print(f"[{n}/{len(units)}] {'ok   ' if ok else 'FAIL '} {name}", flush=True)
    print(f"DONE: {len(units) - len(bad)} ok, {len(bad)} with errors, {int(time.time() - start)} s; logs in {OBJ}")
    sys.exit(1 if bad else 0)

if __name__ == "__main__":
    main()
