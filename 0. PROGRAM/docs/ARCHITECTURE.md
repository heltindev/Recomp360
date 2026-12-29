# Architecture — Recomp360

## 1. Data flow

```
                 +---------------------------+
  ISO PS2 -----> |  analyzer (Recomp360)     | ---> config.toml + overlays + assets
                 +---------------------------+
                            |
                            v
                 +---------------------------+
  SCUS_971.77 -> |  recompiler core          | ---> game C++ (one function per FN)
                 +---------------------------+
                            |
                            v
                 +---------------------------+
                 |  runtime core + modules   |  (EE memory, syscalls, VU, GS, SPU2, IOP)
                 +---------------------------+
                      |                  |
               host/pc              host/x360
          (raylib, fopen)       (xsdk: XAM, XInput, Xenos)
                      |                  |
                      v                  v
                 PC exe (test)      powerpc-xsdk-elf -> .xex -> Xenia
```

## 2. Recompiler
- Input: PS2 ELF + `config.toml` (Ghidra functions, stubs, patches).
- Decodes R5900 (MIPS III + MMI + COP1 + VU0 macro).
- Emits literal C++: each instruction becomes a macro/op (e.g.: `ctx->r4 = ADD32(ctx->r4, 0x20)`).
- PS2 memory addresses (32-bit) are accessed through helpers (`MEM_READ32`, etc.) to
  allow swapping on big-endian and region checking.

## 3. Runtime
| Module | Responsibility |
|---|---|
| `core/memory` | 32 MB EE RDRAM + scratchpad + VU mem + GS mem + ROM |
| `core/dispatch` | address -> recompiled function table |
| `core/syscalls` | `syscall` instruction (EE kernel IDs) |
| `core/dmac` | DMA channels (VIF0/1, GIF, SIF, SPR...) |
| `iop` | R3000A (IRX) + SIF RPC; sound modules (989snd, libsd), CDVD |
| `vu` | VU0 (macro + micro), VU1 (microcode loaded via DMA) |
| `gs` | GS registers + GIF packet parser + draw lists |
| `audio` | SPU2 cores + 989snd HLE/LE -> 48 kHz stereo PCM buffer |
| `host` | abstraction: files, video, audio, input, time |

### Host interface (minimal)
```cpp
struct Host {
    bool  file_read(const char* path, void*& data, size_t& size);
    void  video_present();                     // buffer swap
    void  audio_submit(const int16_t* pcm, size_t frames);
    void  input_poll(PadState& pad);
    uint64_t ticks_us();
};
```
- `host/pc`: implementation with raylib (or SDL/GLFW) + OS files.
- `host/x360`: implementation with xsdk (XAM), XInput, Xenos (vulkan4xenon).
- The recompiled game code and the modules (core, GS, VU, audio) do not know the host.

## 4. GS -> Xenos (summary)
- The GS works with draw lists (display lists) in GIF packets.
- The runtime renderer translates GIF packets into abstract commands: `DrawTriangle`,
  `SetRegister(VTX/XYZ/RGBA/UV/TEX0/TEST/FB/ALPHA...)`, `TransferImage`, `SwapBuffers`.
- On PC: simplified GS emulator or OpenGL/Vulkan backend (to be defined).
- On the 360: Xenos backend via `vulkan4xenon` (or xsdk D3D9) with equivalent shaders.
- VU1 generates transformed/lit vertices through its own microcode; the VU1 interpreter
  needs to exist before any minimally faithful 3D rendering.

## 5. Endianness
PS2 (little) -> Xbox 360 (big). The recompiler must emit accesses via helpers that swap
in game memory; asset buffers loaded by DMA may use a "raw/byteswap" flag.
