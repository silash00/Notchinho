import Foundation
import Network

/// Whether the Mac has a usable network path, and a way to hear when that changes.
/// `RefreshScheduler` depends on this protocol, not on `NetworkMonitor`, so tests can
/// switch the network on and off.
@MainActor
protocol NetworkStatus: AnyObject {
    var isOnline: Bool { get }
    /// Calls `handler` with the new value every time `isOnline` changes (not for repeats).
    /// Keep the token to stop observing.
    func addObserver(_ handler: @escaping @MainActor (Bool) -> Void) -> UUID
    func removeObserver(_ token: UUID)
}

/// The app-wide network path, from one `NWPathMonitor`. Event-driven: no polling.
///
/// The path monitor only runs while someone observes it (it is started by the first observer
/// and cancelled with the last), so switching the network modules off leaves nothing behind.
@MainActor
final class NetworkMonitor: NetworkStatus {
    static let shared = NetworkMonitor()

    /// True until the first path update: better to try (and back off) than to wait for a
    /// report that may take a moment at launch.
    private(set) var isOnline = true

    private var observers: [UUID: @MainActor (Bool) -> Void] = [:]
    private var monitor: NWPathMonitor?
    /// Bumped whenever a monitor is cancelled: updates it had already queued for the main
    /// thread are dropped instead of overwriting a newer state.
    private var generation = 0
    private let queue = DispatchQueue(label: "com.silash00.Notchinho.network", qos: .utility)

    private init() {}

    func addObserver(_ handler: @escaping @MainActor (Bool) -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        if monitor == nil { startMonitor() }
        return token
    }

    func removeObserver(_ token: UUID) {
        guard observers.removeValue(forKey: token) != nil, observers.isEmpty else { return }
        monitor?.cancel()
        monitor = nil
        generation &+= 1
        // Unknown again until a new monitor reports.
        isOnline = true
    }

    private func startMonitor() {
        let monitor = NWPathMonitor()
        let generation = generation
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.update(online, generation: generation) }
            }
        }
        monitor.start(queue: queue)
        self.monitor = monitor
    }

    private func update(_ online: Bool, generation: Int) {
        guard generation == self.generation, online != isOnline else { return }
        isOnline = online
        notchLog.notice("network \(online ? "online" : "offline", privacy: .public)")
        // A handler may remove observers: iterate over a copy.
        for handler in Array(observers.values) { handler(online) }
    }
}
