# Recomp360

**Recomp360 is an open-source tool that translates PlayStation 1 and PlayStation 2 games into Xbox 360 programs (`.xex` files) — ahead of time, on your computer.**

> **Honest status up front:** this project is in development and **no game is playable yet**.
> What already works is real and tested (see "What already truly works" below): games have
> been translated, Xbox 360 files have been generated, and those files open and run the
> game's opening code ("boot") in the Xenia emulator. What is still missing is mainly the
> part that draws the game's picture on screen, plus full sound, controller, memory card
> and more games. This README explains everything in plain language first, then gives the
> full technical details at the end — nothing is hidden.

> **Bring your own games.** Recomp360 does **not** include any game, game assets or BIOS.
> You supply a disc image of a game you own. Do not redistribute games or assets.
> This is a personal reverse-engineering / recompilation study project.

> **No AI at runtime.** Recomp360 does not use AI while it runs: everything runs offline
> and deterministically — the computer itself rewrites the code using the rules and
> analysis programmed into the tool. Same game + same version = same result.
> Third-party tools are registered in `0. PROGRAM/src/external/dependencies.toml` and
> `0. PROGRAM/docs/TOOLS.md`.

## What is Recomp360, in simple language?

Imagine a book written in a language you do not speak. There are two ways to read it:

1. **Hire a live interpreter.** Someone sits next to you and translates every sentence
   out loud, in real time, while you read. That is what an **emulator** does: it pretends
   to be the original console, translating the game's instructions on the fly, every
   second, for as long as you play. It works for almost any game, but the interpreter
   has to keep up with the reading speed.
2. **Translate the book once, in advance.** A translator produces a complete new edition
   in your language. After that, you just read it directly — no interpreter needed.
   That is **static recompilation**, and that is what Recomp360 does.

A PlayStation 1/2 game is a program written for the PlayStation's processor (a MIPS
chip). The Xbox 360 has a completely different processor (a PowerPC chip), so it cannot
run that program directly — just like you cannot read a book in a language you do not
know. Recomp360 reads the game's program, translates it instruction by instruction into
C++ (a programming language both worlds understand), and then compiles that C++ into a
real Xbox 360 program (an `.xex` file) using the open-source **xsdk** toolchain.

There is a catch, and it is the hard part of this project: a game is not only its
program. It also constantly talks to the console's hardware — "draw this triangle",
"play this sound", "read the controller", "load the next level from the disc". On the
Xbox 360 none of that hardware exists, so Recomp360 also needs a **runtime**: a layer of
new code that listens to those requests and answers them the Xbox 360 way. Think of it
as the translated book's footnotes and glossary: the story is translated, but someone
still has to explain the references. Building that runtime — graphics (GS/VU1 on PS2,
GPU on PS1), sound, controller, memory card, disc reading — is most of the remaining
work, and this README is honest about exactly how far it has gotten.

So, to be clear:

- Recomp360 is **not an emulator**. It does not pretend to be a PlayStation while you
  play; it converts the game beforehand into an Xbox 360 program.
- It is **not a magic converter** either. Each game may need fixes, and today **no game
  is playable yet** — the translated games start up and run their opening code, but you
  cannot play them.
- It **does not include games or a BIOS**. You bring your own disc image.

## What it does, step by step (folders 0 to 4)

The project folder is organized like a small factory line. Each numbered folder is one
stage:

| Folder | What it is, in plain language |
|---|---|
| `0. PROGRAM/` | The factory itself: the tool's source code, game profiles, documentation (`0. PROGRAM/docs/`), and local study material (`0. PROGRAM/references/`). You normally do not need to touch it. |
| `1. PS2_GAMES/` | The loading dock: your games go here, one folder per game, with the disc image (`.iso`, `.cue`+`.bin`, `.zip`) in `image/` and the extracted disc files in `disc/`. |
| `2. REVERSE_ENGINEERING/` | The inspection lab: analysis results per game — logs, `config.toml`, disc info, backups, and the translated C++ code. |
| `3. XBOX360_CODE/` | The translation desk for the Xbox 360: code prepared for the 360's processor (CMake project, Xenon/PowerPC runner, headers and sources ready for the xsdk). |
| `4. XEX_GAMES/` | The shipping shelf: the final `.xex` files generated, ready to open in Xenia or (one day) on a real Xbox 360. |

And the work itself flows like this when you pick a game in the menu:

1. **Reverse engineering** — the disc is extracted, the game's executable is identified,
   and the program is analyzed (how many functions it has, which system libraries it
   calls, and so on). Results land in `2. REVERSE_ENGINEERING/`.
2. **Xbox 360 code** — the game program is translated to C++ and prepared for the
   Xbox 360 in `3. XBOX360_CODE/<game>/`.
3. **Compiling → XEX** — the xsdk compiles everything into an `.xex` in `4. XEX_GAMES/`
   and opens it in Xenia so you can see how far it gets.

While this runs, two progress bars show the work live, file by file, with a **spinner**,
percentage, **time estimate (ETA)**, total time when finished, and a scrolling log of the
files being extracted/rewritten/compiled under each bar. **Ctrl+C** cancels and returns
to the menu; on the next run, finished steps and already-compiled files are reused
(resume), so you do not start from zero.

### The two translation engines (PS2 and PS1)

- **PlayStation 2 games** are translated with the help of **PS2Recomp** (an existing
  open-source recompiler, GPL-3.0, kept separate — see the license section), which
  turns the PS2 program (MIPS R5900) into C++. Recomp360 then rewrites that C++ for the
  Xbox 360's byte order, adds its own runtime (`0. PROGRAM/x360_runtime.cpp`), and
  compiles it with the xsdk.
- **PlayStation 1 games** use Recomp360's own engine, in `0. PROGRAM/src/engine/ps1/`
  (PS-X executable analysis, MIPS R3000A decoder, path/CFG analysis and recompilation
  emitter), with a per-platform router in `0. PROGRAM/src/engine/router.py`.

## What already truly works (with evidence)

Everything below was actually run and checked on 29/12/2026. If something is not listed
here as working, assume it does not work yet.

- ✅ **The one-button menu works.** Double-click `Recomp360.cmd`, pick the game number,
  and the whole process runs with live progress (spinner/ETA/log, resume with Ctrl+C).
  The embedded test suite passes **10/10** (`Recomp360.cmd test`).
- ✅ **The Xbox 360 toolchain works end to end.** The xsdk's sample `hello.xex` loaded
  and ran in Xenia Canary (validated on 29/12/2026), proving the
  compile → `.xex` → Xenia path.
- ✅ **Disc extraction works** for ISO and BIN/CUE images.
- ✅ **A PS2 game was translated:** *Downhill Domination (USA) (Demo)* — 5.248 of 5.373
  functions translated (97,7%), producing about 90 MB of C++, with 0 failures.
- ✅ **A PS2 diagnostic XEX exists and runs:** `4. XEX_GAMES/downhill_diagnostic.xex`
  opens in Xenia, executes the translated game code, reads the real disc image, prints
  the game's own messages, plays the opening audio stream, and shows a **diagnostic
  screen** (a dashboard with technical info — not the game's picture). It does **not**
  start the game properly and is **not playable**: there is no full GS/VU1 video yet,
  sound and controller are only partial. Details in the technical section below.
- ✅ **A PS1 game was translated and its boot runs on "Xbox 360":** *Pong: The Next
  Level* (PS1) was recompiled (803 functions, 117.104/117.104 instructions in one
  generation; 804 functions, 117.081/117.081 with an extra entry in another), its boot
  executed in the PC diagnostic runner, and the `.xex` generated with the xsdk **opened
  and executed the boot in Xenia Canary**, keeping the title alive. It is still **not
  playable**: PS1 GPU/CD/audio/controller emulation is missing, so there is no game
  picture.
- ✅ **Another PS2 game was translated:** *Pink Pong (Europe)* — 3.014/3.221 functions
  (93,6%), 51 MB of C++. Its PC runtime hit a known callback-stack error that has a
  defensive fix applied but **not yet proven** (the game image was missing at retest).

## What is still missing to finish the project

In plain language, in order of importance:

1. **The game's picture (video).** This is the big one. On PS2, the graphics chip (GS)
   and its geometry partner (VU1) are not fully implemented: today there is a diagnostic
   screen and the first real graphics packets from the game are being decoded, but no
   full GS/VU1 video — so you do not see the game itself. On PS1, the GPU is not
   emulated yet either. Without this, nothing is playable, no matter how well the
   translation works.
2. **Full sound.** The PS2 opening audio stream already plays, but real IOP/SPU2 sound
   (the PS2's sound subsystem and its second processor) is not done; several sound
   replies are still simulated for this specific game. PS1 audio (SPU) is only a stub
   plan so far.
3. **Controller.** Partial: on PS2, controller initialization and reading are wired to
   the Xbox 360 controller (`XamInputGetState`), but pressure/vibration/disconnect
   handling still needs refinement. On PS1, mapping the Xbox 360 pad to the PS1 pad
   (SIO) is still to do.
4. **Memory card.** Initialization exists as a stub; mapping a virtual save to a local
   file on Xbox 360 storage is still to do (PS2 `sceMc*`).
5. **IOP (the PS2's second processor).** Several system replies (RPC) are simulated
   with game-specific answers instead of a real IOP. Replacing those simulations with
   real behavior is required for other games to work.
6. **Opening video decoding (PS2).** The opening movie stream is read and its audio
   plays, but the MPEG-2/IPU video decoder is not implemented yet, so the movie picture
   does not appear.
7. **More games.** Only three games have been through the pipeline so far (Downhill
   Domination Demo and Pink Pong on PS2, Pong on PS1). Other games will need profiles,
   testing and fixes; PS3 is only an idea for someday, nothing is implemented.
8. **Real console testing.** Everything so far was tested in Xenia Canary, not on a
   real Xbox 360 (RGH/JTAG).
9. **Polish:** a graphical interface (today it is a terminal menu), automating the
   recompile → build-xex → test-in-Xenia cycle in one command with a report, and
   automatic handling of new indirect jumps on PS1.

The detailed stage plan (boot/kernel, opening video, DMA → GIF → GS graphics, VIF1/VU1
geometry, IOP/audio, controller/memory card/optimization) is in
`0. PROGRAM/docs/PLAN.md` and summarized in the technical section below.

## How to use

### Requirements

- **Windows** with **Python 3.11+** installed (the menu/CLI is Python, embedded in
  `Recomp360.cmd`; it uses only the standard library — no mandatory dependencies).
  Optional: `capstone` and `pyelftools` for the ELF report
  (`pip install -r requirements.txt`).
- **WSL** (Debian) — the heavy lifting (PS2Recomp, xsdk builds) runs there.
- **PS2Recomp** in WSL (`/root/PS2Recomp`) — the PS2 translation core (GPL-3.0,
  separate dependency, not included in this repository).
- **xsdk** in WSL (`/root/xsdk`) — the open-source Xbox 360 toolchain that compiles
  the C++ and generates the `.xex`.
- **Xenia Canary** — to test the generated `.xex` files.
- **Your own game disc image** (`.iso`, `.cue`+`.bin` or `.zip`) in `1. PS2_GAMES/`.
  No games or BIOS are included.

### The one-button menu (recommended)

- Double-click **`Recomp360.cmd`**: with no arguments, it requests elevation (UAC) and
  restarts as Administrator (developer mode); the screen header is clean, with no
  version or badge.
- The start screen has **one button only**: choosing the game number runs the whole
  process. You can also paste the path of an `.iso`/`.cue`/`.zip` at the prompt to
  import and run it right away. Loose images in `1. PS2_GAMES/`, in
  `1. PS2_GAMES/<folder>/` or in `1. PS2_GAMES/<folder>/image/` are recognized
  automatically and matched to a profile by name; extraction moves the image to
  `1. PS2_GAMES/<slug>/image/` without duplicating the file. Entries with no image stay
  hidden in the menu. If a game's image is missing, the program tells you the expected
  path in `1. PS2_GAMES/`.

```
  ╔════════════════════════════════════════════════════════════════════╗
  ║  RECOMP360   PS1 / PS2 ──▶ XBOX 360 (.XEX)                         ║
  ╚════════════════════════════════════════════════════════════════════╝

  [1] Downhill Domination      PS2 · recompiled
  [2] Pink Pong                PS2 · recompiled

  [0] Exit
```

(The menu labels above are shown exactly as the program prints them today.)

### Command line

With arguments in the terminal, it runs directly, without asking for UAC
(`--no-color` optional). The Python code lives inside the `.cmd` itself; tests and
utilities are also embedded in it.

```
Recomp360.cmd --status
Recomp360.cmd tools
Recomp360.cmd import "path\game.iso"
Recomp360.cmd analyze <slug>
Recomp360.cmd recompile <slug>
Recomp360.cmd build-runtime <slug>
Recomp360.cmd run <slug> --seconds 20
Recomp360.cmd build-xex <slug>
Recomp360.cmd report <slug>
Recomp360.cmd ghidra <slug>
Recomp360.cmd xenia [file.xex]
Recomp360.cmd play <slug> [--no-build]
Recomp360.cmd test
Recomp360.cmd tool <name> [args]
```

## How to contribute

Recomp360 is open source and contributions are welcome. Good ways to help:

1. **Test a game and report honestly.** Run the pipeline on a game you own and report
   exactly how far it got, with log lines as evidence. "It booted to X and stopped at Y"
   is gold; "it works" without a log is not.
2. **Pick a missing piece** from "What is still missing" above or from the stage plan
   in `0. PROGRAM/docs/PLAN.md` (GS rasterizer, VU1, IOP/SPU2, memory card, PS1
   GPU/CD/SPU/pad, and so on) and implement the smallest honest slice of it.
3. **Improve documentation** so more laypeople can understand and use the project.
4. **Review byte-order (endianness) code.** The PS2 is little-endian and the Xbox 360
   is big-endian; several real bugs already came from that difference, and more
   graphics/vector operations still need auditing.

Ground rules (the project's principles):

1. **No faking XEX files:** every `.xex` must really be compiled with the xsdk and run
   in Xenia.
2. **Honesty in reports:** a report only shows percentages that come from a log;
   everything else is "not validated / pending". Never claim a game is playable without
   proof.
3. **One game at a time,** with a reusable runtime and tools.
4. **Third-party tools** are registered with license and form of use in
   `0. PROGRAM/src/external/dependencies.toml`; never copy GPL code into this project
   without respecting its license. Check the license before copying any snippet.
5. **No games, assets or BIOS** in the repository — ever. Bring your own.
6. Keep the tool **deterministic and offline**: no AI, network or external service
   dependency at runtime.

## License

Recomp360 is open source, released under the **MIT License**.

Copyright (c) 2026 Helton Bruno da Silva Leiras (heltindev)

See the [`LICENSE`](LICENSE) file in the repository root for the full license text.

Third-party tools and games are **not** included in this repository and keep their own
licenses. In particular: PS2Recomp and PCSX2 are GPL-3.0 and are used only as separate
programs/references — no code from them is copied into Recomp360; the xsdk is MIT;
Xenia Canary and Capstone are BSD-3-Clause; pyelftools is Public Domain; Ghidra is
Apache-2.0. The full registry is in `0. PROGRAM/src/external/dependencies.toml` and
`0. PROGRAM/docs/TOOLS.md`. Games, game assets and BIOS files belong to their respective
owners and are never distributed with this project.

---

# Technical details / current status

Everything below is the detailed technical record. It is the same honest picture as
above, with the numbers, addresses and log evidence.

## Current status in detail (29/12/2026)

Besides the PS2 pipeline, there is a **PlayStation 1 engine in development** in
`0. PROGRAM/src/engine/ps1/` (PS-X executable analysis, MIPS R3000A decoder, path/CFG
analysis and recompilation emitter), with a per-platform router in
`0. PROGRAM/src/engine/router.py`. On 29/12/2026 *Pong: The Next Level* (PS1) was
recompiled (803 functions, 117.104/117.104 instructions), the boot executed in the PC
diagnostic runner and the `.xex` generated with the xsdk **opened and executed the boot
in Xenia Canary**, keeping the title alive. That still does **not** mean a playable
game: PS1 GPU/CD/audio/controller emulation is missing (see "What is missing" and
"Known errors and problems" below).

On PS2 there is already a **diagnostic XEX** of Downhill
(`4. XEX_GAMES/downhill_diagnostic.xex`, 38.227.968 bytes in the most recent generation
checked on 29/12/2026 at 18:15): it runs in Xenia and executes recompiled code, but
stays on a **black screen / diagnostic screen and does not start the game** — no game
image, partial sound and partial controller (the runtime does not have full GS/VU1
video yet). It is not playable; it is proof of execution and a debugging tool (the log
shows how far the boot got, and a real diagnostic screen via `xsdk_gpu`/`xsdk_text` was
added in `0. PROGRAM/x360_runtime.cpp` to display PC, steps, checkpoints, ISO status,
game messages and the latest stubs).
The boot has already passed `InitAlarm`/`InitThread`, `sceSifBindRpc` (simulated
"connected" reply, no real IOP), controller/memory card initialization
(`scePadInit`/`sceMcInit`, `scePadPortOpen`/`scePadGetState`/`scePadInfoMode`/
`scePadRead` connected to `XamInputGetState`), the 989snd sound library wait (simulated
RPC replies in `sceSifCallRpc` for `0x75C7E0` func 1 and `0x4CAAC0` func 3, without
full audio), the EE timers (`0x10000000`/`0x10000800`/`0x10001000`/`0x10001800`) and
real ISO reading via `sceCdRead` and real streaming via
`sceCdStStart`/`sceCdStRead` (`4. XEX_GAMES/disc.iso` is a hardlink of the original
ISO — do not edit that file), printing `Size of file TOC 77544`,
`Dialog location 176333` and `controlDataSize: 4915220, sampleTableSize: 49872`.
After beating the syscall `0x64` loop at `0x001FF1C0` (`sub_001FF050`), the boot
advanced through `sceGsResetGraph`, `sceGsSetDefDispEnv`/`DrawEnv`/`Clear`,
`sceGsSyncV` (alternating field), `sceMpegInit`/`sceMpegCreate`/`AddCallback`/
`AddStrCallback`, `sceSifInitIopHeap`/`sceSifAllocIopHeap`,
`sceCdStInit`/`Start`/`Read`, `sceMpegDemuxPssRing` and `scePadRead`. In the 15 s test
in Xenia (`4. XEX_GAMES/downhill_diagnostic.xex.xenia.log`), **there was no
`assert` and no jump to `0x65737361`**; the title executes the main/opening-video loop
until it hits the `20.000.000` checkpoint budget at
`PAROU: laco longo demais (orcamento) 0x01312D01 (ultimo alvo 0x0021DF50)`
(logging unemulated I/O accesses at `0x1000xxxx` and not-yet-simulated RPCs
`0x0075C740`, `0x0075C790`, `0x004C6040`). In other words: **the game is still not
playable (no GS/VU1 rasterizer)**. A real diagnostic screen via
`xsdk_gpu`/`xsdk_text` was added in `0. PROGRAM/x360_runtime.cpp` to display PC, steps,
checkpoints, ISO status, game messages and the latest stubs: on a real console it uses
`xsdk_present_open`, and in Xenia — where `xsdk_present_open` returns
`STATUS_IO_TIMEOUT` (`0xC00000B5`) because of the unemulated `DC_LUT_AUTOFILL`
(`0x1928`) register — it uses a direct fallback via `xsdk_gpu_swap` (`VdSwap`),
confirmed in the log as
(`R360: display ok via VdSwap fallback (1280x720, present=C00000B5)`). The
runtime now also emulates the basics of **DMAC (`VIF1`/ch1, `GIF`/ch2, `D_STAT`)**,
**`GIF_STAT`/`VIF1_STAT`** and **`INTC_STAT`/`INTC_MASK`** with an initial `GIFtag`
parser (shown live on the diagnostic screen); in the Xenia log the game's real packets
already appear with intact endianness:
`DMA ch2 kick mode=1 tadr=0065D900` → `GIFtag addr=0065D910 nloop=22 eop=1 flg=0 nreg=1 r0=E`
and `DMA ch2 kick mode=1 tadr=0093CA00` → `GIFtag addr=0093CA10 nloop=1 eop=1 flg=0 nreg=1 r0=E`.
With `sceGsSetDefDrawEnv`, `sceGsSetDefDrawEnv2` and `sceGsSetDefClear`
implemented in `0. PROGRAM/x360_runtime.cpp`, the `A+D` decoder
(`gsRegs[256]`) now reads the 22 real qwords of packet `0x0065D910` (8+8+6):
`FRAME_1`/`FRAME_2` (`0x010A0046`, `fbw=10` → 640 px), `ZBUF_1`/`ZBUF_2`,
`XYOFFSET_1`/`XYOFFSET_2`, `SCISSOR_1`/`SCISSOR_2` (`640×224`), `PRMODECONT`,
`COLCLAMP`, `DTHE`, `TEST_1`/`TEST_2`, `PRIM=6` (`SPRITE`), `RGBAQ` (`Q=1.0f`)
and `XYZF2` (clear). With the `sceGsSetDefClear(p, ztest, x, y, w, h, ...)` fix
and the diagnostic workaround in `sceMpegDemuxPssRing` (returning `size` bytes
consumed; **still no MPEG-2/IPU decoder**), the Xenia log confirms:
`GS SPRITE (0,0)-(640,224) argb=00000000` and continuous reading of the real
**MPEG-2 PSS stream (`magic=000001BA`)** in 64 KB blocks cycling through the 320 KB
ring buffer (`01E635D0`..`01EA35D0`), where the real PSS scanner confirms the
contiguous **video (`E0`, ~4090 bytes)** and **audio (`BD`, ~4090
bytes)** packets aligned in 16 KB *packs* (`off=29, 4125, 8221, 12317, 16398,
20494, 24590, 28686, 32782...`). The `sequence_header` parser (`00 00 01 B3`)
confirmed **MPEG-2 video `640×368` at `29.97 fps`** (`R360: PSS seq_header 640x368 fps=29.97`)
and the `BD` audio payload header revealed **`FF A0 00 00 53 53 68 64`**
(`SShd`, Sony Sound/ADS header embedded in the `0xA0` private stream):
**`PCM16BE` (`fmt=0x1`), `48000 Hz`, `2 ch`, `interleave=0x200` (512 B = 256
samples/channel, no loop)** and **`SSbd dataSize=769024`** (~4 s of stereo
audio — aligned directly with `xsdk/audio.h`, which uses 256 samples/frame at
48 kHz). The runtime already opens **`xsdk_audio_open`** (`R360: audio open st=00000000`
in Xenia, importing `XAudioRegisterRenderDriverClient` /
`XAudioSubmitRenderDriverFrame`) and sends the stereo `PCM16BE` frames to the
audio queue with real-time cadence (`xsdk_audio_next_frame(25, ...)`):
in the Xenia log, the whole ~4 s stream played with a **fixed 16-frame
buffer, `silent=0` and `drop=0`** (`queued=150/300/450/600/750`,
`played=134/284/434/584/734`, `left=3971`), showing
`aberto/queued/played/silent/drop` live on the 1280×720 diagnostic screen.
Right after the opening audio ends (`queued=750`, `left=3971`), the boot stops
calling `sceMpegDemuxPssRing` and enters a synchronization loop using
`syscall 0x44` (`WaitSema`), `0x42` (`SignalSema`), `0x2B` and `0x64`
(no `assert`, no `0x65737361` and no `PAROU` in the 15 s test; reset writes
to the Timer counters `0x10000000`–`0x10001800` were silenced in
`Store32`). With the real **EE kernel semaphore table (`0x40`–`0x45`)**
implemented in `0. PROGRAM/x360_runtime.cpp`, the Xenia log confirms the
creation of 3 binary mutexes (`CreateSema id=1/2/3 init=1 max=1`) and the
paired use of `WaitSema(3)`/`SignalSema(3)` in that loop. The instrumentation of
`sceMpegAddCallback`/`sceMpegAddStrCallback` also captured the real callbacks
registered by the game (`type=0..5` at `00239FD0`, `00239FF8`, `0023A028`,
`0023A050`, `0023A078`, and `StrCallback` at `0022DBD8`) and confirmed that
`sceMpegDemuxPssRing` is no longer called after `queued=750` (`demux post-740`
does not fire). With real **`CreateThread`/`StartThread`
(`0x20`/`0x22`)** registration, the log confirmed the game creates **2 real EE threads**
during the opening (both `prio=1`, the same level as
`RotateThreadReadyQueue(1)` / `syscall 0x2B`):
`id=1 func=00221CD8 sp=00662380 sz=0x800 arg=0` and
`id=2 func=00239D38 sp=00662B80 sz=0x4000 arg=00661258` (`sceMpeg*`). With the
**deterministic cooperative EE scheduler** (`ExCreateThread` +
`NtCreateEvent` passing the baton in `syscall 0x2B` / `RotateThreadReadyQueue`,
plus `GetThreadId` `0x2F`) implemented in `0. PROGRAM/x360_runtime.cpp`,
**both threads execute in Xenia** (`Thread id=1 executando func=00221CD8`
and `Thread id=2 executando func=00239D38`) and thread 2 reached for the first
time **`sceMpegGetPicture (a0=00661258 a1=215D0000 ra=00239E18)`** while keeping the
audio continuous (`silent=0 drop=0`). The next steps are decoding MPEG-2/IPU video
into buffer `0x015D0000` (`640×368`), a GS rasterizer
(sprites/triangles + textures), VIF1/VU1 and real IOP/SPU2.
If the game image is missing, the program reports the expected path in `1. PS2_GAMES/`.

## Flow (one button, three bars)

Choosing the game number runs everything, with live progress (spinner, %, ETA,
scrolling log of files being extracted/rewritten/compiled and resume with
Ctrl+C reusing steps and already-compiled objects):

1. **Reverse engineering** — `1. PS2_GAMES` → `2. REVERSE_ENGINEERING`
   (extraction, executable identification, analysis).
2. **Xbox 360 code** — prepares `3. XBOX360_CODE/<game>/` (CMakeLists, Xenon/PowerPC
   runner, headers and sources ready for the xsdk; on PS2 it includes
   `README_XBOX360.txt` explaining what still needs porting from ps2xRuntime).
3. **Compiling -> XEX** — PS1 generates the `.xex` in `4. XEX_GAMES/` and opens it in
   Xenia; PS2 validates on PC and, for Downhill, generates and opens the diagnostic XEX
   (`downhill_diagnostic.xex`, black/diagnostic screen, no full game image/sound/controller).

Opening `Recomp360.cmd` with no arguments requests elevation (administrator/
developer mode); commands with arguments run directly, without UAC. Loose
`.iso`/`.cue`+`.bin`/`.zip` images or images in folders are recognized.

## Structure (simple)

```
Recomp360/
├── Recomp360.cmd          whole program (menu/CLI; Python code embedded in the .cmd)
├── requirements.txt       optional Python dependencies
├── 1. PS2_GAMES/             games (one per folder): image/ (ISO/BIN/CUE) + disc/ (extracted)
├── 2. REVERSE_ENGINEERING/   results per game: logs, config.toml, disc_info, backup/
├── 3. XBOX360_CODE/          code prepared for Xbox 360 (CMake, Xenon/PowerPC runner, headers/sources for xsdk)
├── 4. XEX_GAMES/             destination of the generated final .xex files
├── 0. PROGRAM/profiles/              TOML profile of each game (name, platform, executable)
├── 0. PROGRAM/references/           local study material (e.g.: PSX360 1.4, binary only)
├── 0. PROGRAM/src/
│   ├── core/
│   │   ├── iso_manager/ps2disc.py       ISO / BIN+CUE → extraction + ELF/PS-X EXE detection
│   │   └── elf_analyzer/elf_report.py   ELF report (pyelftools + Capstone) + recon
│   ├── integrations/
│   │   ├── ps2recomp/ps2recomp.py       WSL: analyze, recompile, PC runtime, run
│   │   └── ghidra/ghidra_export.py      headless Ghidra + DumpInfo.java (function CSV)
│   ├── runtime/                         (to build: EE, VU, GS, IOP, SPU2, host x360)
│   ├── compiler/                        (xsdk already validated; LLVM postponed)
│   └── external/dependencies.toml       registry of tools, licenses and status
└── 0. PROGRAM/docs/                  PLAN.md, ARCHITECTURE.md, DECISION.md, TOOLS.md
```

Per-game folders:

```
1. PS2_GAMES/<slug>/
├── image/     original image (.iso, .cue+.bin, .zip) — what you downloaded
├── disc/      extracted files (ELF + assets) — what the runtime sees
└── README.md  game notes
```

## Pipeline

```
PS2 ISO/CUE/ZIP
  │  [ps2disc.py]  extracts image and files, finds SYSTEM.CNF → ELF
  ▼
PS2 ELF (MIPS R5900)
  │  [elf_report.py + ps2_analyzer via WSL/PS2Recomp]  report, SCE stubs, config.toml
  ▼
Recompilation
  │  [ps2_recomp via WSL/PS2Recomp]  MIPS R5900 → C++ (per function)
  ▼
Compatibility runtime
  │  [ps2xRuntime]  EE memory, syscalls, GS/VU/SPU2/IOP (basic in PS2Recomp)
  ▼
Xbox 360
  │  [xsdk]  powerpc-xsdk-elf → .xex   ← pipeline validated with hello.xex
  ▼
Xenia Canary (test)
```

PS1 pipeline (own engine, without PS2Recomp):

```
PS1 BIN/CUE/ISO
  │  [ps2disc.py]  extracts files, finds SYSTEM.CNF → PS-X EXE
  ▼
PS-X EXE (MIPS R3000A)
  │  [src/engine/ps1/]  analysis, CFG, MIPS → C++ recompilation per function
  ▼
PS1 runtime (BIOS HLE)
  │  PC diagnostic runner (build-runtime/run) and Xbox 360 runner (build-xex)
  ▼
Xbox 360
  │  [xsdk]  powerpc-xsdk-elf → .xex   ← Pong: boot executes in Xenia
  ▼
Xenia Canary (test)                  ← PS1 GPU/CD/SPU/controller still missing to play
```

## Status table (29/12/2026)

| Stage | Status |
|---|---|
| One-button menu + live progress (spinner/ETA/log, resume with Ctrl+C) + admin/dev mode | ✅ everything inside `Recomp360.cmd` (embedded tests/utilities, `test` 10/10); numbered folders `0. PROGRAM/`, `1. PS2_GAMES/`, `2. REVERSE_ENGINEERING/`, `3. XBOX360_CODE/`, `4. XEX_GAMES/` |
| xsdk → XEX → Xenia toolchain | ✅ the xsdk sample `hello.xex` loaded and ran in Xenia Canary (validated on 29/12/2026) |
| Disc extraction | ✅ ISO and BIN/CUE (2352) → ISO → files (Pong: 148 files; DD already extracted) |
| ELF analysis (PS2Recomp) on Downhill Domination | ✅ 127 SCE stubs, 243 without handler, 1 jump table |
| Downhill Domination recompilation | ✅ 5.248/5.373 functions (97,7%) → 90 MB of C++, 0 failures |
| PC runtime (`ps2EntryRunner`) | ✅ generated for Downhill Domination (Demo) on 29/12/2026 (`2. REVERSE_ENGINEERING/Downhill Domination (USA) (Demo)/bin/ps2EntryRunner`, 48.981.872 bytes); menu shows "PC runtime ready" |
| PS2 diagnostic XEX (Downhill) | ⚠️ `4. XEX_GAMES/downhill_diagnostic.xex` (38.227.968 bytes, 29/12/2026 18:02): runs in Xenia, finds entry `0x0010A008` and executes recompiled code, but stays on a **black screen and does not start the game** (no full image/sound/controller; Back exits). The first version froze in a loop at the start (`pc=0x0010A12C`, BSS clearing) after accessing `FFFFFFF0`; proven cause: `_mm_extract_epi32(v,0)` on big-endian returns the high half of the 128-bit register — fixed in the rewrite (index `i^1`, 16/32/64 accesses with byteswap and 128-bit via little-endian 64-bit halves). Then the boot passed BSS and did `SetupThread`/`SetupHeap`, but froze in a loop calling syscall `0x83` (FindAddress); the runtime started keeping the EE syscall table in RDRAM (`SetSyscall` `0x74` installs the game's own routines, which are called back). Then the boot called the `InitAlarm` stub and ended at `pc=0x00000000`; proven cause: `getRegU32` read the wrong register half on big-endian and returned 0 as the return address — fixed in `x360_build.py`, adjusting the 32-bit reads across all rewritten code (backup `x360_build.py.antes_lanes.bak` on the PC; other 32-bit graphics/vector operations may have the same problem and have not yet been reviewed). Then (29/12/2026) the boot passed `InitAlarm`/`InitThread` and the functionless syscall, `sceSifBindRpc` with a simulated "connected" reply (no real IOP; `client->server` at offset 36), `scePadInit`/`sceMcInit` (stubs) and the 989snd sound library wait with simulated RPC replies (version 3.0 returned to client `0x75C7E0` function 1 and a return buffer marked with `-1` at the start/end; no full audio). `write`/`memset`/`memcpy`/`memmove` work in the runtime and the game's own messages appear in the log. `sceCdRead` reads ISO sectors for real (`game:\\disc.iso`; `4. XEX_GAMES/disc.iso` is a hardlink of the original ISO, do not edit) and the game prints `Size of file TOC 77544` (file index from 0 to 77.544 bytes). Reported blocker: **repeated internal assert and jump to `0x65737361`** (text letters = corrupted memory), without the initial instrumentation capturing who calls the assert; instrumentation strengthened in `x360_runtime.cpp` (stack dump on the first `assertion` and `R360: assert chamado` at target `0x252778`). In the most recent log checked (29/12/2026 18:02, XEX of 38.227.968 bytes) there is no assert: it reads sectors, prints `Dialog location 176333` and `controlDataSize: 4915220, sampleTableSize: 49872` and stops on budget in a syscall `0x64` loop (`a1=3`), `PAROU: laco longo demais (orcamento) 0x01312D01 (ultimo alvo 0x002582A0)`, `fim, pc=0x001FF1C0` — **black screen, does not start the game**, no full video/sound/controller. Later progress (diagnostic screen, DMAC/GIF parsing, opening audio, semaphores and EE threads) is described in "Current status in detail" above. Generation via the menu (one button) or `Recomp360.cmd x360 [build|link]` (the `x360_build.py`/`x360_xex.py` scripts and the other `.py` files live embedded in `Recomp360.cmd`): SIMDe translates x86 SIMD, the rewrite adjusts the bytes and the xsdk compiles the 169 batches for PowerPC with no error; objects in `/root/x360probe/obj` in WSL. Log: `4. XEX_GAMES/downhill_diagnostic.xex.xenia.log` |
| Game test on PC (WSLg) | 🔜 first run (option [6] Run on PC); the game has not been run yet — note: a later record says the PC runtime already ran the 20 s test without exiting on its own, apparently waiting for the opening MPEG video (see checklist below) |
| PS2 runtime on Xbox 360 (xsdk) | 🔜 in progress: diagnostic XEX runs recompiled code (above); full GS/VU1 video, IOP/SPU2, controller and memory card are not done |
| Pong PS1 recompiled | ✅ 804 functions, 117.081/117.081 instructions (with the extra entry `0x800d66b4`); polling identified: reads GPUSTAT `0x1F801814` and Timer0 `0x1F801110` millions of times receiving 0. RAM mirroring (stack at `0x807fffxx` was being lost), GPUSTAT ready bits and counting timers fixed; boot retest pending (Pong image missing from `1. PS2_GAMES/` on 29/12/2026) |
| PS2 development build (PC) | ✅ LTO off in dev (`PS2X_ENABLE_LTO=OFF`): linking with `-flto=auto` (16 processes) blew up WSL RAM (7 GB) and failed. LTO remains available for release by turning the option back on. **Slowness fix (29/12/2026):** `register_functions.cpp` is a giant constructor (~62 thousand lines) that was compiled inside the unity build with `-O3` and held up the end of the build alone on one core for 7 min or more; it now compiles separately with `-O0` (it only fills the function table at startup, without affecting game performance). The change is in `0. PROGRAM/src/integrations/ps2recomp/ps2recomp.py` and the program adds the adjustment (`RECOMP360_FAST_REGISTER`) to PS2Recomp's `CMakeLists.txt` on the next build of each installation. Measurements on Downhill Domination (Demo): full build ~18 min → **6 min 10 s**; running again with no changes: **8 s**; `register_functions.cpp`: 7+ min → **7 s** |
| Rewrite speed | ✅ PS1 compilation in parallel (previously serial), up to 8 jobs (`RECOMP360_JOBS`), generated C++ copy in a single process, embedded header/CMakeLists only rewritten if they change (true incremental ninja) |
| Pink Pong on PC (callback stack) | ⚠️ `EE invocation stack space exhausted` error after `SetupHeap`; probable cause: the game's main stack covers the callback window (1 MB at the top of RAM) and `reserveAsyncCallbackStack` returns 0. Defensive fix applied in WSL PS2Recomp (extends the window downward without invading the heap, with `[asyncstack]` log; backup/diff in `/root/recomp360/backup/`), **not yet proven** because the Pink Pong image/ELF was not in `1. PS2_GAMES/` at the 29/12/2026 retest |
| Pong PS1 in Xenia | ✅ the `.xex` generated with `build-xex` (7.557.120 bytes) loaded and executed the boot in Xenia Canary keeping the title alive; ⚠️ that file is no longer on the PC (`4. XEX_GAMES/` empty on 29/12/2026) and needs to be generated again when the Pong image returns; ❌ still not playable (PS1 GPU/CD/audio not emulated; in Xenia `xsdk_present_open` fails for lack of a display controller) |

### Games

- **Pink Pong (Europe)** — PS2, `SLES_525.19` (R5900 ELF, PAL, 1.612.984 bytes).
  Imported and recompiled on 29/12/2026: analysis with 274 SCE stubs, 349 library
  functions without handler, 1 jump table; recompilation 3.014/3.221 functions (93,6%),
  265 stubs, 0 decode failures, 51 MB of C++ in WSL. Next blocker:
  compile/run the PC runtime and then the Xbox 360/XEX runtime.
- **Downhill Domination (USA)** — PS2, `SCUS_971.77` (R5900 ELF). Recompiled.
- **Pong: The Next Level (USA)** — ⚠️ **it is the PlayStation 1 version** (`SLUS_808.89`, `PS-X EXE`,
  R3000A; `BOOT=cdrom:\slus_808.89;1`). PS2Recomp rejects it (`Failed to parse ELF file`).
  Pong: The Next Level was never released for PS2 (platforms: PS1, Windows, GBC, Mac).
  Import/extraction works, but it cannot be recompiled with the PS2 pipeline;
  it uses the project's own PS1 engine (`0. PROGRAM/src/engine/ps1/`). Generate the XEX:
  `Recomp360.cmd recompile pong_the_next_level`, then
  `Recomp360.cmd build-xex pong_the_next_level` →
  the final `.xex` in `4. XEX_GAMES/` (path printed by the program), compiling from `3. XBOX360_CODE/<game>/`.
  On 29/12/2026 the Pong image is missing from `1. PS2_GAMES/`, so it does not appear in the menu.

## What is missing for the program to work (detailed checklist)

Honest summary: Recomp360 has already **recompiled** Pong (PS1) and the `.xex` **opened
and executed the boot in Xenia**, but the game is still **not playable**, its image
needs to return to `1. PS2_GAMES/`, and Downhill Domination (PS2)
has already executed on PC and in the Xenia diagnostic XEX (black/diagnostic screen,
reading the disc, opening audio playing), but is still **not playable** on either. In
priority order, what is missing:

### 1. Pong (PS1) playable in Xenia/Xbox 360 — current blocker
- [x] **Identify the polling at `0x800ded88`** (29/12/2026): MMIO instrumentation
      showed reads of GPUSTAT (`0x1F801814`, 3,29 million times) and the Timer0 counter
      (`0x1F801110`, 6,58 million), always 0; and the stack at `0x807fffxx`
      fell outside RAM (the 2 MB mirroring was missing). Fixes applied:
      mirroring, ready GPUSTAT (`0x1C000000`), counting timers, I_STAT/I_MASK/
      DMA/CD/SPU stored and logged. Boot retest still needed (Pong image
      missing from `1. PS2_GAMES/` on this date) and then continue the handlers/extra entries cycle.
- [ ] **Unblock the polling at `0x800ded88`**: identify what the loop reads (GPUSTAT
      `0x1F801814`, IRQ `0x1F801070`, CD `0x1F801800`, timers `0x1F80110x` or a VSync
      variable in RAM) and reply as the hardware would.
- [ ] **60 Hz VBlank + interrupts (IRQ)**: generate VBlank and execute the handler the
      game registered via `HookEntryInt`.
- [ ] **PS1 GPU**: GP0/GP1 registers, DMA, 1024×512 VRAM, polygon/sprite drawing;
      start only with the commands Pong uses, logging the unknown ones. Validate by
      saving VRAM as PNG on PC.
- [x] **Minimal screen test** (29/12/2026): `0. PROGRAM/src/compiler/screen_test.cpp` →
      the test `screen_test.xex` proved that in Xenia Canary
      `xsdk_splash_show` and `xsdk_present_open` fail with `0xc00000b5`
      (`gpu_open` OK) — no display controller, as the xsdk docs say
      (GETTING_STARTED, section 9). The xsdk present path only paints on a real
      console; in Xenia vulkan4xenon would be needed (not installed in WSL) or
      another path. The X360 runner already calls splash before present, like the
      xsdk hello.
- [ ] **Image on the Xenia screen**: today `xsdk_present_open` fails in Xenia Canary
      (`0xc00000b5`, no display controller). A presentation path that works there is
      missing (study the xsdk `hello.xex` and cuphead360's vulkan4xenon);
      without it, even with an emulated GPU, nothing appears in Xenia. (Note: for the
      PS2 diagnostic XEX, a direct `xsdk_gpu_swap`/`VdSwap` fallback already shows the
      diagnostic screen in Xenia — see "Current status in detail".)
- [ ] **CD-ROM**: read sectors directly from BIN/CUE (extracted files lose the
      LBA position the game may request) and reply to the commands Pong uses.
- [ ] **Controller (pad)**: map the Xbox 360 controller to the PS1 pad (SIO).
- [ ] **Audio (SPU)**: at first a stub that accepts the commands; real sound later.
- [ ] **Automatic indirect jumps**: today new destinations enter by hand in
      `extra_entries.json`. A fallback is missing (small R3000A interpreter) that
      executes the non-recompiled destination and notes the address for the next build.
- [ ] **Avoid `rldic`**: 43 instructions that Xenia skips; adjust code generation/
      flags (32-bit types) and check with `objdump`.
- [ ] **Test on a real console** (RGH/JTAG): so far only Xenia Canary.

### 2. Downhill Domination (PS2) running
- [x] Finish linking the PC runtime (`ps2EntryRunner`) without LTO and with
      `register_functions.cpp` at `-O0` (full Demo build in 6 min 10 s).
- [x] **First run on PC** (WSLg): the game ran the 20 s test without exiting
      on its own (`EXIT=124` is the test timeout), apparently waiting for the opening
      MPEG video (decoder with no data, `sawInput=0`); possible workaround:
      skip the video when no data arrives, to try to reach the menu.
- [x] Diagnostic XEX in Xenia executing recompiled code, reading the disc
      (`sceCdRead`, 77.544-byte TOC) and passing the RPC/sound waits with
      simulated replies (black/diagnostic screen, no full video/sound/controller).
- [ ] **Fix the assert/corrupted memory** (repeated assert and jump to
      `0x65737361`) and/or the current syscall `0x64` loop: record return
      addresses directly from the game stack, find who calls the assert and fix the
      cause, without a workaround that hides the error.
- [ ] Implement the SCE stubs that are actually called (controller, memory
      card, threads and the rest of the IOP; log each one and implement only those that
      appear). The simulated RPC replies (sceSifBindRpc/989snd) are a workaround
      specific to this game, not a real IOP.
- [ ] Port video (GS/VU1) and the rest of the PS2 runtime to the Xbox 360 (xsdk):
      EE/VU/GS/IOP/SPU2, graphics, sound and controller. Without GS/VU1 the screen
      stays black/diagnostic-only; that is the biggest part of the work.

### Stage plan until the game runs (Downhill, PS2 → Xbox 360)

Summary of the plan recorded in `0. PROGRAM/docs/PLAN.md` (29/12/2026), from the
diagnostic XEX to the game actually running:

1. **EE boot/kernel:** audit 32/64/128-bit vector/graphics byteswap; complete
   EE registers `0x1000xxxx` (timers, `INTC`/VBlank for `sceGsSyncV`,
   `DMAC` free/busy); real threads/semaphores
   (`CreateThread`/`StartThread`/`WakeupThread`/`SleepThread`/`CreateSema`/
   `WaitSema`/`SignalSema`).
2. **Opening video:** complete `sceCdSt*` streaming (ring buffer/seek/EOF)
   and `sceMpeg*` (PSS demux + decoder, or an honest diagnostic bypass before
   the MPEG-2/IPU decoder).
3. **DMA → GIF → GS graphics:** DMA parser (GIF ch2/VIF1 ch1, tags
   `cnt`/`ref`/`next`/`call`/`ret`/`end`), GIF parser
   (`PACKED`/`REGLIST`/`IMAGE`, GS registers) and a minimal GS rasterizer on
   the xsdk (2D sprites/flat triangles/textures; then UV/alpha/scissor/
   z-buffer/CLUT; `xsdk_present` on console, `xsdk_gpu_swap` in Xenia).
4. **VIF1 + VU1 geometry:** VIF1 parser (`UNPACK`/`STCYCL`/`STMOD`/`MSCAL`/
   `MSCNT`/`MPG`/`DIRECT`) and VU1 microprograms via interpreter or
   static recompilation to C++/VMX128, with `XGKICK` to the GIF.
5. **Real IOP/audio:** replace the simulated RPCs (`sceSifBindRpc`/
   `CallRpc`/`CheckStatRpc`, clients `0x75C7E0`, `0x4CAAC0`, `0x75C740`,
   `0x75C790`, `0x4C6040`) and SPU2/ADPCM (VAG/989snd streams) mixing into
   `xsdk/audio.h`.
6. **Controller/memory card/optimization:** `scePadRead`/`XamInputGetState`,
   vibration and disconnect; `sceMc*` in a local file; byteswap/checkpoint
   performance, validation against PCSX2 and README at each stage.

Practical recommendation: start with **Stage 1.2 + 3.6**, logging/interpreting
the `DMAC` (`0x10009000`/`0x1000A000`) and `GIF`/`VIF1`
(`0x10003020`/`0x10003C00`) writes already present in the Xenia log.

### 3. Program in general
- [ ] Automate the recompile → build-xex → test in Xenia cycle in a single command,
      with a report of what executed and where it stopped.
- [ ] Graphical interface (today it is a terminal/visual menu).
- [ ] Support for other PS1 games besides Pong (profiles, tests) and, someday, PS3
      (only an idea for now; nothing implemented).
- [x] **Recomp360 license: MIT** (see the License section above). Studied references
      (cuphead360 with no license at the root; PCSXR-360/PSX360 PCSX family, GPLv2) are
      registered in `0. PROGRAM/src/external/dependencies.toml`; no code from them was
      incorporated.

## Known errors and problems (29/12/2026)

- **Pong stops in hardware polling (`0x800ded88`)**: the recompiled boot executes, makes
  9 BIOS calls (all handled: `InitHeap`, `HookEntryInt`, `ChangeClearPad`,
  `_96_remove`, GPU, `write`, Enter/ExitCriticalSection syscall etc.) and then waits
  for a hardware register to reply. Without emulated GPU/CD, it does not advance.
  The runner has an execution budget to stop cleanly instead of freezing.
- **No game image in Xenia**: there is no PS1 GPU yet, so the title stays alive
  (heartbeat in the log, exit with **Back+Start**), but with no game drawing. In Xenia
  `xsdk_present_open` fails with `0xc00000b5` for lack of a display controller (expected,
  confirmed in the xsdk docs); on a real console there is a pulsing green screen path.
- **"Title terminated" (fixed)**: the first version of the XEX returned from `main` after
  the diagnostic and Xenia showed "Game requested exit to dashboard". Fixed by
  keeping the title alive in a frame/heartbeat loop.
- **43 `rldic` instructions skipped by Xenia** in some recompiled/libc functions
  (pointed out by `xenia_scan`): results through those paths in Xenia are not
  reliable; on a real console they execute.
- **Indirect jumps**: destinations such as `0x800e1d00` and `0x800e1fa8` had to enter
  manually in `2. REVERSE_ENGINEERING/pong_the_next_level/extra_entries.json`; new ones may appear
  as the boot advances.
- **PS2Recomp rejects Pong** (`Failed to parse ELF file`): expected, it is PS1
  (`PS-X EXE`), not a PS2 ELF. Use the project's own PS1 engine.
- **PS2 PC runtime records differ**: one status record says the Demo `ps2EntryRunner`
  was generated (full build in 6 min 10 s after the `register_functions.cpp` `-O0` fix)
  but the game had not been run yet; another record (checklist above) says the first
  PC run already happened (20 s test, waiting for the opening MPEG video). Either way,
  nothing of Downhill Domination has been validated as playable.
- **Downhill in the XEX: assert/corrupted memory and syscall loop**: in one run
  the game fired a repeated assert and jumped to `0x65737361` (text in memory);
  the initial instrumentation did not capture the caller. In the 29/12/2026 18:02 log the
  assert does not appear and the boot stops on budget in a syscall `0x64` loop
  (`pc=0x001FF1C0`, last target `0x002582A0`), after reading the disc (TOC 77.544).
  Black/diagnostic screen in both cases: without full GS/VU1 there is no game image, and the
  `sceSifBindRpc`/989snd RPC replies are simulated (no real IOP/full audio).
  Later progress (diagnostic screen, opening audio, semaphores, EE threads) is in
  "Current status in detail" above.
- **Nothing validated on a real console** (RGH/JTAG): all XEX tests were in
  Xenia Canary.

## How to generate and open the Pong XEX

```
Recomp360.cmd recompile pong_the_next_level
Recomp360.cmd build-xex pong_the_next_level
Recomp360.cmd xenia "<path of the .xex printed by build-xex>"
```

The generated file stays in the game folder in `2. REVERSE_ENGINEERING/` (and the final destination is `4. XEX_GAMES/`; check the full path the program prints when generating)
(7.557.120 bytes in the 29/12/2026 generation). It embeds the game executable, so it
does **not** go to GitHub — the repository keeps only the tool's code.

## GitHub libraries and references (base)

Projects that Recomp360 uses or studies as a base. **No third-party code has been
incorporated so far** without registration in `0. PROGRAM/src/external/dependencies.toml`; before copying
any snippet, check each one's license.

### Actually used in the build
- **xsdk** (xenosworks/xsdk) — PowerPC toolchain that compiles the C++ and generates the `.xex`.
- **vulkan4xenon** (xenosworks/vulkan4xenon) — Vulkan graphics path on the 360 GPU,
  to study for presenting an image in Xenia/console.
- **PS2Recomp** — MIPS R5900 → C++ recompilation and PC runtime of the PS2 pipeline.

### Architecture and behavior reference (study, do not copy without a license)
- **cuphead360** (dougieprishpreed/cuphead360) — game compiled ahead-of-time for the
  360 with the same xsdk + vulkan4xenon; CMake pattern, file logging and `game:/`
  reading. No license at the repo root.
- **pcsxr-360** (Wolf3s/pcsxr-360) — source of the PCSXR-Reloaded port for the 360:
  `libpcsxcore` (psxhw, psxcounters/VBlank, GPU, CD, SIO, SPU, BIOS HLE) and software
  GPU in `plugins/xbox_soft`. **GPLv2** headers.
- **PSX360 1.4** (local folder `0. PROGRAM/references/`) — PS1 emulator for the 360 based on
  PCSXR-360, binary and shaders only; behavior reference, no source code.
- **ps2-web-recomp** — another PS2 recompilation, with overlays, a GS renderer and
  VU1 translation; study for Downhill Domination.
- **N64Recomp** — MIPS → C recompilation architecture reference.
- **Salvia 360 / RetroArch 360** and XEX emulators with source (FCE360-Enhanced,
  Snes360-Enhanced, Genesis Plus 360, PPSSPP 360) — presentation, controller and
  audio reference on the Xbox 360.

### Reverse engineering and debugging
- **Ghidra** + **ghidra-emotionengine-reloaded** (PS2 support in Ghidra).
- **spimdisasm** and **rabbitizer** — MIPS disassemblers for scripts.
- **splat** — splits the executable into code and data.
- **m2c** — decompiles MIPS to C, to understand specific functions.
- **PCSX-Redux** — PS1 debugger to compare registers/behavior.
- **PCSX2** — reference and debugging on the PS2 side.

Project flow: reverse engineering → PS2Recomp or the project's own PS1 engine generates
C++ → xsdk compiles to PowerPC/XEX. There is no library that turns PS1/PS2 into a ready
XEX: the Xbox 360 runtime is written here.

## Principles

1. **No faking XEX files:** every `.xex` must really be compiled with the xsdk and run in Xenia.
2. **Honesty in reports:** a report only shows percentages that come from a log; the rest is
   "not validated / pending".
3. **One game at a time,** with a reusable runtime and tools.
4. **Third-party tools** are registered with license and form of use; never copy
   GPL code into ours without respecting the license.
