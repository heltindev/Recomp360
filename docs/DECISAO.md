# Decisão de arquitetura — Recomp360 (híbrido)

Data: 2026-12-29

## Decisão
Adotar arquitetura **híbrida**:

| Camada | Linguagem | Papel |
|---|---|---|
| Frontend / orquestração | **Python** | CLI/UI, extração de ISO, análise, geração de configs, relatórios, chamada das ferramentas |
| Núcleo de recompilação | **C++** (base: PS2Recomp) | Decodificar R5900/MMI/VU0-macro e emitir C++ por função |
| Runtime de compatibilidade | **C++** | Memória EE, syscalls, DMA, IOP, VU1, GS, SPU2, host abstrato |
| Backend de compilação | **xsdk GCC** (`powerpc-xsdk-elf-gcc`) | Compilar o C++ gerado + runtime para PowerPC Xenon e empacotar `.xex` |
| Destino | **Xbox 360 / Xenia Canary** | Testar o `.xex` |

## Papel do LLVM (por enquanto: adiado)
- LLVM **não tem backend Xbox 360/XEX** upstream; a ABI Xenon (VMX128, alinhamentos,
  convenções de chamada) e o empacotamento XEX não saem prontos dele.
- O `xsdk` já entrega GCC 15 `powerpc-xsdk-elf`, assembler/linker e ferramenta de XEX
  (foi o que gerou o `hello.xex` que já roda no Xenia).
- Portanto: **não usar LLVM como backend principal agora**. Reavaliar apenas se
  precisarmos de um caminho MIPS→LLVM IR→PPC com passes próprios (ex.: lifting mais
  agressivo do MIPS/VU), e mesmo assim o empacotamento continuaria via xsdk.

## O que NÃO fazer
- Não tentar "compilar o ELF PS2 direto para XEX": são ISAs, ABIs, endianness e
  hardwares diferentes.
- Não embutir IA no produto final: o Recomp360 é software determinístico; IA/humano
  só escrevem e ajustam o código-fonte.
- Não usar XDK proprietário da Microsoft (licenciado); o SDK é o **xsdk** open-source.

## Estrutura de pastas (simples, em uso)
```
Recomp360/
├── Recomp360.cmd          abre o menu visual no Windows
├── recomp360.py           programa: menu visual, CLI, importação, relatórios, ações
├── requirements.txt       dependências Python opcionais (capstone, pyelftools)
├── games/<slug>/          um jogo por pasta
│   ├── image/             imagem baixada (.iso, .cue+.bin, .zip)
│   ├── disc/              arquivos extraídos (ELF + assets)
│   └── README.md          notas do jogo
├── profiles/<slug>.toml   perfil do jogo (nome, plataforma, executável, imagem)
├── output/                resultados por jogo: analyzer.log, config.toml, recomp.log,
│   │                      elf_report.txt, functions.csv, runtime_build.log, runtime.log, bin/
│   └── samples/           hello.xex (xsdk) + log do teste no Xenia
├── src/
│   ├── core/
│   │   ├── iso_manager/   ps2disc.py (ISO / BIN+CUE / extração / detecção PS2 x PS1)
│   │   └── elf_analyzer/  elf_report.py (pyelftools + Capstone), recon_elf.py (recon antigo)
│   ├── integrations/
│   │   ├── ps2recomp/     ps2recomp.py (WSL: analisar, recompilar, runtime PC, rodar)
│   │   └── ghidra/        ghidra_export.py + DumpInfo.java (CSV de funções)
│   ├── runtime/           (a construir: EE/memória, hardware, graphics, audio, host pc/x360)
│   ├── compiler/          (xsdk já validado; LLVM adiado)
│   └── external/
│       ├── dependencies.toml   registro das ferramentas (licença, estado, papel)
│       └── LICENSES/           textos de licença das ferramentas de terceiros
├── tools/                 utilitários avulsos (recon_assets.py, vag2wav.py, disasm_test.py)
└── docs/                  PLANO.md, ARQUITETURA.md, DECISAO.md, FERRAMENTAS.md
```

Fora do repositório (ficam na máquina/WSL, como dependências separadas):
`/root/PS2Recomp` (GPL-3.0), `/root/xsdk` (MIT), `/root/recomp360/<slug>/` (trabalho
por jogo no WSL) e `tools\` no perfil do Windows (Ghidra, JDK, PCSX2, Xenia portátil).

## Consequências
- O trabalho já iniciado (Ghidra, PS2Recomp, xsdk, scripts Python) é todo aproveitado.
- O runtime precisa nascer **portável** (interface de host) para depois trocar o
  host PC pelo host Xbox 360 sem reescrever a lógica do PS2 emulado.
