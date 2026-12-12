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
}

/// What a running module can do with the notch.
@MainActor
struct ModuleContext {
    let showIsland: (Island) -> Void
    let dismissIsland: (UUID) -> Void
    /// Shows an activity beside the closed notch. When several modules have one,
    /// the highest priority wins.
    let showLiveActivity: (LiveActivity, _ priority: Int) -> Void
    /// Removes the activity with this id.
    let clearLiveActivity: (String) -> Void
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
    @ObservationIgnored private var context: ModuleContext?

    private init() {}

    var activeModules: [any NotchModule] {
        modules.filter { running.contains($0.id) }
    }

    /// Running modules that have a card, grouped into rows: full-width cards alone,
    /// the others in pairs (in registry order).
    var cardRows: [[any NotchModule]] {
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

    func start(context: ModuleContext) {
        self.context = context
        sync()
    }

    /// Stops every running module (app quitting).
    func stopAll() {
        for module in modules where running.contains(module.id) {
            module.stop()
        }
        running.removeAll()
    }

    /// Starts or stops modules to match availability and the user's settings.
    func sync() {
        guard let context else { return }
        for module in modules {
            let shouldRun = module.isAvailable && AppSettings.shared.isModuleEnabled(module.id)
            if shouldRun, !running.contains(module.id) {
                module.start(context: context)
                running.insert(module.id)
                notchLog.notice("module \(module.id, privacy: .public) started")
            } else if !shouldRun, running.contains(module.id) {
                module.stop()
                running.remove(module.id)
                notchLog.notice("module \(module.id, privacy: .public) stopped")
            }
        }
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
