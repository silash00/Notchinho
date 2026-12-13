import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Favourite apps as small icons in the open notch's header (no extra height):
/// click to open or bring to front.
@MainActor
@Observable
final class AppsModule: NotchModule {
    let id = "apps"
    let name = "Apps"
    let symbol = "square.grid.2x2.fill"

    struct App: Identifiable {
        let id: String // bundle identifier
        let name: String
        let url: URL
        let icon: NSImage
    }

    /// Favourite bundle identifiers, in display order.
    private(set) var bundleIDs: [String] {
        didSet {
            UserDefaults.standard.set(bundleIDs, forKey: Self.storageKey)
            apps = Self.resolve(bundleIDs)
        }
    }
    /// Favourites that are still installed, resolved once per change (LaunchServices
    /// lookups and icons are too slow to redo on every render).
    private(set) var apps: [App] = []
    private(set) var running = Set<String>()

    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var context: ModuleContext?

    private static let storageKey = "apps.favorites"
    /// Starts empty: you pick the apps (+ in the header, or Settings → Modules → Apps).
    init() {
        bundleIDs = UserDefaults.standard.stringArray(forKey: Self.storageKey) ?? []
        apps = Self.resolve(bundleIDs)
    }

    private static func resolve(_ bundleIDs: [String]) -> [App] {
        bundleIDs.compactMap { id in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            var name = FileManager.default.displayName(atPath: url.path)
            if name.hasSuffix(".app") { name.removeLast(4) } // shown when Finder shows extensions
            return App(id: id, name: name, url: url, icon: NSWorkspace.shared.icon(forFile: url.path))
        }
    }

    func start(context: ModuleContext) {
        self.context = context
        apps = Self.resolve(bundleIDs) // pick up apps installed or removed since launch
        refreshRunning()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshRunning() }
            })
        }
    }

    func stop() {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
        context = nil
    }

    func makeHeaderAccessory() -> AnyView? { AnyView(AppsRow(module: self)) }
    func makeSettings() -> AnyView? { AnyView(AppsSettingsView(module: self)) }

    // MARK: - Actions

    /// Launches the app or brings it to the front, then closes the notch. Like a Dock click,
    /// `openApplication` also asks a running app with no windows to open one.
    func open(_ app: App) {
        NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first?.unhide()
        NSWorkspace.shared.openApplication(at: app.url, configuration: NSWorkspace.OpenConfiguration())
        context?.closePanel()
    }

    /// Lets the user pick apps from /Applications.
    func addApps() {
        let panel = NSOpenPanel()
        panel.title = "Add apps to Notchinho"
        panel.prompt = "Add"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier, !bundleIDs.contains(id) {
                bundleIDs.append(id)
            }
        }
    }

    func remove(_ id: String) {
        bundleIDs.removeAll { $0 == id }
    }

    func move(_ id: String, by offset: Int) {
        guard let index = bundleIDs.firstIndex(of: id) else { return }
        let target = index + offset
        guard bundleIDs.indices.contains(target) else { return }
        bundleIDs.swapAt(index, target)
    }

    private func refreshRunning() {
        running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }
}

// MARK: - Header row

private struct AppsRow: View {
    let module: AppsModule

    var body: some View {
        HStack(spacing: 6) {
            ForEach(module.apps.prefix(10)) { app in
                AppButton(app: app, isRunning: module.running.contains(app.id)) {
                    module.open(app)
                } onRemove: {
                    module.remove(app.id)
                }
            }
            Button(action: module.addApps) {
                Image(systemName: "plus")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 18, height: 18)
                    .background(.white.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Add apps")
        }
    }
}

private struct AppButton: View {
    let app: AppsModule.App
    let isRunning: Bool
    let onOpen: () -> Void
    let onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            Image(nsImage: app.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 22, height: 22)
                .scaleEffect(hovering ? 1.15 : 1)
                .overlay(alignment: .bottom) {
                    Circle()
                        .fill(.white.opacity(isRunning ? 0.85 : 0))
                        .frame(width: 3, height: 3)
                        .offset(y: 5)
                }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.spring(response: 0.25, dampingFraction: 0.6), value: hovering)
        .help(app.name)
        .contextMenu {
            Button("Remove from Notchinho", role: .destructive, action: onRemove)
        }
    }
}

// MARK: - Settings

private struct AppsSettingsView: View {
    let module: AppsModule

    var body: some View {
        let apps = module.apps
        ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
            HStack(spacing: 8) {
                Image(nsImage: app.icon)
                    .resizable()
                    .frame(width: 20, height: 20)
                Text(app.name)
                Spacer()
                Button { module.move(app.id, by: -1) } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.borderless)
                    .disabled(index == 0)
                Button { module.move(app.id, by: 1) } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.borderless)
                    .disabled(index == apps.count - 1)
                Button(role: .destructive) { module.remove(app.id) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
            }
        }
        Button("Add Apps…", action: module.addApps)
    }
}

#if DEBUG
extension AppsModule {
    /// Marks apps as running for README screenshots (`--demo`); favourites come from the
    /// `-apps.favorites` launch argument, so nothing is saved.
    func applyDemo(running: Set<String>) {
        self.running = running
    }
}
#endif
