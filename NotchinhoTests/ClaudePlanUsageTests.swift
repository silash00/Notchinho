import Foundation
import Testing
@testable import Notchinho

/// Reading Claude Code's login through `security`, with a fake `security` (a shell script) so
/// the real Keychain is never touched, the in-memory token cache, and how a fetch uses it
/// (against a fake usage endpoint, never the real one).
@Suite("Claude Code login", .timeLimit(.minutes(1)))
final class ClaudePlanUsageTests {
    private let folder: URL

    init() throws {
        folder = try makeTemporaryFolder()
        _ = FakeUsageAPI.install
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A fake `security` that logs each run's arguments (to count Keychain reads) and runs
    /// `body`. It keeps the real argument list.
    private func reader(_ body: String, timeout: TimeInterval = 10) throws -> ClaudeCredentialsReader {
        let script = folder.appendingPathComponent("security-\(UUID().uuidString.prefix(8))")
        try "#!/bin/sh\necho \"$*\" >> '\(runsFile.path)'\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return ClaudeCredentialsReader(executable: script, timeout: timeout)
    }

    private var runsFile: URL { folder.appendingPathComponent("runs") }

    private var runLines: [Substring] {
        ((try? String(contentsOf: runsFile, encoding: .utf8)) ?? "").split(separator: "\n")
    }

    private var runs: Int { runLines.count }

    /// Prints a credentials file the way `security -w` does; `expiresIn` nil leaves out `expiresAt`.
    private func printing(token: String = "tok-1", expiresIn: TimeInterval?) -> String {
        let expiry = expiresIn.map { ", \"expiresAt\": \(Int((Date().timeIntervalSince1970 + $0) * 1000))" } ?? ""
        return "echo '{\"claudeAiOauth\": {\"accessToken\": \"\(token)\"\(expiry)}}'"
    }

    /// A Keychain whose token can change between reads, as when Claude Code signs in again.
    private var tokenFile: URL { folder.appendingPathComponent("token") }

    private func keychain(holding token: String) throws -> ClaudeTokenStore {
        try token.write(to: tokenFile, atomically: true, encoding: .utf8)
        let expiry = Int((Date().timeIntervalSince1970 + 3600) * 1000)
        let body = "printf '{\"claudeAiOauth\": {\"accessToken\": \"%s\", \"expiresAt\": \(expiry)}}' \"$(cat '\(tokenFile.path)')\""
        return ClaudeTokenStore(reader: try reader(body))
    }

    private func uniqueToken() -> String { "tok-\(UUID().uuidString)" }

    // MARK: - Reading the Keychain

    @Test func asksSecurityForTheClaudeCodeItem() throws {
        _ = try reader(printing(expiresIn: 3600)).read()
        #expect(runLines == ["find-generic-password -s Claude Code-credentials -w"])
    }

    @Test func readsTheToken() throws {
        let credentials = try reader(printing(expiresIn: 3600)).read()
        #expect(credentials.accessToken == "tok-1")
        #expect(credentials.expiresAt.map { abs($0.timeIntervalSinceNow - 3600) < 5 } == true, "milliseconds")
    }

    @Test func readsAHexEncodedSecret() throws {
        // `security -w` prints a secret with any byte outside printable ASCII as hex.
        let json = #"{"claudeAiOauth":{"accessToken":"tok-hex"},"mcpOAuth":{"Agenda é":{}}}"#
        let hex = Data(json.utf8).map { String(format: "%02x", $0) }.joined()
        #expect(try reader("echo \(hex)").read().accessToken == "tok-hex")
    }

    @Test func missingItemMeansNotSignedIn() throws {
        #expect(throws: ClaudePlanUsageError.noCredentials) { try reader("exit 44").read() }
    }

    @Test func anyOtherFailureIsDenied() throws {
        #expect(throws: ClaudePlanUsageError.keychainDenied) { try reader("exit 1").read() }
        let missing = ClaudeCredentialsReader(executable: folder.appendingPathComponent("nope"))
        #expect(throws: ClaudePlanUsageError.keychainDenied) { try missing.read() }
    }

    @Test func unexpectedContentMeansNotSignedIn() throws {
        #expect(throws: ClaudePlanUsageError.noCredentials) { try reader("echo '{}'").read() }
        #expect(throws: ClaudePlanUsageError.noCredentials) { try reader("echo not-json").read() }
    }

    @Test func givesUpOnAPromptNobodyAnswers() throws {
        // `exec`, so the terminated process is the one holding the pipe.
        let started = Date()
        #expect(throws: ClaudePlanUsageError.keychainDenied) { try reader("exec sleep 10", timeout: 0.5).read() }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    // MARK: - Keeping the token

    @Test func expiredTokenIsNotSent() async throws {
        let store = ClaudeTokenStore(reader: try reader(printing(expiresIn: -60)))
        await #expect(throws: ClaudePlanUsageError.expired) { try await store.read() }
        #expect(store.kept == nil)
    }

    @Test func keepsTheTokenUntilItExpires() async throws {
        let store = ClaudeTokenStore(reader: try reader(printing(expiresIn: 3600)))
        #expect(try await store.read() == "tok-1")
        #expect(store.kept == "tok-1")
        store.invalidate()
        #expect(store.kept == nil)
    }

    @Test func doesNotKeepATokenWithoutAnExpiry() async throws {
        let store = ClaudeTokenStore(reader: try reader(printing(expiresIn: nil)))
        _ = try await store.read()
        #expect(store.kept == nil)
    }

    @Test func doesNotKeepATokenCloseToExpiry() async throws {
        let store = ClaudeTokenStore(reader: try reader(printing(expiresIn: 30)))
        _ = try await store.read()
        #expect(store.kept == nil, "a token in its last minute isn't kept")
    }

    /// A read can't be cancelled (it may wait on a Keychain prompt): one abandoned by
    /// switching plan limits off and on must not let a second `security` (and prompt) start.
    @Test func concurrentReadsShareOneSecurityRun() async throws {
        let store = ClaudeTokenStore(reader: try reader("sleep 1\n" + printing(expiresIn: 3600)))
        async let first = store.read()
        async let second = store.read()
        #expect(try await [first, second] == ["tok-1", "tok-1"])
        #expect(runs == 1)
        #expect(store.kept == "tok-1")
        _ = try await store.read()
        #expect(runs == 2, "a read after the shared one runs `security` again")
    }

    @Test func aReadRunningWhenInvalidatedIsNotKept() async throws {
        let store = ClaudeTokenStore(reader: try reader("sleep 1\n" + printing(expiresIn: 3600)))
        async let token = store.read()
        // Let the read start, then forget the token as switching plan limits off does.
        #expect(await waitUntil { self.runs == 1 })
        store.invalidate()
        #expect(try await token == "tok-1", "whoever waits still gets it")
        #expect(store.kept == nil)
        _ = try await store.read()
        #expect(runs == 2, "the next read goes to the Keychain again")
    }

    @Test func failuresAreNotKept() async throws {
        let store = ClaudeTokenStore(reader: try reader("exit 1"))
        await #expect(throws: ClaudePlanUsageError.keychainDenied) { try await store.read() }
        #expect(store.kept == nil)
    }

    // MARK: - Fetching

    @Test func readsTheKeychainOncePerToken() async throws {
        let token = uniqueToken()
        FakeUsageAPI.accept(token)
        let store = try keychain(holding: token)
        #expect(try await ClaudePlanUsageClient.fetch(tokens: store).session?.percent == 42)
        _ = try await ClaudePlanUsageClient.fetch(tokens: store)
        #expect(runs == 1)
    }

    @Test func refusedTokenIsReadAgainNextTime() async throws {
        let store = try keychain(holding: uniqueToken())
        await #expect(throws: ClaudePlanUsageError.unauthorized) { try await ClaudePlanUsageClient.fetch(tokens: store) }
        #expect(runs == 1, "a token just read isn't read again right away")
        #expect(store.kept == nil)
        await #expect(throws: ClaudePlanUsageError.unauthorized) { try await ClaudePlanUsageClient.fetch(tokens: store) }
        #expect(runs == 2)
    }

    @Test func refusedKeptTokenGivesWayToANewLogin() async throws {
        let old = uniqueToken(), new = uniqueToken()
        FakeUsageAPI.accept(old)
        let store = try keychain(holding: old)
        _ = try await ClaudePlanUsageClient.fetch(tokens: store)
        // Claude Code signed in again: the old token is refused, the Keychain has a new one.
        FakeUsageAPI.refuse(old)
        FakeUsageAPI.accept(new)
        try new.write(to: tokenFile, atomically: true, encoding: .utf8)
        #expect(try await ClaudePlanUsageClient.fetch(tokens: store).session?.percent == 42)
        #expect(runs == 2)
        #expect(store.kept == new)
    }

    @Test func refusedKeptTokenIsRetriedOnlyOnce() async throws {
        let token = uniqueToken()
        FakeUsageAPI.accept(token)
        let store = try keychain(holding: token)
        _ = try await ClaudePlanUsageClient.fetch(tokens: store)
        FakeUsageAPI.refuse(token)
        await #expect(throws: ClaudePlanUsageError.unauthorized) { try await ClaudePlanUsageClient.fetch(tokens: store) }
        #expect(runs == 2, "same token in the Keychain: no second request")
        #expect(store.kept == nil)
    }
}

/// Stands in for api.anthropic.com in this test process: 200 for accepted tokens, 401 for any
/// other. Tests use unique tokens, so they can share it while running in parallel.
private final class FakeUsageAPI: URLProtocol, @unchecked Sendable {
    private static let accepted = Locked<Set<String>>([])

    /// Registered once and never removed: unregistering while another test is fetching would
    /// send its request to the real endpoint.
    static let install: Void = { URLProtocol.registerClass(FakeUsageAPI.self) }()

    static func accept(_ token: String) { _ = accepted.withValue { $0.insert(token) } }
    static func refuse(_ token: String) { _ = accepted.withValue { $0.remove(token) } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "api.anthropic.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let status = Self.accepted.current.contains(token) ? 200 : 401
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"five_hour": {"utilization": 42}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
