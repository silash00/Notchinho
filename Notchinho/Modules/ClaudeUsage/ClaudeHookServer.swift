import Foundation

/// Unix-domain socket the Claude Code hook script connects to.
///
/// Protocol: the script sends one line `EVENT <name> <base64 JSON from Claude Code>\n`.
/// For most events we close right away. For the events in `replyEvents` we keep the
/// connection open until the user answers in the notch; whatever we write back (a decision
/// JSON, or nothing) is what the hook prints to Claude Code.
///
/// Only processes running as the same user can connect (the socket is 0600 inside the
/// user's Library), but the server still bounds what a client can make it do.
final class ClaudeHookServer: @unchecked Sendable {
    /// Identifies a hook waiting for a reply. Never reused, unlike file descriptors.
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

    /// Events whose hook waits for an answer: a permission decision or a question's answer.
    static let replyEvents: Set<String> = ["PermissionRequest", "AskUserQuestion"]

    private struct Client {
        let source: DispatchSourceRead
        var buffer = Data()
        var parsed = false
        /// Set while the hook waits for our reply.
        var channel: ReplyChannel?
        /// The hook finished sending (nc half-closes) but still waits for our reply.
        var readingSuspended = false
    }

    private static let maxClients = 64
    private static let maxLineBytes = 8_000_000
    private static let peerCheckInterval: DispatchTimeInterval = .seconds(2)

    let path: String
    private let queue = DispatchQueue(label: "com.silash00.Notchinho.claude-hooks")
    private var listenSource: DispatchSourceRead?
    private var listenSuspended = false
    private var peerCheckTimer: DispatchSourceTimer?
    private var clients: [Int32: Client] = [:]
    private var nextChannel: ReplyChannel = 1
    private let onEvent: @Sendable (Event) -> Void
    private let onReplyChannelClosed: @Sendable (ReplyChannel) -> Void

    init(path: String,
         onEvent: @escaping @Sendable (Event) -> Void,
         onReplyChannelClosed: @escaping @Sendable (ReplyChannel) -> Void) {
        self.path = path
        self.onEvent = onEvent
        self.onReplyChannelClosed = onReplyChannelClosed
    }

    func start() throws {
        try queue.sync {
            unlink(path)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }

            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            guard path.utf8.count < capacity else { close(fd); throw POSIXError(.ENAMETOOLONG) }
            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { _ = strlcpy($0, path, capacity) }
            }
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, listen(fd, 16) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
            chmod(path, 0o600) // only this user can talk to us
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptClients(listener: fd) }
            source.setCancelHandler { close(fd) }
            source.resume()
            listenSource = source

            // `nc` half-closes after sending, so a hook that's killed while waiting for an
            // answer (Esc / Ctrl-C in Claude Code) is only noticed by checking the peer.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.peerCheckInterval, repeating: Self.peerCheckInterval)
            timer.setEventHandler { [weak self] in self?.dropVanishedPeers() }
            timer.resume()
            peerCheckTimer = timer
        }
    }

    func stop() {
        queue.sync {
            peerCheckTimer?.cancel()
            peerCheckTimer = nil
            if listenSuspended { listenSource?.resume() }
            listenSuspended = false
            listenSource?.cancel()
            listenSource = nil
            for fd in Array(clients.keys) { closeClient(fd) }
            unlink(path)
        }
    }

    /// Answers a waiting hook. `nil` means "no decision": Claude Code shows its normal prompt.
    func reply(to channel: ReplyChannel, with json: Data?) {
        queue.async { [self] in
            guard let fd = clients.first(where: { $0.value.channel == channel })?.key else { return }
            if let json {
                var line = json
                line.append(0x0A)
                line.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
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
        let count = read(fd, &chunk, chunk.count)
        if count < 0, errno == EAGAIN { return }
        if count == 0, var client = clients[fd], client.channel != nil {
            // End of the request, not a disconnect: keep the socket for the reply.
            client.source.suspend()
            client.readingSuspended = true
            clients[fd] = client
            return
        }
        if count <= 0 {
            let channel = clients[fd]?.channel
            closeClient(fd)
            if let channel { onReplyChannelClosed(channel) }
            return
        }
        guard var client = clients[fd], !client.parsed else { return }
        client.buffer.append(contentsOf: chunk[0..<count])
        guard let newline = client.buffer.firstIndex(of: 0x0A) else {
            clients[fd] = client
            if client.buffer.count > Self.maxLineBytes { closeClient(fd) } // refuse absurd payloads
            return
        }
        client.parsed = true
        let line = String(decoding: client.buffer[client.buffer.startIndex..<newline], as: UTF8.self)
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[0] == "EVENT", let payload = Data(base64Encoded: parts[2]) else {
            closeClient(fd)
            return
        }
        let ancestors = Self.ancestors(ofPeer: fd)
        if Self.replyEvents.contains(parts[1]) {
            let channel = nextChannel
            nextChannel += 1
            client.channel = channel
            clients[fd] = client
            onEvent(Event(name: parts[1], payload: payload, replyChannel: channel, ancestors: ancestors))
        } else {
            clients[fd] = client
            closeClient(fd)
            onEvent(Event(name: parts[1], payload: payload, replyChannel: nil, ancestors: ancestors))
        }
    }

    /// Closes waiting connections whose hook process has gone away.
    private func dropVanishedPeers() {
        for (fd, client) in clients where client.readingSuspended && Self.peerClosed(fd) {
            closeClient(fd)
            if let channel = client.channel { onReplyChannelClosed(channel) }
        }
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

    private func closeClient(_ fd: Int32) {
        guard let client = clients.removeValue(forKey: fd) else { return }
        // A suspended source must be resumed for its cancel handler (which closes fd) to run.
        if client.readingSuspended { client.source.resume() }
        client.source.cancel()
        if listenSuspended, clients.count < Self.maxClients {
            listenSuspended = false
            listenSource?.resume()
        }
    }
}
