import Foundation

/// What a refresh reports back to its `RefreshScheduler`, which decides when to run again.
enum RefreshOutcome: Equatable, Sendable {
    /// Fresh data: next run after the scheduler's `interval`.
    case success
    /// Transient (offline, server error, location timeout): retry soon, backing off.
    case failure
    /// Run again after this many seconds: a slow fallback for something that fixes itself
    /// elsewhere (an expired login, no city typed yet). May exceed `interval`; a `trigger()`
    /// or `refreshNow()` still runs sooner.
    case retryAfter(TimeInterval)
    /// The server said when (429): nothing runs sooner but `refreshNow()` outside a run, and
    /// what was asked during the run is dropped.
    case rateLimited(TimeInterval)
    /// Can't succeed on its own, and trying costs something (a Keychain prompt): no more
    /// scheduled runs until `refreshNow()` or `trigger()`.
    case paused
}

/// Time as the scheduler sees it. Tests replace both to step through the schedule.
@MainActor
struct RefreshClock {
    var now: @MainActor () -> Date
    /// Throws when the waiting task is cancelled.
    var sleep: @MainActor (Duration) async throws -> Void

    static var system: RefreshClock {
        RefreshClock(now: { Date() }, sleep: { try await Task.sleep(for: $0) })
    }
}

/// Runs a network module's refresh: on start, every `interval` after a success, a few seconds
/// after a failure (backing off up to `interval`), as soon as the network comes back or the
/// user returns, and never on its own while the Mac is offline or nobody is at it (no requests
/// on dark wakes). Only `refreshNow()`, a click, gets past those gates.
///
/// Only one run is ever in flight. Between runs there is at most one sleeping task, for the
/// next deadline; events (network, presence, clicks) recompute it. No polling ticks.
///
/// `Task.sleep` counts the time the Mac sleeps, so on wake an overdue timer fires at once,
/// usually before Wi-Fi is back: the away and offline gates turn that into a wait, and the
/// presence or network event that opens the gate starts the run, `onlineDelay` later.
@MainActor
final class RefreshScheduler {
    typealias Work = @MainActor () async -> RefreshOutcome

    let interval: TimeInterval
    /// Waits after the 1st, 2nd… failure in a row; past the list each wait doubles, up to
    /// `interval`.
    let retryDelays: [TimeInterval]
    /// Wait after the network comes back (or the user does): Wi-Fi reports "satisfied" a
    /// moment before DNS and routes are really usable.
    let onlineDelay: TimeInterval
    /// `trigger()` never starts a run sooner than this after the last one started.
    let minimumTriggerGap: TimeInterval

    /// When the last successful run finished.
    private(set) var lastSuccess: Date?
    /// When the last run started (scheduled or not).
    private(set) var lastRunStart: Date?
    /// The last run's outcome; nil before the first one finishes.
    private(set) var lastOutcome: RefreshOutcome?
    /// When the next scheduled run is due; nil while paused, while a run is in flight, or
    /// when stopped. Can be in the past while offline or away (it runs once the gate opens).
    private(set) var nextRun: Date?
    /// Failures in a row, for the backoff.
    private(set) var consecutiveFailures = 0
    /// Between `start` and `stop`.
    private(set) var isRunning = false
    private(set) var isAway = false

    var isInFlight: Bool { runTask != nil }
    /// Running, but nothing scheduled: only `refreshNow()` or `trigger()` runs it again.
    var isPaused: Bool { isRunning && !isInFlight && nextRun == nil }
    /// Whether `trigger()` would run right away (started, not in flight, no run within
    /// `minimumTriggerGap`, online and someone at the Mac). Otherwise it defers the run.
    var canTrigger: Bool {
        guard isRunning, !isInFlight, gatesOpen else { return false }
        return earliestTriggeredRun <= clock.now()
    }

    private let network: any NetworkStatus
    private let clock: RefreshClock
    private let work: Work
    private var networkToken: UUID?
    private var timerTask: Task<Void, Never>?
    private var runTask: Task<Void, Never>?
    /// Identifies the run in flight: a run cancelled by `stop()` can't report back.
    private var runID = 0
    /// `refreshNow()` came in while a run was in flight: run again right after it.
    private var rerunRequested = false
    /// `trigger()` came in while a run was in flight: run again no sooner than this.
    private var triggeredRun: Date?

    init(interval: TimeInterval,
         retryDelays: [TimeInterval] = [15, 30, 60, 120],
         onlineDelay: TimeInterval = 2,
         minimumTriggerGap: TimeInterval = 30,
         network: any NetworkStatus = NetworkMonitor.shared,
         clock: RefreshClock = .system,
         work: @escaping Work) {
        self.interval = interval
        self.retryDelays = retryDelays
        self.onlineDelay = onlineDelay
        self.minimumTriggerGap = minimumTriggerGap
        self.network = network
        self.clock = clock
        self.work = work
    }

    // MARK: - Lifecycle

    /// Starts observing the network and runs right away (unless offline or away; then as soon
    /// as that's over).
    func start(isAway: Bool) {
        guard !isRunning else { return }
        isRunning = true
        self.isAway = isAway
        lastOutcome = nil
        consecutiveFailures = 0
        rerunRequested = false
        triggeredRun = nil
        networkToken = network.addObserver { [weak self] online in
            self?.networkChanged(isOnline: online)
        }
        nextRun = clock.now()
        reschedule()
    }

    /// Cancels the timer and any run in flight, and stops observing the network.
    func stop() {
        guard isRunning else { return }
        isRunning = false
        timerTask?.cancel()
        timerTask = nil
        runTask?.cancel()
        runTask = nil
        runID &+= 1
        rerunRequested = false
        triggeredRun = nil
        nextRun = nil
        if let networkToken { network.removeObserver(networkToken) }
        networkToken = nil
    }

    // MARK: - Events

    /// A click or a settings change: runs now, even if paused, away or offline (the user
    /// asked), and starts the backoff over. During a run, runs once more right after it.
    func refreshNow() {
        guard isRunning else { return }
        consecutiveFailures = 0
        if isInFlight {
            rerunRequested = true
        } else {
            startRun()
        }
    }

    /// A hint from outside that a run would now succeed (e.g. Claude Code just refreshed its
    /// login). Runs as soon as allowed: no sooner than `minimumTriggerGap` after the last run
    /// started (a burst of hints costs one request), and not while offline or away (it waits
    /// for the gate like a scheduled run). Brings a deferred deadline forward (`.retryAfter`
    /// or paused included), but never a server's `.rateLimited` one.
    func trigger() {
        guard isRunning else { return }
        let earliest = earliestTriggeredRun
        if isInFlight {
            // Applied when the run ends, unless it succeeded or was rate limited (see `finish`).
            triggeredRun = min(triggeredRun ?? earliest, earliest)
            return
        }
        if case .rateLimited = lastOutcome, nextRun != nil { return }
        consecutiveFailures = 0
        nextRun = min(nextRun ?? earliest, earliest)
        reschedule()
    }

    private var earliestTriggeredRun: Date {
        let now = clock.now()
        guard let lastRunStart else { return now }
        return max(now, lastRunStart.addingTimeInterval(minimumTriggerGap))
    }

    /// Asleep, displays off or locked (true), or back (false).
    func presenceChanged(isAway: Bool) {
        guard isRunning, isAway != self.isAway else { return }
        self.isAway = isAway
        if isAway {
            reschedule()
        } else {
            gateOpened()
        }
    }

    private func networkChanged(isOnline: Bool) {
        guard isRunning else { return }
        // Going offline doesn't cancel a run in flight: it fails on its own if it must.
        if isOnline { gateOpened() } else { reschedule() }
    }

    /// Back online, or the user is back: a run that came due meanwhile, or a failure's retry
    /// (the failure was probably the network), goes `onlineDelay` from now. Other deadlines
    /// (interval, `.retryAfter`, `.rateLimited`) are kept, but never sooner than that.
    ///
    /// A retry is brought forward only if the failed run started at least `retryDelays[0]` ago,
    /// so a flapping network costs at most one extra request per 15 s; the backoff isn't reset.
    private func gateOpened() {
        guard isRunning, let due = nextRun else { return } // paused, or a run in flight
        let now = clock.now()
        let catchUp = now.addingTimeInterval(onlineDelay)
        let failedAWhileAgo = lastOutcome == .failure && lastRunStart.map {
            now.timeIntervalSince($0) >= (retryDelays.first ?? 0)
        } ?? false
        nextRun = failedAWhileAgo ? catchUp : max(due, catchUp)
        reschedule()
    }

    // MARK: - Timer

    private var gatesOpen: Bool { !isAway && network.isOnline }

    /// One sleeping task for `nextRun`, or none while gated, paused or in flight.
    private func reschedule() {
        timerTask?.cancel()
        timerTask = nil
        guard isRunning, !isInFlight, let due = nextRun, gatesOpen else { return }
        let delay = due.timeIntervalSince(clock.now())
        guard delay > 0 else {
            startRun()
            return
        }
        let sleep = clock.sleep
        timerTask = Task { [weak self] in
            do { try await sleep(.seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.timerFired()
        }
    }

    private func timerFired() {
        timerTask = nil
        // On wake the timer fires before presence and the network catch up: leave the run
        // due, the event that opens the gate starts it.
        guard isRunning, !isInFlight, nextRun != nil, gatesOpen else { return }
        startRun()
    }

    // MARK: - Runs

    private func startRun() {
        timerTask?.cancel()
        timerTask = nil
        nextRun = nil
        lastRunStart = clock.now()
        runID &+= 1
        let id = runID
        let work = work
        runTask = Task { [weak self] in
            let outcome = await work()
            self?.finish(outcome, runID: id)
        }
    }

    private func finish(_ outcome: RefreshOutcome, runID id: Int) {
        guard isRunning, id == runID else { return } // stopped meanwhile
        runTask = nil
        lastOutcome = outcome
        let now = clock.now()
        switch outcome {
        case .success:
            lastSuccess = now
            consecutiveFailures = 0
            nextRun = now.addingTimeInterval(interval)
        case .failure:
            nextRun = now.addingTimeInterval(retryDelay(afterFailures: consecutiveFailures))
            consecutiveFailures += 1
        case .retryAfter(let seconds), .rateLimited(let seconds):
            nextRun = now.addingTimeInterval(max(seconds, 0))
        case .paused:
            nextRun = nil
        }
        let triggered = triggeredRun
        triggeredRun = nil
        switch outcome {
        case .rateLimited:
            // The server said when: what was asked during the run waits for that.
            rerunRequested = false
        case .success:
            break // fresh data: the hint is answered
        case .failure, .retryAfter, .paused:
            if let triggered { nextRun = min(nextRun ?? triggered, triggered) }
        }
        if rerunRequested {
            rerunRequested = false
            consecutiveFailures = 0
            startRun()
            return
        }
        reschedule()
    }

    /// The wait after `failures` earlier failures in a row (0 for the first).
    private func retryDelay(afterFailures failures: Int) -> TimeInterval {
        guard let last = retryDelays.last else { return interval }
        let delay = failures < retryDelays.count
            ? retryDelays[failures]
            : last * pow(2, Double(failures - retryDelays.count + 1))
        return min(delay, interval)
    }
}
