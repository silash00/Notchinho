import Foundation
import Testing
@testable import Notchinho

@MainActor
@Suite("Island queue")
struct IslandQueueTests {
    private let queue = IslandQueue()

    init() {
        queue.defaultDuration = { 60 } // nothing expires during a test unless it asks to
    }

    private func island(_ title: String, _ priority: Island.Priority = .normal,
                        duration: Double? = nil, key: String? = nil, owner: String? = nil,
                        expiresAt: Date? = nil) -> Island {
        var island = Island(symbol: "circle", title: title)
        island.priority = priority
        island.duration = duration
        island.replaceKey = key
        island.owner = owner
        island.expiresAt = expiresAt
        return island
    }

    /// Titles in the order they show, dismissing each one.
    private func drain() -> [String] {
        var shown: [String] = []
        while let current = queue.current {
            shown.append(current.title)
            queue.dismissCurrent()
        }
        return shown
    }

    @Test func showsOneAtATimeInOrder() {
        queue.enqueue(island("A"))
        queue.enqueue(island("B"))
        queue.enqueue(island("C"))
        #expect(drain() == ["A", "B", "C"])
    }

    @Test func higherPriorityDisplacesTheCurrentIsland() {
        queue.enqueue(island("Track"))
        queue.enqueue(island("Approval", .high, duration: .infinity))
        #expect(drain() == ["Approval", "Track"], "the displaced island comes back")
    }

    @Test func samePriorityWaits() {
        queue.enqueue(island("First approval", .high, duration: .infinity))
        queue.enqueue(island("Second approval", .high, duration: .infinity))
        #expect(drain() == ["First approval", "Second approval"])
    }

    @Test func higherPriorityWaitsInLineBeforeLowerOnes() {
        queue.enqueue(island("Showing"))
        queue.canPresent = { false }
        queue.enqueue(island("Low", .low))
        queue.enqueue(island("High 1", .high))
        queue.enqueue(island("Normal", .normal))
        queue.enqueue(island("High 2", .high))
        queue.canPresent = { true }
        queue.dismissCurrent()
        #expect(drain() == ["High 1", "High 2", "Normal", "Low"])
    }

    @Test func holdsIslandsWhileItCannotPresent() {
        queue.canPresent = { false }
        queue.enqueue(island("Held"))
        #expect(queue.current == nil)
        queue.canPresent = { true }
        queue.presentNextIfPossible()
        #expect(queue.current?.title == "Held")
    }

    @Test func sameReplaceKeyReplacesTheShowingIsland() {
        queue.enqueue(island("Song 1", key: "media.track"))
        queue.enqueue(island("Other"))
        queue.enqueue(island("Song 2", key: "media.track"))
        #expect(queue.current?.title == "Song 2")
        queue.enqueue(island("Song 3", key: "media.track"))
        #expect(drain() == ["Song 3", "Other"], "older songs were dropped, not replayed")
    }

    @Test func sameReplaceKeyReplacesAWaitingIsland() {
        queue.enqueue(island("Showing"))
        queue.enqueue(island("Song 1", key: "media.track"))
        queue.enqueue(island("Other"))
        queue.enqueue(island("Song 2", key: "media.track"))
        #expect(drain() == ["Showing", "Other", "Song 2"])
    }

    @Test func dismissRemovesQueuedIslandsToo() {
        queue.enqueue(island("A"))
        let queued = island("B")
        queue.enqueue(queued)
        queue.dismiss(id: queued.id)
        #expect(drain() == ["A"])
    }

    @Test func dismissAllRemovesEverythingAModulePosted() {
        queue.enqueue(island("Mine 1", owner: "claude-usage"))
        queue.enqueue(island("Theirs", owner: "media"))
        queue.enqueue(island("Mine 2", owner: "claude-usage"))
        queue.dismissAll(owner: "claude-usage")
        #expect(drain() == ["Theirs"])
    }

    @Test func reportsChanges() {
        var seen: [String?] = []
        queue.onChange = { seen.append($0?.title) }
        queue.enqueue(island("A"))
        queue.dismissCurrent()
        #expect(seen == ["A", nil])
    }

    @Test func expiresAfterItsDuration() async {
        queue.enqueue(island("Short", duration: 0.1))
        #expect(queue.current != nil)
        // The minimum on-screen time is 0.8 s; the timeout only bounds a broken queue.
        #expect(await waitUntil(timeout: 5) { queue.current == nil })
    }

    @Test func waitsWhileThePointerIsOnTheNotch() async {
        queue.isPaused = true
        queue.enqueue(island("Under the pointer", duration: 0.1))
        // Well past the minimum on-screen time, it must still be there.
        #expect(!(await waitUntil(timeout: 1.5) { queue.current == nil }))
        queue.isPaused = false
        #expect(await waitUntil(timeout: 5) { queue.current == nil })
    }

    // MARK: - Nobody at the Mac

    @Test func holdsEverythingWhileNobodyIsThere() {
        queue.isHeld = true
        queue.enqueue(island("Normal"))
        queue.enqueue(island("Approval", .high, duration: .infinity))
        #expect(queue.current == nil)
        queue.isHeld = false
        #expect(drain() == ["Approval", "Normal"])
    }

    @Test func holdingPutsTheShowingIslandBack() {
        var seen: [String?] = []
        queue.onChange = { seen.append($0?.title) }
        queue.enqueue(island("Meeting soon"))
        queue.isHeld = true
        #expect(queue.current == nil)
        #expect(seen == ["Meeting soon", nil], "hidden, not left to time out unseen")
        queue.isHeld = false
        #expect(queue.current?.title == "Meeting soon")
    }

    @Test func dropsWhatExpiredWhileHeld() {
        var clock = Date()
        queue.now = { clock }
        queue.isHeld = true
        queue.enqueue(island("Charging 64%", key: "battery.charger", expiresAt: clock.addingTimeInterval(60)))
        queue.enqueue(island("Charging 68%", key: "battery.charger", expiresAt: clock.addingTimeInterval(60)))
        queue.enqueue(island("Low battery", .high))
        queue.enqueue(island("Meeting", expiresAt: clock.addingTimeInterval(600)))
        clock.addTimeInterval(300)
        queue.isHeld = false
        #expect(drain() == ["Low battery", "Meeting"])
    }

    @Test func dropsWhatExpiredWaitingBehindOthers() {
        var clock = Date()
        queue.now = { clock }
        queue.enqueue(island("Approval", .high, duration: .infinity))
        queue.enqueue(island("Track", key: "media.track", expiresAt: clock.addingTimeInterval(10)))
        clock.addTimeInterval(30)
        #expect(drain() == ["Approval"])
    }
}
