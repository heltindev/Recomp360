# Tool audit — Recomp360

Technical registry of the third-party tools that Recomp360 uses, evaluates or plans to use.
The executable source of this registry is `src/external/dependencies.toml`; the **[8] Tools and
licenses** menu shows the same table with the machine's live status (`python recomp360.py tools`).

Audit criteria: **license**, **real status on the machine** (does it compile? does it run?), **what already
works**, **what is missing**, **how Recomp360 uses it**, **decision** (integrate / adapt / postpone).

## Summary table

| Tool | License | Status | Role in Recomp360 | Decision |
|---|---|---|---|---|
| PS2Recomp (`ran-j/PS2Recomp`) | GPL-3.0 | **integrated** (WSL, commit `d21b8ac`) | MIPS R5900 → C++ core + PC runtime | integrate as a separate dependency |
| Ghidra 12.2 + `ghidra-emotionengine-reloaded` | Apache-2.0 (Ghidra) | **integrated** | R5900 RE, functions, CSV | integrate (headless + `DumpInfo.java`) |
| xsdk (`powerpc-xsdk-elf`) | MIT | **integrated** (WSL) | Compiles C++ → `.xex` | integrate (validated with `hello.xex`) |
| Xenia Canary | BSD-3-Clause | **integrated** | Tests `.xex` | integrate |
| Capstone 5.0.7 | BSD-3-Clause | **integrated** (Python) | MIPS32 disassembly in the report | integrate (optional) |
| pyelftools 0.33 | Public Domain | **integrated** (Python) | ELF reading | integrate (optional) |
| PCSX2 2.8.2 | GPL-3.0 | **installed** (not run yet) | Hardware reference | use as a reference, do not incorporate |
| CMake 3.31.6 + Ninja | BSD-3-Clause | **installed** (WSL) | PS2Recomp/runtime build | use |
| ffmpeg | GPL/LGPL | **installed** | `.pss` → `.mp4`, audio | use offline |
| LIEF | Apache-2.0 | **planned** (no wheel for Python 3.15) | More complete ELF | postpone; pyelftools covers it today |
| LLVM | Apache-2.0 WITH LLVM-exception | **evaluated** (not installed) | IR/optimization | **postponed** (no Xbox 360/XEX backend) |
| OpenXeChain / SynthXEX | to verify | **evaluated** (not cloned) | XEX2 format study | reference; xsdk already generates XEX |
| EERecomp (`PS2-Recomp-Tool/EERecomp`) | to verify | **evaluated** (slow clone) | Reference (ELF/R5900/runtime) | audit later |
| Unicorn | GPL-2.0 | **planned** | Emulation for differential tests | postpone |
| Dear ImGui | MIT | **planned** | Future C++ graphical UI | postpone |
| PySide6 | LGPL-3.0 | **planned** | Future Python graphical UI | postpone (current UI is terminal) |

## Details

### 1. PS2Recomp — recompilation core
- **Where**: WSL Debian `/root/PS2Recomp` (clone of `ran-j/PS2Recomp`, commit `d21b8ac`), compiled
  with GCC 14/CMake/Ninja (`build/` recomp+analyzer; `build_runtime/` PC runtime).
- **Use in Recomp360**: `src/integrations/ps2recomp/ps2recomp.py` (via `wsl.exe` + stdin, without
  quoting problems). Each game has `/root/recomp360/<slug>/` with `config.toml`, logs, `output/`.
- **What already works**: `ps2_analyzer` (SCE stubs, jump tables, TOML config) and `ps2_recomp`
  (Downhill Domination: 5.248/5.373 functions, 0 decode failures, 0 unhandled instructions,
  90 MB of C++). `ps2xRuntime` compiles on PC (WSL).
- **What is missing**: runtime validated in a real game (basic GS/VU1/SPU2/IOP), Xbox 360 port.
- **License/conflict**: GPL-3.0. We do not copy PS2Recomp code into Recomp360; it runs
  as a separate program. If we ever distribute derived binaries, comply with the GPL (source etc.).
- **Note**: PS2Recomp's Ghidra export script (`ExportPS2Functions.java`) is
  interactive (GUI); we use our own headless `DumpInfo.java` (CSV `entry,size,name,thunk`).

### 2. Ghidra 12.2 + `ghidra-emotionengine-reloaded` — reverse engineering
- **Where**: `tools\ghidra_12.2_PUBLIC`, JDK 25 (`tools\jdk-25.0.5.1+2`), extension in
  `Ghidra\Extensions\ghidra-emotionengine-reloaded`; `DownhillDomination` project already analyzed
  (5.098 functions; `tools\work\functions.csv`).
- **Use in Recomp360**: `src/integrations/ghidra/ghidra_export.py` + `DumpInfo.java` (in the menu:
  `[g] Export functions via Ghidra (CSV)`), writing `output/<slug>/functions.csv`.
- **Caution**: an ELF path with spaces breaks headless mode (we copy to `%TEMP%\recomp360_ghidra`),
  JDK 25 is required, and the extension must be in `Ghidra\Extensions\ghidra-emotionengine-reloaded`.

### 3. PCSX2 — hardware reference
- **Where**: `tools\pcsx2\pcsx2-qt.exe` (v2.8.2). **Status**: installed; not yet run on this
  machine. **Decision**: use it to compare the original game (PS2) with the recompiled output; never
  incorporate it into the runtime. It does not run PS1 discs.

### 4. xsdk — Xbox 360 compilation
- **Where**: WSL `/root/xsdk` (GCC 15 `powerpc-xsdk-elf`, `xex` tools); `build/samples/hello/hello.xex`
  copied to `output/samples/hello.xex`.
- **Use in Recomp360**: menu [9] / `recomp360.py xenia` tests `hello.xex` on Xenia Canary
  (module loads, main thread runs, process stays alive).
- **What is missing**: generating a game `.xex` — depends on the PS2 runtime on PowerPC (phase 4).

### 5. Xenia Canary — XEX testing
- **Where**: `%TEMP%\nuvio-decoder-smoke\xenia_canary.exe` (portable, `portable.txt`).
- **Use**: `xenia_test()` in `recomp360.py` — redirects stdout to a file (the pipe fills up and
  froze the emulator), waits N seconds, terminates and summarizes: module loaded, main thread,
  log in `output/samples/hello.xex.xenia.log`.

### 6. Capstone + pyelftools — local ELF analysis
- **Use**: `src/core/elf_analyzer/elf_report.py` — header/sections/segments/symbols
  (pyelftools) and MIPS32 instruction histogram (Capstone). Result in
  `output/<slug>/elf_report.txt`.
- **Limitation**: R5900 has MMI/128-bit that Capstone MIPS32 does not decode (they become `.byte`);
  the number is "approximate" and the report says so.

### 7. LIEF, LLVM, SynthXEX, EERecomp, Unicorn, ImGui, PySide6 (evaluated/planned)
- **LIEF**: not installed (no wheel for Python 3.15 on this machine); planned as an alternative
  ELF analyzer. Today `pyelftools` + `ps2disc.py` cover it.
- **LLVM**: postponed. It has no Xbox 360/XEX backend nor Xenon ABI; xsdk (GCC) already compiles and packages.
  Reassess only if we need MIPS → LLVM IR lifting for optimization.
- **OpenXeChain/SynthXEX**: reference for the XEX2 format; xsdk already generates XEX. Clone/audit the
  license when we study our own packaging.
- **EERecomp**: a shallow clone attempt timed out at 90 s; audit license and maturity later
  (it may serve as a reference for analyzer/decoder/runtime).
- **Unicorn**: planned for differential tests of isolated functions (together with PCSX2).
- **Dear ImGui / PySide6**: planned for a future graphical UI; the current UI is the terminal
  menu (`recomp360.py`), which works without installing anything.

## Usage rules
1. A third-party tool **does not enter** the repository without a pinned commit/version, a recorded
   license and a documented form of use (see `src/external/dependencies.toml`).
2. GPL code (PS2Recomp, PCSX2) stays **outside** our code, as an executable/service called
   by Recomp360.
3. Every tool needs a reproducible test on our machine before entering as
   "integrated" (e.g.: `hello.xex` on Xenia, `ps2_recomp` on `SCUS_971.77`).
