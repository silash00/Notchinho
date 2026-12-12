# Changelog

Formato baseado em [Keep a Changelog](https://keepachangelog.com/pt-BR/1.1.0/).

## [Não lançado]

### Adicionado

- Claude Code: responder às perguntas do Claude (`AskUserQuestion`) com botões numa ilha.
- Claude Code: clique numa sessão do card, ou na ilha de "terminou"/"esperando", para trazer o terminal dela para a frente.
- Claude Code: modo silencioso, ligado por padrão, que não mostra ilhas nem toca sons quando o terminal da sessão já está na frente; aprovações e perguntas ficam no terminal.
- Claude Code: sons opcionais quando uma tarefa termina ou o Claude precisa de você.
- Claude Code: subagentes em andamento ao lado de cada sessão e tokens por dia dos últimos 30 dias no card.
- Ilhas com mais de dois botões mostram os botões numa linha própria.

### Alterado

- Os hooks já instalados são atualizados sozinhos ao abrir o app: entra um hook de `PreToolUse` só para `AskUserQuestion`, e aprovação e pergunta mostram "Waiting for … in the notch…" no Claude Code enquanto esperam. Versões anteriores do app continuam funcionando com os hooks novos.
- Um pedido de permissão de um subagente não é mais cancelado pela atividade de outro agente da mesma sessão.

## [0.1.0] - 2026-12-12

Primeira versão pública.

### Adicionado

- Painel ao passar o mouse no notch, ilhas com fila e prioridade, e "orelhas" para atividades em andamento.
- Módulos: Apps, Now Playing, Claude Code (uso do plano, atividade dos agentes e aprovação de permissões), Calendar, Weather, AirPods, Battery e Markets.
- Configurações por módulo, iniciar com o macOS e oferta de conexão com o Claude Code na primeira execução.
- `make install`, `make demo` e CI no GitHub Actions.
- `AGENTS.md`, `CLAUDE.md` e a skill `new-module` (com template) para desenvolver com agentes de IA.

[Não lançado]: https://github.com/silash00/Notchinho/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/silash00/Notchinho/releases/tag/v0.1.0
