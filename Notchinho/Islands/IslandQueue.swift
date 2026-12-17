import Foundation

/// Shows one island at a time, highest priority first (FIFO within a priority).
///
/// A higher-priority island displaces the one showing, which goes back to the head of the
/// queue (with the time it had left), so an approval never waits behind a track change.
/// The auto-dismiss countdown waits while the pointer is on the notch, and nothing shows
/// while the queue is held (nobody at the Mac); islands that expire meanwhile are dropped.
@MainActor
final class IslandQueue {
    private(set) var current: Island?
    private var pending: [Island] = []
    private var dismissTask: Task<Void, Never>?
    /// Seconds `current` has left on screen; `.infinity` stays until dismissed.
    private var remaining: TimeInterval = 0
    private var countdownStartedAt: Date?

    /// An island always gets at least this long, even when resumed with less time left.
    private static let minimumTime: TimeInterval = 0.8

    /// Called whenever the visible island changes (nil = nothing to show).
    var onChange: ((Island?) -> Void)?
    /// Asked before presenting; return false to hold islands (e.g. while the notch is open).
    var canPresent: () -> Bool = { true }
    /// Duration for islands that don't set their own.
    var defaultDuration: () -> TimeInterval = { 4 }

    /// True while the pointer is on the notch: the countdown waits, also for an island
    /// that shows up under the pointer.
    var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            if isPaused { stopCountdown() } else { startCountdown() }
        }
    }

    /// True while nobody can see the notch (asleep, displays off, locked). The showing island
    /// goes back to the queue with the time it had left, so nothing runs out unseen.
    var isHeld = false {
        didSet {
            guard isHeld != oldValue else { return }
            if isHeld, current != nil {
                displaceCurrent()
                onChange?(nil)
            } else if !isHeld {
                presentNextIfPossible()
            }
        }
    }

    /// Current time, replaceable in tests.
    var now: () -> Date = Date.init

    func enqueue(_ island: Island) {
        if let key = island.replaceKey {
            pending.removeAll { $0.replaceKey == key }
            if current?.replaceKey == key {
                show(island)
                return
            }
        }
        insert(island)
        presentNextIfPossible()
    }

    /// Shows the next island if nothing is showing, or if the next one outranks what is.
    /// Also called when the notch closes, so an approval that arrived meanwhile goes first.
    func presentNextIfPossible() {
        let date = now()
        pending.removeAll { $0.expiresAt.map { $0 <= date } ?? false }
        guard !isHeld, canPresent(), let next = pending.first else { return }
        if let current {
            guard next.priority > current.priority else { return }
            displaceCurrent()
        }
        show(pending.removeFirst())
    }

    /// Removes an island whether it's showing or still waiting in the queue.
    func dismiss(id: UUID) {
        if current?.id == id {
            dismissCurrent()
        } else {
            pending.removeAll { $0.id == id }
        }
    }

    /// Removes every island a module posted (it stopped).
    func dismissAll(owner: String) {
        pending.removeAll { $0.owner == owner }
        if current?.owner == owner { dismissCurrent() }
    }

    func dismissCurrent() {
        stopCountdown()
        guard current != nil else { return }
        current = nil
        onChange?(nil)
        presentNextIfPossible()
    }

    // MARK: - Private

    /// Behind islands of the same or higher priority, ahead of lower ones.
    private func insert(_ island: Island) {
        let index = pending.firstIndex { $0.priority < island.priority } ?? pending.endIndex
        pending.insert(island, at: index)
    }

    /// Puts the showing island back at the head of its priority, keeping the time it had left.
    private func displaceCurrent() {
        guard var displaced = current else { return }
        stopCountdown()
        if remaining.isFinite {
            displaced.duration = max(remaining, Self.minimumTime)
        }
        let index = pending.firstIndex { $0.priority <= displaced.priority } ?? pending.endIndex
        pending.insert(displaced, at: index)
        current = nil
    }

    private func show(_ island: Island) {
        stopCountdown()
        current = island
        remaining = island.duration ?? defaultDuration()
        // May set `isPaused` (the island can appear under the pointer) before the countdown starts.
        onChange?(island)
        startCountdown()
    }

    private func startCountdown() {
        guard current != nil, !isPaused, countdownStartedAt == nil, remaining.isFinite else { return }
        countdownStartedAt = Date()
        let delay = max(remaining, Self.minimumTime)
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.dismissCurrent()
        }
    }

    private func stopCountdown() {
        dismissTask?.cancel()
        dismissTask = nil
        guard let started = countdownStartedAt else { return }
        remaining -= Date().timeIntervalSince(started)
        countdownStartedAt = nil
    }
}
