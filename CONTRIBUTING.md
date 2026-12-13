# Contribuindo com o Notchinho

Obrigado pelo interesse! O Notchinho tem três princípios: **leve**, **rápido** e **fácil de configurar**. Toda mudança deve manter os três.

## Ambiente

```sh
brew install xcodegen cmake
make run        # compila (Debug) e abre o app
make project    # gera o Notchinho.xcodeproj para abrir no Xcode
```

O `Notchinho.xcodeproj` é gerado a partir do `project.yml` e não vai para o Git. Edite o `project.yml`, não o projeto. O `Info.plist` e o `Notchinho.entitlements` também são gerados, mas vão para o Git: depois de mudar o `project.yml`, rode `make project` e inclua os dois no commit.

Para uma assinatura estável no seu Mac (evita pedir permissões a cada build), veja **Configuração → Assinatura** no README.

## Antes de abrir um PR

- `make build` sem erros nem avisos (o projeto usa Swift 6 com concorrência estrita).
- `make test` passando. Mudou a leitura dos eventos do Claude Code, o instalador dos hooks, o socket, as aprovações e perguntas do módulo Claude Code, a fila de ilhas ou a contagem de tokens? Inclua um teste em `NotchinhoTests/`.
- Teste no app de verdade (`make run`).
- **Não mude** chaves do `UserDefaults`, caminhos em `~/Library/Application Support/Notchinho` nem o protocolo dos hooks do Claude Code sem uma migração. Quem já usa o app não pode perder configurações.
- Se a interface mudou, gere as imagens do README de novo com `make demo`. Elas usam dados fictícios.

## Performance

- Nada de animações contínuas em repouso. Para indicadores animados, prefira efeitos de SF Symbols (`symbolEffect`), que o sistema anima.
- Polling só com intervalos generosos (minutos) e respeitando limites de APIs.
- Trabalho pesado (disco, Keychain, rede) fora da main thread.

## Criando um módulo

Usa um agente de IA? O [`AGENTS.md`](AGENTS.md) e a skill [`.claude/skills/new-module`](.claude/skills/new-module/SKILL.md) (com template) têm tudo de que ele precisa.

1. Crie `Notchinho/Modules/<Nome>/<Nome>Module.swift` com uma classe `@MainActor @Observable` que siga `NotchModule`. O `id` é salvo nas preferências: escolha bem, ele não pode mudar depois.
2. Implemente `start(context:)` e `stop()`. Tudo o que `start` liga, `stop` desliga (tasks, observers, processos).
3. Card: `makeCard()`, com `cardWidth` e `cardHeight` e o estilo `moduleCardStyle()`.
4. Avisos: `context.showIsland(_:)`. Atividade ao lado do notch: `context.showLiveActivity(_:_:)`.
5. Opções: `makeSettings()`, com preferências em uma classe `@Observable` que grava no `UserDefaults` com o prefixo do módulo (ex.: `weather.city`).
6. Registre em `ModuleRegistry.modules` (`Notchinho/Modules/NotchModule.swift`).
7. Se o módulo pedir permissão, adicione a descrição de uso no `project.yml` e documente no README.
8. Se o módulo acessa a rede, adicione o destino na tabela de privacidade do README.
9. Opcional: uma extensão `#if DEBUG` com `applyDemo(...)` e a chamada no `DemoRenderer`, para aparecer no `make demo`.

## Depurando

- Logs: `/usr/bin/log stream --style compact --predicate 'subsystem == "com.silash00.Notchinho"'`.
- A versão de debug aceita comandos de teste (ilha, hover, mídia, bateria); veja `Notchinho/Debug/DebugCommands.swift`.

## Publicando uma versão

1. No `project.yml`, suba o `MARKETING_VERSION` (ex.: `0.2.0`) e some 1 ao `CURRENT_PROJECT_VERSION`. Rode `make project` e `make build`.
2. No `CHANGELOG.md`, transforme `[Não lançado]` em `[0.2.0] - AAAA-MM-DD`, abra um `[Não lançado]` vazio e atualize os links de comparação no fim do arquivo.
3. Faça o commit na `main` e crie a tag com o mesmo número: `git tag v0.2.0 && git push origin v0.2.0`.
4. O workflow **Release** compila o app a partir da tag (ad-hoc, sem Team ID), confere a versão, o adaptador de mídia e a assinatura, e envia `Notchinho-0.2.0.zip` e o `.sha256` para um rascunho de release.
5. Revise o rascunho no GitHub (notas, destaques, instruções de instalação) e publique.

Se o workflow falhar, corrija na `main`, apague a tag (`git push --delete origin v0.2.0 && git tag -d v0.2.0`) e crie de novo.

## Estilo

- Código, comentários, textos da interface e o `AGENTS.md` em inglês; o resto da documentação em português.
- Siga o `.editorconfig` (4 espaços, LF).
- Comentários explicam o *porquê*, não o *o quê*.
