# Recomp360

Recompilador estático modular **PlayStation 1/2 → C++ → Xbox 360 (XEX)**, com menu visual de terminal.

> Estudo pessoal de engenharia reversa / recompilação. Não redistribuir jogos nem assets.
> Não usa IA em tempo de execução: tudo roda offline e é determinístico — o próprio
> computador reescreve o código com as regras e a análise programadas na ferramenta.
> Ferramentas de terceiros ficam em `src/external/dependencies.toml` e `docs/FERRAMENTAS.md`.

Além do pipeline PS2, há uma engine de **PlayStation 1 em desenvolvimento** em
`src/engine/ps1/` (análise do executável PS-X, decodificador MIPS R3000A, análise de
caminhos/CFG e emissor de recompilação), com roteador por plataforma em
`src/engine/router.py`. Em 29/12/2026 o *Pong: The Next Level* (PS1) foi recompilado
(803 funções, 117.104/117.104 instruções), o boot executou no runner de diagnóstico do PC
e o `.xex` gerado com o xsdk **abriu e executou o boot no Xenia Canary**, mantendo o título
vivo. Isso ainda **não** significa jogo jogável: falta emular GPU/CD/áudio/controle do PS1
(ver "O que falta" e "Erros e problemas conhecidos" abaixo).

## Abrir o programa

- Duplo clique em **`Recomp360.cmd`** (abre o terminal com o menu visual), ou
- `python recomp360.py` na pasta do projeto (Python 3.11+; testado em 3.15).

Sem dependências obrigatórias — o menu usa só a biblioteca padrão. Opcionais: `capstone` e
`pyelftools` (relatório de ELF; `pip install -r requirements.txt`).

```
  RECOMP360 · recompilador estático PS2 → Xbox 360
  AMBIENTE  WSL  PS2Recomp  Runtime PC  xsdk  Xenia  Ghidra
  JOGOS EM games/
     1  Downhill Domination (USA)     PS2     recompilado
     2  Pong: The Next Level (USA)    PS1     recompilado + XEX (boot no Xenia)
  DICA  ...
  [1] Selecionar jogo       [2] Importar jogo (.iso/.cue/.zip)
  [3] Analisar ELF (PS2)    [4] Recompilar (MIPS → C++)
  [5] Compilar runtime PC   [6] Rodar no PC (WSLg)
  [7] Relatório             [8] Ferramentas e licenças
  [9] Testar XEX no Xenia   [g] Ghidra (CSV)   [o] Abrir pasta   [0] Sair
```

Também funciona por linha de comando (`--no-color` opcional):

```
python recomp360.py --status
python recomp360.py tools
python recomp360.py import "caminho\jogo.iso"
python recomp360.py analyze <slug>
python recomp360.py recompile <slug>
python recomp360.py build-runtime <slug>
python recomp360.py run <slug> --seconds 20
python recomp360.py build-xex <slug>
python recomp360.py report <slug>
python recomp360.py ghidra <slug>
python recomp360.py xenia [arquivo.xex]
```

## Estrutura (simples)

```
Recomp360/
├── Recomp360.cmd          abre o menu visual no Windows
├── recomp360.py           programa: menu, importação, relatório, ações
├── requirements.txt       dependências Python opcionais
├── games/                 um jogo por pasta
│   ├── downhill_domination/   image/ (ISO) + disc/ (extraído) + README.md
│   └── pong_the_next_level/   image/ (bin/cue/zip/iso) + disc/ (extraído) + README.md
├── profiles/              perfil TOML de cada jogo (nome, plataforma, executável)
├── output/                resultados por jogo: logs, config, elf_report, functions.csv, runtime bin
│   └── samples/hello.xex  XEX de exemplo do xsdk (validado no Xenia)
├── src/
│   ├── core/
│   │   ├── iso_manager/ps2disc.py       ISO / BIN+CUE → extração + detecção de ELF/PS-X EXE
│   │   └── elf_analyzer/elf_report.py   relatório ELF (pyelftools + Capstone) + recon
│   ├── integrations/
│   │   ├── ps2recomp/ps2recomp.py       WSL: analisar, recompilar, runtime PC, rodar
│   │   └── ghidra/ghidra_export.py      Ghidra headless + DumpInfo.java (CSV de funções)
│   ├── runtime/                         (a construir: EE, VU, GS, IOP, SPU2, host x360)
│   ├── compiler/                        (xsdk já validado; LLVM adiado)
│   └── external/dependencies.toml       registro de ferramentas, licenças e status
├── tools/                 utilitários avulsos (recon_assets.py, vag2wav.py, disasm_test.py)
└── docs/                  PLANO.md, ARQUITETURA.md, DECISAO.md, FERRAMENTAS.md
```

Pastas por jogo:

```
games/<slug>/
├── image/     imagem original (.iso, .cue+.bin, .zip) — o que você baixou
├── disc/      arquivos extraídos (ELF + assets) — é o que o runtime enxerga
└── README.md  notas do jogo
```

## Pipeline

```
ISO/CUE/ZIP PS2
  │  [ps2disc.py]  extrai imagem e arquivos, acha SYSTEM.CNF → ELF
  ▼
ELF PS2 (MIPS R5900)
  │  [elf_report.py + ps2_analyzer via WSL/PS2Recomp]  relatório, stubs SCE, config.toml
  ▼
Recompilação
  │  [ps2_recomp via WSL/PS2Recomp]  MIPS R5900 → C++ (por função)
  ▼
Runtime de compatibilidade
  │  [ps2xRuntime]  memória EE, syscalls, GS/VU/SPU2/IOP (básico no PS2Recomp)
  ▼
Xbox 360
  │  [xsdk]  powerpc-xsdk-elf → .xex   ← pipeline validado com hello.xex
  ▼
Xenia Canary (teste)
```

Pipeline PS1 (engine própria, sem PS2Recomp):

```
BIN/CUE/ISO PS1
  │  [ps2disc.py]  extrai arquivos, acha SYSTEM.CNF → PS-X EXE
  ▼
PS-X EXE (MIPS R3000A)
  │  [src/engine/ps1/]  análise, CFG, recompilação MIPS → C++ por função
  ▼
Runtime PS1 (HLE de BIOS)
  │  runner PC de diagnóstico (build-runtime/run) e runner Xbox 360 (build-xex)
  ▼
Xbox 360
  │  [xsdk]  powerpc-xsdk-elf → .xex   ← Pong: boot executa no Xenia
  ▼
Xenia Canary (teste)                  ← falta GPU/CD/SPU/controle do PS1 p/ jogar
```

## Status atual (29/12/2026)

| Etapa | Status |
|---|---|
| Menu visual + organização + perfis | ✅ `recomp360.py`, `Recomp360.cmd` |
| Toolchain xsdk → XEX → Xenia | ✅ `output/samples/hello.xex` carrega e roda no Xenia Canary |
| Extração de discos | ✅ ISO e BIN/CUE (2352) → ISO → arquivos (Pong: 148 arq.; DD já extraído) |
| Análise ELF (PS2Recomp) no Downhill Domination | ✅ 127 stubs SCE, 243 sem handler, 1 jump table |
| Recompilação Downhill Domination | ✅ 5.248/5.373 funções (97,7%) → 90 MB de C++, 0 falhas |
| Runtime PC (`ps2EntryRunner`) | ⏳ link LTO em andamento no WSL |
| Teste do jogo no PC (WSLg) | 🔜 primeira execução |
| Runtime PS2 no Xbox 360 (xsdk) | 🔜 |
| Pong PS1 recompilado | ✅ 803 funções, 117.104/117.104 instruções; boot executa no runner PC e dentro do XEX (9 chamadas BIOS tratadas, para em loop de polling de hardware em `0x800ded88`) |
| Pong PS1 no Xenia | ✅ `output/pong_the_next_level/bin/pong_the_next_level.xex` (7.557.120 bytes, `build-xex`) carrega e executa o boot no Xenia Canary e mantém o título vivo; ❌ ainda não é jogável (GPU/CD/áudio do PS1 não emulados; no Xenia o `xsdk_present_open` falha por falta de display controller) |

### Jogos

- **Downhill Domination (USA)** — PS2, `SCUS_971.77` (ELF R5900). Alvo principal; recompilado.
- **Pong: The Next Level (USA)** — ⚠️ **é a versão de PlayStation 1** (`SLUS_808.89`, `PS-X EXE`,
  R3000A; `BOOT=cdrom:\slus_808.89;1`). O PS2Recomp rejeita (`Failed to parse ELF file`).
  Pong: The Next Level nunca foi lançado para PS2 (plataformas: PS1, Windows, GBC, Mac).
  A importação/extração funciona, mas não dá para recompilar com o pipeline PS2;
  ele usa a engine PS1 própria (`src/engine/ps1/`). Gerar o XEX:
  `python recomp360.py recompile pong_the_next_level`, depois
  `python recomp360.py build-xex pong_the_next_level` →
  `output/pong_the_next_level/bin/pong_the_next_level.xex`.

## O que falta

### Pong (PS1) — para ficar jogável no Xenia/Xbox 360
- [ ] GPU do PS1: registradores, DMA, VRAM, VBlank — é o que o boot está esperando no
      loop de polling em `0x800ded88`.
- [ ] CD-ROM: leitura dos arquivos do jogo a partir do disco extraído.
- [ ] Timers e interrupções (IRQ) do PS1.
- [ ] Áudio (SPU) e controle (pad) mapeados para o Xbox 360.
- [ ] Continuar o ciclo de handlers de BIOS e `extra_entries.json` conforme o boot
      avançar além do polling; idealmente automatizar a descoberta de entradas indiretas.
- [ ] Evitar as instruções `rldic` que o Xenia pula (ver erros abaixo), ajustando a
      geração de código ou as flags do compilador.

### Downhill Domination (PS2)
- [ ] Terminar o link do runtime PC (`ps2EntryRunner`, LTO) e fazer a primeira execução
      no PC (WSLg).
- [ ] Tratar os 243 stubs SCE sem handler identificados na análise.
- [ ] Portar o runtime PS2 para o Xbox 360 (xsdk): EE/VU/GS/IOP/SPU2, gráfico, som,
      controle e leitura de disco; gerar o `.xex` do jogo e testar no Xenia.

### Geral
- [ ] Interface gráfica (hoje é terminal/menu visual).
- [ ] Suporte a PS3 (só ideia por enquanto; nada implementado).

## Erros e problemas conhecidos (29/12/2026)

- **Pong para em polling de hardware (`0x800ded88`)**: o boot recompilado executa, faz
  9 chamadas de BIOS (todas tratadas: `InitHeap`, `HookEntryInt`, `ChangeClearPad`,
  `_96_remove`, GPU, `write`, syscall Enter/ExitCriticalSection etc.) e depois fica
  esperando um registrador de hardware responder. Sem GPU/CD emulados, não avança.
  O runner tem orçamento de execução para parar limpo em vez de travar.
- **Sem imagem do jogo no Xenia**: ainda não há GPU do PS1, então o título fica vivo
  (heartbeat no log, saída com **Back+Start**), mas sem desenho do jogo. No Xenia o
  `xsdk_present_open` falha com `0xc00000b5` por falta de display controller (esperado,
  confirmado nos docs do xsdk); em console real há caminho de tela verde pulsante.
- **"Title terminated" (corrigido)**: a primeira versão do XEX retornava do `main` após
  o diagnóstico e o Xenia mostrava "Game requested exit to dashboard". Corrigido
  mantendo o título vivo em loop de frames/heartbeat.
- **43 instruções `rldic` puladas pelo Xenia** em algumas funções recompiladas/libc
  (apontado pelo `xenia_scan`): resultados por esses caminhos no Xenia não são
  confiáveis; no console real elas executam.
- **Saltos indiretos**: destinos como `0x800e1d00` e `0x800e1fa8` precisaram entrar
  manualmente em `output/pong_the_next_level/extra_entries.json`; novos podem surgir
  conforme o boot avançar.
- **PS2Recomp rejeita o Pong** (`Failed to parse ELF file`): esperado, é PS1
  (`PS-X EXE`), não ELF de PS2. Use a engine PS1 própria.
- **Runtime PC do PS2 ainda sem primeira execução**: link LTO em andamento; nada do
  Downhill Domination foi validado rodando ainda.
- **Nada validado em console real** (RGH/JTAG): todos os testes de XEX foram no
  Xenia Canary.

## Como gerar e abrir o XEX do Pong

```
python recomp360.py recompile pong_the_next_level
python recomp360.py build-xex pong_the_next_level
python recomp360.py xenia "output\pong_the_next_level\bin\pong_the_next_level.xex"
```

O arquivo gerado fica em `output/pong_the_next_level/bin/pong_the_next_level.xex`
(7.557.120 bytes na geração de 29/12/2026). Ele embute o executável do jogo, então
**não** vai para o GitHub — o repositório guarda só o código da ferramenta.

## Princípios

1. **Nada de falsificar XEX**: todo `.xex` tem que ser compilado de verdade com xsdk e rodar no Xenia.
2. **Honestidade nos relatórios**: o relatório só mostra percentual vindo de log; o resto é
   "não validado / pendente".
3. **Um jogo por vez**, com runtime e ferramentas reutilizáveis.
4. **Ferramentas de terceiros** são registradas com licença e forma de uso; nada de copiar
   código GPL para dentro do nosso sem respeitar a licença.
