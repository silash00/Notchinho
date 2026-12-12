import SwiftUI

@main
struct NotchinhoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Notchinho", systemImage: "rectangle.topthird.inset.filled") {
            MenuContent()
        }
        Settings {
            SettingsView()
        }
    }
}

private struct MenuContent: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings…") {
            openSettings()
            NSApp.activate()
        }
        .keyboardShortcut(",")
        Button("Toggle Notch") { NotchManager.shared.togglePrimary() }
            .keyboardShortcut("o")
        #if DEBUG
        Button("Show Test Island") { NotchManager.shared.showTestIsland() }
            .keyboardShortcut("t")
        #endif
        Divider()
        Button("Quit Notchinho") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if SnapshotRenderer.runIfRequested() { return }
        if DemoRenderer.runIfRequested() { return }
        DebugCommands.install()
        #endif
        handleTerminationSignal()
        NotchManager.shared.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Stops helper processes (media adapter) and the Claude hook socket.
        ModuleRegistry.shared.stopAll()
    }

    /// `kill`/`pkill` sends SIGTERM, which would otherwise exit without cleanup.
    private func handleTerminationSignal() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        terminationSignal = source
    }
}
