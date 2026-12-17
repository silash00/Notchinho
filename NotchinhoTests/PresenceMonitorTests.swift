import Testing
@testable import Notchinho

/// Away while any reason holds (asleep, displays off, locked); back only when all are over.
@MainActor
@Suite("Presence")
struct PresenceMonitorTests {
    private let presence = PresenceMonitor()

    @Test func awayUntilEveryReasonIsOver() {
        var changes: [Bool] = []
        presence.onChange = { changes.append($0) }
        presence.set(.screensAsleep, away: true)
        presence.set(.locked, away: true)
        presence.set(.screensAsleep, away: false)
        #expect(presence.isAway, "still locked")
        presence.set(.locked, away: false)
        #expect(!presence.isAway)
        #expect(changes == [true, false], "reported once each way")
    }

    @Test func repeatedNotificationsChangeNothing() {
        var changes: [Bool] = []
        presence.onChange = { changes.append($0) }
        presence.set(.systemAsleep, away: false) // a wake without a sleep before it
        presence.set(.locked, away: true)
        presence.set(.locked, away: true)
        #expect(changes == [true])
    }
}
