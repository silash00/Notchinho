import SwiftUI

/// A self-contained feature: it can show a card in the open notch, post islands,
/// and expose its own settings. Add a module by conforming to this protocol and
/// listing it in `ModuleRegistry.modules`.
@MainActor
protocol NotchModule: AnyObject {
    var id: String { get }
    var name: String { get }
    var symbol: String { get }
    /// False when the module cannot run on this Mac (for example, no battery).
    var isAvailable: Bool { get }

    func start(context: ModuleContext)
    func stop()

    /// Card shown in the open notch.
    func makeCard() -> AnyView?
    /// How much of a row the card takes.
    var cardWidth: CardWidth { get }
    /// Card height in points (a row is as tall as its tallest card).
    var cardHeight: CGFloat { get }
    /// Module options shown in Settings → Modules.
    func makeSettings() -> AnyView?
    /// Small view placed in the open notch's header row (takes no extra height).
    func makeHeaderAccessory() -> AnyView?
    /// The notch disappeared from every display (lid closed, mirroring started) or came back.
    func notchVisibilityChanged(isShown: Bool)
    /// Nobody can see the notch (asleep, displays off, locked) or someone is back. Network
    /// modules pass it to their `RefreshScheduler`, so nothing is fetched on dark wakes.
    func presenceChanged(isAway: Bool)
}

/// How much of a row a card takes. Non-full cards share a row with the next one,
/// split by weight (a `.wide` card gets twice the space of a `.regular` one).
enum CardWidth {
    case regular, wide, full

    var weight: CGFloat {
        switch self {
        case .regular: 1
        case .wide: 2
        case .full: 1
        }
    }
}

extension NotchModule {
    var isAvailable: Bool { true }
    var cardWidth: CardWidth { .regular }
    var cardHeight: CGFloat { 56 }
    func makeCard() -> AnyView? { nil }
    func makeSettings() -> AnyView? { nil }
    func makeHeaderAccessory() -> AnyView? { nil }
    func notchVisibilityChanged(isShown: Bool) {}
    func presenceChanged(isAway: Bool) {}
}

/// What a running module can do with the notch. Each module gets its own context, which
/// tags what it posts so the registry can remove leftovers when the module stops.
@MainActor
struct ModuleContext {
    let showIsland: (Island) -> Void
    let dismissIsland: (UUID) -> Void
    /// Shows an activity beside the closed notch. When several modules have one,
    /// the highest priority wins.
    let showLiveActivity: (LiveActivity, _ priority: Int) -> Void
    /// Removes the activity with this id.
    let clearLiveActivity: (String) -> Void
    /// Closes the open notch (e.g. after launching an app from it).
    let closePanel: () -> Void
    /// True while nobody can see the notch (asleep, displays off, locked). Islands wait for
    /// the user's return on their own; this is for what can't wait, like sounds.
    var isUserAway: () -> Bool = { false }
    /// False while no display shows the notch (lid closed, mirrored to a TV): the user may be
    /// right there, so what needs an answer goes elsewhere (e.g. the terminal).
    var isNotchShown: () -> Bool = { true }
}

/// What the notch offers the registry; `owner` is the posting module's id.
@MainActor
struct ModuleHost {
    let showIsland: (Island) -> Void
    let dismissIsland: (UUID) -> Void
    let showLiveActivity: (LiveActivity, _ priority: Int, _ owner: String) -> Void
    let clearLiveActivity: (String) -> Void
    /// Dismisses the islands and clears the live activities a module left behind.
    let removeAll: (_ owner: String) -> Void
    let closePanel: () -> Void
    let isUserAway: () -> Bool
    let isNotchShown: () -> Bool
}

/// Owns every module and starts the ones that are available and enabled.
@MainActor
@Observable
final class ModuleRegistry {
    static let shared = ModuleRegistry()

    /// Order here is the order of cards in the open notch.
    let modules: [any NotchModule] = [
        AppsModule(),
        MediaModule(),
        BatteryModule(),
        ClaudeUsageModule(),
        CalendarModule(),
        WeatherModule(),
        AirPodsModule(),
        MarketsModule(),
    ]

    private(set) var running: Set<String> = []
    @ObservationIgnored private var host: ModuleHost?

    /// `cardRows` is read on every pointer event while the notch is open (to size the hot
    /// zone), so it is cached; tracking invalidates it when `running` or anything a module's
    /// `makeCard()` reads changes. Views read `cardRowsVersion` to see the invalidation.
    private var cardRowsVersion = 0
    @ObservationIgnored private var cachedCardRows: [[any NotchModule]]?

    private init() {}

    var activeModules: [any NotchModule] {
        modules.filter { running.contains($0.id) }
    }

    /// Running modules that have a card, grouped into rows: full-width cards alone,
    /// the others in pairs (in registry order).
    var cardRows: [[any NotchModule]] {
        _ = cardRowsVersion
        if let cachedCardRows { return cachedCardRows }
        let rows = withObservationTracking {
            computeCardRows()
        } onChange: { [weak self] in
            // Observed properties are main-actor state (`running`, module properties), so
            // they change, and this runs, on the main thread.
            MainActor.assumeIsolated { self?.invalidateCardRows() }
        }
        cachedCardRows = rows
        return rows
    }

    private func invalidateCardRows() {
        cachedCardRows = nil
        cardRowsVersion &+= 1
    }

    private func computeCardRows() -> [[any NotchModule]] {
        var rows: [[any NotchModule]] = []
        var pending: (any NotchModule)?
        for module in activeModules where module.makeCard() != nil {
            if module.cardWidth == .full {
                rows.append([module])
            } else if let first = pending {
                rows.append([first, module])
                pending = nil
            } else {
                pending = module
            }
        }
        if let pending { rows.append([pending]) }
        return rows
    }

    func module(id: String) -> (any NotchModule)? {
        modules.first { $0.id == id }
    }

    func start(host: ModuleHost) {
        guard self.host == nil else { return }
        self.host = host
        sync()
    }

    func notchVisibilityChanged(isShown: Bool) {
        activeModules.forEach { $0.notchVisibilityChanged(isShown: isShown) }
    }

    func presenceChanged(isAway: Bool) {
        activeModules.forEach { $0.presenceChanged(isAway: isAway) }
    }

    /// Stops every running module (app quitting).
    func stopAll() {
        for module in modules where running.contains(module.id) {
            stop(module)
        }
    }

    /// Starts or stops modules to match availability and the user's settings.
    func sync() {
        guard let host else { return }
        for module in modules {
            let shouldRun = module.isAvailable && AppSettings.shared.isModuleEnabled(module.id)
            if shouldRun, !running.contains(module.id) {
                module.start(context: context(for: module.id, host: host))
                running.insert(module.id)
                notchLog.notice("module \(module.id, privacy: .public) started")
            } else if !shouldRun, running.contains(module.id) {
                stop(module)
                notchLog.notice("module \(module.id, privacy: .public) stopped")
            }
        }
    }

    private func stop(_ module: any NotchModule) {
        module.stop()
        running.remove(module.id)
        // A module should clean up after itself; this catches what it missed.
        host?.removeAll(module.id)
    }

    private func context(for owner: String, host: ModuleHost) -> ModuleContext {
        ModuleContext(
            showIsland: { island in
                var island = island
                island.owner = owner
                host.showIsland(island)
            },
            dismissIsland: host.dismissIsland,
            showLiveActivity: { activity, priority in host.showLiveActivity(activity, priority, owner) },
            clearLiveActivity: host.clearLiveActivity,
            closePanel: host.closePanel,
            isUserAway: host.isUserAway,
            isNotchShown: host.isNotchShown
        )
    }
}

#if DEBUG
extension ModuleRegistry {
    /// Shows these modules' cards without starting them (no permissions, no network).
    func demoActivate(_ ids: [String]) {
        running = Set(ids)
    }
}
#endif
