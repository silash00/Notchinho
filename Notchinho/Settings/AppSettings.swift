import Foundation
import Observation

/// App-wide preferences, persisted in UserDefaults.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    @ObservationIgnored private let defaults = UserDefaults.standard
    /// Called when the set of displays that get a notch changes.
    @ObservationIgnored var onDisplaysChanged: (() -> Void)?

    /// Seconds the pointer must rest on the notch before it opens.
    var openDelay: Double {
        didSet { defaults.set(openDelay, forKey: Key.openDelay) }
    }

    /// Default seconds an island stays on screen.
    var islandDuration: Double {
        didSet { defaults.set(islandDuration, forKey: Key.islandDuration) }
    }

    var showOnAllDisplays: Bool {
        didSet {
            defaults.set(showOnAllDisplays, forKey: Key.showOnAllDisplays)
            if showOnAllDisplays != oldValue { onDisplaysChanged?() }
        }
    }

    /// A display with a notch was seen on this Mac. Without it, a Mac whose lid is closed (or
    /// whose display is mirrored) would look like one without a notch and get a virtual one.
    @ObservationIgnored var macHasNotch: Bool {
        didSet { if macHasNotch != oldValue { defaults.set(macHasNotch, forKey: Key.macHasNotch) } }
    }

    /// Whether the "Notchinho is running" island has been shown (first launch).
    @ObservationIgnored var didShowWelcome: Bool {
        didSet { defaults.set(didShowWelcome, forKey: Key.didShowWelcome) }
    }

    private var disabledModules: Set<String> {
        didSet { defaults.set(Array(disabledModules).sorted(), forKey: Key.disabledModules) }
    }

    func isModuleEnabled(_ id: String) -> Bool {
        !disabledModules.contains(id)
    }

    func setModule(_ id: String, enabled: Bool) {
        if enabled {
            disabledModules.remove(id)
        } else {
            disabledModules.insert(id)
        }
    }

    private enum Key {
        static let openDelay = "openDelay"
        static let islandDuration = "islandDuration"
        static let showOnAllDisplays = "showOnAllDisplays"
        static let disabledModules = "disabledModules"
        static let didShowWelcome = "didShowWelcome"
        static let macHasNotch = "macHasNotch"
    }

    private init() {
        defaults.register(defaults: [
            Key.openDelay: 0.18,
            Key.islandDuration: 4.0,
            // Off since 0.2.2: a virtual notch on a TV or external display got in the way.
            Key.showOnAllDisplays: false,
        ])
        openDelay = defaults.double(forKey: Key.openDelay)
        islandDuration = defaults.double(forKey: Key.islandDuration)
        showOnAllDisplays = defaults.bool(forKey: Key.showOnAllDisplays)
        didShowWelcome = defaults.bool(forKey: Key.didShowWelcome)
        macHasNotch = defaults.bool(forKey: Key.macHasNotch)
        disabledModules = Set(defaults.stringArray(forKey: Key.disabledModules) ?? [])
    }
}
