import Foundation
import Testing
@testable import Notchinho

/// The socket server, alone and with the real hook script (`sh` + `nc`), in a temporary home
/// (see `TemporaryHome`). Every wait is bounded: a broken server fails the test, never hangs it.
@Suite("Hook server", .temporaryHome, .timeLimit(.minutes(1)))
final class ClaudeHookServerTests {
    private struct SocketError: Error { let errno: Int32 }

    private let events = Locked<[ClaudeHookServer.Event]>([])
    private let closedChannels = Locked<[ClaudeHookServer.ReplyChannel]>([])
    private var server: ClaudeHookServer!

    deinit {
        server?.stop()
    }

    private var socketPath: String {
        get throws { try temporaryHome().appendingPathComponent("s.sock").path }
    }

    private func startServer(at path: String) throws {
        let events = events, closed = closedChannels
        server = ClaudeHookServer(path: path,
                                  onEvent: { event in events.withValue { $0.append(event) } },
                                  onReplyChannelClosed: { channel in closed.withValue { $0.append(channel) } })
        try server.start()
    }

    private func line(_ name: String, _ json: [String: Any]) throws -> String {
        let payload = try JSONSerialization.data(withJSONObject: json).base64EncodedString()
        return "EVENT \(name) \(payload)\n"
    }

    private static func address(_ path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strlcpy($0, path, 104) }
        }
        return address
    }

    /// Connects like `nc -U`: sends the text, then half-closes.
    private func send(_ text: String, to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = Self.address(path)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            close(fd)
            throw SocketError(errno: code)
        }
        // A test must fail, not hang, if the server never answers.
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        Array(text.utf8).withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
        shutdown(fd, SHUT_WR)
        return fd
    }

    /// Everything the server writes back until it closes (or 10 s pass).
    private func readAll(_ fd: Int32) -> String {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            result.append(contentsOf: buffer[0..<count])
        }
        close(fd)
        return String(decoding: result, as: UTF8.self)
    }

    /// The reply channel of the first event, once it arrives.
    private func firstChannel() async throws -> ClaudeHookServer.ReplyChannel {
        #expect(await waitUntil { !self.events.current.isEmpty })
        return try #require(events.current.first?.replyChannel)
    }

    // MARK: Protocol

    @Test func deliversEventsWithTheirPayloadAndSender() async throws {
        let path = try socketPath
        try startServer(at: path)
        let fd = try send(try line("Stop", ["session_id": "s1"]), to: path)
        #expect(readAll(fd).isEmpty, "non-waiting events are closed without a reply")
        #expect(await waitUntil { self.events.current.count == 1 })

        let event = try #require(events.current.first)
        #expect(event.name == "Stop")
        #expect(event.replyChannel == nil)
        #expect(AgentHookEvent(name: event.name, payload: event.payload)?.sessionID == "s1")
        #expect(event.ancestors.first == getpid(), "the sender is this test process")
    }

    @Test(arguments: ClaudeHookServer.replyEvents.sorted())
    func waitingEventsGetTheReply(_ name: String) async throws {
        let path = try socketPath
        try startServer(at: path)
        let fd = try send(try line(name, ["session_id": "s1"]), to: path)
        server.reply(to: try await firstChannel(), with: Data(#"{"ok":true}"#.utf8))
        #expect(readAll(fd) == "{\"ok\":true}\n")
    }

    @Test func noDecisionClosesWithoutOutput() async throws {
        let path = try socketPath
        try startServer(at: path)
        let fd = try send(try line("PermissionRequest", [:]), to: path)
        server.reply(to: try await firstChannel(), with: nil)
        #expect(readAll(fd).isEmpty)
    }

    @Test func largeRepliesArriveWhole() async throws {
        let path = try socketPath
        try startServer(at: path)
        let fd = try send(try line("AskUserQuestion", [:]), to: path)
        let big = "{\"x\":\"" + String(repeating: "a", count: 300_000) + "\"}"
        server.reply(to: try await firstChannel(), with: Data(big.utf8))
        #expect(readAll(fd) == big + "\n")
    }

    @Test func largePayloadsArriveWhole() async throws {
        let path = try socketPath
        try startServer(at: path)
        let content = String(repeating: "x", count: 2_000_000)
        _ = readAll(try send(try line("PostToolUse", ["tool_response": content]), to: path))
        #expect(await waitUntil { !self.events.current.isEmpty })
        let json = try JSONSerialization.jsonObject(with: try #require(events.current.first?.payload)) as? [String: Any]
        #expect((json?["tool_response"] as? String)?.count == content.count)
    }

    @Test func aHookThatGoesAwayIsReported() async throws {
        let path = try socketPath
        try startServer(at: path)
        let fd = try send(try line("PermissionRequest", [:]), to: path)
        let channel = try await firstChannel()
        close(fd) // Esc in Claude Code kills the hook
        #expect(await waitUntil(timeout: 8) { self.closedChannels.current == [channel] })
    }

    @Test func malformedLinesAreDropped() async throws {
        let path = try socketPath
        try startServer(at: path)
        _ = readAll(try send("HELLO there\n", to: path))
        _ = readAll(try send("EVENT Stop not-base64!!\n", to: path))
        // The server handled (and closed) both before this one connected, on its one queue.
        _ = readAll(try send(try line("Stop", ["session_id": "sentinel"]), to: path))
        #expect(await waitUntil { !self.events.current.isEmpty })
        let delivered = events.current.map { AgentHookEvent(name: $0.name, payload: $0.payload)?.sessionID }
        #expect(delivered == ["sentinel"])
    }

    @Test func replyChannelsAreNeverReused() async throws {
        let path = try socketPath
        try startServer(at: path)
        for sent in 1...2 {
            let fd = try send(try line("PermissionRequest", [:]), to: path)
            #expect(await waitUntil { self.events.current.count == sent })
            server.reply(to: try #require(events.current.last?.replyChannel), with: nil)
            _ = readAll(fd)
        }
        server.stop()
        try startServer(at: path) // a restarted server continues the sequence
        let fd = try send(try line("PermissionRequest", [:]), to: path)
        #expect(await waitUntil { self.events.current.count == 3 })
        let channels = events.current.compactMap(\.replyChannel)
        #expect(Set(channels).count == 3)
        server.reply(to: try #require(channels.last), with: nil)
        _ = readAll(fd)
    }

    // MARK: Ownership of the socket

    @Test func aSecondInstanceDoesNotTakeOverTheSocket() throws {
        let path = try socketPath
        try startServer(at: path)
        let second = ClaudeHookServer(path: path, onEvent: { _ in }, onReplyChannelClosed: { _ in })
        #expect(throws: ClaudeHookServer.AlreadyRunning.self) { try second.start() }
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func stopRemovesItsSocket() throws {
        let path = try socketPath
        try startServer(at: path)
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
        server = nil
    }

    /// If another process replaced the socket file, stop() leaves the new one alone.
    @Test func stopLeavesASocketItDoesNotOwn() throws {
        let path = try socketPath
        try startServer(at: path)
        unlink(path)
        let other = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(other) }
        var address = Self.address(path)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(other, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)

        server.stop()
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func socketIsPrivateToTheUser() throws {
        let path = try socketPath
        try startServer(at: path)
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    // MARK: The real hook script

    /// Runs the installed script like Claude Code does: JSON on stdin, event name as argument.
    /// If it is still running after `deadline`, `giveUp` runs (stopping the server, which
    /// closes the connection `nc` waits on) and the test fails.
    private static func runScript(_ event: String, stdin json: String, deadline: TimeInterval = 20,
                                  giveUp: @Sendable () -> Void = {}) async throws -> (output: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [ClaudeHookInstaller.scriptURL.path, event]
        process.environment = ["HOME": ClaudeHookInstaller.home.path, "PATH": "/usr/bin:/bin"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(json.utf8))
        try input.fileHandleForWriting.close()
        if !(await waitUntil(timeout: deadline) { !process.isRunning }) {
            Issue.record("the hook script was still running after \(deadline) s")
            giveUp()
            process.terminate()
            _ = await waitUntil { !process.isRunning }
        }
        // The output is a line at most, so it fits the pipe until we read it here.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return (String(decoding: data, as: UTF8.self), process.terminationStatus)
    }

    /// Installs the script in the temporary home and starts the server on its socket.
    private func installScriptAndServer() throws -> ClaudeHookServer {
        try ClaudeHookInstaller.install()
        try startServer(at: ClaudeHookInstaller.socketPath)
        return server
    }

    @Test func scriptRelaysTheDecisionToClaudeCode() async throws {
        let server = try installScriptAndServer()
        async let result = Self.runScript("PermissionRequest", stdin: #"{"session_id":"s1","tool_name":"Bash"}"#,
                                          giveUp: { server.stop() })
        server.reply(to: try await firstChannel(), with: Data(#"{"decision":"allow"}"#.utf8))
        #expect(try await result.output == "{\"decision\":\"allow\"}\n")
        #expect(try await result.status == 0)
        let payload = try #require(events.current.first?.payload)
        #expect(AgentHookEvent(name: "PermissionRequest", payload: payload)?.toolName == "Bash")
    }

    /// The user can take their time: the script waits for the notch (up to the approval
    /// timeout), not just a moment.
    @Test func scriptWaitsForASlowAnswer() async throws {
        let server = try installScriptAndServer()
        async let result = Self.runScript("AskUserQuestion", stdin: #"{"session_id":"s1"}"#, giveUp: { server.stop() })
        let channel = try await firstChannel()
        try await Task.sleep(for: .seconds(2.5))
        server.reply(to: channel, with: Data(#"{"answer":"late"}"#.utf8))
        #expect(try await result.output == "{\"answer\":\"late\"}\n")
    }

    @Test func scriptPrintsNothingForOtherEvents() async throws {
        let server = try installScriptAndServer()
        let result = try await Self.runScript("Stop", stdin: #"{"session_id":"s1"}"#, giveUp: { server.stop() })
        #expect(result.output.isEmpty)
        #expect(result.status == 0)
        #expect(await waitUntil { self.events.current.first?.name == "Stop" })
    }

    @Test func scriptIsHarmlessWhenTheAppIsNotRunning() async throws {
        try ClaudeHookInstaller.install()
        let started = Date()
        let result = try await Self.runScript("PermissionRequest", stdin: "{}")
        #expect(result.output.isEmpty)
        #expect(result.status == 0)
        #expect(Date().timeIntervalSince(started) < 2)
    }
}
