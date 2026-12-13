import SwiftUI

@main
struct NotchinhoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // Not in the menu bar while unit tests run inside the app.
        MenuBarExtra("Notchinho", systemImage: "rectangle.topthird.inset.filled",
                     isInserted: .constant(!AppDelegate.isRunningTests)) {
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

    /// True when the app is only hosting unit tests (Xcode sets this variable for the test run).
    nonisolated static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Unit tests run inside the app: no notch, modules, hook server (it would take the
        // real socket and touch ~/.claude) or debug commands.
        if Self.isRunningTests { return }
        #if DEBUG
        if SnapshotRenderer.runIfRequested() { return }
        if DemoRenderer.runIfRequested() { return }
        DebugCommands.install()
        #endif
        handleTerminationSignal()
        NotchManager.shared.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Under tests nothing was started; touching the registry would create every module.
        guard !Self.isRunningTests else { return }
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
