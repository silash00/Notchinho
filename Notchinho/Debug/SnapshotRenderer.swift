#if DEBUG
import AppKit
import SwiftUI

/// Debug helper: `Notchinho --snapshot <dir>` renders each notch state to PNG and quits.
/// Lets you check the visuals without screen-recording permission.
@MainActor
enum SnapshotRenderer {
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--snapshot"), args.indices.contains(flag + 1) else { return false }
        let dir = URL(fileURLWithPath: args[flag + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let notch = CGSize(width: 185, height: 32)
        let island = Island(symbol: "calendar", tint: .orange, title: "Design review", subtitle: "Starts in 5 min")
        for state in [NotchState.closed, .island, .open] {
            let model = NotchViewModel(closedSize: notch)
            model.island = island
            model.state = state
            let view = NotchView(model: model, onTap: {}, onClose: {})
                .frame(width: NotchViewModel.maximumOpenSize.width + 60, height: NotchViewModel.maximumOpenSize.height + 40)
                .background(Color(white: 0.85))
                .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            if let image = renderer.nsImage,
               let tiff = image.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: dir.appendingPathComponent("notch-\(state.rawValue).png"))
            }
        }
        NSApp.terminate(nil)
        return true
    }
}

/// Debug hooks driven from the command line, e.g.
/// `swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(.init("com.silash00.Notchinho.debug"), object: "island", userInfo: nil, deliverImmediately: true)'`
/// Commands: island, hover-enter, hover-leave, toggle, settings, media-demo, media-pause,
/// media-clear, battery:<percent>:<plugged 0|1>. Debug builds only; nothing here can answer
/// a Claude Code permission request.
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
