# Recomp360

Recompilador estático modular **PlayStation 1/2 → C++ → Xbox 360 (XEX)**, com menu visual de terminal.

> Estudo pessoal de engenharia reversa / recompilação. Não redistribuir jogos nem assets.
> Não usa IA em tempo de execução: tudo roda offline e é determinístico — o próprio
> computador reescreve o código com as regras e a análise programadas na ferramenta.
> Ferramentas de terceiros ficam em `0. PROGRAMA/src/external/dependencies.toml` e `0. PROGRAMA/docs/FERRAMENTAS.md`.

Além do pipeline PS2, há uma engine de **PlayStation 1 em desenvolvimento** em
`0. PROGRAMA/src/engine/ps1/` (análise do executável PS-X, decodificador MIPS R3000A, análise de
caminhos/CFG e emissor de recompilação), com roteador por plataforma em
`0. PROGRAMA/src/engine/router.py`. Em 29/12/2026 o *Pong: The Next Level* (PS1) foi recompilado
(803 funções, 117.104/117.104 instruções), o boot executou no runner de diagnóstico do PC
e o `.xex` gerado com o xsdk **abriu e executou o boot no Xenia Canary**, mantendo o título
vivo. Isso ainda **não** significa jogo jogável: falta emular GPU/CD/áudio/controle do PS1
(ver "O que falta" e "Erros e problemas conhecidos" abaixo).

## Abrir o programa

- Duplo clique em **`Recomp360.cmd`**: sem argumentos, ele pede elevação (UAC) e
  reinicia como Administrador (modo desenvolvedor); o cabeçalho da tela é limpo,
sem versão nem badge.
- Com argumentos no terminal (`Recomp360.cmd --status`, `test` etc.), roda direto,
  sem pedir UAC. O código Python vive dentro do próprio `.cmd` (precisa do
  Python 3.11+ instalado); testes e utilitários também estão embutidos nele.

Sem dependências obrigatórias — o menu usa só a biblioteca padrão. Opcionais: `capstone` e
`pyelftools` (relatório de ELF; `pip install -r requirements.txt`).

A tela inicial é de **um botão só**: escolher o número do jogo já executa todo o
processo. Também dá para colar o caminho de um `.iso`/`.cue`/`.zip` no prompt para
importar e rodar na hora. Imagens soltas em `1. PS2_GAMES/`, em `1. PS2_GAMES/<pasta>/` ou em
`1. PS2_GAMES/<pasta>/image/` são reconhecidas automaticamente e associadas ao perfil pelo
nome; a extração move a imagem para `1. PS2_GAMES/<slug>/image/` sem duplicar o arquivo.
Entradas sem imagem ficam ocultas no menu.

```
  ╔════════════════════════════════════════════════════════════════════╗
  ║  RECOMP360   PS1 / PS2 ──▶ XBOX 360 (.XEX)                         ║
  ╚════════════════════════════════════════════════════════════════════╝

  [1] Downhill Domination      PS2 · recompilado
  [2] Pink Pong                PS2 · recompilado

  [0] Sair
```

Ao escolher, duas barras de progresso mostram o trabalho ao vivo, arquivo por
arquivo, com **spinner**, percentual, **previsão de tempo (ETA)**, tempo total ao
concluir e um log rolante dos arquivos sendo extraídos/reescritos/compilados embaixo
de cada barra. **Ctrl+C** cancela e volta ao menu; na próxima execução as etapas e
os `.o` já compilados são reaproveitados (retomada).

1. **Engenharia reversa** — extração do disco (contagem e nome do arquivo),
   identificação do executável e análise (streaming do log do analisador no PS2).
2. **Recompilando -> XEX** — no PS1, cada `ps1_funcs_XX.cpp` virando `.o` e os
   passos do Ninja/xsdk até gerar o `.xex`, imprimir o caminho completo e abrir o
   Xenia sozinho; no PS2, os `.cpp` reescritos em tempo real e os passos do
   `cmake --build` do runtime de PC.

No PS2 já sai um **XEX de diagnóstico** do Downhill
(`4. XEX_GAMES/downhill_diagnostico.xex`, 38.215.680 bytes): ele roda no Xenia e
executa código recompilado, mas fica com **tela preta e não inicia o jogo** — sem
imagem, sem som e sem controle (o runtime ainda não tem vídeo). Não é jogável; é
prova de execução e ferramenta de depuração (o log mostra até onde o boot chegou).
Último teste (29/12/2026): recompilação completa dos 169 lotes sem erro em 277 s
e o boot avançou além do `InitAlarm`/`InitThread`, parando numa syscall instalada
sem função (`0x80075000`, `pc=0x0025CF88`).
Se faltar a imagem do jogo, o programa avisa o caminho esperado em `1. PS2_GAMES/`.

Também funciona por linha de comando (`--no-color` opcional):

```
Recomp360.cmd --status
Recomp360.cmd tools
Recomp360.cmd import "caminho\jogo.iso"
Recomp360.cmd analyze <slug>
Recomp360.cmd recompile <slug>
Recomp360.cmd build-runtime <slug>
Recomp360.cmd run <slug> --seconds 20
Recomp360.cmd build-xex <slug>
Recomp360.cmd report <slug>
Recomp360.cmd ghidra <slug>
Recomp360.cmd xenia [arquivo.xex]
Recomp360.cmd jogar <slug> [--sem-build]
Recomp360.cmd test
Recomp360.cmd tool <nome> [args]
```

## Fluxo (um botão, três barras)

Escolher o número do jogo executa tudo, com progresso ao vivo (spinner, %, ETA,
log rolando dos arquivos sendo extraídos/reescritos/compilados e retomada com
Ctrl+C reaproveitando etapas e objetos já compilados):

1. **Engenharia reversa** — `1. PS2_GAMES` → `2. REVERSE_ENGINEERING`
   (extração, identificação do executável, análise).
2. **Codigo Xbox 360** — prepara `3. XBOX360_CODE/<jogo>/` (CMakeLists, runner
   Xenon/PowerPC, headers e fontes prontos para o xsdk; no PS2 inclui
   `README_XBOX360.txt` explicando o que falta portar do ps2xRuntime).
3. **Compilando -> XEX** — PS1 gera o `.xex` em `4. XEX_GAMES/` e abre no Xenia;
   PS2 valida no PC e, no Downhill, gera e abre o XEX de diagnóstico
   (`downhill_diagnostico.xex`, tela preta, sem imagem/som/controle).

Abrir o `Recomp360.cmd` sem argumentos pede elevação (modo administrador/
desenvolvedor); comandos com argumentos rodam direto, sem UAC. Imagens
`.iso`/`.cue`+`.bin`/`.zip` soltas ou em pastas são reconhecidas.

## Estrutura (simples)

```
Recomp360/
├── Recomp360.cmd          programa inteiro (menu/CLI; código Python embutido no .cmd)
├── requirements.txt       dependências Python opcionais
├── 1. PS2_GAMES/             jogos (um por pasta): image/ (ISO/BIN/CUE) + disc/ (extraído)
├── 2. REVERSE_ENGINEERING/   resultados por jogo: logs, config.toml, disc_info, backup/
├── 3. XBOX360_CODE/          código preparado p/ Xbox 360 (CMake, runner Xenon/PowerPC, headers/fontes p/ xsdk)
├── 4. XEX_GAMES/             destino dos .xex finais gerados
├── 0. PROGRAMA/profiles/              perfil TOML de cada jogo (nome, plataforma, executável)
├── 0. PROGRAMA/referencias/           material de estudo local (ex.: PSX360 1.4, só binário)
├── 0. PROGRAMA/src/
│   ├── core/
│   │   ├── iso_manager/ps2disc.py       ISO / BIN+CUE → extração + detecção de ELF/PS-X EXE
│   │   └── elf_analyzer/elf_report.py   relatório ELF (pyelftools + Capstone) + recon
│   ├── integrations/
│   │   ├── ps2recomp/ps2recomp.py       WSL: analisar, recompilar, runtime PC, rodar
│   │   └── ghidra/ghidra_export.py      Ghidra headless + DumpInfo.java (CSV de funções)
│   ├── runtime/                         (a construir: EE, VU, GS, IOP, SPU2, host x360)
│   ├── compiler/                        (xsdk já validado; LLVM adiado)
│   └── external/dependencies.toml       registro de ferramentas, licenças e status
└── 0. PROGRAMA/docs/                  PLANO.md, ARQUITETURA.md, DECISAO.md, FERRAMENTAS.md
```

Pastas por jogo:

```
1. PS2_GAMES/<slug>/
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
| Menu de um botão + progresso ao vivo (spinner/ETA/log, retomada com Ctrl+C) + modo admin/dev | ✅ tudo dentro do `Recomp360.cmd` (testes/utilitários embutidos, `test` 10/10); pastas numeradas `0. PROGRAMA/`, `1. PS2_GAMES/`, `2. REVERSE_ENGINEERING/`, `3. XBOX360_CODE/`, `4. XEX_GAMES/` |
| Toolchain xsdk → XEX → Xenia | ✅ `hello.xex` de exemplo do xsdk carregou e rodou no Xenia Canary (validado em 29/12/2026) |
| Extração de discos | ✅ ISO e BIN/CUE (2352) → ISO → arquivos (Pong: 148 arq.; DD já extraído) |
| Análise ELF (PS2Recomp) no Downhill Domination | ✅ 127 stubs SCE, 243 sem handler, 1 jump table |
| Recompilação Downhill Domination | ✅ 5.248/5.373 funções (97,7%) → 90 MB de C++, 0 falhas |
| Runtime PC (`ps2EntryRunner`) | ✅ gerado para o Downhill Domination (Demo) em 29/12/2026 (`2. REVERSE_ENGINEERING/Downhill Domination (USA) (Demo)/bin/ps2EntryRunner`, 48.981.872 bytes); menu mostra "runtime PC pronto" |
| XEX de diagnóstico PS2 (Downhill) | ⚠️ `4. XEX_GAMES/downhill_diagnostico.xex` (38.215.680 bytes, 29/12/2026): roda no Xenia, acha o entry `0x0010A008` e executa código recompilado, mas fica com **tela preta e não inicia o jogo** (sem imagem/som/controle; Back sai). Primeira versão travava em laço no começo (`pc=0x0010A12C`, limpeza de BSS) após acesso a `FFFFFFF0`; causa provada: `_mm_extract_epi32(v,0)` no big-endian devolve a metade alta do registrador de 128 bits — corrigido na reescrita (índice `i^1`, acessos 16/32/64 com byteswap e 128 bits por metades de 64 little-endian). Depois o boot passou do BSS e fez `SetupThread`/`SetupHeap`, mas travava em laço chamando a syscall `0x83` (FindAddress); o runtime passou a manter a tabela de syscalls do EE na RDRAM (`SetSyscall` `0x74` instala as rotinas do próprio jogo, que são chamadas de volta). Depois o boot chamava o stub `InitAlarm` e encerrava em `pc=0x00000000`; causa provada: `getRegU32` lia a metade errada do registrador no big-endian e devolvia 0 como endereço de retorno — corrigido em `x360_build.py`, ajustando as leituras de 32 bits em todo o código reescrito (backup `x360_build.py.antes_lanes.bak` no PC; outras operações de 32 bits gráficas/vetoriais podem ter o mesmo problema e ainda não foram revisadas). No teste mais recente (29/12/2026, recompilação completa dos 169 lotes sem erro em 277 s, XEX de 38.215.680 bytes) o boot passou do `InitAlarm` e do `InitThread`, instalou e chamou syscalls do próprio jogo e parou em `PAROU: syscall instalada sem funcao 0x80075000` (`pc=0x0025CF88`) — ou seja, **continua com tela preta e não inicia o jogo**, sem vídeo/som/controle; o próximo bloqueio é resolver essa syscall sem função e os handlers/stubs seguintes do boot, depois o restante do runtime (threads, disco, GS, som, controle). Geração automática pelo menu (um botão) ou `0. PROGRAMA/Compilar_X360.cmd`: SIMDe traduz o SIMD x86, a reescrita ajusta os bytes e o xsdk compila os 169 lotes para PowerPC sem erro (~4 min 30 s); objetos em `/root/x360probe/obj` no WSL. Log: `%TEMP%\nuvio-decoder-smoke\cache\downhill_diagnostico.log` |
| Teste do jogo no PC (WSLg) | 🔜 primeira execução (opção [6] Rodar no PC); o jogo ainda não foi executado |
| Runtime PS2 no Xbox 360 (xsdk) | 🔜 |
| Pong PS1 recompilado | ✅ 804 funções, 117.081/117.081 instruções (com a entrada extra `0x800d66b4`); polling identificado: lê GPUSTAT `0x1F801814` e Timer0 `0x1F801110` milhões de vezes recebendo 0. Corrigidos espelhamento da RAM (pilha em `0x807fffxx` se perdia), GPUSTAT com bits de pronto e timers contando; reteste do boot pendente (imagem do Pong ausente de `1. PS2_GAMES/` em 29/12/2026) |
| Build de desenvolvimento PS2 (PC) | ✅ LTO desligado no dev (`PS2X_ENABLE_LTO=OFF`): o link com `-flto=auto` (16 processos) estourou a RAM do WSL (7 GB) e falhou. LTO continua disponível para release ligando a opção de volta. **Correção de lentidão (29/12/2026):** o `register_functions.cpp` é um construtor gigante (~62 mil linhas) que era compilado dentro do unity com `-O3` e prendia o fim do build sozinho num núcleo por 7 min ou mais; agora compila separado com `-O0` (só preenche a tabela de funções na inicialização, sem afetar o desempenho do jogo). A mudança está em `0. PROGRAMA/src/integrations/ps2recomp/ps2recomp.py` e o programa acrescenta o ajuste (`RECOMP360_FAST_REGISTER`) ao `CMakeLists.txt` do PS2Recomp no próximo build de cada instalação. Medições no Downhill Domination (Demo): build completo ~18 min → **6 min 10 s**; rodar de novo sem mudanças: **8 s**; `register_functions.cpp`: 7+ min → **7 s** |
| Velocidade da reescrita | ✅ compilação PS1 em paralelo (antes serial), jobs até 8 (`RECOMP360_JOBS`), cópia do C++ gerado em um processo só, header embutido/CMakeLists só reescritos se mudarem (ninja incremental de verdade) |
| Pink Pong no PC (pilha de callbacks) | ⚠️ erro `EE invocation stack space exhausted` após o `SetupHeap`; causa provável: a pilha principal do jogo cobre a janela de callbacks (1 MB no topo da RAM) e `reserveAsyncCallbackStack` retorna 0. Correção defensiva aplicada no PS2Recomp do WSL (estende a janela para baixo sem invadir o heap, com log `[asyncstack]`; backup/diff em `/root/recomp360/backup/`), **ainda não provada** porque a imagem/ELF do Pink Pong não estava em `1. PS2_GAMES/` no reteste de 29/12/2026 |
| Pong PS1 no Xenia | ✅ o `.xex` gerado com `build-xex` (7.557.120 bytes) carregou e executou o boot no Xenia Canary mantendo o título vivo; ⚠️ esse arquivo não está mais no PC (`4. XEX_GAMES/` vazia em 29/12/2026) e precisa ser gerado de novo quando a imagem do Pong voltar; ❌ ainda não é jogável (GPU/CD/áudio do PS1 não emulados; no Xenia o `xsdk_present_open` falha por falta de display controller) |

### Jogos

- **Pink Pong (Europe)** — PS2, `SLES_525.19` (ELF R5900, PAL, 1.612.984 bytes).
  Importado e recompilado em 29/12/2026: análise com 274 stubs SCE, 349 funções de
  biblioteca sem handler, 1 jump table; recompilação 3.014/3.221 funções (93,6%),
  265 stubs, 0 falhas de decodificação, 51 MB de C++ no WSL. Próximo bloqueio:
  compilar/rodar o runtime PC e depois o runtime Xbox 360/XEX.
- **Downhill Domination (USA)** — PS2, `SCUS_971.77` (ELF R5900). Recompilado.
- **Pong: The Next Level (USA)** — ⚠️ **é a versão de PlayStation 1** (`SLUS_808.89`, `PS-X EXE`,
  R3000A; `BOOT=cdrom:\slus_808.89;1`). O PS2Recomp rejeita (`Failed to parse ELF file`).
  Pong: The Next Level nunca foi lançado para PS2 (plataformas: PS1, Windows, GBC, Mac).
  A importação/extração funciona, mas não dá para recompilar com o pipeline PS2;
  ele usa a engine PS1 própria (`0. PROGRAMA/src/engine/ps1/`). Gerar o XEX:
  `Recomp360.cmd recompile pong_the_next_level`, depois
  `Recomp360.cmd build-xex pong_the_next_level` →
  o `.xex` final em `4. XEX_GAMES/` (caminho impresso pelo programa), compilando de `3. XBOX360_CODE/<jogo>/`.
  Em 29/12/2026 a imagem do Pong está ausente de `1. PS2_GAMES/`, então ele não aparece no menu.

## O que falta para o programa funcionar

Resumo honesto: o Recomp360 já **recompilou** o Pong (PS1) e o `.xex` **abriu e executou
o boot no Xenia**, mas o jogo ainda **não é jogável**, a imagem dele precisa voltar
para `1. PS2_GAMES/` e o Downhill Domination (PS2)
ainda **não executou** nem no PC. Em ordem de prioridade, falta:

### 1. Pong (PS1) jogável no Xenia/Xbox 360 — bloqueio atual
- [x] **Identificar o polling em `0x800ded88`** (29/12/2026): instrumentação MMIO
      mostrou leitura de GPUSTAT (`0x1F801814`, 3,29 milhões de vezes) e do contador
      do Timer0 (`0x1F801110`, 6,58 milhões), sempre 0; e a pilha em `0x807fffxx`
      caía fora da RAM (faltava o espelhamento de 2 MB). Correções aplicadas:
      espelhamento, GPUSTAT pronto (`0x1C000000`), timers contando, I_STAT/I_MASK/
      DMA/CD/SPU armazenados e registrados. Falta retestar o boot (imagem do Pong
      ausente de `1. PS2_GAMES/` nesta data) e seguir o ciclo de handlers/extra entries.
- [ ] **Destravar o polling em `0x800ded88`**: identificar o que o loop lê (GPUSTAT
      `0x1F801814`, IRQ `0x1F801070`, CD `0x1F801800`, timers `0x1F80110x` ou variável
      de VSync em RAM) e responder como o hardware responderia.
- [ ] **VBlank a 60 Hz + interrupções (IRQ)**: gerar o VBlank e executar o handler que
      o jogo registrou via `HookEntryInt`.
- [ ] **GPU do PS1**: registradores GP0/GP1, DMA, VRAM 1024×512, desenho de
      polígonos/sprites; começar só com os comandos que o Pong usar, logando os
      desconhecidos. Validar salvando a VRAM em PNG no PC.
- [x] **Teste de tela mínimo** (29/12/2026): `0. PROGRAMA/src/compiler/screen_test.cpp` →
      o `screen_test.xex` de teste provou que no Xenia Canary
      `xsdk_splash_show` e `xsdk_present_open` falham com `0xc00000b5`
      (`gpu_open` OK) — sem display controller, como dizem os docs do xsdk
      (GETTING_STARTED, seção 9). O caminho xsdk present só pinta em console
      real; no Xenia seria preciso vulkan4xenon (não instalado no WSL) ou
      outro caminho. Runner X360 já chama splash antes do present, igual ao
      hello do xsdk.
- [ ] **Imagem na tela do Xenia**: hoje o `xsdk_present_open` falha no Xenia Canary
      (`0xc00000b5`, sem display controller). Falta um caminho de apresentação que
      funcione ali (estudar o `hello.xex` do xsdk e o vulkan4xenon do cuphead360);
      sem isso, mesmo com GPU emulada, nada aparece no Xenia.
- [ ] **CD-ROM**: ler setores direto do BIN/CUE (os arquivos extraídos perdem a
      posição LBA que o jogo pode pedir) e responder aos comandos que o Pong usar.
- [ ] **Controle (pad)**: mapear o controle do Xbox 360 para o pad do PS1 (SIO).
- [ ] **Áudio (SPU)**: no começo um stub que aceita os comandos; som de verdade depois.
- [ ] **Saltos indiretos automáticos**: hoje destinos novos entram na mão em
      `extra_entries.json`. Falta um fallback (interpretador R3000A pequeno) que
      execute o destino não recompilado e anote o endereço para o próximo build.
- [ ] **Evitar `rldic`**: 43 instruções que o Xenia pula; ajustar geração de código/
      flags (tipos de 32 bits) e conferir com `objdump`.
- [ ] **Testar em console real** (RGH/JTAG): até hoje só Xenia Canary.

### 2. Downhill Domination (PS2) rodando
- [x] Terminar o link do runtime PC (`ps2EntryRunner`) sem LTO e com o
      `register_functions.cpp` em `-O0` (build completo da Demo em 6 min 10 s).
- [ ] Fazer a **primeira execução no PC** (WSLg) — opção [6] Rodar no PC.
- [ ] Implementar os stubs SCE que forem realmente chamados (243 sem handler na
      análise; logar cada um e implementar só os que aparecerem).
- [ ] Portar o runtime PS2 para o Xbox 360 (xsdk): EE/VU/GS/IOP/SPU2, gráfico, som,
      controle e leitura de disco; gerar o `.xex` do jogo e testar no Xenia.

### 3. Programa em geral
- [ ] Automatizar o ciclo recompilar → build-xex → testar no Xenia num comando só,
      com relatório do que executou e onde parou.
- [ ] Interface gráfica (hoje é terminal/menu visual).
- [ ] Suporte a outros jogos PS1 além do Pong (perfis, testes) e, um dia, PS3
      (só ideia por enquanto; nada implementado).
- [ ] **Licença do Recomp360: pendente de decisão do autor** (não escolhida ainda). Referências estudadas (cuphead360 sem licença
      na raiz; PCSXR-360/PSX360 família PCSX, GPLv2) estão registradas em
      `0. PROGRAMA/src/external/dependencies.toml`; nenhum código delas foi incorporado.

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
  manualmente em `2. REVERSE_ENGINEERING/pong_the_next_level/extra_entries.json`; novos podem surgir
  conforme o boot avançar.
- **PS2Recomp rejeita o Pong** (`Failed to parse ELF file`): esperado, é PS1
  (`PS-X EXE`), não ELF de PS2. Use a engine PS1 própria.
- **Runtime PC do PS2 ainda sem primeira execução**: o `ps2EntryRunner` da Demo já
  foi gerado (build completo em 6 min 10 s após a correção do
  `register_functions.cpp` em `-O0`), mas o jogo ainda não foi executado; nada do
  Downhill Domination foi validado rodando ainda.
- **Nada validado em console real** (RGH/JTAG): todos os testes de XEX foram no
  Xenia Canary.

## Como gerar e abrir o XEX do Pong

```
Recomp360.cmd recompile pong_the_next_level
Recomp360.cmd build-xex pong_the_next_level
Recomp360.cmd xenia "<caminho do .xex impresso pelo build-xex>"
```

O arquivo gerado fica na pasta do jogo em `2. REVERSE_ENGINEERING/` (e o destino final é `4. XEX_GAMES/`; confira o caminho completo que o programa imprime ao gerar)
(7.557.120 bytes na geração de 29/12/2026). Ele embute o executável do jogo, então
**não** vai para o GitHub — o repositório guarda só o código da ferramenta.

## Bibliotecas e referências do GitHub (base)

Projetos que o Recomp360 usa ou estuda como base. **Nenhum código de terceiros foi
incorporado até aqui** sem registro em `0. PROGRAMA/src/external/dependencies.toml`; antes de copiar
qualquer trecho, conferir a licença de cada um.

### Usados de verdade no build
- **xsdk** (xenosworks/xsdk) — toolchain PowerPC que compila o C++ e gera o `.xex`.
- **vulkan4xenon** (xenosworks/vulkan4xenon) — caminho gráfico Vulkan na GPU do 360,
  a estudar para apresentar imagem no Xenia/console.
- **PS2Recomp** — recompilação MIPS R5900 → C++ e runtime PC do pipeline PS2.

### Referência de arquitetura e comportamento (estudar, não copiar sem licença)
- **cuphead360** (dougieprishpreed/cuphead360) — jogo compilado ahead-of-time para o
  360 com o mesmo xsdk + vulkan4xenon; padrão de CMake, log em arquivo e leitura
  `game:/`. Sem licença na raiz do repo.
- **pcsxr-360** (Wolf3s/pcsxr-360) — fonte do port do PCSXR-Reloaded para o 360:
  `libpcsxcore` (psxhw, psxcounters/VBlank, GPU, CD, SIO, SPU, HLE de BIOS) e GPU
  software em `plugins/xbox_soft`. Cabeçalhos **GPLv2**.
- **PSX360 1.4** (pasta local `0. PROGRAMA/referencias/`) — emulador PS1 para 360 baseado no
  PCSXR-360, só binário e shaders; referência de comportamento, sem código-fonte.
- **ps2-web-recomp** — outra recompilação de PS2, com overlays, renderizador do GS e
  tradução de VU1; estudar para o Downhill Domination.
- **N64Recomp** — referência de arquitetura de recompilação MIPS → C.
- **Salvia 360 / RetroArch 360** e emuladores XEX com fonte (FCE360-Enhanced,
  Snes360-Enhanced, Genesis Plus 360, PPSSPP 360) — referência de apresentação,
  controle e áudio no Xbox 360.

### Engenharia reversa e depuração
- **Ghidra** + **ghidra-emotionengine-reloaded** (suporte PS2 no Ghidra).
- **spimdisasm** e **rabbitizer** — desmontadores MIPS para scripts.
- **splat** — divide o executável em código e dados.
- **m2c** — descompila MIPS para C, para entender funções específicas.
- **PCSX-Redux** — depurador de PS1 para comparar registradores/comportamento.
- **PCSX2** — referência e depuração do lado PS2.

Fluxo do projeto: engenharia reversa → PS2Recomp ou a engine PS1 própria gera C++ →
xsdk compila para PowerPC/XEX. Não há biblioteca que transforme PS1/PS2 em XEX pronto:
o runtime do Xbox 360 é escrito aqui.

## Princípios

1. **Nada de falsificar XEX**: todo `.xex` tem que ser compilado de verdade com xsdk e rodar no Xenia.
2. **Honestidade nos relatórios**: o relatório só mostra percentual vindo de log; o resto é
   "não validado / pendente".
3. **Um jogo por vez**, com runtime e ferramentas reutilizáveis.
4. **Ferramentas de terceiros** são registradas com licença e forma de uso; nada de copiar
   código GPL para dentro do nosso sem respeitar a licença.
