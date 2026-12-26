// Template for a new Notchinho module. Copy to Notchinho/Modules/<Name>/<Name>Module.swift,
// rename every "Template"/"template", and delete what the module doesn't need.
// This file lives outside Notchinho/, so it is not compiled.

import SwiftUI

/// One line on what the module shows and where the data comes from.
@MainActor
@Observable
final class TemplateModule: NotchModule {
    /// Persisted (disabledModules, key prefix): never rename after release.
    let id = "template"
    let name = "Template"
    let symbol = "sparkles"
    var cardWidth: CardWidth { .regular }
    var cardHeight: CGFloat { 56 }

    let settings = TemplateSettings()

    /// State read by the card: stored properties are observed by SwiftUI.
    private(set) var value: String?
    private(set) var failed = false

    @ObservationIgnored private var context: ModuleContext?
    /// Runs `refresh()` every `interval`, retries failures in seconds, waits for the network
    /// and skips runs while nobody is at the Mac.
    @ObservationIgnored private var scheduler: RefreshScheduler?
    /// The island this module posted last, so stop() can take it down.
    @ObservationIgnored private var islandID: UUID?
    private static let interval: TimeInterval = 10 * 60 // minutes, not seconds

    func start(context: ModuleContext) {
        self.context = context
        let scheduler = RefreshScheduler(interval: Self.interval) { [weak self] in
            await self?.refresh() ?? .paused
        }
        self.scheduler = scheduler
        scheduler.start(isAway: context.isUserAway())
    }

    /// Undo everything start() did: the user can toggle modules at any time.
    func stop() {
        scheduler?.stop()
        scheduler = nil
        if let islandID { context?.dismissIsland(islandID) }
        islandID = nil
        context?.clearLiveActivity(id)
        context = nil
    }

    func presenceChanged(isAway: Bool) {
        scheduler?.presenceChanged(isAway: isAway)
    }

    /// Card click (or a settings change): runs now, even after `.paused`.
    func refreshNow() {
        scheduler?.refreshNow()
    }

    func makeCard() -> AnyView? { AnyView(TemplateCard(module: self)) }
    func makeSettings() -> AnyView? { AnyView(TemplateSettingsView(settings: settings)) }

    /// Tells the scheduler when to run again.
    private func refresh() async -> RefreshOutcome {
        var request = URLRequest(url: URL(string: "https://example.com/api")!)
        request.timeoutInterval = 15
        request.setValue("Notchinho (macOS)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let newValue = String(decoding: data, as: UTF8.self)
            if settings.notify, let old = value, old != newValue {
                let island = Island(symbol: symbol, tint: .teal, title: "Template changed", subtitle: newValue)
                islandID = island.id
                context?.showIsland(island)
            }
            value = newValue
            failed = false
            return .success
        } catch {
            failed = true // keep showing the last value
            notchLog.notice("template refresh failed: \(error.localizedDescription, privacy: .public)")
            return .failure
        }
    }
}

/// Preferences, persisted with the module id as key prefix.
@MainActor
@Observable
final class TemplateSettings {
    @ObservationIgnored private let defaults = UserDefaults.standard

    var notify: Bool { didSet { defaults.set(notify, forKey: Key.notify) } }

    private enum Key {
        static let notify = "template.notify"
    }

    init() {
        defaults.register(defaults: [Key.notify: true])
        notify = defaults.bool(forKey: Key.notify)
    }
}

private struct TemplateCard: View {
    let module: TemplateModule

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: module.symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.teal)
            VStack(alignment: .leading, spacing: 1) {
                Text(module.value ?? "–")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(module.failed ? "Offline" : module.name)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .moduleCardStyle(height: module.cardHeight)
        .contentShape(Rectangle())
        .onTapGesture(perform: module.refreshNow)
    }
}

private struct TemplateSettingsView: View {
    @Bindable var settings: TemplateSettings

    var body: some View {
        Toggle("Notify when the value changes", isOn: $settings.notify)
    }
}

#if DEBUG
extension TemplateModule {
    /// Fake state for README screenshots (`make demo`).
    func applyDemo(_ value: String) {
        self.value = value
    }
}
#endif
