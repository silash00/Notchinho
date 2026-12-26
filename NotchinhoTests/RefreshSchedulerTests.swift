import Foundation
import Testing
@testable import Notchinho

/// A refresh the test finishes by hand: each run waits until `finish` gives its outcome.
@MainActor
private final class FakeWork {
    private(set) var calls = 0
    private var pending: [CheckedContinuation<RefreshOutcome, Never>] = []
    var waiting: Int { pending.count }

    func run() async -> RefreshOutcome {
        calls += 1
        return await withCheckedContinuation { pending.append($0) }
    }

    /// Ends the oldest run still waiting, then lets the scheduler react.
    func finish(_ outcome: RefreshOutcome) async throws {
        if pending.isEmpty { await settle() }
        try #require(!pending.isEmpty, "no run in flight")
        pending.removeFirst().resume(returning: outcome)
        await settle()
    }
}

/// The schedule of `RefreshScheduler`, with a fake clock and network: every sleep is recorded
/// and only ends when the test moves the clock, so nothing waits for real time.
@MainActor
@Suite("Refresh scheduler", .timeLimit(.minutes(1)))
struct RefreshSchedulerTests {
    private let network = FakeNetwork()
    private let clock = FakeClock()
    private let work = FakeWork()

    private func makeScheduler(interval: TimeInterval = 300) -> RefreshScheduler {
        RefreshScheduler(interval: interval, network: network, clock: clock.refreshClock) { [work] in
            await work.run()
        }
    }

    /// The one timer the scheduler sleeps on, in seconds from now; nil when there is none.
    private func timer() async -> TimeInterval? {
        await settle()
        #expect(clock.pendingDelays.count <= 1, "never more than one timer")
        return clock.pendingDelays.first
    }

    /// Lets the timer due in `seconds` fire, and checks that it started a run.
    private func fire(after seconds: TimeInterval, _ scheduler: RefreshScheduler) async {
        let calls = work.calls
        clock.advance(by: seconds)
        await settle()
        #expect(work.calls == calls + 1)
        #expect(scheduler.isInFlight)
    }

    // MARK: Outcomes

    @Test func runsAtStartThenAfterTheIntervalOnSuccess() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        #expect(scheduler.isInFlight)
        await settle()
        #expect(work.calls == 1)
        #expect(await timer() == nil, "no timer while a run is in flight")

        try await work.finish(.success)
        #expect(scheduler.lastSuccess == clock.now)
        #expect(await timer() == 300)
        clock.advance(by: 299)
        await settle()
        #expect(work.calls == 1)
        await fire(after: 1, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func failuresBackOffDoublingUpToTheInterval() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        for delay in [15.0, 30, 60, 120, 240, 300, 300] {
            try await work.finish(.failure)
            #expect(await timer() == delay)
            await fire(after: delay, scheduler)
        }
        try await work.finish(.failure)
        scheduler.stop()
    }

    /// A failure that lasts retries at the module's own pace (every 30 min for Weather), not
    /// every 2 min forever.
    @Test func backoffKeepsDoublingPastTheListedDelays() async throws {
        let scheduler = makeScheduler(interval: 1800)
        scheduler.start(isAway: false)
        for delay in [15.0, 30, 60, 120, 240, 480, 960, 1800, 1800] {
            try await work.finish(.failure)
            #expect(await timer() == delay)
            await fire(after: delay, scheduler)
        }
        try await work.finish(.success)
        #expect(await timer() == 1800)
        scheduler.stop()
    }

    @Test func backoffNeverExceedsTheInterval() async throws {
        let scheduler = makeScheduler(interval: 40)
        scheduler.start(isAway: false)
        for delay in [15.0, 30, 40, 40] {
            try await work.finish(.failure)
            #expect(await timer() == delay)
            await fire(after: delay, scheduler)
        }
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test(arguments: [600.0, 5], [false, true])
    func retryAfterIsHonoured(seconds: TimeInterval, rateLimited: Bool) async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(rateLimited ? .rateLimited(seconds) : .retryAfter(seconds))
        #expect(await timer() == seconds, "neither capped at the interval nor raised to a backoff step")
        await fire(after: seconds, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func pausedRunsOnlyWhenAsked() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.paused)
        #expect(scheduler.isPaused)
        #expect(await timer() == nil)

        clock.advance(by: 10_000)
        network.isOnline = false
        network.isOnline = true
        scheduler.presenceChanged(isAway: true)
        scheduler.presenceChanged(isAway: false)
        #expect(await timer() == nil, "network and presence don't resume a pause")
        #expect(work.calls == 1)

        scheduler.refreshNow()
        await settle()
        #expect(work.calls == 2)
        try await work.finish(.success)
        #expect(await timer() == 300)
        scheduler.stop()
    }

    @Test func aSuccessResetsTheBackoff() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.failure)
        await fire(after: 15, scheduler)
        try await work.finish(.failure)
        #expect(await timer() == 30)
        await fire(after: 30, scheduler)
        try await work.finish(.success)
        await fire(after: 300, scheduler)
        try await work.finish(.failure)
        #expect(await timer() == 15)
        scheduler.stop()
    }

    @Test func refreshNowResetsTheBackoff() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.failure)
        await fire(after: 15, scheduler)
        try await work.finish(.failure)
        #expect(await timer() == 30)

        scheduler.refreshNow()
        #expect(await timer() == nil, "the pending timer is replaced by the run")
        #expect(work.calls == 3)
        try await work.finish(.failure)
        #expect(await timer() == 15)
        scheduler.stop()
    }

    // MARK: Network

    @Test func offlineAtStartWaitsForTheNetwork() async throws {
        network.isOnline = false
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        #expect(!scheduler.isInFlight)
        #expect(await timer() == nil)
        clock.advance(by: 3600)
        await settle()
        #expect(work.calls == 0)

        network.isOnline = true
        #expect(await timer() == 2, "onlineDelay: DNS and routes lag the path report")
        await fire(after: 2, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func backOnlineRightAfterAFailureKeepsTheBackoff() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.failure)
        #expect(await timer() == 15)
        network.isOnline = false
        #expect(await timer() == nil, "no timer while offline")
        clock.advance(by: 5)
        network.isOnline = true
        #expect(await timer() == 10, "the run failed 5 s ago: the retry keeps its deadline")
        await fire(after: 10, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    /// Internet down while the path stays "satisfied": the backoff grows to minutes. When a
    /// real network change comes (a hotspot), retry now instead of waiting it out.
    @Test func backOnlineAfterALongBackoffRetriesSoon() async throws {
        let scheduler = makeScheduler(interval: 1800)
        scheduler.start(isAway: false)
        for delay in [15.0, 30, 60, 120, 240, 480] {
            try await work.finish(.failure)
            await fire(after: delay, scheduler)
        }
        try await work.finish(.failure)
        #expect(await timer() == 960)
        clock.advance(by: 60)
        network.isOnline = false
        network.isOnline = true
        #expect(await timer() == 2, "not 15 more minutes")
        await fire(after: 2, scheduler)
        try await work.finish(.failure)
        #expect(await timer() == 1800, "the backoff wasn't reset")
        scheduler.stop()
    }

    @Test func aFlappingNetworkCostsAtMostOneRequestPer15Seconds() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.failure)
        await fire(after: 15, scheduler)
        try await work.finish(.failure)
        #expect(await timer() == 30)
        // Flaps within 15 s of the failed run: nothing changes.
        for _ in 0..<5 {
            clock.advance(by: 1)
            network.isOnline = false
            network.isOnline = true
        }
        #expect(await timer() == 25)
        #expect(work.calls == 2, "five flaps, no request")

        // 15 s after it: one retry, onlineDelay later.
        clock.advance(by: 10)
        network.isOnline = false
        network.isOnline = true
        #expect(await timer() == 2)
        await fire(after: 2, scheduler)
        try await work.finish(.failure)
        #expect(await timer() == 60)

        // That retry failed too: flaps right after it are free again.
        for _ in 0..<5 {
            clock.advance(by: 2)
            network.isOnline = false
            network.isOnline = true
        }
        #expect(await timer() == 50)
        #expect(work.calls == 3)
        scheduler.stop()
    }

    @Test func backOnlineAfterARetryCameDueRunsAfterTheOnlineDelay() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.failure)
        network.isOnline = false
        clock.advance(by: 60)
        await settle()
        #expect(work.calls == 1)
        network.isOnline = true
        #expect(await timer() == 2)
        await fire(after: 2, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func backOnlineWithFreshDataKeepsTheSchedule() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.success)
        clock.advance(by: 10)
        network.isOnline = false
        clock.advance(by: 10)
        network.isOnline = true
        #expect(await timer() == 280, "nothing was due: no extra request")
        #expect(work.calls == 1)
        scheduler.stop()
    }

    @Test func backOnlineAfterARunCameDueRunsAfterTheOnlineDelay() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.success)
        network.isOnline = false
        clock.advance(by: 400)
        await settle()
        #expect(work.calls == 1)
        network.isOnline = true
        #expect(await timer() == 2)
        await fire(after: 2, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func goingOfflineKeepsTheRunInFlight() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        network.isOnline = false
        #expect(scheduler.isInFlight)
        try await work.finish(.success)
        #expect(scheduler.lastSuccess == clock.now, "its result counts")
        #expect(await timer() == nil)
        network.isOnline = true
        #expect(await timer() == 300)
        scheduler.stop()
    }

    /// On wake the timer can fire before the path monitor reports the network is gone.
    @Test func aTimerFiringWhileOfflineWaitsForTheNetwork() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.success)
        network.goOfflineSilently()
        clock.advance(by: 300)
        await settle()
        #expect(work.calls == 1)
        #expect(await timer() == nil)
        network.isOnline = true
        #expect(await timer() == 2)
        await fire(after: 2, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    // MARK: Presence

    @Test func aTimerFiringWhileAwayRunsWhenTheUserIsBack() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.success)
        #expect(await timer() == 300)
        // Away, and the overdue sleep ends at once (no yield in between): as on a dark wake.
        scheduler.presenceChanged(isAway: true)
        clock.advance(by: 300)
        await settle()
        #expect(work.calls == 1)
        clock.advance(by: 3600)
        #expect(await timer() == nil)
        #expect(work.calls == 1)

        scheduler.presenceChanged(isAway: false)
        #expect(await timer() == 2, "Wi-Fi rejoins on wake")
        await fire(after: 2, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func startedAwayRunsWhenTheUserIsBack() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: true)
        #expect(!scheduler.isInFlight)
        #expect(await timer() == nil)
        scheduler.presenceChanged(isAway: false)
        #expect(await timer() == 2)
        await fire(after: 2, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func backWithFreshDataKeepsTheSchedule() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.success)
        scheduler.presenceChanged(isAway: true)
        clock.advance(by: 10)
        scheduler.presenceChanged(isAway: false)
        #expect(await timer() == 290)
        #expect(work.calls == 1)
        scheduler.stop()
    }

    @Test func refreshNowRunsWhileAway() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: true)
        scheduler.refreshNow()
        await settle()
        #expect(work.calls == 1, "the user clicked: they're there")
        try await work.finish(.success)
        #expect(await timer() == nil, "still nothing scheduled while away")
        scheduler.presenceChanged(isAway: false)
        #expect(await timer() == 300)
        scheduler.stop()
    }

    // MARK: One run at a time

    @Test func refreshNowDuringARunRunsOnceMoreAfterIt() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        scheduler.refreshNow()
        scheduler.refreshNow()
        scheduler.refreshNow()
        await settle()
        #expect(work.calls == 1)
        #expect(work.waiting == 1, "never two runs at once")

        try await work.finish(.success)
        #expect(work.calls == 2)
        #expect(scheduler.isInFlight)
        #expect(await timer() == nil)
        try await work.finish(.success)
        #expect(work.calls == 2, "the clicks during the run cost one rerun")
        #expect(await timer() == 300)
        scheduler.stop()
    }

    @Test func triggerWithinTheGapRunsOnceTheGapPasses() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        scheduler.trigger()
        scheduler.trigger()
        await settle()
        #expect(work.calls == 1, "never two runs at once")
        // A slow fallback (Claude Code's login expired): the hints during the run still count.
        try await work.finish(.retryAfter(1800))
        #expect(await timer() == 30, "the triggers during the run wait out the gap")

        clock.advance(by: 29)
        #expect(!scheduler.canTrigger)
        scheduler.trigger()
        await settle()
        #expect(work.calls == 1)
        #expect(await timer() == 1, "one deadline for the whole burst")

        await fire(after: 1, scheduler)
        #expect(work.calls == 2)
        try await work.finish(.success)
        #expect(await timer() == 300)
        scheduler.stop()
    }

    @Test func aTriggerDuringARunThatSucceedsIsAnswered() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        scheduler.trigger()
        try await work.finish(.success)
        #expect(await timer() == 300, "fresh data: no second run")
        #expect(work.calls == 1)
        scheduler.stop()
    }

    @Test(arguments: [RefreshOutcome.failure, .paused])
    func aTriggerDuringARunThatDoesNotSucceedIsKept(outcome: RefreshOutcome) async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        scheduler.trigger()
        try await work.finish(outcome)
        // A failure's 15 s retry comes first; a pause gets the trigger's 30 s.
        #expect(await timer() == (outcome == .failure ? 15 : 30))
        scheduler.stop()
    }

    @Test func triggerAfterTheGapRunsAtOnce() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.success)
        clock.advance(by: 30)
        #expect(scheduler.canTrigger)
        scheduler.trigger()
        #expect(scheduler.isInFlight)
        try await work.finish(.success)
        scheduler.stop()
    }

    /// E.g. Claude Code's login: a fetch on unlock finds it expired, the turn ending 20 s
    /// later must not wait for the 30-minute fallback.
    @Test func triggerBringsALaterDeadlineForward() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.retryAfter(1800))
        clock.advance(by: 20)
        scheduler.trigger()
        #expect(await timer() == 10)
        await fire(after: 10, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func triggerResumesAPause() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.paused)
        scheduler.trigger()
        #expect(await timer() == 30)
        await fire(after: 30, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func triggerWaitsForTheUserAndTheNetwork() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.retryAfter(1800))
        clock.advance(by: 60)

        scheduler.presenceChanged(isAway: true)
        #expect(!scheduler.canTrigger)
        scheduler.trigger()
        await settle()
        #expect(work.calls == 1, "no request while the Mac is locked")
        #expect(await timer() == nil)
        scheduler.presenceChanged(isAway: false)
        #expect(await timer() == 2, "due: runs once the user is back")

        network.isOnline = false
        scheduler.trigger()
        await settle()
        #expect(work.calls == 1)
        network.isOnline = true
        #expect(await timer() == 2)
        await fire(after: 2, scheduler)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test(arguments: [false, true])
    func aRateLimitDropsWhatWasAskedDuringTheRun(viaTrigger: Bool) async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        if viaTrigger { scheduler.trigger() } else { scheduler.refreshNow() }
        try await work.finish(.rateLimited(600))
        #expect(!scheduler.isInFlight, "the server said when")
        #expect(work.calls == 1)
        #expect(await timer() == 600)
        scheduler.stop()
    }

    @Test func aSlowFallbackKeepsARefreshAskedDuringTheRun() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        scheduler.refreshNow() // e.g. Weather: a city typed while the last lookup was running
        try await work.finish(.retryAfter(1800))
        #expect(scheduler.isInFlight)
        #expect(work.calls == 2)
        try await work.finish(.success)
        scheduler.stop()
    }

    @Test func triggerNeverBringsARateLimitForward() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        try await work.finish(.rateLimited(600))
        clock.advance(by: 60)
        scheduler.trigger()
        #expect(await timer() == 540)
        #expect(work.calls == 1)
        scheduler.refreshNow()
        #expect(scheduler.isInFlight, "a click still gets through")
        try await work.finish(.success)
        scheduler.stop()
    }

    // MARK: Lifecycle

    @Test func stopCancelsTheTimerAndStopsObservingTheNetwork() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        #expect(network.observerCount == 1)
        try await work.finish(.success)
        #expect(await timer() == 300)

        scheduler.stop()
        scheduler.stop() // twice is fine
        #expect(!scheduler.isRunning)
        #expect(network.observerCount == 0)
        #expect(await timer() == nil, "the sleep was cancelled")
        clock.advance(by: 3600)
        network.isOnline = false
        network.isOnline = true
        scheduler.refreshNow()
        scheduler.trigger()
        scheduler.presenceChanged(isAway: true)
        await settle()
        #expect(work.calls == 1, "nothing runs after stop")
    }

    @Test func aRunInFlightAtStopIsIgnored() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        await settle()
        scheduler.stop()
        #expect(!scheduler.isInFlight)
        try await work.finish(.success)
        #expect(scheduler.lastSuccess == nil)
        #expect(scheduler.lastOutcome == nil)
        #expect(await timer() == nil)
    }

    @Test func startAfterStopWorksAndIgnoresTheOldRun() async throws {
        let scheduler = makeScheduler()
        scheduler.start(isAway: false)
        await settle()
        scheduler.stop()
        scheduler.start(isAway: false)
        await settle()
        #expect(work.calls == 2)
        #expect(network.observerCount == 1)

        try await work.finish(.paused) // the run from before stop
        #expect(scheduler.isInFlight, "the old run's result doesn't end the new one")
        #expect(!scheduler.isPaused)
        try await work.finish(.failure)
        #expect(await timer() == 15)
        await fire(after: 15, scheduler)
        try await work.finish(.success)
        scheduler.stop()
        #expect(network.observerCount == 0)
    }
}
