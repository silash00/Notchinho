# AGENTS.md

Guide for AI coding agents (Claude Code, Codex, Cursor, Copilot, Gemini…) working on Notchinho.
Humans: see [CONTRIBUTING.md](CONTRIBUTING.md). Repository docs are in Portuguese; code, comments
and UI strings are in English.

## What this is

Notchinho is a macOS menu-bar app (`LSUIElement`) that turns the MacBook notch into a small
panel: hover to open a grid of module cards, short "islands" drop down for events, and "ears"
beside the closed notch show live activities (music, Claude Code working).

Principles, in priority order: **lightweight, fast, easy to configure**. Idle CPU is ~0.2%;
keep it that way.

## Commands

```sh
brew install xcodegen cmake   # once
make run        # build Debug and open it
make build      # Debug build only — must finish with zero errors and zero warnings
make test       # unit + integration tests (Swift Testing, NotchinhoTests/), also run by CI
make project    # (re)generate Notchinho.xcodeproj from project.yml (+ build the media adapter)
make vendor     # rebuild the media adapter (e.g. after changing the deployment target)
make install    # Release build copied to /Applications
make demo       # regenerate README images in docs/images (fake data)
make clean      # delete build output and the generated Xcode project
```

Releases are built by `.github/workflows/release.yml` when a `v*` tag is pushed; see
"Publicando uma versão" in CONTRIBUTING.md.

Tests live in `NotchinhoTests/` (Swift Testing, hosted in the app, which skips its normal
startup and menu-bar icon under tests). They cover hook-event parsing and approval summaries,
the settings.json installer, the transcript scanner, the island queue, the refresh scheduler
(fake network and clock) and Weather's outcome with no city, the socket server with the real
hook script, reading the Claude Code login (fake `security`), presence, the display layout, the
battery islands, and `ClaudeUsageModule`'s approvals/questions and plan refresh outcomes (fake
server, notch and plan fetcher, never `start(context:)`). Anything touching Claude Code paths
uses the `.temporaryHome` trait (the installer refuses the real home under tests); settings use a
`UserDefaults` suite in that folder, never the app's own defaults. Add a test with every change
to those areas; UI and hardware (Bluetooth, EventKit, media) are still verified by running the
app (below).

## Layout

```
project.yml              XcodeGen spec — the source of truth. Notchinho.xcodeproj, Info.plist
                         and the .entitlements file are GENERATED: never edit them by hand.
                         Info.plist and .entitlements are committed: after changing project.yml,
                         run `make project` and commit them with it.
Config/                  Signing.xcconfig (ad-hoc by default, bundle ID) + optional Local.xcconfig
                         (gitignored, personal Team ID — never commit it)
Notchinho/
  App/                   entry point, menu-bar menu, AppDelegate
  Notch/                 NSPanel per display, geometry (NSScreen+Notch), view model, NotchManager,
                         DisplayLayout (which displays get the notch: never mirrored ones),
                         PresenceMonitor (asleep / displays off / locked)
  Islands/               Island model and the priority queue (held while nobody is at the Mac)
  Modules/NotchModule.swift   protocol, ModuleContext, ModuleRegistry (module list + order)
  Modules/<Name>/        one folder per module
  Views/                 NotchView (shape, ears, islands), HomeView (open panel, card style)
  Settings/              AppSettings, launch at login, Settings window
  Debug/                 DEBUG-only: --snapshot, --demo, debug notifications
Scripts/                 mediaremote-adapter build (pinned commit, app's deployment target)
Vendor/                  built by `make vendor` (gitignored)
```

## Architecture in one paragraph

`NotchManager` builds one `NotchWindowController` per display and starts `ModuleRegistry`.
Each module conforms to `NotchModule` (`@MainActor`), receives a `ModuleContext` in
`start(context:)` and uses it to show islands (`showIsland`/`dismissIsland`) and live activities
(`showLiveActivity(_, priority)`/`clearLiveActivity`). The open panel lays out `makeCard()` views
in rows (`cardWidth` `.regular`/`.wide`/`.full`, `cardHeight`); the window height comes from
`NotchViewModel.openSize`. `makeHeaderAccessory()` puts a tiny view in the header row (used by
Apps). `makeSettings()` adds a section in Settings → Modules. Network modules (Weather, Markets,
Claude plan limits) poll through `RefreshScheduler` (`Modules/RefreshScheduler.swift`): the
refresh returns a `RefreshOutcome` (success, failure, retry after, rate limited, paused) and the
scheduler handles the interval, the retry backoff, the network (`NetworkMonitor`) and presence
(`presenceChanged(isAway:)`, forwarded by `ModuleRegistry`) — never a `while { sleep }` loop.

## Hard rules (do not break existing installs)

Users upgrade in place. These are persisted or external contracts — changing any of them
requires an explicit migration and a CHANGELOG entry:

- **Bundle ID** `com.silash00.Notchinho` (in `Config/Signing.xcconfig`): settings domain,
  TCC permissions, launch-at-login.
- **Module ids** (`apps`, `media`, `battery`, `claude-usage`, `calendar`, `weather`, `airpods`,
  `markets`): stored in `disabledModules`.
- **UserDefaults keys**: `openDelay`, `islandDuration`, `showOnAllDisplays`, `disabledModules`,
  `didShowWelcome`, `macHasNotch`, and every module key, which is prefixed with the module name
  (`battery.lowThreshold`, `weather.city`, `apps.favorites`, `claude.*`…).
- **Paths**: `~/Library/Application Support/Notchinho/` (`claude-hook.sh`, `claude.sock`).
- **Claude Code hook protocol**: the script sends `EVENT <name> <base64 JSON>\n` over the Unix
  socket; for `PermissionRequest` and `AskUserQuestion` (a `PreToolUse` hook matching only that
  tool) the app replies with the hook output JSON or nothing. Installed hooks in
  `~/.claude/settings.json` are identified by the `Notchinho/claude-hook.sh` marker;
  `ClaudeHookInstaller.upgradeIfNeeded()` refreshes them for users who already connected, so
  changes to the script or hook list must stay compatible with older app versions.

## Code rules

- **Swift 6, strict concurrency.** UI and modules are `@MainActor`. Callbacks from other queues
  (IOBluetooth, sockets, Process) hop with `DispatchQueue.main.async { MainActor.assumeIsolated { … } }`.
  Use `MainActor.assumeIsolated` only where the code is provably on the main thread.
- **Lifecycle:** whatever `start(context:)` creates, `stop()` tears down — tasks cancelled,
  observers/monitors removed, processes terminated, islands it owns dismissed. Modules can be
  toggled at runtime from Settings.
- **Performance:** no continuously running animations or `TimelineView` at idle; use SF Symbol
  effects (`symbolEffect`). Poll in minutes, not seconds. Disk, Keychain and network work off
  the main actor.
- **Privacy:** no analytics. Network calls only to the services listed in the README privacy
  table (add yours there). Never log personal data as `.public` — titles, names, paths and
  commands use `privacy: .private(mask: .hash)`. Credentials are read-only.
- **Security:** a Claude Code approval must show exactly what is approved (real command/path),
  never an agent-written description. Nothing outside the UI may answer an approval or a
  question.
- **Design:** the notch background is pure black in every state (anything else reveals the
  hardware notch). Keep cards compact; reuse `moduleCardStyle(height:tint:)`. Don't grow the panel
  without a reason.
- Comments explain *why*. Match the surrounding style (`.editorconfig`: 4 spaces, LF).

## Verifying a change

1. `make build` — zero errors and warnings; `make test` — all tests pass.
2. `make run`, hover the notch, check the card and Settings → Modules.
3. Logs: `log stream --style compact --predicate 'subsystem == "com.silash00.Notchinho"'`
   (use `/usr/bin/log` in zsh).
4. Debug builds listen for commands (see `Debug/DebugCommands.swift`), e.g.
   ```sh
   swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(.init("com.silash00.Notchinho.debug"), object: "island", userInfo: nil, deliverImmediately: true)'
   ```
   Commands: `island`, `toggle`, `hover-enter`, `hover-leave`, `settings`, `media-demo`,
   `media-pause`, `media-clear`, `battery:<pct>:<0|1>`, `away` / `back` (pretend the session
   is locked / unlocked).
5. UI changed? `make demo` and look at `docs/images/`.

## Adding a module

Claude Code users: run the `new-module` skill (`.claude/skills/new-module/`). Everyone else:
follow `.claude/skills/new-module/SKILL.md` — it is plain Markdown with a template in
`.claude/skills/new-module/Template.swift`.
