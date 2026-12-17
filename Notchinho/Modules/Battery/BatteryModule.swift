import SwiftUI
import IOKit.ps

/// Battery card plus islands for charger changes, full charge and low battery.
@MainActor
@Observable
final class BatteryModule: NotchModule {
    let id = "battery"
    let name = "Battery"
    let symbol = "battery.75percent"

    let settings: BatterySettings
    private(set) var status: BatteryStatus?

    @ObservationIgnored private var context: ModuleContext?
    @ObservationIgnored private var runLoopSource: CFRunLoopSource?
    @ObservationIgnored private var announcedFull = false
    @ObservationIgnored private var announcedLow = false

    /// Charger islands replace each other, so a burst of plug changes shows only the last:
    /// charging with the lid closed, macOS flips between AC and battery on every dark wake.
    private static let chargerIslandKey = "battery.charger"
    /// Charger and full-charge islands that waited longer than this (e.g. while the Mac was
    /// locked) are old news: the card shows the state.
    private static let newsLifetime: TimeInterval = 60

    init(settings: BatterySettings = BatterySettings()) {
        self.settings = settings
    }

    var isAvailable: Bool { BatteryStatus.current() != nil }

    func start(context: ModuleContext) {
        self.context = context
        status = BatteryStatus.current()
        // Don't announce a full charge the Mac already had, but do warn if it starts low.
        announcedFull = status.map { $0.isPluggedIn && $0.isFull } ?? false
        announcedLow = false
        if let status { checkLow(status) }

        let pointer = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { pointer in
            guard let pointer else { return }
            let module = Unmanaged<BatteryModule>.fromOpaque(pointer).takeUnretainedValue()
            MainActor.assumeIsolated { module.refresh() }
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, pointer)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = source
        }
    }

    func stop() {
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        runLoopSource = nil
        context = nil
    }

    func makeCard() -> AnyView? {
        AnyView(BatteryCard(module: self))
    }

    func makeSettings() -> AnyView? {
        AnyView(BatterySettingsView(settings: settings))
    }

    private func refresh() {
        guard let new = BatteryStatus.current() else { return }
        apply(new)
    }

    /// Updates the card and posts islands for meaningful transitions.
    func apply(_ new: BatteryStatus) {
        let old = status
        status = new
        guard let old, let context else { return }

        if new.isPluggedIn != old.isPluggedIn, settings.notifyCharger {
            let subtitle = ["\(new.percent)%", new.timeText].compactMap { $0 }.joined(separator: " · ")
            var island: Island
            if !new.isPluggedIn {
                island = Island(symbol: new.symbol, tint: .white, title: "On battery", subtitle: subtitle)
            } else if new.isCharging {
                island = Island(symbol: "bolt.fill", tint: .green, title: "Charging", subtitle: subtitle)
            } else {
                // On power but not charging: full, held by Optimized Charging, or a weak charger.
                island = Island(symbol: "powerplug.fill", tint: .green, title: "Plugged in", subtitle: subtitle)
            }
            island.replaceKey = Self.chargerIslandKey
            island.expiresAt = Date().addingTimeInterval(Self.newsLifetime)
            context.showIsland(island)
        }

        if new.isPluggedIn {
            announcedLow = false
            if new.isFull, !announcedFull, settings.notifyFull {
                announcedFull = true
                var island = Island(symbol: "battery.100percent.bolt", tint: .green,
                                    title: "Fully charged", subtitle: "You can unplug your Mac")
                island.expiresAt = Date().addingTimeInterval(Self.newsLifetime)
                context.showIsland(island)
            }
        } else {
            announcedFull = false
            checkLow(new)
        }
    }

    /// Warns once per discharge. No expiry: if nobody is at the Mac, it waits for them.
    private func checkLow(_ status: BatteryStatus) {
        guard let context, !status.isPluggedIn, status.percent <= settings.lowThreshold,
              !announcedLow, settings.notifyLow else { return }
        announcedLow = true
        context.showIsland(lowBatteryIsland(status))
    }

    #if DEBUG
    /// Wires a fake context and a starting status without IOKit or notifications.
    func attachForTesting(context: ModuleContext, status: BatteryStatus) {
        self.context = context
        self.status = status
        announcedFull = status.isPluggedIn && status.isFull
    }
    #endif

    private func lowBatteryIsland(_ status: BatteryStatus) -> Island {
        Island(symbol: "battery.25percent", tint: .red, title: "Low battery",
               subtitle: ["\(status.percent)% remaining", status.timeText].compactMap { $0 }.joined(separator: " · "),
               priority: .high)
    }
}

@MainActor
@Observable
final class BatterySettings {
    @ObservationIgnored private let defaults: UserDefaults

    var notifyCharger: Bool { didSet { defaults.set(notifyCharger, forKey: Key.charger) } }
    var notifyFull: Bool { didSet { defaults.set(notifyFull, forKey: Key.full) } }
    var notifyLow: Bool { didSet { defaults.set(notifyLow, forKey: Key.low) } }
    var lowThreshold: Int { didSet { defaults.set(lowThreshold, forKey: Key.threshold) } }

    private enum Key {
        static let charger = "battery.notifyCharger"
        static let full = "battery.notifyFull"
        static let low = "battery.notifyLow"
        static let threshold = "battery.lowThreshold"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [Key.charger: true, Key.full: true, Key.low: true, Key.threshold: 20])
        notifyCharger = defaults.bool(forKey: Key.charger)
        notifyFull = defaults.bool(forKey: Key.full)
        notifyLow = defaults.bool(forKey: Key.low)
        lowThreshold = defaults.integer(forKey: Key.threshold)
    }
}

private struct BatteryCard: View {
    let module: BatteryModule

    var body: some View {
        if let status = module.status {
            HStack(spacing: 10) {
                Image(systemName: status.symbol)
                    .font(.system(size: 20))
                    .foregroundStyle(tint(for: status))
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(status.percent)%")
                        .font(.system(size: 15, weight: .semibold))
                        .monospacedDigit()
                    Text(status.timeText ?? status.stateText)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer(minLength: 0)
            }
            .moduleCardStyle()
        }
    }

    private func tint(for status: BatteryStatus) -> Color {
        if status.isPluggedIn { return .green }
        return status.percent <= module.settings.lowThreshold ? .red : .white
    }
}

private struct BatterySettingsView: View {
    @Bindable var settings: BatterySettings

    var body: some View {
        Toggle("Charger connected or disconnected", isOn: $settings.notifyCharger)
        Toggle("Fully charged", isOn: $settings.notifyFull)
        Toggle("Low battery", isOn: $settings.notifyLow)
        Stepper("Low battery at \(settings.lowThreshold)%", value: $settings.lowThreshold, in: 5...50, step: 5)
            .disabled(!settings.notifyLow)
    }
}
