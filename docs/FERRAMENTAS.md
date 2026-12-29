# Auditoria de ferramentas — Recomp360

Registro técnico das ferramentas de terceiros que o Recomp360 usa, avalia ou planeja usar.
A fonte executável desse registro é `src/external/dependencies.toml`; o menu **[8] Ferramentas e
licenças** mostra o mesmo quadro com o estado ao vivo da máquina (`python recomp360.py tools`).

Critérios da auditoria: **licença**, **estado real na máquina** (compila? roda?), **o que já
funciona**, **o que falta**, **como o Recomp360 usa**, **decisão** (integrar / adaptar / adiar).

## Quadro resumido

| Ferramenta | Licença | Estado | Papel no Recomp360 | Decisão |
|---|---|---|---|---|
| PS2Recomp (`ran-j/PS2Recomp`) | GPL-3.0 | **integrado** (WSL, commit `d21b8ac`) | Núcleo MIPS R5900 → C++ + runtime PC | integrar como dependência separada |
| Ghidra 12.2 + `ghidra-emotionengine-reloaded` | Apache-2.0 (Ghidra) | **integrado** | RE R5900, funções, CSV | integrar (headless + `DumpInfo.java`) |
| xsdk (`powerpc-xsdk-elf`) | MIT | **integrado** (WSL) | Compila C++ → `.xex` | integrar (validado com `hello.xex`) |
| Xenia Canary | BSD-3-Clause | **integrado** | Testa `.xex` | integrar |
| Capstone 5.0.7 | BSD-3-Clause | **integrado** (Python) | Desmontagem MIPS32 no relatório | integrar (opcional) |
| pyelftools 0.33 | Public Domain | **integrado** (Python) | Leitura de ELF | integrar (opcional) |
| PCSX2 2.8.2 | GPL-3.0 | **instalado** (não rodado ainda) | Referência de hardware | usar como referência, não incorporar |
| CMake 3.31.6 + Ninja | BSD-3-Clause | **instalado** (WSL) | Build do PS2Recomp/runtime | usar |
| ffmpeg | GPL/LGPL | **instalado** | `.pss` → `.mp4`, áudio | usar offline |
| LIEF | Apache-2.0 | **plano** (sem wheel p/ Python 3.15) | ELF mais completo | adiar; pyelftools cobre hoje |
| LLVM | Apache-2.0 WITH LLVM-exception | **avaliado** (não instalado) | IR/otimização | **adiado** (sem backend Xbox 360/XEX) |
| OpenXeChain / SynthXEX | a verificar | **avaliado** (não clonado) | Estudo do formato XEX2 | referência; xsdk já gera XEX |
| EERecomp (`PS2-Recomp-Tool/EERecomp`) | a verificar | **avaliado** (clone lento) | Referência (ELF/R5900/runtime) | auditar depois |
| Unicorn | GPL-2.0 | **plano** | Emulação p/ testes diferenciais | adiar |
| Dear ImGui | MIT | **plano** | UI gráfica C++ futura | adiar |
| PySide6 | LGPL-3.0 | **plano** | UI gráfica Python futura | adiar (UI atual é terminal) |

## Detalhes

### 1. PS2Recomp — núcleo de recompilação
- **Onde**: WSL Debian `/root/PS2Recomp` (clone do `ran-j/PS2Recomp`, commit `d21b8ac`), compilado
  com GCC 14/CMake/Ninja (`build/` recomp+analyzer; `build_runtime/` runtime PC).
- **Uso no Recomp360**: `src/integrations/ps2recomp/ps2recomp.py` (via `wsl.exe` + stdin, sem
  problemas de aspas). Cada jogo tem `/root/recomp360/<slug>/` com `config.toml`, logs, `output/`.
- **O que já funciona**: `ps2_analyzer` (stubs SCE, jump tables, config TOML) e `ps2_recomp`
  (Downhill Domination: 5.248/5.373 funções, 0 falhas de decodificação, 0 instruções não tratadas,
  90 MB de C++). `ps2xRuntime` compila no PC (WSL).
- **O que falta**: runtime validado em jogo real (GS/VU1/SPU2/IOP básicos), port Xbox 360.
- **Licença/conflito**: GPL-3.0. Não copiamos código do PS2Recomp para o Recomp360; ele roda
  como programa separado. Se um dia distribuirmos binários derivados, cumprir a GPL (fonte etc.).
- **Observação**: o script de export do Ghidra do PS2Recomp (`ExportPS2Functions.java`) é
  interativo (GUI); usamos o nosso `DumpInfo.java` headless (CSV `entry,size,name,thunk`).

### 2. Ghidra 12.2 + `ghidra-emotionengine-reloaded` — engenharia reversa
- **Onde**: `tools\ghidra_12.2_PUBLIC`, JDK 25 (`tools\jdk-25.0.5.1+2`), extensão em
  `Ghidra\Extensions\ghidra-emotionengine-reloaded`; projeto `DownhillDomination` já analisado
  (5.098 funções; `tools\work\functions.csv`).
- **Uso no Recomp360**: `src/integrations/ghidra/ghidra_export.py` + `DumpInfo.java` (no menu:
  `[g] Exportar funções via Ghidra (CSV)`), gravando `output/<slug>/functions.csv`.
- **Atenção**: caminho do ELF com espaços quebra o headless (copiamos para `%TEMP%\recomp360_ghidra`),
  JDK 25 é obrigatório, e a extensão precisa estar em `Ghidra\Extensions\ghidra-emotionengine-reloaded`.

### 3. PCSX2 — referência de hardware
- **Onde**: `tools\pcsx2\pcsx2-qt.exe` (v2.8.2). **Estado**: instalado; ainda não executado nesta
  máquina. **Decisão**: usar para comparar o jogo original (PS2) com a saída recompilada; nunca
  incorporar ao runtime. Não roda discos de PS1.

### 4. xsdk — compilação Xbox 360
- **Onde**: WSL `/root/xsdk` (GCC 15 `powerpc-xsdk-elf`, `xex` tools); `build/samples/hello/hello.xex`
  copiado para `output/samples/hello.xex`.
- **Uso no Recomp360**: o menu [9] / `recomp360.py xenia` testa o `hello.xex` no Xenia Canary
  (módulo carrega, thread principal executa, processo permanece vivo).
- **O que falta**: gerar `.xex` do jogo — depende do runtime PS2 em PowerPC (fase 4).

### 5. Xenia Canary — teste de XEX
- **Onde**: `%TEMP%\nuvio-decoder-smoke\xenia_canary.exe` (portátil, `portable.txt`).
- **Uso**: `xenia_test()` em `recomp360.py` — redireciona stdout para arquivo (pipe enche e
  travava o emulador), espera N segundos, encerra e resume: módulo carregado, thread principal,
  log em `output/samples/hello.xex.xenia.log`.

### 6. Capstone + pyelftools — análise local do ELF
- **Uso**: `src/core/elf_analyzer/elf_report.py` — cabeçalho/seções/segmentos/símbolos
  (pyelftools) e histograma de instruções MIPS32 (Capstone). Resultado em
  `output/<slug>/elf_report.txt`.
- **Limitação**: R5900 tem MMI/128 bits que o Capstone MIPS32 não decodifica (viram `.byte`);
  o número é "aproximado" e o relatório diz isso.

### 7. LIEF, LLVM, SynthXEX, EERecomp, Unicorn, ImGui, PySide6 (avaliados/planejados)
- **LIEF**: não instalado (sem wheel para Python 3.15 nesta máquina); planejado como analisador
  de ELF alternativo. Hoje `pyelftools` + `ps2disc.py` cobrem.
- **LLVM**: adiado. Não tem backend Xbox 360/XEX nem ABI Xenon; o xsdk (GCC) já compila e empacota.
  Reavaliar só se precisarmos de lifting MIPS → LLVM IR para otimização.
- **OpenXeChain/SynthXEX**: referência para o formato XEX2; xsdk já gera XEX. Clonar/auditar
  licença quando formos estudar empacotamento próprio.
- **EERecomp**: tentativa de clone raso estourou 90 s; auditar licença e maturidade depois
  (pode servir de referência para analisador/decodificador/runtime).
- **Unicorn**: planejado para testes diferenciais de funções isoladas (junto com PCSX2).
- **Dear ImGui / PySide6**: planejados para uma UI gráfica futura; a UI atual é o menu de
  terminal (`recomp360.py`), que funciona sem instalar nada.

## Regras de uso
1. Ferramenta de terceiros **não entra** no repositório sem commit/versão fixados, licença
   registrada e forma de uso documentada (ver `src/external/dependencies.toml`).
2. Código GPL (PS2Recomp, PCSX2) fica **fora** do nosso código, como executável/serviço chamado
   pelo Recomp360.
3. Toda ferramenta precisa de um teste reproduzível na nossa máquina antes de entrar como
   "integrada" (ex.: `hello.xex` no Xenia, `ps2_recomp` no `SCUS_971.77`).
