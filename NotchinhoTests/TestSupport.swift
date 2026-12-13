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
