# Architecture decision — Recomp360 (hybrid)

Date: 2026-12-29

## Decision
Adopt a **hybrid** architecture:

| Layer | Language | Role |
|---|---|---|
| Frontend / orchestration | **Python** | CLI/UI, ISO extraction, analysis, config generation, reports, calling the tools |
| Recompilation core | **C++** (base: PS2Recomp) | Decode R5900/MMI/VU0-macro and emit C++ per function |
| Compatibility runtime | **C++** | EE memory, syscalls, DMA, IOP, VU1, GS, SPU2, abstract host |
| Compilation backend | **xsdk GCC** (`powerpc-xsdk-elf-gcc`) | Compile the generated C++ + runtime for PowerPC Xenon and package `.xex` |
| Target | **Xbox 360 / Xenia Canary** | Test the `.xex` |

## Role of LLVM (for now: postponed)
- LLVM **has no upstream Xbox 360/XEX backend**; the Xenon ABI (VMX128, alignments,
  calling conventions) and XEX packaging do not come ready-made from it.
- `xsdk` already provides GCC 15 `powerpc-xsdk-elf`, assembler/linker and an XEX tool
  (which is what generated the `hello.xex` that already runs on Xenia).
- Therefore: **do not use LLVM as the main backend now**. Reassess only if we
  need a MIPS→LLVM IR→PPC path with our own passes (e.g.: more aggressive
  MIPS/VU lifting), and even then packaging would remain via xsdk.

## What NOT to do
- Do not try to "compile the PS2 ELF straight to XEX": they are different ISAs, ABIs,
  endianness and hardware.
- Do not embed AI in the final product: Recomp360 is deterministic software; AI/humans
  only write and adjust the source code.
- Do not use Microsoft's proprietary (licensed) XDK; the SDK is the open-source **xsdk**.

## Folder structure (simple, in use)
```
Recomp360/
├── Recomp360.cmd          opens the visual menu on Windows
├── recomp360.py           program: visual menu, CLI, import, reports, actions
├── requirements.txt       optional Python dependencies (capstone, pyelftools)
├── games/<slug>/          one game per folder
│   ├── image/             downloaded image (.iso, .cue+.bin, .zip)
│   ├── disc/              extracted files (ELF + assets)
│   └── README.md          game notes
├── profiles/<slug>.toml   game profile (name, platform, executable, image)
├── output/                results per game: analyzer.log, config.toml, recomp.log,
│   │                      elf_report.txt, functions.csv, runtime_build.log, runtime.log, bin/
│   └── samples/           hello.xex (xsdk) + Xenia test log
├── src/
│   ├── core/
│   │   ├── iso_manager/   ps2disc.py (ISO / BIN+CUE / extraction / PS2 vs PS1 detection)
│   │   └── elf_analyzer/  elf_report.py (pyelftools + Capstone), recon_elf.py (old recon)
│   ├── integrations/
│   │   ├── ps2recomp/     ps2recomp.py (WSL: analyze, recompile, PC runtime, run)
│   │   └── ghidra/        ghidra_export.py + DumpInfo.java (function CSV)
│   ├── runtime/           (to build: EE/memory, hardware, graphics, audio, host pc/x360)
│   ├── compiler/          (xsdk already validated; LLVM postponed)
│   └── external/
│       ├── dependencies.toml   tool registry (license, status, role)
│       └── LICENSES/           third-party tool license texts
├── tools/                 standalone utilities (recon_assets.py, vag2wav.py, disasm_test.py)
└── docs/                  PLAN.md, ARCHITECTURE.md, DECISION.md, TOOLS.md
```

Outside the repository (they stay on the machine/WSL, as separate dependencies):
`/root/PS2Recomp` (GPL-3.0), `/root/xsdk` (MIT), `/root/recomp360/<slug>/` (per-game
work in WSL) and `tools\` in the Windows profile (Ghidra, JDK, PCSX2, portable Xenia).

## Consequences
- The work already started (Ghidra, PS2Recomp, xsdk, Python scripts) is all reused.
- The runtime needs to be born **portable** (host interface) so the PC host can later be
  swapped for the Xbox 360 host without rewriting the emulated PS2 logic.
