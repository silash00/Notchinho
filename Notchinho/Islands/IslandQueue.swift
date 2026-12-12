import Foundation

/// Shows one island at a time, highest priority first (FIFO within a priority).
/// The auto-dismiss countdown pauses while the user hovers the island.
@MainActor
final class IslandQueue {
    private(set) var current: Island?
    private var pending: [Island] = []
    private var dismissTask: Task<Void, Never>?
    private var remaining: TimeInterval = 0
    private var countdownStartedAt: Date?

    /// Called whenever the visible island changes (nil = nothing to show).
    var onChange: ((Island?) -> Void)?
    /// Asked before presenting; return false to hold islands (e.g. while the notch is open).
    var canPresent: () -> Bool = { true }
    /// Duration for islands that don't set their own.
    var defaultDuration: () -> TimeInterval = { 4 }

    func enqueue(_ island: Island) {
        let index = pending.firstIndex { $0.priority < island.priority } ?? pending.endIndex
        pending.insert(island, at: index)
        presentNextIfPossible()
    }

    func presentNextIfPossible() {
        guard current == nil, canPresent(), !pending.isEmpty else { return }
        let next = pending.removeFirst()
        current = next
        remaining = next.duration ?? defaultDuration()
        onChange?(next)
        resumeCountdown()
    }

    func pauseCountdown() {
        guard let started = countdownStartedAt else { return }
        remaining -= Date().timeIntervalSince(started)
        countdownStartedAt = nil
        dismissTask?.cancel()
        dismissTask = nil
    }

    /// Removes an island whether it's showing or still waiting in the queue.
    func dismiss(id: UUID) {
        if current?.id == id {
            dismissCurrent()
        } else {
            pending.removeAll { $0.id == id }
        }
    }

    func resumeCountdown() {
        guard current != nil, countdownStartedAt == nil, remaining.isFinite else { return }
        countdownStartedAt = Date()
        let delay = max(remaining, 0.8)
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.dismissCurrent()
        }
    }

    func dismissCurrent() {
        dismissTask?.cancel()
        dismissTask = nil
        countdownStartedAt = nil
        guard current != nil else { return }
        current = nil
        onChange?(nil)
        presentNextIfPossible()
    }
}
