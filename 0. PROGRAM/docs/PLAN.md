# Plan — Recomp360

## Initial target
**Downhill Domination (USA)** — `SCUS_971.77` (PS2, Incog Inc. engine, stripped ELF of 1,69 MB).

## Modular architecture (as it is on disk)

```
Recomp360/                      (see README.md for the full tree)
├── recomp360.py                visual menu + CLI (Python)
├── games/<slug>/               image/ + disc/ + README.md per game
├── profiles/<slug>.toml        profile per game
├── output/<slug>/              logs, config.toml, elf_report, functions.csv, bin/
├── src/core/iso_manager/       ISO / BIN+CUE extraction, PS2 vs PS1 detection
├── src/core/elf_analyzer/      ELF report (pyelftools + Capstone)
├── src/integrations/           ps2recomp (WSL) and ghidra (headless)
├── src/runtime/                (to build) EE memory, hardware, graphics, audio, host pc/x360
├── src/compiler/               (xsdk validated; LLVM postponed)
└── src/external/               dependencies.toml + LICENSES

External dependencies (outside the repo):
  WSL /root/PS2Recomp           MIPS R5900 -> C++ core + ps2xRuntime (GPL-3.0)
  WSL /root/xsdk                PowerPC toolchain -> .xex (MIT)
  WSL /root/recomp360/<slug>/   per-game working folder (config, C++ output, build)
  Windows tools\                Ghidra 12.2 + JDK 25, PCSX2, portable Xenia Canary
```

### Per-game compatibility layer
Each game has:
- `profiles/<slug>.toml` + `output/<slug>/config.toml` (stubs, syscall addresses, patches)
- `overrides.cpp` (game-specific runtime hooks — planned, does not exist yet)
- `games/<slug>/disc/` (assets in the original format — the recompiled code reads the same formats)

## Phases

### Phase 0 — xsdk → XEX → Xenia pipeline (completed)
- [x] Finish the `powerpc-xsdk-elf` toolchain (WSL Debian)
- [x] xsdk `make` + samples (`/root/xsdk/build/samples/hello/hello.xex`, 397.312 bytes)
- [x] Compile `hello.xex`/`cube.xex`
- [x] Run on Xenia Canary: module loaded (`GAME:\hello.xex`), main thread ran and stayed alive for 12 s (no crash). Xenia `unknown GPU register` warnings in the sample.

### Phase 1 — Reconnaissance (completed)
- [x] ELF: MIPS LE, entry `0x0010a008`, 24 DVP overlays, `.vutext` 41 KB, no symbols
- [x] 5.098 functions in Ghidra 12.2 + `ghidra-emotionengine-reloaded` extension
- [x] Asset inventory (`.ngp`, `.tex`, `.ptr`, `.rtx`, `.vpk`, `.pss`, `.vag`, `.skx`, `.pts`...)
- [x] `vag2wav.py` (VAG -> WAV) and PSS -> MP4 via ffmpeg

### Phase 2 — Static recompilation experiment (almost completed)
- [x] Compile PS2Recomp (recomp + analyzer) in WSL
- [x] Export Ghidra functions (our own headless `DumpInfo.java` script -> CSV; PS2Recomp's
      `ExportPS2Functions.java` is interactive/GUI). 5.098 functions in the
      `DownhillDomination` project; the integration re-exports via the `[g]` menu.
- [x] Run `ps2_analyzer` and `ps2_recomp` on `SCUS_971.77` (via menu/`recomp360.py`)
- [x] Measure: 5.248/5.373 functions translated (97,7%), 90 MB of C++, 126 stubs, 0 decode
      failures, 0 unhandled instructions, 494 warnings (JR/JALR -> fallback)
- [ ] Compile the generated C++ + `ps2xRuntime` on PC (`ps2EntryRunner`, LTO link) — in progress
- [ ] First run on PC (WSLg) and record what the runtime covers (GS? VU1? IOP? audio? CDVD?)
- [x] Organization: `games/<slug>/`, `profiles/`, `output/`, visual menu `recomp360.py` +
      `Recomp360.cmd`, integrations (PS2Recomp via WSL, Ghidra, Xenia, Capstone/pyelftools)
- [x] Tool audit in `docs/TOOLS.md` + `src/external/dependencies.toml`
- [ ] Light PS2 test game: Pong: The Next Level is PS1 (PS-X EXE), out of scope — choose
      a real PS2 game (preferably CD-ROM) to validate the full flow

### Phase 3 — PS2 runtime on PC (iteration)
- [ ] Feed CDVD/VFS with the game's extracted files
- [ ] IOP: run the `.irx` files (989snd, cdvdstm, libsd) or HLE
- [ ] VU1: interpret/compile `.vutext` microcode
- [ ] GS: GIF packets -> render (raylib/OpenGL)
- [ ] Audio: SPU2/989snd -> PCM
- [ ] Goal: reach the game's first screen on PC

### Phase 4 — Port the runtime to Xbox 360 (xsdk)
- [ ] x360 host layer: files (XAM), input (XInput), audio, threads
- [ ] Endianness: little-endian PS2 memory on big-endian PowerPC (read/write helpers with swap)
- [ ] MMI 128-bit: VMX128 or scalar emulation
- [ ] DVP overlays: recompile each overlay at its load address
- [ ] GS -> Xenos (vulkan4xenon or xsdk D3D9): shaders and pipeline
- [ ] Compile with `powerpc-xsdk-elf` and generate `.xex`
- [ ] Run on Xenia Canary

### Phase 5 — Playability
- [ ] Boot to the menu
- [ ] Load a track (`.ngp/.tex/.skx`)
- [ ] 3D render + physics + audio
- [ ] Package assets (STFS/game directory on Xenia)

## Known risks
- VU1 is custom microcode loaded at runtime; it needs a VU1 interpreter/compiler.
- The GS is a year-2000 GPU with a fixed path (draws via GIF packets); mapping it to Xenos shaders is the biggest effort.
- Stripped ELF: requires mapping stubs by address (Ghidra + analyzer).
- Dynamically loaded DVP overlays do not appear as static functions in the main ELF.
- The PS2Recomp runtime is experimental and has poor VU/GS performance.
- Xbox 360: 512 MB RAM, big-endian, xsdk toolchain with limited C++; `vulkan4xenon` is immature.

## PS2 strategy — static recompilation with native substitution (29/12/2026)

User's decision, recorded without changing the current priority: **finish Pong
(PS1) first**, because it validates compiler, XEX, image and controller with
less complexity. The PS2 work below only starts afterwards.

Central idea: recompiled game code; graphics, audio and disc reading
rewritten directly for the Xbox 360, without emulating the PS2 hardware piece by piece.

1. **PC base**: Downhill Domination running with PS2Recomp as a comparison
   reference.
2. **Measurement**: record the most-called functions, VU1 microprograms and GS modes
   used.
3. **Native first**: replace SCE disc/audio/controller/
   synchronization stubs with 360 functions.
4. **Graphics**: translate GS packets to the 360 GPU, batching draws
   and caching converted textures.
5. **VU1**: convert each microprogram to C++ with VMX128; later, if
   worthwhile, vertex shaders.
6. **Cores**: one for the game, one for geometry, one for submitting graphics
   and audio.
7. **Compiler last**: -O2/-O3, PGO if xsdk supports it, optimize only
   what measurement points to.

Realistic goal: scene on screen → menu → track at 30 fps. If a simple track stays
well below that after steps 4–6, stop the 360 port and stay with the PC
version. No guarantee of running smoothly; a long project.

## Step plan — from the diagnostic XEX to the game running (29/12/2026)

Plan provided by the user to get from the current diagnostic XEX
(`0. PROGRAM/x360_runtime.cpp`) to *Downhill Domination* actually running
on Xbox 360 / Xenia. Recorded without deleting the phases/strategy above; where the
work has already advanced (timers, basic DMAC/GIF, controller via `XamInputGetState`,
`sceCdSt*` streaming), the corresponding item is to complete/validate, not redo.

### Step 1 — Stabilize the boot and the EE kernel (short term)
1. **Audit byte order (big-endian × little-endian):** review 32/64/128-bit
   vector/graphics operations in the rewrite script
   (`x360_build.py`, embedded in `Recomp360.cmd`), since the PS2 is LE and the
   Xbox 360 is BE.
2. **Emulate the EE register basics (`0x1000xxxx`):**
   - Timers (`0x10000000`–`0x10001800`): already have a simple counter; complete
     mode/compare/overflow.
   - `INTC` (`0x1000F000`/`0x1000F010`) and VBlank interrupt (for
     `sceGsSyncV` and handlers registered by the game).
   - `DMAC` (`0x10008000`–`0x1000E010`) with free/busy channel status
     so it does not hang waiting for a transfer.
3. **EE threads and semaphores:** properly implement `CreateThread`,
   `StartThread`, `WakeupThread`, `SleepThread`, `CreateSema`, `WaitSema` and
   `SignalSema` (runtime still single-threaded, kernel stubs returning `0`).

### Step 2 — Unblock the opening video flow (`sceMpeg*` + `sceCdSt*`)
4. **Full CD/DVD streaming:** `sceCdStStart`/`sceCdStRead` already read
   `game:\disc.iso`; validate ring buffer, seek and EOF in `sceCdStRead`.
5. **`sceMpeg*` demuxer and decoder:** implement `sceMpegDemuxPssRing`
   (separate MPEG-2 video and PSS audio) and frame decoding — or,
   initially, an honest diagnostic bypass to test the game beyond the
   opening before porting the MPEG-2/IPU decoder.

### Step 3 — Minimal graphics pipeline: DMA → GIF → GS
6. **DMA parser (`CHCR`, `MADR`, `QWC`, `TADR`)** for the **GIF
   (ch2)** and **VIF1 (ch1)** channels, following DMA tags (`cnt`, `ref`, `next`, `call`,
   `ret`, `end`).
7. **GIF parser** (`PACKED`, `REGLIST`, `IMAGE`) extracting internal GS
   registers (`FRAME`, `ZBUF`, `TEX0`, `PRIM`, `RGBAQ`, `XYZ2`,
   `BITBLTBUF`, `TRXPOS`, `TRXREG`, `TRXDIR`).
8. **Minimal GS rasterizer on `xsdk`:**
   - First only **2D sprites, flat triangles and texture upload**
     (enough for menus, logos and HUD).
   - Then **UV/textures, alpha blending, scissor, z-buffer and CLUT**.
   - Real framebuffer via `xsdk_gpu` + `xsdk_present` (console) /
     `xsdk_gpu_swap` (Xenia).

### Step 4 — 3D geometry: VIF1 + VU1
9. **VIF1 parser** (`UNPACK`, `STCYCL`, `STMOD`, `MSCAL`, `MSCNT`, `MPG`,
   `DIRECT`) sending data and microprograms to VU1.
10. **VU1 microprogram execution:** interpreter (simpler to
    validate) or static recompilation of `.vutext`/`MPG` to
    C++/AltiVec/VMX128, generating `XGKICK` commands for the GIF parser.

### Step 5 — Real IOP and audio (`989snd` / SPU2)
11. **Replace the simulated RPCs** (`sceSifBindRpc`, `sceSifCallRpc`,
    `sceSifCheckStatRpc` for `0x75C7E0`, `0x4CAAC0`, `0x75C740`,
    `0x75C790`, `0x4C6040`).
12. **Audio subsystem (SPU2/ADPCM):** decode PS-ADPCM (VAG/989snd streams)
    and mix the channels into the `xsdk/audio.h` output.

### Step 6 — Controller, memory card and optimization
13. **Full controller:** refine `scePadRead` (already connected to
    `XamInputGetState`), button pressure/vibration (`XamInputSetState`) and
    disconnect states.
14. **Memory Card (`sceMc*`):** map a virtual save to a local file in
    Xbox 360 storage.
15. **Performance and tests:** reduce `byteswap`/checkpoint overhead,
    validate against PCSX2 and update `README.md` at each proven step.

**Recorded practical recommendation:** start with **Step 1.2 + 3.6** — log and
interpret the real `DMAC` writes at `0x10009000`/`0x1000A000` and
`GIF`/`VIF1` at `0x10003020`/`0x10003C00` that already appear in the Xenia log,
because that shows exactly the first packets *Downhill
Domination* tries to send to the screen.
