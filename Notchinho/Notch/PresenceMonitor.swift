import AppKit

/// Tells whether someone can see the notch: not while the Mac sleeps, the displays are off
/// or the session is locked. Islands wait meanwhile instead of showing to nobody, and
/// charging with the lid closed (macOS flips between AC and battery on every dark wake)
/// doesn't leave a pile of them for the unlock.
@MainActor
final class PresenceMonitor {
    enum Reason: Hashable { case systemAsleep, screensAsleep, locked }

    private(set) var reasons: Set<Reason> = []
    var isAway: Bool { !reasons.isEmpty }
    /// Called when `isAway` changes.
    var onChange: ((Bool) -> Void)?

    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    func start() {
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let events: [(NotificationCenter, Notification.Name, Reason, Bool)] = [
            (workspace, NSWorkspace.willSleepNotification, .systemAsleep, true),
            (workspace, NSWorkspace.didWakeNotification, .systemAsleep, false),
            (workspace, NSWorkspace.screensDidSleepNotification, .screensAsleep, true),
            (workspace, NSWorkspace.screensDidWakeNotification, .screensAsleep, false),
            (distributed, Notification.Name("com.apple.screenIsLocked"), .locked, true),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"), .locked, false),
        ]
        observers = events.map { center, name, reason, away in
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.set(reason, away: away) }
            }
            return (center, observer)
        }
    }

    func stop() {
        observers.forEach { center, observer in center.removeObserver(observer) }
        observers = []
        reasons = []
    }

    func set(_ reason: Reason, away: Bool) {
        let wasAway = isAway
        if away { reasons.insert(reason) } else { reasons.remove(reason) }
        guard isAway != wasAway else { return }
        notchLog.debug("presence \(self.isAway ? "away" : "back", privacy: .public)")
        onChange?(isAway)
    }
}
