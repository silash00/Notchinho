import Foundation
import Testing
@testable import Notchinho

/// A short, unique folder under /tmp. Unix socket paths are limited to 104 bytes, so the
/// usual (long) temporary directory can't hold a socket.
func makeTemporaryFolder() throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/nt-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Gives each test its own temporary home folder, removed afterwards: the hook installer's
/// paths (settings.json, script, socket) all point inside it. It is a task-local value, so
/// tests that use it can run in parallel. Read it in the test with `ClaudeHookInstaller.home`.
///
/// A test that writes Claude Code settings without this trait fails (the installer refuses
/// the real home under tests) instead of touching ~/.claude.
struct TemporaryHome: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        // Called once for the suite (no test case) and once per test case; only the latter
        // gets a home, so tests never share one.
        guard testCase != nil else { return try await function() }
        let home = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        try await ClaudeHookInstaller.$home.withValue(home) {
            try await function()
        }
    }
}

extension Trait where Self == TemporaryHome {
    static var temporaryHome: Self { TemporaryHome() }
}

/// The running test's temporary home (see `TemporaryHome`). Fails the test rather than
/// return the real home.
func temporaryHome() throws -> URL {
    let home = ClaudeHookInstaller.home
    try #require(home.path.hasPrefix("/tmp/nt-"), "the test needs the .temporaryHome trait")
    return home
}

/// Thread-safe value holder for callbacks that run on other queues.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value { withValue { $0 } }
}

/// Polls `condition` (on the caller's actor) until it holds, `timeout` passes or the task is
/// cancelled.
func waitUntil(timeout: TimeInterval = 5, isolation: isolated (any Actor)? = #isolation,
               _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline, !Task.isCancelled {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

/// Lets every job already queued on the main actor run (and whatever those queue in turn), so
/// a test can check that something did *not* happen. Fakes here never touch real time.
@MainActor
func settle() async {
    for _ in 0..<50 { await Task.yield() }
}

extension Duration {
    var seconds: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) * 1e-18
    }
}

/// A network the test switches on and off.
@MainActor
final class FakeNetwork: NetworkStatus {
    private var observers: [UUID: @MainActor (Bool) -> Void] = [:]
    var isOnline = true {
        didSet { if isOnline != oldValue { observers.values.forEach { $0(isOnline) } } }
    }
    var observerCount: Int { observers.count }

    func addObserver(_ handler: @escaping @MainActor (Bool) -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }

    func removeObserver(_ token: UUID) { observers[token] = nil }

    /// The path changed but the report hasn't arrived yet (as on wake).
    func goOfflineSilently() {
        let saved = observers
        observers = [:]
        isOnline = false
        observers = saved
    }
}

/// Time that only moves when the test says so. Sleeps are recorded and wait until `advance`
/// passes their deadline (or their task is cancelled): nothing ever waits for real.
@MainActor
final class FakeClock {
    private struct Sleeper {
        let deadline: Date
        let continuation: CheckedContinuation<Void, any Error>
    }

    private(set) var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private var sleepers: [Int: Sleeper] = [:]
    private var nextID = 0

    var refreshClock: RefreshClock {
        RefreshClock(now: { [unowned self] in now }, sleep: { [unowned self] in try await sleep(for: $0) })
    }

    /// Seconds from now to each pending sleep's deadline, soonest first.
    var pendingDelays: [TimeInterval] {
        sleepers.values.map { $0.deadline.timeIntervalSince(now) }.sorted()
    }

    /// Moves time on and wakes the sleeps due by then (soonest first). The woken tasks run
    /// once the test yields.
    func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        // A hair of slack: deadlines go through `Duration` and back.
        let due = sleepers.filter { $0.value.deadline <= now.addingTimeInterval(0.001) }
            .sorted { $0.value.deadline < $1.value.deadline }
        for (id, sleeper) in due {
            sleepers[id] = nil
            sleeper.continuation.resume()
        }
    }

    /// Moves time on without waking any sleep: the timer hasn't fired yet.
    func jump(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }

    private func sleep(for duration: Duration) async throws {
        let id = nextID
        nextID += 1
        let deadline = now.addingTimeInterval(duration.seconds)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                register(id, deadline: deadline, continuation: continuation)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.cancelSleep(id) }
        }
    }

    private func register(_ id: Int, deadline: Date, continuation: CheckedContinuation<Void, any Error>) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
        } else {
            sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
        }
    }

    private func cancelSleep(_ id: Int) {
        sleepers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }
}
