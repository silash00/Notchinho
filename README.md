<p align="center">
  <img src="docs/logo.png" width="160" alt="Ícone do Notchinho">
</p>

<h1 align="center">Notchinho</h1>

<p align="center">
  O notch do seu Mac, finalmente útil: música, uso do Claude Code, agenda, clima, bateria e mais, a um passo do cursor.<br>
  <b>Leve, rápido e fácil de configurar.</b>
</p>

<p align="center">
  <a href="https://github.com/silash00/Notchinho/actions/workflows/ci.yml"><img src="https://github.com/silash00/Notchinho/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-black?logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Swift-6-orange?logo=swift" alt="Swift 6">
  <img src="https://img.shields.io/badge/SwiftUI-AppKit-blue" alt="SwiftUI + AppKit">
  <a href="LICENSE"><img src="https://img.shields.io/badge/licen%C3%A7a-MIT-green" alt="Licença MIT"></a>
</p>

<p align="center">
  <img src="docs/images/hero.png" alt="Painel do Notchinho aberto com música, bateria, uso do Claude Code, agenda, clima e cotações">
</p>

---

## O que é

O Notchinho fica na barra de menu e usa o espaço em volta do notch da câmera:

- **Passe o mouse no notch** e ele se expande em um painel com cards: o que está tocando, uso do Claude Code, próximo evento, clima, bateria, cotações e mais.
- **Ilhas** surgem do notch para avisos rápidos: música nova, reunião começando, AirPods conectados, um agente do Claude Code pedindo aprovação. Elas fecham sozinhas e pausam enquanto o mouse está em cima.
- **"Orelhas"** ao lado do notch mostram atividades em andamento: a capa do álbum enquanto a música toca, ou um agente do Claude Code trabalhando.

Em Macs sem notch, o app desenha um notch virtual no topo da tela. Em Macs com notch, ele fica só na tela do notch: com a tampa fechada ou a tela espelhada (numa TV, por exemplo), ele some até o notch voltar.

**Ilhas:** avisos que surgem do notch e fecham sozinhos.

<p align="center">
  <img src="docs/images/islands.png" alt="Ilhas: aprovação do Claude Code, música nova, reunião com Join, AirPods, tarefa concluída, limite de uso e uma pergunta do Claude com as opções em botões">
</p>

**Orelhas:** o que está acontecendo agora, ao lado do notch fechado (música tocando, agente trabalhando, agente esperando você).

<p align="center">
  <img src="docs/images/live-activities.png" width="720" alt="Orelhas ao lado do notch: música, Claude trabalhando e Claude esperando aprovação">
</p>

### Por que o Notchinho

- **Leve:** o download tem cerca de 2 MB (uns 6 MB instalado, com Apple Silicon e Intel), ocupa em torno de 70 MB de memória e fica perto de 0% de CPU em repouso. As animações usam os efeitos nativos dos SF Symbols, que o próprio sistema anima.
- **Rápido:** abre com o hover em menos de 0,2 s (ajustável), e as ilhas aparecem na hora.
- **Fácil de configurar:** funciona assim que abre. Cada permissão é pedida só quando o módulo precisa dela, e o próprio notch oferece conectar o Claude Code, sem precisar procurar nas configurações.

## Módulos

Cada módulo pode ser ligado ou desligado em **Settings → Modules**.

| Módulo | O que faz |
|---|---|
| **Apps** | Seus apps favoritos em ícones pequenos no cabeçalho do painel: clique para abrir ou trazer para frente. Você escolhe quais (botão **+** ou Settings) |
| **Now Playing** | Capa, título, barra de progresso (clique ou arraste para pular) e controles (anterior, tocar/pausar, próxima) de qualquer player: Music, Spotify, navegadores… Ilha ao trocar de faixa e capa ao lado do notch enquanto toca |
| **Claude Code** | % usado da sessão de 5 h e da semana (como o `/usage`), tokens do dia e dos últimos 30 dias. Mostra o que cada sessão e seus subagentes estão fazendo, avisa quando uma tarefa termina ou quando o Claude espera você, permite **aprovar permissões e responder às perguntas do Claude direto no notch**, e um clique leva ao terminal da sessão |
| **Calendar** | Próximo evento com botão **Join** para Meet, Zoom, Teams, Webex e FaceTime. Ilha minutos antes de cada reunião |
| **Weather** | Condição atual, temperatura, mínima e máxima e chance de chuva, para a sua localização ou uma cidade escolhida |
| **AirPods** | Bateria de cada fone e do estojo, ilha ao conectar, aviso de bateria baixa e ilha com **Connect** ao abrir o estojo perto do Mac |
| **Battery** | Porcentagem e tempo restante. Ilhas ao conectar o carregador, na carga completa e com bateria baixa |
| **Markets** | Bitcoin em R$ e US$ e dólar em R$, com a variação do dia (▲ verde, ▼ vermelho) |

## Requisitos

- macOS 14 (Sonoma) ou mais novo
- Para compilar: Xcode 26 ou mais novo e [Homebrew](https://brew.sh) para instalar as ferramentas de build:

```sh
brew install xcodegen cmake
```

## Instalação

### Baixar o app pronto

Baixe o `Notchinho-<versão>.zip` da [página de releases](https://github.com/silash00/Notchinho/releases/latest), descompacte e mova o `Notchinho.app` para `/Applications`.

O app é assinado localmente (ad-hoc), sem notarização da Apple, então o macOS bloqueia a primeira abertura. Para liberar, tente abrir uma vez e depois vá em **Ajustes do Sistema → Privacidade e Segurança → Abrir Mesmo Assim**. Outra opção é rodar no Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/Notchinho.app
```

### Compilar do código-fonte

```sh
git clone https://github.com/silash00/Notchinho.git
cd Notchinho
make install
```

O `make install` faz quatro coisas:
1. Compila o adaptador de mídia (`make vendor`, na primeira vez).
2. Gera o projeto do Xcode a partir do `project.yml`.
3. Compila a versão Release.
4. Instala em `/Applications/Notchinho.app` e abre o app.

Outros comandos úteis:

| Comando | O que faz |
|---|---|
| `make run` | Compila e abre a versão de debug, sem instalar |
| `make build` | Só compila a versão de debug |
| `make project` | Só gera o `Notchinho.xcodeproj`, para abrir no Xcode |
| `make vendor` | Recompila o adaptador de mídia |
| `make clean` | Apaga o build e o projeto gerado |
| `make demo` | Gera de novo as imagens do README |

## Configuração

### 1. Assinatura (recomendado)

Sem configurar nada, o app é assinado localmente (ad-hoc) e funciona normalmente. A desvantagem é que o macOS trata cada compilação como um app novo e **pede as permissões de novo a cada instalação**.

Para uma assinatura estável, com qualquer conta da Apple (a gratuita serve):

1. No Xcode, vá em **Settings → Accounts**, entre com a sua conta e, em **Manage Certificates…**, crie um certificado **Apple Development**.
2. Copie o exemplo e coloque o seu Team ID:

   ```sh
   cp Config/Local.xcconfig.example Config/Local.xcconfig
   ```

   ```
   CODE_SIGN_IDENTITY = Apple Development
   DEVELOPMENT_TEAM = SEU_TEAM_ID
   ```

   O `Config/Local.xcconfig` fica fora do Git. Se o seu time não puder usar o bundle ID `com.silash00.Notchinho`, defina outro ali (`PRODUCT_BUNDLE_IDENTIFIER`); para o macOS será um app diferente, com configurações e permissões próprias.

3. Rode `make install` de novo.

> Se o `security find-identity -v -p codesigning` não listar o certificado, instale o intermediário [Apple WWDR G3](https://www.apple.com/certificateauthority/) no Keychain.

### 2. Iniciar com o macOS

Abra **Settings…** pelo ícone do Notchinho na barra de menu (ou ⌘,) e ligue **Launch at login**. Use a cópia instalada em `/Applications`.

### 3. Permissões

O macOS pede cada permissão uma vez, quando o módulo correspondente começa a funcionar:

| Permissão | Módulo | Para quê |
|---|---|---|
| Calendários | Calendar | Ler os próximos eventos |
| Localização | Weather | Clima do local atual. Dá para usar uma cidade fixa no lugar |
| Bluetooth | AirPods | Bateria dos fones e detecção do estojo aberto |

O módulo Claude Code também lê o login do Claude Code (item "Claude Code-credentials" do Keychain) para consultar os limites do plano. A leitura é feita com o comando `security`, o mesmo que o próprio Claude Code usa e que o item normalmente já autoriza, então o macOS não pede senha. Se o item não autorizar o `security`, o macOS pergunta; se você negar, o app para de tentar até você clicar no card. A troca: o macOS não pede uma autorização específica para o Notchinho; a proteção do item é a que o Claude Code definiu ao gravá-lo. Nada é gravado no Keychain, e o token fica só em memória, até expirar, desligar o módulo ou desligar **Show plan limits**.

### 4. Claude Code

Em **Settings → Modules → Claude Code**:

- **Show plan limits:** mostra o % da sessão e da semana. Usa o login do Claude Code (só leitura, via `security`) e consulta `api.anthropic.com`. Desligado, o app não toca no Keychain.
- **Connect to Claude Code:** instala hooks no `~/.claude/settings.json`, com backup em `settings.json.before-notchinho`, para mostrar a atividade dos agentes e permitir aprovar permissões pelo notch. Seus outros hooks não são alterados (o arquivo é regravado em JSON formatado, com as chaves em ordem alfabética; links simbólicos são preservados). Na primeira vez que o Notchinho abre com o Claude Code instalado, ele oferece essa conexão numa ilha, com o botão **Connect**. Abra uma sessão nova do Claude Code depois de conectar.

Os hooks chamam `~/Library/Application Support/Notchinho/claude-hook.sh`, que repassa os eventos ao app por um socket local, acessível só pelo seu usuário. Se o Notchinho estiver fechado, o Claude Code segue normalmente. Uma aprovação não respondida em 5 minutos volta a ser perguntada no terminal, e a ilha some se você responder ou cancelar por lá.

A ilha de aprovação mostra exatamente o que será liberado: o comando real (Bash), o caminho do arquivo, a URL ou a busca. Ferramentas cujo conteúdo não dá para resumir com segurança (MCP, por exemplo) e comandos longos demais para caber na ilha continuam sendo perguntados no terminal.

Quando o Claude faz uma pergunta de escolha única com até 4 opções curtas, ela aparece numa ilha com uma opção por botão; **Terminal** devolve a pergunta para o terminal (para escrever outra resposta) e o traz para a frente. Perguntas com várias partes ou de múltipla escolha vão direto para o terminal.

Outras opções da seção:

- **Stay quiet while the session's terminal is in front** (ligado por padrão): se você já está olhando o terminal daquela sessão, o Notchinho não mostra ilhas nem toca sons, e aprovações e perguntas ficam no próprio terminal.
- **Play sounds** (desligado por padrão): sons do sistema quando uma tarefa termina ou o Claude precisa de você.
- Clique numa sessão no card, ou na ilha de "terminou"/"esperando", para trazer o terminal dela para a frente (Terminal, iTerm2, Ghostty, Warp, VS Code, Cursor…). Sessões dentro do tmux não são reconhecidas.

## Uso

- **Abrir o painel:** passe o mouse no notch ou use **Toggle Notch** (⌘O) no menu.
- **Fechar:** tire o mouse do painel ou clique fora dele.
- **Configurações:** **Settings…** no menu (⌘,), com as abas **General** (tempo para abrir, duração das ilhas, telas) e **Modules**.
- **Atualizar um card:** clique em Clima, Markets ou no uso do Claude para atualizar na hora.

## Privacidade

Tudo roda localmente. Só estes pedidos saem do Mac:

| Destino | Quando | O que é enviado |
|---|---|---|
| `api.anthropic.com` | Limites do plano, a cada 5 min | O token de login do Claude Code |
| `economia.awesomeapi.com.br` | Markets, a cada 5 min | Nada além da consulta das cotações |
| `api.open-meteo.com` | Weather, a cada 30 min | Coordenadas aproximadas (~1 km) |
| `geocoding-api.open-meteo.com` | Weather, quando você digita uma cidade | O nome da cidade |
| Apple (MapKit / CLGeocoder) | Weather | Coordenadas, para obter o nome da cidade |

Os tokens do dia e dos últimos 30 dias vêm dos registros locais do Claude Code (`~/.claude/projects`). Os logs do app (`log stream`) mascaram títulos, nomes, projetos e comandos. O módulo AirPods só escuta sinais Bluetooth, sem transmitir nada.

## Como funciona

| Pasta | Conteúdo |
|---|---|
| `Notchinho/App/` | Ponto de entrada, menu da barra e ciclo de vida |
| `Notchinho/Notch/` | A janela sobre o notch, a medição do notch físico, o hover e o gerenciador de telas |
| `Notchinho/Islands/` | Ilhas e a fila com prioridade |
| `Notchinho/Modules/` | Um diretório por módulo, cada um seguindo o protocolo `NotchModule` |
| `Notchinho/Settings/` | Preferências, janela de configurações e iniciar com o macOS |
| `Notchinho/Views/` | Forma do notch, ilhas e o painel aberto |
| `Notchinho/Debug/` | Só na versão de debug: `--demo`, `--snapshot` e comandos de teste |
| `Config/` | Assinatura e bundle ID (`Local.xcconfig` opcional, fora do Git) |
| `Scripts/` | Build do adaptador de mídia |

O `project.yml` é a fonte da verdade: o `Notchinho.xcodeproj`, o `Info.plist` e o arquivo de entitlements são gerados pelo XcodeGen.

### Criando um módulo

1. Crie uma classe `@MainActor @Observable` que siga `NotchModule`, com `start(context:)` e `stop()`.
2. Para mostrar algo no painel, implemente `makeCard()` com o estilo `moduleCardStyle()`; `cardWidth` e `cardHeight` definem o espaço do card.
3. Para avisar o usuário, use `context.showIsland(_:)`. Para mostrar algo ao lado do notch, use `context.showLiveActivity(_:_:)`.
4. Se o módulo tiver opções, implemente `makeSettings()`, com as chaves prefixadas pelo `id` do módulo. O `id` é salvo nas preferências e não pode mudar depois.
5. Adicione o módulo à lista em `ModuleRegistry.modules`.

O passo a passo completo, com um template pronto, está em [`.claude/skills/new-module`](.claude/skills/new-module/SKILL.md).

### Desenvolvendo com IA

O repositório vem preparado para agentes de código:

- [`AGENTS.md`](AGENTS.md): arquitetura, comandos, regras que não podem ser quebradas e como validar uma mudança. É lido pelo Codex, Cursor, Copilot, Gemini e outros.
- [`CLAUDE.md`](CLAUDE.md): importa o `AGENTS.md` para o Claude Code.
- Skill `new-module`: no Claude Code, peça algo como *"cria um módulo que mostra meus PRs abertos no GitHub"* e ele segue o roteiro e o template do projeto.

### Imagens do README

As imagens em `docs/images/` são geradas pela própria interface do app, com dados fictícios (nenhum evento, sessão ou uso real):

```sh
make demo
```

## Contribuindo

Veja o [CONTRIBUTING.md](CONTRIBUTING.md). Mudanças estão no [CHANGELOG.md](CHANGELOG.md). Falhas de segurança: siga o [SECURITY.md](SECURITY.md), não abra uma issue pública.

## Créditos

- [mediaremote-adapter](https://github.com/ungive/mediaremote-adapter) (BSD-3-Clause): dá acesso ao "Tocando agora" do sistema. Desde o macOS 15.4, a Apple bloqueia o MediaRemote para apps de terceiros.
- [AwesomeAPI](https://docs.awesomeapi.com.br/api-de-moedas): cotações.
- [Open-Meteo](https://open-meteo.com): previsão do tempo e busca de cidades.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): geração do projeto do Xcode.

> O endpoint de uso do plano do Claude e o formato do sinal Bluetooth dos AirPods não são documentados oficialmente e podem mudar em versões futuras.

## Licença

[MIT](LICENSE). O mediaremote-adapter, baixado e compilado durante o build, tem licença própria (BSD-3-Clause).
