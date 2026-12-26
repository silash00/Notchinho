# Changelog

Formato baseado em [Keep a Changelog](https://keepachangelog.com/pt-BR/1.1.0/).

## [Não lançado]

## [0.2.4] - 2026-12-26

### Corrigido

- Tempo, Mercados e os limites do plano do Claude ficavam desatualizados depois de ligar o Mac ou de acordá-lo: a primeira tentativa acontecia antes de a rede voltar, falhava, e a próxima só vinha depois de 5 min (30 min no Tempo). Agora eles atualizam assim que a rede volta, tentam de novo em segundos depois de uma falha (15 s, 30 s, 1 min, 2 min…, espaçando até o intervalo normal se a falha continuar) e não fazem requisições com o Mac dormindo, a tela apagada ou a sessão bloqueada.
- Claude Code: com o login expirado (Claude Code parado há um tempo) ou ausente, o card de limites ficava parado até um clique. Agora ele atualiza sozinho quando o Claude Code termina um turno (pelos hooks), que é quando o Claude Code renova o login, ou a cada 30 min.

## [0.2.3] - 2026-12-21

### Corrigido

- Claude Code: o macOS pedia a senha do Keychain a cada ~8 h. Ao renovar o login, o Claude Code regrava o item "Claude Code-credentials" e isso apagava o **Always Allow** dado ao Notchinho. Agora o login é lido com o comando `security`, o mesmo que o Claude Code usa e que o item já autoriza, então normalmente não há mais pedido de senha (nem depois de atualizar o Notchinho). O token fica em memória até expirar (ou até desligar o módulo ou **Show plan limits**), em vez de o Keychain ser lido a cada 5 min; um clique no card lê o login de novo. Continua sendo só leitura.

## [0.2.2] - 2026-12-19

### Corrigido

- Espelhando a tela (numa TV, por exemplo), o notch aparecia também na imagem espelhada. Agora ele some enquanto a tela estiver espelhada e volta quando o espelhamento termina.
- Num Mac com notch e a tampa fechada, não aparece mais um notch virtual no monitor externo.
- **Show on all displays** agora se chama **Also show on external displays** e vem desligado: o notch fica só na tela que tem o notch. Quem ligou a opção em Settings continua com ela ligada (nunca numa tela espelhada).
- Sem notch visível (tampa fechada ou tela espelhada), as aprovações e perguntas do Claude Code são feitas no terminal, em vez de esperar uma resposta que ninguém vê, e as ilhas esperam o notch voltar.

## [0.2.1] - 2026-12-16

### Corrigido

- Ilhas não aparecem mais para ninguém: com o Mac dormindo, a tela apagada ou a sessão bloqueada, elas esperam você voltar, e as que perderam o sentido nesse tempo são descartadas.
  - Bateria: carregando com a tampa fechada, o macOS alterna entre carregador e bateria a cada despertar em segundo plano, e ao desbloquear apareciam várias ilhas de carga seguidas (64%, 68%…). Agora fica só a mais recente, e só se tiver menos de 1 minuto; "Fully charged" também vale por 1 minuto. O aviso de bateria fraca espera o tempo que for preciso.
  - Calendar: o aviso de reunião disparado com o Mac bloqueado não se perde mais; ele aparece quando você volta, se a reunião ainda não começou.
  - Claude Code: ao voltar, aparece só o estado mais recente de cada projeto (terminou, esperando ou parou), não uma ilha por turno. Os sons não tocam enquanto ninguém está no Mac.
  - Now Playing e AirPods: ilhas de troca de faixa, conexão e estojo aberto que esperaram demais na fila são descartadas.

## [0.2.0] - 2026-12-13

### Adicionado

- Now Playing: clique ou arraste a barra de progresso para pular para outro ponto da música.
- Testes automatizados (`make test`, também no CI): leitura dos eventos do Claude Code e resumos de aprovação, instalação dos hooks no `settings.json`, contagem de tokens, fila de ilhas, o socket com o script de hook real e as respostas a aprovações e perguntas.

### Corrigido

- Now Playing: a ilha de troca de faixa espera até 1 s pela capa do álbum antes de aparecer, em vez de mostrar a cor rosa genérica quando o player (Spotify, por exemplo) manda a capa um instante depois.
- Claude Code: com o `settings.json` como link simbólico (dotfiles), o backup `settings.json.before-notchinho` era só outro link para o mesmo arquivo e mostrava as configurações já alteradas; agora é uma cópia do original.
- Claude Code: perguntas (`AskUserQuestion`) com caracteres invisíveis ou de controle no texto ou nas opções são feitas no terminal, como já acontecia com as aprovações.
- Claude Code: conectar com um `settings.json` em formato inesperado não deixa mais o script nem o backup para trás.
- Rodando os testes, o app não inicia o notch nem os comandos de debug e não mostra um segundo ícone na barra de menus.

## [0.1.1] - 2026-12-13

### Adicionado

- Claude Code: responder às perguntas do Claude (`AskUserQuestion`) com botões numa ilha.
- Claude Code: clique numa sessão do card, ou na ilha de "terminou"/"esperando", para trazer o terminal dela para a frente.
- Claude Code: modo silencioso, ligado por padrão, que não mostra ilhas nem toca sons quando o terminal da sessão já está na frente; aprovações e perguntas ficam no terminal.
- Claude Code: sons opcionais quando uma tarefa termina ou o Claude precisa de você.
- Claude Code: subagentes em andamento ao lado de cada sessão e tokens por dia dos últimos 30 dias no card.
- Ilhas com mais de dois botões mostram os botões numa linha própria.
- Botão "Open Login Items" em Settings quando o macOS pede aprovação para iniciar com o sistema.
- Rótulos de acessibilidade nos botões de ícone; "Reduzir movimento" desliga as animações do notch.
- Fluxo de release no GitHub Actions (tag `v*`), `SECURITY.md`, Dependabot para as actions e CI que falha com avisos.

### Corrigido

- O adaptador de mídia da v0.1.0 exigia o macOS da máquina de build (27.2); agora é compilado para o macOS 14, como o app. Sem isso o Now Playing provavelmente não funcionava em versões anteriores do macOS.
- Builds Release não levam mais o entitlement `get-task-allow` (outros processos podiam se anexar ao app).
- Aprovações no notch: o texto não é mais cortado no meio (o projeto foi para o título e o texto encolhe para caber), comandos com caracteres invisíveis ou de controle e Bash com parâmetros extras são perguntados no terminal, e os botões só respondem 0,6 s depois de aparecer, para um clique duplo não aprovar o pedido seguinte.
- Uma segunda cópia do app aberta não toma mais o socket da primeira.
- Ao trazer o terminal da sessão para a frente (modo silencioso), aprovações e perguntas pendentes voltam para o terminal em vez de bloqueá-lo.
- Negar o acesso ao Keychain não gera mais um pedido novo a cada 5 minutos.
- Ilhas de prioridade alta (aprovações, perguntas) passam na frente das outras; a música não enfileira mais ilhas de faixas antigas.
- Em Macs sem notch, as ilhas ficam sempre na mesma tela, e acordar o Mac não fecha mais o painel aberto.
- O painel fecha de forma confiável 300 ms depois que o mouse sai, e não abre sozinho quando uma ilha some sob o ponteiro.
- O brilho das ilhas que esperam resposta para de pulsar depois de alguns segundos.
- Calendário: reuniões canceladas somem, eventos de dia inteiro não geram aviso, o link de Join só aceita https e apps de chamada conhecidos, e a permissão concedida depois passa a valer sem reabrir o app.
- Bateria: com o carregador conectado sem carregar, a ilha diz "Plugged in".
- Clima: trocar de cidade não mostra mais o clima da anterior, e erros de rede não aparecem como "City not found".
- Apps: clicar num app aberto sem janelas abre uma janela, como no Dock.

### Desempenho

- Menos trabalho na thread principal e menos acordadas em repouso: eventos dos hooks, música (capa reduzida), Calendário e Bluetooth são processados fora dela; o uso local do Claude lê só o que foi acrescentado aos registros; o scan dos AirPods só roda quando nenhum fone pareado está conectado; o servidor de hooks só usa timer enquanto há conexões.

### Alterado

- Os hooks já instalados são atualizados sozinhos ao abrir o app: entra um hook de `PreToolUse` só para `AskUserQuestion`, e aprovação e pergunta mostram "Waiting for … in the notch…" no Claude Code enquanto esperam. Versões anteriores do app continuam funcionando com os hooks novos.
- Um pedido de permissão de um subagente não é mais cancelado pela atividade de outro agente da mesma sessão.
- Os hooks esperando resposta ganham `timeout` explícito, e o caminho do script passa a ir entre aspas simples (reinstalado sozinho ao abrir o app).
- AirPods: bateria atualizada a cada 60 s, só com o fone conectado.

## [0.1.0] - 2026-12-12

Primeira versão pública.

### Adicionado

- Painel ao passar o mouse no notch, ilhas com fila e prioridade, e "orelhas" para atividades em andamento.
- Módulos: Apps, Now Playing, Claude Code (uso do plano, atividade dos agentes e aprovação de permissões), Calendar, Weather, AirPods, Battery e Markets.
- Configurações por módulo, iniciar com o macOS e oferta de conexão com o Claude Code na primeira execução.
- `make install`, `make demo` e CI no GitHub Actions.
- `AGENTS.md`, `CLAUDE.md` e a skill `new-module` (com template) para desenvolver com agentes de IA.

[Não lançado]: https://github.com/silash00/Notchinho/compare/v0.2.4...HEAD
[0.2.4]: https://github.com/silash00/Notchinho/compare/v0.2.3...v0.2.4
[0.2.3]: https://github.com/silash00/Notchinho/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/silash00/Notchinho/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/silash00/Notchinho/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/silash00/Notchinho/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/silash00/Notchinho/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/silash00/Notchinho/releases/tag/v0.1.0
