# Arquitetura — Recomp360

## 1. Fluxo de dados

```
                 +---------------------------+
  ISO PS2 -----> |  analyzer (Recomp360)     | ---> config.toml + overlays + assets
                 +---------------------------+
                            |
                            v
                 +---------------------------+
  SCUS_971.77 -> |  recompiler core          | ---> C++ do jogo (uma função por FN)
                 +---------------------------+
                            |
                            v
                 +---------------------------+
                 |  runtime core + modules   |  (memória EE, syscalls, VU, GS, SPU2, IOP)
                 +---------------------------+
                      |                  |
               host/pc              host/x360
          (raylib, fopen)       (xsdk: XAM, XInput, Xenos)
                      |                  |
                      v                  v
                 exe PC (teste)     powerpc-xsdk-elf -> .xex -> Xenia
```

## 2. Recompilador
- Entrada: ELF PS2 + `config.toml` (funções do Ghidra, stubs, patches).
- Decodifica R5900 (MIPS III + MMI + COP1 + VU0 macro).
- Emite C++ literal: cada instrução vira macro/op (ex.: `ctx->r4 = ADD32(ctx->r4, 0x20)`).
- Endereços de memória PS2 (32 bits) são acessados por helpers (`MEM_READ32`, etc.) para
  permitir swap no big-endian e checagem de região.

## 3. Runtime
| Módulo | Responsabilidade |
|---|---|
| `core/memory` | 32 MB EE RDRAM + scratchpad + VU mem + GS mem + ROM |
| `core/dispatch` | tabela endereço -> função recompilada |
| `core/syscalls` | instrução `syscall` (IDs de kernel EE) |
| `core/dmac` | canais DMA (VIF0/1, GIF, SIF, SPR...) |
| `iop` | R3000A (IRX) + SIF RPC; módulos de som (989snd, libsd), CDVD |
| `vu` | VU0 (macro + micro), VU1 (microcódigo carregado via DMA) |
| `gs` | registradores GS + parser de pacotes GIF + listas de desenho |
| `audio` | SPU2 cores + 989snd HLE/LE -> buffer PCM estéreo 48 kHz |
| `host` | abstração: arquivos, vídeo, áudio, input, tempo |

### Interface host (mínima)
```cpp
struct Host {
    bool  file_read(const char* path, void*& data, size_t& size);
    void  video_present();                     // swap de buffers
    void  audio_submit(const int16_t* pcm, size_t frames);
    void  input_poll(PadState& pad);
    uint64_t ticks_us();
};
```
- `host/pc`: implementação com raylib (ou SDL/GLFW) + arquivos do SO.
- `host/x360`: implementação com xsdk (XAM), XInput, Xenos (vulkan4xenon).
- O código do jogo recompilado e os módulos (core, GS, VU, áudio) não conhecem o host.

## 4. GS -> Xenos (resumo)
- O GS trabalha com listas de desenho (display lists) em pacotes GIF.
- O renderer do runtime traduz pacotes GIF em comandos abstratos: `DrawTriangle`,
  `SetRegister(VTX/XYZ/RGBA/UV/TEX0/TEST/FB/ALPHA...)`, `TransferImage`, `SwapBuffers`.
- No PC: emulador de GS simplificado ou backend OpenGL/Vulkan (a definir).
- No 360: backend Xenos via `vulkan4xenon` (ou D3D9 do xsdk) com shaders equivalentes.
- O VU1 gera os vértices transformados/iluminados por microcódigo próprio; o interpretador
  VU1 precisa existir antes de qualquer render 3D minimamente fiel.

## 5. Endianness
PS2 (little) -> Xbox 360 (big). O recompilador deve emitir acessos via helpers que fazem
swap em memória do jogo; buffers de assets carregados por DMA podem usar flag de "raw/byteswap".
