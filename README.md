# Recomp360

O **Recomp360** é um projeto de pesquisa em engenharia de software que busca analisar jogos de PlayStation 1, PlayStation 2 e PlayStation 3 e recompilar suas instruções para um formato que o Xbox 360 consiga executar.

Cada videogame foi construído com processadores, sistemas e formas de execução diferentes. O Recomp360 funciona como um tradutor entre essas plataformas: ele estuda como o jogo funciona na plataforma original e tenta traduzir suas instruções para o destino.

> **Importante:** o Recomp360 não é simplesmente um emulador. A ideia principal é a recompilação: em vez de simular continuamente o processador original, o projeto busca traduzir o código do jogo para instruções que o Xbox 360 consiga executar.

## Sem depender de IA

A ideia do Recomp360 é o **próprio computador reescrever o código**, usando regras e análise programadas na ferramenta — sem depender de uma inteligência artificial para fazer a tradução. O mesmo jogo, analisado com a mesma versão da ferramenta, deve gerar o mesmo resultado.

## Como funciona

O projeto está sendo desenvolvido primeiro para funcionar pelo terminal, sem interface gráfica.

1. **Importar o jogo** — o usuário fornece os arquivos do jogo.
2. **Identificar a plataforma** — descobre se é PS1, PS2 ou PS3.
3. **Analisar o jogo** — estuda as instruções e como o jogo funciona.
4. **Recompilar** — traduz as instruções para código compatível com o destino.
5. **Gerar a versão para Xbox 360** — produz uma saída que possa ser preparada para execução no console, quando a compatibilidade permitir.

## Estado atual

- **PS2:** pipeline de análise e recompilação existente sendo preservado.
- **PS1:** sistema que identifica o executável, interpreta instruções do processador e analisa os caminhos que o programa pode percorrer.
- **Roteador:** direciona cada jogo para o sistema de análise correspondente à plataforma.

Exemplo real: na análise de *Pong: The Next Level* (PlayStation 1), o Recomp360 identificou **116.760 instruções alcançáveis** e decodificou todas elas com o decodificador implementado.

Isso é um avanço importante, mas ainda não significa que o jogo já esteja funcionando no Xbox 360.

## Visão do projeto

- Analisar jogos de diferentes gerações do PlayStation.
- Entender suas arquiteturas e instruções.
- Recompilar o código dos jogos.
- Adaptar o funcionamento para o hardware do Xbox 360.
- Gerar versões executáveis no console, quando a compatibilidade permitir.

É como construir uma ponte entre plataformas que foram projetadas para funcionar de maneiras completamente diferentes.

## Aviso

Este repositório contém apenas o código e a documentação do Recomp360. Nenhum jogo, ROM, ISO, BIOS, chave ou arquivo protegido de terceiros deve ser incluído neste repositório. Use apenas cópias de jogos que você possui legalmente.
