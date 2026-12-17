#if DEBUG
import Foundation

/// Debug hooks driven from the command line, e.g.
/// `swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(.init("com.silash00.Notchinho.debug"), object: "island", userInfo: nil, deliverImmediately: true)'`
/// Commands: island, hover-enter, hover-leave, toggle, settings, media-demo, media-pause,
/// media-clear, battery:<percent>:<plugged 0|1>, away, back. Debug builds only; nothing here
/// can answer a Claude Code permission request.
@MainActor
enum DebugCommands {
    private static var observer: NSObjectProtocol?

    static func install() {
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.silash00.Notchinho.debug"), object: nil, queue: .main
        ) { note in
            let command = note.object as? String ?? ""
            MainActor.assumeIsolated {
                notchLog.notice("debug command \(command, privacy: .public)")
                NotchManager.shared.handleDebugCommand(command)
            }
        }
    }
}
#endif
