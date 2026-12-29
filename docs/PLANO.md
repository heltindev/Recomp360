# Plano — Recomp360

## Alvo inicial
**Downhill Domination (USA)** — `SCUS_971.77` (PS2, engine Incog Inc., ELF stripped de 1,69 MB).

## Arquitetura modular (como está no disco)

```
Recomp360/                      (ver README.md para a árvore completa)
├── recomp360.py                menu visual + CLI (Python)
├── games/<slug>/               image/ + disc/ + README.md por jogo
├── profiles/<slug>.toml        perfil por jogo
├── output/<slug>/              logs, config.toml, elf_report, functions.csv, bin/
├── src/core/iso_manager/       extração de ISO / BIN+CUE, detecção PS2 x PS1
├── src/core/elf_analyzer/      relatório ELF (pyelftools + Capstone)
├── src/integrations/           ps2recomp (WSL) e ghidra (headless)
├── src/runtime/                (a construir) memória EE, hardware, graphics, audio, host pc/x360
├── src/compiler/               (xsdk validado; LLVM adiado)
└── src/external/               dependencies.toml + LICENSES

Dependências externas (fora do repo):
  WSL /root/PS2Recomp           núcleo MIPS R5900 -> C++ + ps2xRuntime (GPL-3.0)
  WSL /root/xsdk                toolchain PowerPC -> .xex (MIT)
  WSL /root/recomp360/<slug>/   pasta de trabalho por jogo (config, output C++, build)
  Windows tools\                Ghidra 12.2 + JDK 25, PCSX2, Xenia Canary portátil
```

### Camada de compatibilidade por jogo
Cada jogo tem:
- `profiles/<slug>.toml` + `output/<slug>/config.toml` (stubs, endereços de syscall, patches)
- `overrides.cpp` (hooks de runtime específicos — previsto, ainda não existe)
- `games/<slug>/disc/` (assets no formato original — o código recompilado lê os mesmos formatos)

## Fases

### Fase 0 — Pipeline xsdk → XEX → Xenia (concluída)
- [x] Terminar toolchain `powerpc-xsdk-elf` (WSL Debian)
- [x] `make` do xsdk + samples (`/root/xsdk/build/samples/hello/hello.xex`, 397.312 bytes)
- [x] Compilar `hello.xex`/`cube.xex`
- [x] Rodar no Xenia Canary: módulo carregado (`GAME:\hello.xex`), thread principal executou e permaneceu viva por 12 s (sem crash). Avisos de `unknown GPU register` do Xenia no sample.

### Fase 1 — Reconhecimento (concluída)
- [x] ELF: MIPS LE, entry `0x0010a008`, 24 overlays DVP, `.vutext` 41 KB, sem símbolos
- [x] 5.098 funções no Ghidra 12.2 + extensão `ghidra-emotionengine-reloaded`
- [x] Inventário de assets (`.ngp`, `.tex`, `.ptr`, `.rtx`, `.vpk`, `.pss`, `.vag`, `.skx`, `.pts`...)
- [x] `vag2wav.py` (VAG -> WAV) e PSS -> MP4 via ffmpeg

### Fase 2 — Experimento de recompilação estática (quase concluída)
- [x] Compilar PS2Recomp (recomp + analyzer) no WSL
- [x] Exportar funções do Ghidra (script próprio `DumpInfo.java` headless -> CSV; o
      `ExportPS2Functions.java` do PS2Recomp é interativo/GUI). 5.098 funções no projeto
      `DownhillDomination`; a integração reexporta via menu `[g]`.
- [x] Rodar `ps2_analyzer` e `ps2_recomp` no `SCUS_971.77` (via menu/`recomp360.py`)
- [x] Medir: 5.248/5.373 funções traduzidas (97,7%), 90 MB de C++, 126 stubs, 0 falhas de
      decodificação, 0 instruções não tratadas, 494 warnings (JR/JALR -> fallback)
- [ ] Compilar o C++ gerado + `ps2xRuntime` no PC (`ps2EntryRunner`, link LTO) — em andamento
- [ ] Primeira execução no PC (WSLg) e registro do que o runtime cobre (GS? VU1? IOP? áudio? CDVD?)
- [x] Organização: `games/<slug>/`, `profiles/`, `output/`, menu visual `recomp360.py` +
      `Recomp360.cmd`, integrações (PS2Recomp via WSL, Ghidra, Xenia, Capstone/pyelftools)
- [x] Auditoria das ferramentas em `docs/FERRAMENTAS.md` + `src/external/dependencies.toml`
- [ ] Jogo de teste PS2 leve: Pong: The Next Level é PS1 (PS-X EXE), fora do escopo — escolher
      um jogo PS2 de verdade (de preferência CD-ROM) para validar o fluxo completo

### Fase 3 — Runtime PS2 no PC (iteração)
- [ ] Alimentar CDVD/VFS com os arquivos extraídos do jogo
- [ ] IOP: rodar os `.irx` (989snd, cdvdstm, libsd) ou HLE
- [ ] VU1: interpretar/compilar microcódigo `.vutext`
- [ ] GS: pacotes GIF -> render (raylib/OpenGL)
- [ ] Áudio: SPU2/989snd -> PCM
- [ ] Meta: chegar à primeira tela do jogo no PC

### Fase 4 — Port do runtime para Xbox 360 (xsdk)
- [ ] Camada host x360: arquivos (XAM), input (XInput), áudio, threads
- [ ] Endianness: memória PS2 little-endian em PowerPC big-endian (helpers read/write com swap)
- [ ] MMI 128-bit: VMX128 ou emulação escalar
- [ ] Overlays DVP: recompilar cada overlay no endereço de carga
- [ ] GS -> Xenos (vulkan4xenon ou D3D9 do xsdk): shaders e pipeline
- [ ] Compilar com `powerpc-xsdk-elf` e gerar `.xex`
- [ ] Rodar no Xenia Canary

### Fase 5 — Jogabilidade
- [ ] Boot até o menu
- [ ] Carregar uma pista (`.ngp/.tex/.skx`)
- [ ] Render 3D + física + áudio
- [ ] Empacotar assets (STFS/diretório de jogo no Xenia)

## Riscos conhecidos
- VU1 é microcódigo próprio carregado em runtime; precisa de interpretador/compilador VU1.
- GS é GPU de 2000 com caminho fixo (draws por pacotes GIF); mapear para shaders Xenos é o maior esforço.
- ELF stripped: exige mapear stubs por endereço (Ghidra + analyzer).
- Overlays DVP carregados dinamicamente não aparecem como funções estáticas no ELF principal.
- Runtime do PS2Recomp é experimental e com performance ruim em VU/GS.
- Xbox 360: 512 MB RAM, big-endian, toolchain xsdk com C++ limitado; `vulkan4xenon` é imaturo.
