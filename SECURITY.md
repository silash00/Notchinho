# Segurança

O Notchinho aprova permissões e responde perguntas do Claude Code pelo notch, lê o login do Claude Code no Keychain e edita o `~/.claude/settings.json`. Falhas nessas partes podem deixar algo ser aprovado sem você ver, então levamos relatos a sério.

## Como relatar

**Não abra uma issue pública.** Use o [relato privado de vulnerabilidade do GitHub](https://github.com/silash00/Notchinho/security/advisories/new) (aba **Security → Report a vulnerability**).

Inclua, se puder:

- versão do Notchinho (**Obter Informações** no Finder, ou o nome do zip) e do macOS;
- o que um atacante consegue fazer e o que ele precisa ter (acesso local, um repositório malicioso aberto no Claude Code…);
- passos para reproduzir.

A resposta inicial vem em até 7 dias. A correção sai numa versão nova, com crédito no CHANGELOG se você quiser.

## Escopo

Interessa principalmente:

- aprovar uma permissão ou responder uma pergunta do Claude Code sem um clique seu no notch, ou mostrando algo diferente do que será aprovado;
- o socket local (`~/Library/Application Support/Notchinho/claude.sock`) e o script de hook;
- vazamento do token do Claude Code ou de dados pessoais (logs, rede).

Só a versão mais recente recebe correções.
