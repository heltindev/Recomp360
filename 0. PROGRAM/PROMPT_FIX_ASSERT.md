# Prompt for another AI — fix the Downhill assert/corrupted memory in Recomp360

Copy and paste everything below the line to the other AI.

---

You are an engineering agent working directly on my PC (Windows + WSL) on the **Recomp360** project. Read this entire prompt before editing any file. Work with evidence: verify the real state on the PC, do not trust only this summary, and never claim something works without having actually tested it.

## Goal

Fix the current boot blocker of **Downhill Domination (USA) (Demo)** (PS2) in the diagnostic XEX that runs on Xenia: an **internal game assert fired repeatedly, followed by a jump to the invalid address `0x65737361`** (those bytes are text letters, a classic sign of corrupted memory / an overwritten pointer). The cause has not yet been found and the initial instrumentation did not capture who calls the assert.

Watch out for an important nuance: in the most recent log I checked (`4. XEX_GAMES\downhill_diagnostic.xex.xenia.log`, 29/12/2026 18:02, XEX of 38.227.968 bytes) **there is no assert line at all** (`assertion`, `R360: assert chamado`, `R360: pilha` and `65737361` appear 0 times). In that log the boot reads disc sectors, prints game messages and stops on budget in a loop calling syscall `0x64` (`a0=00000000 a1=00000003`, 297 times), ending with:

```
R360: PAROU: laco longo demais (orcamento) 0x01312D01 (ultimo alvo 0x002582A0)
R360: fim, pc=0x001FF1C0 passos=62; Back sai
```

So your first step is to **reproduce and confirm what today's current blocker is**: the assert/corrupted memory, the syscall `0x64` loop, or both in different runs. Fix the cause based on the log, without a workaround that merely hides the error (simply ignoring the assert, skipping the function or increasing the budget to fake progress does not count — if you use a temporary workaround to reveal the next blocker, make that explicit in the code and in the report).

## What the project is

Recomp360 is a static recompiler **PlayStation 1/2 → C++ → Xbox 360 (XEX)**. Central principle, in my words: **my computer rewrites the code without depending on an AI** — the tool runs locally, offline and deterministically (same game + same version = same result). You (AI) help develop the tool; the tool itself cannot depend on AI at runtime.

Project folder on my PC:

```
C:\Users\hhhel.DESKTOP-3QIFGGI\Documents\Recomp360
├── Recomp360.cmd            whole program: menu/CLI + embedded Python code
│                            (EMBEDDED_PY with the .py files from src/, x360_build.py,
│                             x360_xex.py, tests/ and tools/; do not recreate the loose
│                             .py files or the tests/tools folders)
├── README.md
├── requirements.txt
├── .gitignore
├── 0. PROGRAM\
│   ├── x360_runtime.cpp     minimal Xbox 360 PS2 runtime (where the stubs are)
│   ├── PROMPT_FIX_ASSERT.md   this prompt
│   ├── src\                 only headers/C++ remain on disk; the .py files live
│   │                        embedded in Recomp360.cmd
│   ├── profiles\            TOML profile of each game
│   ├── docs\                PLAN.md, ARCHITECTURE.md, DECISION.md, TOOLS.md
│   └── references\         local study material (do not upload to GitHub)
├── 1. PS2_GAMES\            games: image/ (ISO/BIN/CUE) + disc/ (extracted)
├── 2. REVERSE_ENGINEERING\  analysis, logs, config.toml and recompiled C++ per game
├── 3. XBOX360_CODE\         code prepared for PowerPC/Xenon (xsdk)
└── 4. XEX_GAMES\            final .xex files + downhill_diagnostic.xex.xenia.log
                             + disc.iso (HARDLINK of the original ISO: DO NOT edit,
                               or the original changes too)
```

Private repository: `github.com/heltindev/Recomp360` (`main` branch). Git is not installed on Windows; GitHub is updated by another tool from a copy of the sources — you do not need to push, just leave the right files on the PC and report what changed.

## How to compile and test

- One-button menu: double-click `Recomp360.cmd` (with no arguments it requests UAC/admin mode; with arguments it runs directly). Choosing the game number runs reverse engineering → Xbox 360 code → compile XEX, with progress bars, live log, ETA and resume with Ctrl+C. For Downhill, the menu generates and opens the diagnostic XEX on Xenia.
- Command line:
  - `Recomp360.cmd --status` — dashboard and exits (no UAC)
  - `Recomp360.cmd x360` — compiles PowerPC objects + links the diagnostic XEX (via WSL; `x360 build` and `x360 link` do each step)
  - `Recomp360.cmd test` — embedded suite, must pass **10/10**
  - `Recomp360.cmd xenia <arquivo.xex>` — opens on Xenia Canary
- The PS2→360 build runs in WSL: the C++ recompiled by PS2Recomp is rewritten (SIMDe translates x86 SIMD; 16/32/64-bit memory reads/writes get byteswap because the PS2 is little-endian and the Xbox 360 is big-endian; 128-bit via little-endian 64-bit halves) and compiled with **xsdk** for PowerPC. There are 169 batches; a full compile has measured 277 s with no error, and incremental builds reuse objects in `/root/x360probe/obj` in WSL. PS2Recomp is in `/root/PS2Recomp` in WSL.
- Xenia test log: `4. XEX_GAMES\downhill_diagnostic.xex.xenia.log` (`R360: ...` lines via DbgPrint). Look for `R360: assert chamado`, `R360: pilha`, `R360: jogo:`, `R360: stub`, `R360: syscall`, `R360: PAROU`.
- The screen stays **black** and that is expected: the runtime does not have video yet (GS/VU1). Do not try to "fix the black screen" in this task; the goal is for the boot to advance in the log. The Back button exits the XEX.

## Detailed current boot state (Downhill Domination Demo, PS2)

Already works / already proven:

1. PS2 recompilation (MIPS R5900 → C++) and compilation of the 169 batches for PowerPC with xsdk, with no error.
2. Diagnostic XEX (`4. XEX_GAMES\downhill_diagnostic.xex`) runs on Xenia Canary, finds entry `0x0010A008` and executes recompiled code. **Black screen, does not start the game, no image/sound/controller, not playable.**
3. Byte-order fixes already made and proven: `_mm_extract_epi32(v,0)` returned the high half on big-endian (initial loop `pc=0x0010A12C`); `getRegU32` read the wrong register half and returned 0 as the return address (ended at `pc=0` after `InitAlarm`) — fixed by adjusting the 32-bit reads across all rewritten code. Other 32-bit graphics/vector operations may have the same problem and **have not yet been reviewed** — consider that a strong hypothesis for the corrupted memory.
4. The runtime keeps the EE syscall table in RDRAM (`SetSyscall` installs the game's own routines, which are called back). Boot passes `SetupThread`/`SetupHeap`/`InitAlarm`/`InitThread`.
5. `write`, `memset`, `memcpy` and `memmove` work in the runtime (`0. PROGRAM\x360_runtime.cpp`); the game's own messages appear in the log as `R360: jogo: ...`.
6. `sceSifBindRpc` replies "connected" in a **simulated** way (marks `client->server` at offset 36; there is no real IOP). Without this the game froze waiting for the RPC.
7. `scePadInit`/`sceMcInit` (controller/memory card) are called and are still stubs.
8. The **989snd** sound library wait was beaten with **simulated, game-specific** RPC replies: version 3.0 returned to client `0x75C7E0` function 1, and a return buffer marked with `-1` at the start and end (pointer at `0x276BF8`, count at `0x276BFC`). It produces no audio.
9. `sceCdRead` reads the ISO for real (`game:\disc.iso`, 2048-byte sectors into RDRAM; log `R360: leu setor N x1 -> 004F0080 status 00000000`). The game prints `Size of file TOC 77544` (file index from 0 to 77.544 bytes), `Dialog location 176333` and `controlDataSize: 4915220, sampleTableSize: 49872`.
10. On PC (`ps2EntryRunner` runtime via WSLg) the game already ran the 20 s test without exiting on its own, apparently waiting for the opening MPEG video. That is another path; your focus is the XEX on Xenia.
11. Build speed already solved: LTO off in dev (it blew up WSL RAM) and `register_functions.cpp` compiled separately with `-O0`. Do not re-enable LTO or `-O3` on that file.

The problem:

- In one run, the game fired an **internal assert repeatedly** and then jumped to **`0x65737361`** (ASCII text bytes — corrupted memory, probably a pointer/return address overwritten by data).
- The initial instrumentation **did not capture who calls the assert**: the call does not pass through the instrumented point.
- Instrumentation already present in `0. PROGRAM\x360_runtime.cpp` (check before duplicating):
  - In the `write` stub: if the text starts with `assertion`, a one-time dump of code addresses found on the game stack (`R360: pilha +XXXX = ...`, scanning `sp..sp+0x2000`, aligned values between `0x100008` and `0x290000`, already byteswapped).
  - In `dispatchGuestBranch`: if the target is `0x252778` (the game's assert), logs up to 3 times `R360: assert chamado ra=... a0=... a1=... s0=...`.
- Suggested next step: **record return addresses directly from the game stack** to identify the assert caller and the function corrupting memory.

## Mandatory rules

1. **Never delete games, ISOs, BIN/CUE, existing XEX files or the `references` folder.** Do not edit `4. XEX_GAMES\disc.iso` (hardlink of the original ISO).
2. **No faking results**: no fake XEX, no saying the game runs/plays without proof in the log, no hiding an assert with a silent workaround. A black screen is expected without GS/VU1 — document it, do not disguise it.
3. The simulated RPC replies (`sceSifBindRpc`, 989snd) are a game-specific workaround. You may keep them and even extend them if that is the path, but make it explicit in the code and report that they are a simulation, not a real IOP.
4. Before overwriting any file, check hashes/timestamps: another AI or I may be editing the project at the same time. If a build/test is running, do not interfere; do only light reads and wait.
5. Keep a backup of anything risky you change (e.g.: `arquivo.bak` next to it) and record what changed, file by file.
6. Do not copy third-party code into the project without checking the license and recording it in `0. PROGRAM\src\external\dependencies.toml`. References such as PCSX2/PS2Recomp are for studying behavior, not for pasting code (mind the GPL).
7. Keep the program deterministic and offline: no depending on AI, network or an external service at runtime.
8. When finished: run `Recomp360.cmd --status` and `Recomp360.cmd test` (10/10), regenerate the XEX (`Recomp360.cmd x360` or via the menu), test on Xenia and **update `README.md`** with the real state (what was proven, what is still missing, black screen if it remains). Do not upload games/XEX/binaries to GitHub.

## What I want back (honest report, in simple numbered Portuguese)

1. What the current blocker was when reproduced (assert, syscall `0x64` loop, or other), with the log lines that prove it.
2. The root cause found, with evidence (who calls the assert, which write corrupts memory, or which wrong value the loop waits for) — separating proven fact from hypothesis.
3. What you changed, file by file, and why each change is the right fix (not a workaround).
4. How far the boot got after the fix, with the new log lines (`R360: jogo:`, new stubs, next blocker).
5. Tests actually run: build (how many batches, time), Xenia (log), `Recomp360.cmd test` (10/10 or what failed).
6. What is still missing, in order: next stubs/handlers, threads, controller, memory card, real IOP and GS/VU1 video (the big part, without which the screen stays black).
7. If you cannot fix it: say exactly where you got stuck, what you already ruled out with evidence and what the next concrete experiment is. Do not invent progress.
