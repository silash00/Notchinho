import Foundation

/// A short, unique folder under /tmp. Unix socket paths are limited to 104 bytes, so the
/// usual (long) temporary directory can't hold a socket.
func makeTemporaryFolder() throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/nt-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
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

/// Polls `condition` until it holds or `timeout` passes.
func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

import Testing

/// Suites that change `ClaudeHookInstaller.home` (global state) are nested here so they
/// never run at the same time.
@Suite(.serialized) enum InstallerHomeSuites {}
