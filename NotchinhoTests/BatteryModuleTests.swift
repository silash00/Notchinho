import Foundation
import Testing
@testable import Notchinho

/// Battery islands: charger changes, full charge and low battery. Holding them while nobody
/// is at the Mac is the queue's job (`IslandQueueTests`); here, what may wait and how long.
/// Default settings (all notifications on, low at 20%) in a temporary suite, never the app's
/// own defaults.
@MainActor
@Suite("Battery islands", .temporaryHome)
final class BatteryModuleTests {
    private let module: BatteryModule
    private var islands: [Island] = []

    init() throws {
        // A path as suite name keeps the plist in the temporary home, out of ~/Library.
        let defaults = try #require(UserDefaults(suiteName: try temporaryHome().appendingPathComponent("defaults").path))
        module = BatteryModule(settings: BatterySettings(defaults: defaults))
    }

    private func attach(_ status: BatteryStatus) {
        module.attachForTesting(context: ModuleContext(
            showIsland: { [unowned self] in islands.append($0) },
            dismissIsland: { _ in },
            showLiveActivity: { _, _ in },
            clearLiveActivity: { _ in },
            closePanel: {}
        ), status: status)
    }

    private func status(_ percent: Int, plugged: Bool) -> BatteryStatus {
        BatteryStatus(percent: percent, isPluggedIn: plugged, isCharging: plugged && percent < 100,
                      isCharged: plugged && percent >= 100, minutesRemaining: nil)
    }

    @Test func announcesChargerChanges() {
        attach(status(50, plugged: false))
        module.apply(status(50, plugged: true))
        module.apply(status(51, plugged: false))
        #expect(islands.map(\.title) == ["Charging", "On battery"])
    }

    /// Charging with the lid closed flips AC/battery on every dark wake: only the last
    /// charger island may wait in the queue, and not for long.
    @Test func chargerIslandsReplaceEachOtherAndExpire() throws {
        attach(status(64, plugged: true))
        module.apply(status(64, plugged: false))
        module.apply(status(68, plugged: true))
        #expect(islands.allSatisfy { $0.replaceKey == "battery.charger" })
        let expiry = try #require(islands.last?.expiresAt)
        #expect(expiry > Date() && expiry < Date().addingTimeInterval(120))
    }

    @Test func fullChargeIsOldNewsLater() {
        attach(status(99, plugged: true))
        module.apply(status(100, plugged: true))
        #expect(islands.map(\.title) == ["Fully charged"])
        #expect(islands.first?.expiresAt != nil)
    }

    @Test func lowBatteryWaitsAsLongAsNeeded() {
        attach(status(25, plugged: false))
        module.apply(status(18, plugged: false))
        module.apply(status(17, plugged: false))
        #expect(islands.map(\.title) == ["Low battery"], "announced once")
        #expect(islands.first?.expiresAt == nil)
    }
}
