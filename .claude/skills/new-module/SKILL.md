---
name: new-module
description: Add a new module to Notchinho (a card in the open notch, plus optional islands, live activity, settings and header accessory). Use when the user asks to create, scaffold or add a module, widget or card to the notch.
---

# Adding a Notchinho module

Read `AGENTS.md` first (hard rules, concurrency, performance, privacy). Then:

## 1. Pin down the module

Before writing code, settle (ask the user only what you can't infer):

- **id**: short, lowercase, kebab-case (`pomodoro`, `github-prs`). It is persisted in
  `disabledModules` and prefixes every settings key, so it can never change after release.
- **name** (shown in Settings) and an SF Symbol **symbol**.
- **Data source**: local API (which framework/permission?) or network (which host? keyless?
  rate limits?). Network hosts must be added to the README privacy table.
- **Card**: `cardWidth` (`.regular` shares a row, `.wide` takes 2/3 of a shared row, `.full` takes
  the row) and `cardHeight` (default 56; 44 for a single compact line). Keep it small.
- Optional: islands (events), a live activity (ongoing state next to the closed notch),
  settings, a header accessory (tiny icons in the header row, no extra height).

## 2. Create the files

Copy `.claude/skills/new-module/Template.swift` to
`Notchinho/Modules/<Name>/<Name>Module.swift` and rename `TemplateModule`, `TemplateSettings`,
`TemplateCard`, `TemplateSettingsView`, the id and the key prefix. Delete what the module
doesn't need (settings, islands, polling). Rules that the template already follows:

- The class is `@MainActor @Observable final class … : NotchModule`; state the card reads is a
  stored property (observed), helpers are `@ObservationIgnored`.
- Everything `start(context:)` creates, `stop()` tears down (cancel tasks, remove observers,
  dismiss islands it owns, clear its live activity). Modules are toggled at runtime.
- Poll in minutes, through `RefreshScheduler` (never a `while { sleep }` loop): the refresh
  returns a `RefreshOutcome` — `.success`, `.failure` (transient: retried in seconds, backing
  off up to the interval), `.retryAfter(seconds)` (a slow fallback, e.g. `interval` for
  "nothing to look up yet", like no city chosen), `.rateLimited(seconds)` (the server said
  when: 429) or `.paused` (only when trying again costs something, like a Keychain prompt). A
  click calls `refreshNow()`. The scheduler waits for the network, skips runs while nobody is
  at the Mac and catches up when they're back; forward `presenceChanged(isAway:)` to it.
- Network: `URLRequest` with a timeout and `User-Agent: Notchinho (macOS)`; on failure keep the
  last value and log with `notchLog.notice`.
- Never log personal data as `.public`; use `privacy: .private(mask: .hash)`.
- The card uses `.moduleCardStyle(height: module.cardHeight)` and stays legible at ~180 pt wide.
- Settings keys: `"<id>.<name>"`, registered defaults in `init`, written in `didSet`.
- Islands wait in a queue, and nothing shows while nobody is at the Mac (asleep, displays off,
  locked). Events that are old news after a while get `expiresAt`; events that repeat (a new
  state replacing the last) get a `replaceKey`, so coming back doesn't replay a pile of them.

## 3. Register it

Add an instance to `ModuleRegistry.modules` in `Notchinho/Modules/NotchModule.swift`. The order
of that array is the card order in the panel.

## 4. Permissions (only if needed)

Add the usage description under `targets.Notchinho.info.properties` and the entitlement under
`targets.Notchinho.entitlements.properties` in `project.yml` (never edit the generated
Info.plist/.entitlements). Request access lazily from `start`, and handle "denied" with a card
state that explains how to enable it. Run `make project` afterwards.

## 5. README demo (recommended)

Add a `#if DEBUG` `applyDemo(...)` extension that sets fake state, then call it and add the id to
`registry.demoActivate([...])` in `Notchinho/Debug/DemoRenderer.swift`. `make demo` regenerates
`docs/images/`.

## 6. Document

- README: a row in the modules table (and the privacy table for network hosts/permissions).
- CHANGELOG: an "Adicionado" entry under the unreleased section.

## 7. Verify

1. `make build`: zero errors, zero warnings (Swift 6 strict concurrency).
2. `make run`: hover the notch; the card shows, Settings → Modules lists it, toggling it off and
   on works with no leftovers (islands, ears, CPU).
3. Check idle CPU stays low (Activity Monitor, or `top -pid $(pgrep -x Notchinho)`).
4. `make demo` if you added demo state.
