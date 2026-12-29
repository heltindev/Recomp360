#!/usr/bin/env python3
"""Gera stubs, embute o ELF e linka o XEX de diagnostico. Rodar depois do x360_build.py."""
import re, shutil, subprocess, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
PROJ = HERE.parent
W = Path("/root/x360probe")
R = "/root/PS2Recomp/ps2xRuntime"
RT = W / "rt"
RT.mkdir(exist_ok=True)

elfs = [p for p in PROJ.glob("*PS2_GAMES/Downhill*/disc/**/SCUS_*") if p.is_file()]
if not elfs:
    sys.exit("ERRO: executavel SCUS_* do Downhill nao encontrado")

need = (W / "need.txt")
objs = sorted((W / "obj").glob("*.o"))
nm = "/root/xsdk-gcc/bin/powerpc-xsdk-elf-nm"
out = subprocess.run([nm, "-C", *map(str, objs)], capture_output=True, text=True, check=True).stdout
pat = re.compile(r"^\s+U (ps2_stubs|ps2_syscalls)::(\w+)\(unsigned char\*, R5900Context\*, PS2Runtime\*\)$", re.M)
stubs = sorted(set(pat.findall(out)))
code = ['#include "ps2_runtime.h"', "void r360_stub(const char *, R5900Context *);"]
for ns, name in stubs:
    code.append(f'namespace {ns} {{ void {name}(uint8_t *, R5900Context *c, PS2Runtime *) {{ r360_stub("{name}", c); }} }}')
(RT / "stubs.cpp").write_text("\n".join(code) + "\n")
(RT / "elf.S").write_text(f'.section .rodata\n.balign 16\n.globl game_elf\ngame_elf:\n.incbin "{elfs[0]}"\n')
shutil.copy(HERE / "x360_runtime.cpp", RT / "runtime.cpp")

inc = [W / "shim", W / "simde", "/root/xsdk/include", f"{R}/include", f"{R}/src/lib/Kernel",
       "/root/PS2Recomp/ps2xIOP/include"]
(RT / "CMakeLists.txt").write_text(f"""cmake_minimum_required(VERSION 3.25)
project(downhill C CXX ASM)
add_executable(downhill runtime.cpp stubs.cpp elf.S)
set_target_properties(downhill PROPERTIES CXX_STANDARD 23 CXX_EXTENSIONS ON)
target_include_directories(downhill PRIVATE {' '.join(map(str, inc))})
target_compile_options(downhill PRIVATE -maltivec -O1)
target_link_libraries(downhill PRIVATE {' '.join(map(str, objs))})
xsdk_add_xex(downhill)
""")
for cmd in (["cmake", "-S", str(RT), "-B", str(RT / "build"), "-G", "Ninja",
             "-DCMAKE_TOOLCHAIN_FILE=/root/xsdk/cmake/xsdk.cmake"],
            ["cmake", "--build", str(RT / "build")]):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        log = r.stdout + r.stderr
        (W / "link.log").write_text(log)
        errors = [l[-250:] for l in log.splitlines() if re.search("error|undefined|truncated|overflow", l, re.I)]
        sys.exit("\n".join(errors[:20] or log.splitlines()[-20:]) + f"\nFALHOU; log: {W / 'link.log'}")
xex = next((RT / "build").rglob("downhill.xex"))
dest = next(PROJ.glob("*XEX_GAMES")) / "downhill_diagnostico.xex"
shutil.copy(xex, dest)
print(f"XEX: {dest} ({dest.stat().st_size} bytes)")
