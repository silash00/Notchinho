import Foundation
import os

/// One rate-limit window ("five_hour" session or "seven_day" week).
struct ClaudeUsageWindow: Sendable, Equatable {
    /// Percent of the window used, 0–100.
    var percent: Double
    var resetsAt: Date?
}

struct ClaudePlanUsage: Sendable, Equatable {
    var session: ClaudeUsageWindow?
    var week: ClaudeUsageWindow?
}

enum ClaudePlanUsageError: Error, Equatable {
    case noCredentials
    case keychainDenied
    case expired
    case unauthorized
    case rateLimited(until: Date)
    case badResponse(Int)
    case network

    var message: String {
        switch self {
        case .noCredentials: "Sign in to Claude Code first"
        case .keychainDenied: "Keychain access denied"
        case .expired, .unauthorized: "Open Claude Code to refresh login"
        case .rateLimited: "Rate limited, retrying later"
        case .badResponse(let code): "Usage API error (\(code))"
        case .network: "Offline"
        }
    }
}

/// Reads plan limits the same way Claude Code's `/usage` does: the OAuth usage endpoint,
/// authenticated with the token Claude Code stores in the login Keychain.
///
/// The endpoint is undocumented and may change. The token is only read (never refreshed,
/// which would rotate Claude Code's credentials) and is only sent to api.anthropic.com.
enum ClaudePlanUsageClient {
    private static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let betaHeader = "oauth-2025-04-20"

    static func fetch(tokens: ClaudeTokenStore = .shared) async throws(ClaudePlanUsageError) -> ClaudePlanUsage {
        let kept = tokens.kept
        let token: String
        if let kept { token = kept } else { token = try await tokens.read() }
        do throws(ClaudePlanUsageError) {
            return try await usage(token: token, tokens: tokens)
        } catch .unauthorized where kept != nil {
            // Claude Code may have replaced the kept token (signed in again): try the one in
            // the Keychain now, once.
            let fresh = try await tokens.read()
            guard fresh != token else {
                tokens.invalidate()
                throw .unauthorized
            }
            return try await usage(token: fresh, tokens: tokens)
        }
    }

    private static func usage(token: String, tokens: ClaudeTokenStore) async throws(ClaudePlanUsageError) -> ClaudePlanUsage {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue("Notchinho/\(appVersion) (macOS)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirects.shared)
        } catch {
            throw .network
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200:
            return try decode(data)
        case 401, 403:
            // Revoked or replaced (signed in again): never send it again.
            tokens.invalidate()
            throw .unauthorized
        case 429:
            let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
                .flatMap(TimeInterval.init) ?? 15 * 60
            throw .rateLimited(until: Date().addingTimeInterval(retryAfter))
        default:
            throw .badResponse(status)
        }
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static func decode(_ data: Data) throws(ClaudePlanUsageError) -> ClaudePlanUsage {
        struct Window: Decodable {
            let utilization: Double?
            let resets_at: String?
        }
        struct Body: Decodable {
            let five_hour: Window?
            let seven_day: Window?
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { throw .badResponse(200) }

        func window(_ raw: Window?) -> ClaudeUsageWindow? {
            guard let raw, let utilization = raw.utilization else { return nil }
            return ClaudeUsageWindow(percent: min(max(utilization, 0), 100), resetsAt: raw.resets_at.flatMap(parseDate))
        }
        return ClaudePlanUsage(session: window(body.five_hour), week: window(body.seven_day))
    }

    private static func parseDate(_ string: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFraction.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }
}

/// Refuses redirects, so the login token is only ever sent to api.anthropic.com.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirects()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

/// Claude Code's login as stored in the Keychain (the parts the usage endpoint needs).
struct ClaudeCredentials: Sendable {
    var accessToken: String
    var expiresAt: Date?
}

/// Reads Claude Code's login with `/usr/bin/security`, the tool Claude Code itself uses.
///
/// Claude Code rewrites its "Claude Code-credentials" item with `security` every time it
/// refreshes the token (about every 8 h), and that rewrite resets the item's access list to
/// `security` alone: an "Always Allow" given to Notchinho was dropped each time, and macOS
/// asked for the password again. Reading through `security` uses the access the item grants
/// to Claude Code's own tool, so there is normally no prompt. Read-only: nothing is ever written.
struct ClaudeCredentialsReader: Sendable {
    var executable = URL(fileURLWithPath: "/usr/bin/security")
    /// `-w` prints only the secret, so it only ever travels through the stdout pipe.
    var arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
    /// Generous on purpose: an item whose access list doesn't include `security` still shows
    /// a Keychain prompt, and the user may take a while to answer it.
    var timeout: TimeInterval = 60

    /// `security`'s exit status when the item doesn't exist.
    private static let itemNotFound: Int32 = 44

    /// Blocks until `security` exits (up to `timeout`): call it on a thread that may wait.
    func read() throws(ClaudePlanUsageError) -> ClaudeCredentials {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            notchLog.notice("claude login: security didn't launch")
            throw .keychainDenied
        }

        // Gives up on a prompt nobody answers. A clean exit that wins the race still counts:
        // the outcome is judged only by how the process ended.
        let watchdog = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        // Drain the pipe before waiting: a full pipe would block `security` forever.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()

        let status = process.terminationStatus
        guard process.terminationReason == .exit else {
            notchLog.notice("claude login: security ended by signal \(status, privacy: .public)")
            throw .keychainDenied
        }
        switch status {
        case 0:
            return try Self.parse(data)
        case Self.itemNotFound:
            throw .noCredentials
        default:
            notchLog.notice("claude login: security exited with \(status, privacy: .public)")
            throw .keychainDenied
        }
    }

    static func parse(_ output: Data) throws(ClaudePlanUsageError) -> ClaudeCredentials {
        struct File: Decodable {
            struct OAuth: Decodable {
                let accessToken: String?
                let expiresAt: Double?
            }
            let claudeAiOauth: OAuth?
        }
        guard var text = String(data: output, encoding: .utf8) else { throw .noCredentials }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // `security -w` prints the secret as hex when it has any byte outside printable ASCII:
        // one accented character anywhere in the JSON (an MCP server's name, say) is enough.
        if !text.hasPrefix("{"), let decoded = Data(hex: text), let json = String(data: decoded, encoding: .utf8) {
            text = json
        }
        guard let file = try? JSONDecoder().decode(File.self, from: Data(text.utf8)),
              let oauth = file.claudeAiOauth,
              let token = oauth.accessToken, !token.isEmpty else { throw .noCredentials }
        // Claude Code stores `expiresAt` in milliseconds.
        return ClaudeCredentials(accessToken: token,
                                 expiresAt: oauth.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) })
    }
}

/// Keeps the token in memory until shortly before it expires, so the Keychain is read about
/// once per token (every ~8 h) instead of on every 5-minute poll.
///
/// Concurrent reads share one run of `security`. A read can't be cancelled (it may sit on a
/// Keychain prompt for up to a minute), so a fetch abandoned by switching plan limits off and
/// on again, or the module, would otherwise leave it running while the next one starts a
/// second and stacks a second prompt.
final class ClaudeTokenStore: Sendable {
    static let shared = ClaudeTokenStore(reader: ClaudeCredentialsReader())

    /// A token this close to expiring is read again rather than sent.
    private static let expiryMargin: TimeInterval = 60

    private struct State: Sendable {
        var cached: ClaudeCredentials?
        var inFlight: Task<Result<ClaudeCredentials, ClaudePlanUsageError>, Never>?
        /// Bumped by `invalidate()`: a read that started before it doesn't keep its token.
        var generation = 0
    }

    private let reader: ClaudeCredentialsReader
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(reader: ClaudeCredentialsReader) {
        self.reader = reader
    }

    /// The token read earlier, unless it's about to expire.
    var kept: String? {
        guard let credentials = state.withLock({ $0.cached }), let expiresAt = credentials.expiresAt,
              expiresAt.addingTimeInterval(-Self.expiryMargin) > Date() else { return nil }
        return credentials.accessToken
    }

    /// Reads the Keychain (or joins the read already running) and keeps the token until it
    /// expires.
    func read() async throws(ClaudePlanUsageError) -> String {
        let reader = reader
        let task = state.withLock { state in
            // Joined even if it began before `invalidate()`: never two `security` at once.
            if let inFlight = state.inFlight { return inFlight }
            let generation = state.generation
            let task = Task.detached { [self] in
                // `security` can wait on a prompt for up to a minute: block a GCD thread, not
                // one of Swift's few cooperative ones.
                let result = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(returning: Result { () throws(ClaudePlanUsageError) in try reader.read() })
                    }
                }
                readFinished(result, generation: generation)
                return result
            }
            state.inFlight = task
            return task
        }
        let credentials = try await task.value.get()
        if let expiresAt = credentials.expiresAt, expiresAt <= Date() { throw .expired }
        return credentials.accessToken
    }

    private func readFinished(_ result: Result<ClaudeCredentials, ClaudePlanUsageError>, generation: Int) {
        state.withLock { state in
            state.inFlight = nil
            guard case .success(let credentials) = result else { return }
            if let expiresAt = credentials.expiresAt, expiresAt <= Date() {
                state.cached = nil // expired: never send it
                return
            }
            // Forgotten while it was being read (switched off, or a new login is expected).
            guard state.generation == generation else { return }
            // Without an expiry there's no telling when it goes stale: read it every time.
            state.cached = credentials.expiresAt == nil ? nil : credentials
        }
    }

    /// Forgets the token (refused by the server, the module was switched off, a new login is
    /// expected): the next fetch reads the Keychain again. A read already running still
    /// answers whoever is waiting for it, but its token isn't kept.
    func invalidate() {
        state.withLock { state in
            state.cached = nil
            state.generation &+= 1
        }
    }
}

private extension Data {
    /// Decodes an even-length string of hex digits; nil for anything else.
    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard !digits.isEmpty, digits.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.init(bytes)
    }
}
