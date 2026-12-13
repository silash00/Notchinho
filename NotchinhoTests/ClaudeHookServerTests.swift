import Foundation
import Testing
@testable import Notchinho

/// The socket server, alone and with the real hook script (`sh` + `nc`), on a temporary path.
extension InstallerHomeSuites {
@Suite("Hook server")
final class ClaudeHookServerTests {
    private let folder: URL
    private let events = Locked<[ClaudeHookServer.Event]>([])
    private let closedChannels = Locked<[ClaudeHookServer.ReplyChannel]>([])
    private var server: ClaudeHookServer!

    init() throws {
        folder = try makeTemporaryFolder()
    }

    deinit {
        server?.stop()
        ClaudeHookInstaller.home = FileManager.default.homeDirectoryForCurrentUser
        try? FileManager.default.removeItem(at: folder)
    }

    private func startServer(at path: String) throws {
        let events = events, closed = closedChannels
        server = ClaudeHookServer(path: path,
                                  onEvent: { event in events.withValue { $0.append(event) } },
                                  onReplyChannelClosed: { channel in closed.withValue { $0.append(channel) } })
        try server.start()
    }

    private func line(_ name: String, _ json: [String: Any]) -> String {
        let payload = try! JSONSerialization.data(withJSONObject: json).base64EncodedString()
        return "EVENT \(name) \(payload)\n"
    }

    /// Connects like `nc -U`: sends the text, then half-closes.
    private func send(_ text: String, to path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strlcpy($0, path, 104) }
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        precondition(connected == 0, "connect failed: \(errno)")
        // A test must fail, not hang, if the server never answers.
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        Array(text.utf8).withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
        shutdown(fd, SHUT_WR)
        return fd
    }

    /// Everything the server writes back until it closes.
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

    private var socketPath: String { folder.appendingPathComponent("s.sock").path }

    // MARK: Protocol

    @Test func deliversEventsWithTheirPayloadAndSender() async throws {
        try startServer(at: socketPath)
        let fd = send(line("Stop", ["session_id": "s1"]), to: socketPath)
        #expect(readAll(fd).isEmpty, "non-waiting events are closed without a reply")
        #expect(await waitUntil { self.events.current.count == 1 })

        let event = try #require(events.current.first)
        #expect(event.name == "Stop")
        #expect(event.replyChannel == nil)
        #expect(AgentHookEvent(name: event.name, payload: event.payload)?.sessionID == "s1")
        #expect(event.ancestors.first == getpid(), "the sender is this test process")
    }

    @Test func waitingEventsGetTheReply() async throws {
        try startServer(at: socketPath)
        for name in ClaudeHookServer.replyEvents {
            events.withValue { $0.removeAll() }
            let fd = send(line(name, ["session_id": "s1"]), to: socketPath)
            #expect(await waitUntil { !self.events.current.isEmpty })
            let channel = try #require(events.current.first?.replyChannel, "\(name) waits for a reply")
            server.reply(to: channel, with: Data("{\"ok\":true}".utf8))
            #expect(readAll(fd) == "{\"ok\":true}\n")
        }
    }

    @Test func noDecisionClosesWithoutOutput() async throws {
        try startServer(at: socketPath)
        let fd = send(line("PermissionRequest", [:]), to: socketPath)
        #expect(await waitUntil { !self.events.current.isEmpty })
        server.reply(to: try #require(events.current.first?.replyChannel), with: nil)
        #expect(readAll(fd).isEmpty)
    }

    @Test func largeRepliesArriveWhole() async throws {
        try startServer(at: socketPath)
        let fd = send(line("AskUserQuestion", [:]), to: socketPath)
        #expect(await waitUntil { !self.events.current.isEmpty })
        let big = "{\"x\":\"" + String(repeating: "a", count: 300_000) + "\"}"
        server.reply(to: try #require(events.current.first?.replyChannel), with: Data(big.utf8))
        #expect(readAll(fd) == big + "\n")
    }

    @Test func largePayloadsArriveWhole() async throws {
        try startServer(at: socketPath)
        let content = String(repeating: "x", count: 2_000_000)
        _ = readAll(send(line("PostToolUse", ["tool_response": content]), to: socketPath))
        #expect(await waitUntil { !self.events.current.isEmpty })
        let json = try JSONSerialization.jsonObject(with: try #require(events.current.first?.payload)) as? [String: Any]
        #expect((json?["tool_response"] as? String)?.count == content.count)
    }

    @Test func aHookThatGoesAwayIsReported() async throws {
        try startServer(at: socketPath)
        let fd = send(line("PermissionRequest", [:]), to: socketPath)
        #expect(await waitUntil { !self.events.current.isEmpty })
        let channel = try #require(events.current.first?.replyChannel)
        close(fd) // Esc in Claude Code kills the hook
        #expect(await waitUntil(timeout: 8) { self.closedChannels.current == [channel] })
    }

    @Test func malformedLinesAreDropped() async throws {
        try startServer(at: socketPath)
        _ = readAll(send("HELLO there\n", to: socketPath))
        _ = readAll(send("EVENT Stop not-base64!!\n", to: socketPath))
        try? await Task.sleep(for: .milliseconds(300))
        #expect(events.current.isEmpty)
    }

    @Test func replyChannelsAreNeverReused() async throws {
        try startServer(at: socketPath)
        for sent in 1...2 {
            let fd = send(line("PermissionRequest", [:]), to: socketPath)
            #expect(await waitUntil { self.events.current.count == sent })
            server.reply(to: try #require(events.current.last?.replyChannel), with: nil)
            _ = readAll(fd)
        }
        server.stop()
        try startServer(at: socketPath) // a restarted server continues the sequence
        let fd = send(line("PermissionRequest", [:]), to: socketPath)
        #expect(await waitUntil { self.events.current.count == 3 })
        let channels = events.current.compactMap(\.replyChannel)
        #expect(Set(channels).count == 3)
        server.reply(to: channels[2], with: nil)
        _ = readAll(fd)
    }

    // MARK: Ownership of the socket

    @Test func aSecondInstanceDoesNotTakeOverTheSocket() throws {
        try startServer(at: socketPath)
        let second = ClaudeHookServer(path: socketPath, onEvent: { _ in }, onReplyChannelClosed: { _ in })
        #expect(throws: ClaudeHookServer.AlreadyRunning.self) { try second.start() }
        #expect(FileManager.default.fileExists(atPath: socketPath))
    }

    @Test func stopRemovesOnlyItsOwnSocket() throws {
        try startServer(at: socketPath)
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socketPath))
        server = nil
    }

    @Test func socketIsPrivateToTheUser() throws {
        try startServer(at: socketPath)
        let mode = try FileManager.default.attributesOfItem(atPath: socketPath)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    // MARK: The real hook script

    /// Runs the installed script like Claude Code does: JSON on stdin, event name as argument.
    private func runScript(_ event: String, stdin json: String) throws -> (output: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [ClaudeHookInstaller.scriptURL.path, event]
        process.environment = ["HOME": folder.path, "PATH": "/usr/bin:/bin"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(json.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), process.terminationStatus)
    }

    private func installScript() throws {
        ClaudeHookInstaller.home = folder
        try ClaudeHookInstaller.install()
    }

    @Test func scriptRelaysTheDecisionToClaudeCode() async throws {
        try installScript()
        try startServer(at: ClaudeHookInstaller.socketPath)
        let events = events, server = server!
        let answerer = Task.detached {
            _ = await waitUntil { !events.current.isEmpty }
            if let channel = events.current.first?.replyChannel {
                server.reply(to: channel, with: Data("{\"decision\":\"allow\"}".utf8))
            }
        }
        let result = try runScript("PermissionRequest", stdin: "{\"session_id\":\"s1\",\"tool_name\":\"Bash\"}")
        await answerer.value
        #expect(result.output == "{\"decision\":\"allow\"}\n")
        #expect(result.status == 0)
        let payload = try #require(events.current.first?.payload)
        #expect(AgentHookEvent(name: "PermissionRequest", payload: payload)?.toolName == "Bash")
    }

    @Test func scriptPrintsNothingForOtherEvents() async throws {
        try installScript()
        try startServer(at: ClaudeHookInstaller.socketPath)
        let result = try runScript("Stop", stdin: "{\"session_id\":\"s1\"}")
        #expect(result.output.isEmpty)
        #expect(result.status == 0)
        #expect(await waitUntil { self.events.current.first?.name == "Stop" })
    }

    @Test func scriptIsHarmlessWhenTheAppIsNotRunning() throws {
        try installScript()
        let started = Date()
        let result = try runScript("PermissionRequest", stdin: "{}")
        #expect(result.output.isEmpty)
        #expect(result.status == 0)
        #expect(Date().timeIntervalSince(started) < 2)
    }
}
}
