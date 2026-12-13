import Testing
@testable import Notchinho

@MainActor
@Suite("Island queue")
struct IslandQueueTests {
    private let queue = IslandQueue()

    init() {
        queue.defaultDuration = { 60 } // nothing expires during a test
    }

    private func island(_ title: String, _ priority: Island.Priority = .normal,
                        duration: Double? = nil, key: String? = nil, owner: String? = nil) -> Island {
        var island = Island(symbol: "circle", title: title)
        island.priority = priority
        island.duration = duration
        island.replaceKey = key
        island.owner = owner
        return island
    }

    @Test func showsOneAtATimeInOrder() {
        queue.enqueue(island("A"))
        queue.enqueue(island("B"))
        #expect(queue.current?.title == "A")
        queue.dismissCurrent()
        #expect(queue.current?.title == "B")
        queue.dismissCurrent()
        #expect(queue.current == nil)
    }

    @Test func higherPriorityDisplacesTheCurrentIsland() {
        queue.enqueue(island("Track"))
        queue.enqueue(island("Approval", .high, duration: .infinity))
        #expect(queue.current?.title == "Approval")
        queue.dismissCurrent()
        #expect(queue.current?.title == "Track", "the displaced island comes back")
    }

    @Test func samePriorityWaits() {
        queue.enqueue(island("First approval", .high, duration: .infinity))
        queue.enqueue(island("Second approval", .high, duration: .infinity))
        #expect(queue.current?.title == "First approval")
    }

    @Test func higherPriorityWaitsInLineBeforeLowerOnes() {
        queue.enqueue(island("Showing"))
        queue.canPresent = { false }
        queue.enqueue(island("Low", .low))
        queue.enqueue(island("High", .high))
        queue.canPresent = { true }
        queue.dismissCurrent()
        #expect(queue.current?.title == "High")
    }

    @Test func holdsIslandsWhileItCannotPresent() {
        queue.canPresent = { false }
        queue.enqueue(island("Held"))
        #expect(queue.current == nil)
        queue.canPresent = { true }
        queue.presentNextIfPossible()
        #expect(queue.current?.title == "Held")
    }

    @Test func sameReplaceKeyReplacesInsteadOfQueueing() {
        queue.enqueue(island("Song 1", key: "media.track"))
        queue.enqueue(island("Other"))
        queue.enqueue(island("Song 2", key: "media.track"))
        #expect(queue.current?.title == "Song 2")
        queue.enqueue(island("Song 3", key: "media.track"))
        #expect(queue.current?.title == "Song 3")
        queue.dismissCurrent()
        #expect(queue.current?.title == "Other")
        queue.dismissCurrent()
        #expect(queue.current == nil, "older songs were dropped, not replayed")
    }

    @Test func dismissRemovesQueuedIslandsToo() {
        queue.enqueue(island("A"))
        let queued = island("B")
        queue.enqueue(queued)
        queue.dismiss(id: queued.id)
        queue.dismissCurrent()
        #expect(queue.current == nil)
    }

    @Test func dismissAllRemovesEverythingAModulePosted() {
        queue.enqueue(island("Mine 1", owner: "claude-usage"))
        queue.enqueue(island("Theirs", owner: "media"))
        queue.enqueue(island("Mine 2", owner: "claude-usage"))
        queue.dismissAll(owner: "claude-usage")
        #expect(queue.current?.title == "Theirs")
        queue.dismissCurrent()
        #expect(queue.current == nil)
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
        try? await Task.sleep(for: .seconds(1.2)) // the minimum on-screen time is 0.8 s
        #expect(queue.current == nil)
    }

    @Test func waitsWhileThePointerIsOnTheNotch() async {
        queue.isPaused = true
        queue.enqueue(island("Under the pointer", duration: 0.1))
        try? await Task.sleep(for: .seconds(1.2))
        #expect(queue.current != nil)
        queue.isPaused = false
        try? await Task.sleep(for: .seconds(1.2))
        #expect(queue.current == nil)
    }
}
