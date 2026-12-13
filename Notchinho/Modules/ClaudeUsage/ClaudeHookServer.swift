import Foundation
import os

/// What `ClaudeUsageModule` needs from a running hook server; tests use a fake.
protocol ClaudeHookReplying: AnyObject {
    /// Answers a waiting hook. `nil` means "no decision": Claude Code shows its normal prompt.
    func reply(to channel: ClaudeHookServer.ReplyChannel, with json: Data?)
    func stop()
}

/// Unix-domain socket the Claude Code hook script connects to.
///
/// Protocol: the script sends one line `EVENT <name> <base64 JSON from Claude Code>\n`.
/// For most events we close right away. For the events in `replyEvents` we keep the
/// connection open until the user answers in the notch; whatever we write back (a decision
/// JSON, or nothing) is what the hook prints to Claude Code.
///
/// Only processes running as the same user can connect (the socket is 0600 inside the
/// user's Library), but the server still bounds what a client can make it do.
final class ClaudeHookServer: ClaudeHookReplying, @unchecked Sendable {
    /// Identifies a hook waiting for a reply. Unique for the life of the process (across
    /// server restarts too), unlike file descriptors, so a late event or answer can never
    /// reach another hook.
    typealias ReplyChannel = UInt64

    struct Event: Sendable {
        let name: String
        let payload: Data
        /// Set when the hook is waiting for a reply (see `replyEvents`).
        let replyChannel: ReplyChannel?
        /// The hook's process and its ancestors, nearest first (nc, sh, claude, shell…, the
        /// terminal app). Read while the hook is still connected, since it exits right after.
        let ancestors: [pid_t]
    }

    /// Another process (e.g. a second copy of Notchinho) is already listening on the socket.
    struct AlreadyRunning: Error {}

    /// Events whose hook waits for an answer: a permission decision or a question's answer.
    static let replyEvents: Set<String> = ["PermissionRequest", "AskUserQuestion"]

    private struct Client {
        let source: DispatchSourceRead
        let acceptedAt = DispatchTime.now()
        var buffer = Data()
        var parsed = false
        /// Set while the hook waits for our reply.
        var channel: ReplyChannel?
        /// The hook finished sending (nc half-closes) but still waits for our reply.
        var readingSuspended = false
    }

    private static let maxClients = 64
    private static let maxLineBytes = 8_000_000
    private static let checkInterval: DispatchTimeInterval = .seconds(2)
    /// A real hook sends its whole line at once; anything slower is not a hook.
    private static let lineDeadline: UInt64 = 5_000_000_000
    /// How long a reply may block on a hook that stopped reading.
    private static let replyTimeout = timeval(tv_sec: 2, tv_usec: 0)

    private static let channelCounter = OSAllocatedUnfairLock<ReplyChannel>(initialState: 0)

    private static func makeChannel() -> ReplyChannel {
        channelCounter.withLock { value in
            value += 1
            return value
        }
    }

    let path: String
    private let queue = DispatchQueue(label: "com.silash00.Notchinho.claude-hooks")
    private var listenSource: DispatchSourceRead?
    private var listenSuspended = false
    /// Runs only while clients are connected, so an idle app has no timer at all.
    private var checkTimer: DispatchSourceTimer?
    private var clients: [Int32: Client] = [:]
    /// Device and inode of the socket we bound, so stop() only removes our own.
    private var boundFile: (device: dev_t, inode: ino_t)?
    private let onEvent: @Sendable (Event) -> Void
    private let onReplyChannelClosed: @Sendable (ReplyChannel) -> Void

    /// `onEvent` and `onReplyChannelClosed` are called on the server's private queue.
    init(path: String,
         onEvent: @escaping @Sendable (Event) -> Void,
         onReplyChannelClosed: @escaping @Sendable (ReplyChannel) -> Void) {
        self.path = path
        self.onEvent = onEvent
        self.onReplyChannelClosed = onReplyChannelClosed
    }

    func start() throws {
        try queue.sync {
            // Taking over the path would silently cut off the other instance, and its stop()
            // would later delete our socket.
            if Self.someoneListens(at: path) { throw AlreadyRunning() }
            unlink(path) // stale socket left by a crash

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Self.posixError() }
            guard var address = Self.address(for: path) else { close(fd); throw POSIXError(.ENAMETOOLONG) }
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, listen(fd, 16) == 0 else {
                let error = Self.posixError()
                close(fd)
                throw error
            }
            chmod(path, 0o600) // only this user can talk to us
            var info = stat()
            if stat(path, &info) == 0 { boundFile = (info.st_dev, info.st_ino) }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptClients(listener: fd) }
            source.setCancelHandler { close(fd) }
            source.resume()
            listenSource = source
        }
    }

    func stop() {
        queue.sync {
            stopCheckTimer()
            if listenSuspended { listenSource?.resume() }
            listenSuspended = false
            listenSource?.cancel()
            listenSource = nil
            for fd in Array(clients.keys) { closeClient(fd) }
            // Only remove the socket if it is still ours (another instance may have replaced it).
            var info = stat()
            if let boundFile, stat(path, &info) == 0,
               info.st_dev == boundFile.device, info.st_ino == boundFile.inode {
                unlink(path)
            }
            boundFile = nil
        }
    }

    /// Answers a waiting hook. `nil` means "no decision": Claude Code shows its normal prompt.
    func reply(to channel: ReplyChannel, with json: Data?) {
        queue.async { [self] in
            guard let fd = clients.first(where: { $0.value.channel == channel })?.key else { return }
            if let json {
                var line = json
                line.append(0x0A)
                Self.writeAll(line, to: fd)
            }
            clients[fd]?.channel = nil
            closeClient(fd)
        }
    }

    // MARK: - Private (queue only)

    private func acceptClients(listener: Int32) {
        while clients.count < Self.maxClients {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else {
                // Out of descriptors: stop listening until a client goes away, instead of
                // spinning on a socket that stays readable.
                if errno == EMFILE || errno == ENFILE { suspendListening() }
                return
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.readClient(fd) }
            source.setCancelHandler { close(fd) }
            clients[fd] = Client(source: source)
            source.resume()
            startCheckTimer()
        }
        suspendListening() // at capacity; resumed when a client closes
    }

    private func suspendListening() {
        guard !listenSuspended else { return }
        listenSource?.suspend()
        listenSuspended = true
    }

    private func readClient(_ fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var count: Int
        repeat { count = read(fd, &chunk, chunk.count) } while count < 0 && errno == EINTR
        if count < 0, errno == EAGAIN { return }
        if count == 0, clients[fd]?.channel != nil {
            // End of the request, not a disconnect: keep the socket for the reply.
            clients[fd]?.source.suspend()
            clients[fd]?.readingSuspended = true
            return
        }
        if count <= 0 {
            let channel = clients[fd]?.channel
            closeClient(fd)
            if let channel { onReplyChannelClosed(channel) }
            return
        }
        guard clients[fd]?.parsed == false else { return }

        // Appended in place (no copy of the buffer), and only the new bytes are searched.
        let previousCount = clients[fd]?.buffer.count ?? 0
        clients[fd]?.buffer.append(contentsOf: chunk[0..<count])
        guard let newline = chunk[0..<count].firstIndex(of: 0x0A) else {
            if previousCount + count > Self.maxLineBytes { closeClient(fd) } // refuse absurd payloads
            return
        }
        clients[fd]?.parsed = true
        let lineEnd = previousCount + newline
        let parts: [String] = clients[fd].map { client in
            client.buffer.prefix(lineEnd)
                .split(separator: 0x20, maxSplits: 2)
                .map { String(decoding: $0, as: UTF8.self) }
        } ?? []
        clients[fd]?.buffer = Data() // not needed any more; may be megabytes
        guard parts.count == 3, parts[0] == "EVENT", let payload = Data(base64Encoded: parts[2]) else {
            closeClient(fd)
            return
        }
        let ancestors = Self.ancestors(ofPeer: fd)
        if Self.replyEvents.contains(parts[1]) {
            let channel = Self.makeChannel()
            clients[fd]?.channel = channel
            onEvent(Event(name: parts[1], payload: payload, replyChannel: channel, ancestors: ancestors))
        } else {
            closeClient(fd)
            onEvent(Event(name: parts[1], payload: payload, replyChannel: nil, ancestors: ancestors))
        }
    }

    private func startCheckTimer() {
        guard checkTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.checkInterval, repeating: Self.checkInterval, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.checkClients() }
        timer.resume()
        checkTimer = timer
    }

    private func stopCheckTimer() {
        checkTimer?.cancel()
        checkTimer = nil
    }

    /// Drops clients that never sent a complete line, and waiting hooks whose process went
    /// away: `nc` half-closes after sending, so a hook killed while waiting for an answer
    /// (Esc / Ctrl-C in Claude Code) is only noticed by checking the peer.
    private func checkClients() {
        let now = DispatchTime.now().uptimeNanoseconds
        for (fd, client) in clients {
            if !client.parsed, now - client.acceptedAt.uptimeNanoseconds > Self.lineDeadline {
                closeClient(fd)
            } else if client.readingSuspended, Self.peerClosed(fd) {
                closeClient(fd)
                if let channel = client.channel { onReplyChannelClosed(channel) }
            }
        }
    }

    private func closeClient(_ fd: Int32) {
        guard let client = clients.removeValue(forKey: fd) else { return }
        // A suspended source must be resumed for its cancel handler (which closes fd) to run.
        if client.readingSuspended { client.source.resume() }
        client.source.cancel()
        if listenSuspended, clients.count < Self.maxClients {
            listenSuspended = false
            listenSource?.resume()
        }
        if clients.isEmpty { stopCheckTimer() }
    }

    // MARK: - Helpers

    /// Writes all of `data`, waiting briefly if the hook is slow to read. The socket is
    /// closed right after, so it's fine to make it blocking here.
    private static func writeAll(_ data: Data, to fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var timeout = replyTimeout
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, base + offset, buffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    // Timed out or the hook is gone: it falls back to Claude Code's own prompt.
                    let code = errno
                    notchLog.error("claude hook reply not delivered (errno \(code, privacy: .public))")
                    return
                }
            }
        }
    }

    private static func address(for path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { return nil }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { _ = strlcpy($0, path, capacity) }
        }
        return address
    }

    /// True when a live process accepts connections on `path` (a stale socket refuses them).
    private static func someoneListens(at path: String) -> Bool {
        guard var address = address(for: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// The connected process and its parents, nearest first, stopping before launchd.
    private static func ancestors(ofPeer fd: Int32) -> [pid_t] {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return [] }
        var chain: [pid_t] = []
        while pid > 1, chain.count < 16, !chain.contains(pid) {
            chain.append(pid)
            pid = parentProcess(of: pid)
        }
        return chain
    }

    private static func parentProcess(of pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    /// True once the other end has fully closed (EV_EOF on the write side).
    private static func peerClosed(_ fd: Int32) -> Bool {
        let kq = kqueue()
        guard kq >= 0 else { return false }
        defer { close(kq) }
        var change = kevent(ident: UInt(fd), filter: Int16(EVFILT_WRITE), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)
        var event = kevent()
        var zero = timespec()
        return kevent(kq, &change, 1, &event, 1, &zero) == 1 && event.flags & UInt16(EV_EOF) != 0
    }
}
