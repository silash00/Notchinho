import AppKit
import SwiftUI

/// Creates one notch controller per display, starts the modules and routes islands
/// to the primary display.
@MainActor
final class NotchManager {
    static let shared = NotchManager()

    private var controllers: [CGDirectDisplayID: NotchWindowController] = [:]
    /// Display that gets islands and live activities; chosen when the controllers are built
    /// so it doesn't move with keyboard focus.
    private var primaryID: CGDirectDisplayID?
    private let islands = IslandQueue()
    private let presence = PresenceMonitor()
    private var liveActivities: [String: (activity: LiveActivity, priority: Int, owner: String)] = [:]
    private var screenObserver: NSObjectProtocol?
    /// Coalesces bursts of screen-parameter notifications (wake, display arrangement).
    private var screenChangeTask: Task<Void, Never>?
    /// What the controllers were built for; a notification that changes none of it is ignored.
    private var displaySignature: [DisplaySignature] = []
    private var welcomeIslandID: UUID?

    private static let screenChangeDelay: Duration = .milliseconds(300)

    /// The highest-priority live activity, shown beside the closed notch.
    private var liveActivity: LiveActivity? {
        liveActivities.values.max { $0.priority < $1.priority }?.activity
    }

    private func refreshLiveActivity() {
        primary?.show(liveActivity: liveActivity)
    }

    private init() {}

    func start() {
        guard screenObserver == nil else { return }
        islands.canPresent = { [weak self] in
            self?.primary?.viewModel.state != .open
        }
        islands.onChange = { [weak self] island in
            guard let self else { return }
            self.primary?.show(island: island)
            if let island, island.id == self.welcomeIslandID, self.primary != nil {
                AppSettings.shared.didShowWelcome = true
            }
        }
        islands.defaultDuration = { AppSettings.shared.islandDuration }
        presence.onChange = { [weak self] isAway in
            self?.updateHold()
            ModuleRegistry.shared.presenceChanged(isAway: isAway)
        }
        presence.start()
        AppSettings.shared.onDisplaysChanged = { [weak self] in
            self?.rebuildControllers()
        }

        rebuildControllers()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenParametersChanged() }
        }

        ModuleRegistry.shared.start(host: ModuleHost(
            showIsland: { [weak self] island in
                self?.show(island)
            },
            dismissIsland: { [weak self] id in
                self?.islands.dismiss(id: id)
            },
            showLiveActivity: { [weak self] activity, priority, owner in
                self?.liveActivities[activity.id] = (activity, priority, owner)
                self?.refreshLiveActivity()
            },
            clearLiveActivity: { [weak self] id in
                self?.liveActivities[id] = nil
                self?.refreshLiveActivity()
            },
            removeAll: { [weak self] owner in
                guard let self else { return }
                self.islands.dismissAll(owner: owner)
                let before = self.liveActivities.count
                self.liveActivities = self.liveActivities.filter { $0.value.owner != owner }
                if self.liveActivities.count != before { self.refreshLiveActivity() }
            },
            closePanel: { [weak self] in
                self?.closePrimary()
            },
            isUserAway: { [weak self] in
                self?.presence.isAway ?? false
            },
            isNotchShown: { [weak self] in
                self?.isNotchShown ?? false
            }
        ))

        showWelcomeOnFirstLaunch()
    }

    // MARK: - Islands

    func show(_ island: Island) {
        islands.enqueue(island)
    }

    #if DEBUG
    func showTestIsland() {
        let samples: [Island] = [
            Island(symbol: "calendar", tint: .orange, title: "Design review", subtitle: "Starts in 5 min"),
            Island(symbol: "music.note", tint: .pink, title: "Now playing", subtitle: "Some song — Some artist"),
            Island(symbol: "battery.100percent.bolt", tint: .green, title: "Fully charged", subtitle: "100%"),
        ]
        show(samples.randomElement()!)
    }
    #endif

    func togglePrimary() {
        primary?.toggle()
    }

    func closePrimary() {
        primary?.close()
    }

    /// Marked as shown once it actually reaches a display (see `islands.onChange`).
    private func showWelcomeOnFirstLaunch() {
        guard !AppSettings.shared.didShowWelcome else { return }
        let island = Island(symbol: "sparkles", tint: .yellow,
                            title: "Notchinho is running", subtitle: "Hover the notch to open it", duration: 6)
        welcomeIslandID = island.id
        show(island)
    }

    #if DEBUG
    func handleDebugCommand(_ command: String) {
        let parts = command.split(separator: ":").map(String.init)
        switch parts.first {
        case "island": showTestIsland()
        case "hover-enter": primary?.onHoverChange?(true)
        case "hover-leave": primary?.onHoverChange?(false)
        case "toggle": togglePrimary()
        // Pretends the session is locked / unlocked, to see islands wait for the user.
        case "away": presence.set(.locked, away: true)
        case "back": presence.set(.locked, away: false)
        case "settings": NSApp.activate(); NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        case "media-demo", "media-pause", "media-clear":
            guard let media = ModuleRegistry.shared.module(id: "media") as? MediaModule else { return }
            let artwork = NSWorkspace.shared.icon(forFile: "/System/Applications/Music.app")
            let track = NowPlaying(title: "Midnight City", artist: "M83", album: "Hurry Up, We're Dreaming",
                                   artwork: artwork, bundleIdentifier: "com.apple.Music",
                                   isPlaying: parts.first == "media-demo", duration: 243, elapsed: 61,
                                   timestamp: Date(), playbackRate: 1)
            media.debugInject(parts.first == "media-clear" ? nil : track)
        case "battery":
            // battery:<percent>:<plugged 0|1>
            guard parts.count == 3, let percent = Int(parts[1]),
                  let battery = ModuleRegistry.shared.module(id: "battery") as? BatteryModule else { return }
            let plugged = parts[2] == "1"
            battery.apply(BatteryStatus(percent: percent, isPluggedIn: plugged, isCharging: plugged && percent < 100,
                                        isCharged: plugged && percent >= 100, minutesRemaining: nil))
        default: break
        }
    }
    #endif

    // MARK: - Displays

    /// What a display looks like to the layout, plus its geometry: a notification that
    /// changes none of it is ignored. (Mirroring with "optimize for" the built-in display
    /// keeps its id and frame, so `isMirrored` is part of it.)
    private struct DisplaySignature: Equatable {
        let display: DisplayLayout.Display
        let frame: CGRect
        let closedSize: CGSize
    }

    /// False while no display may show the notch (lid closed, mirrored to a TV).
    private var isNotchShown: Bool { primary != nil }
    /// What modules were last told, so they hear about a change once.
    private var reportedNotchShown = true

    /// Islands wait while nobody is at the Mac, and while the notch isn't shown: the user is
    /// there but couldn't see them.
    private func updateHold() {
        islands.isHeld = presence.isAway || !isNotchShown
    }

    private var primary: NotchWindowController? {
        primaryID.flatMap { controllers[$0] }
    }

    /// In `NSScreen.screens` order: the menu-bar display first. Not `NSScreen.main`, which
    /// follows the key window (e.g. the Settings window).
    private static func currentDisplaySignature() -> [DisplaySignature] {
        NSScreen.screens.compactMap { screen in
            screen.displayID.map {
                DisplaySignature(display: DisplayLayout.Display(id: $0, hasNotch: screen.hasNotch,
                                                                isMirrored: CGDisplayIsInMirrorSet($0) != 0),
                                 frame: screen.frame, closedSize: screen.closedNotchSize)
            }
        }
    }

    private func screenParametersChanged() {
        screenChangeTask?.cancel()
        screenChangeTask = Task { [weak self] in
            try? await Task.sleep(for: Self.screenChangeDelay)
            guard let self, !Task.isCancelled else { return }
            self.screenChangeTask = nil
            if Self.currentDisplaySignature() != self.displaySignature {
                self.rebuildControllers()
            } else {
                // Same displays: keep the panels (and an open notch), just make sure they're
                // still in front after a wake or a Space change.
                self.controllers.values.forEach { $0.panel.orderFrontRegardless() }
            }
        }
    }

    private func rebuildControllers() {
        controllers.values.forEach { $0.teardown() }
        controllers.removeAll()
        displaySignature = Self.currentDisplaySignature()

        let displays = displaySignature.map(\.display)
        if displays.contains(where: \.hasNotch) { AppSettings.shared.macHasNotch = true }
        let layout = DisplayLayout(displays: displays, showOnAllDisplays: AppSettings.shared.showOnAllDisplays,
                                   macHasNotch: AppSettings.shared.macHasNotch)
        primaryID = layout.primary
        for screen in NSScreen.screens {
            guard let id = screen.displayID, layout.shown.contains(id) else { continue }
            controllers[id] = NotchWindowController(screen: screen)
        }
        notchLog.notice("displays: notch on \(layout.shown.count, privacy: .public) of \(displays.count, privacy: .public)")

        if let primary {
            primary.onHoverChange = { [weak self] hovering in
                notchLog.debug("hover \(hovering ? "enter" : "leave", privacy: .public)")
                self?.islands.isPaused = hovering
            }
            primary.onClosed = { [weak self] in
                self?.islands.presentNextIfPossible()
            }
            primary.show(liveActivity: liveActivity)
            primary.show(island: islands.current)
        }
        // The new windows start closed and not hovered: release anything that was waiting.
        islands.isPaused = false
        updateHold()
        islands.presentNextIfPossible()
        if isNotchShown != reportedNotchShown {
            reportedNotchShown = isNotchShown
            ModuleRegistry.shared.notchVisibilityChanged(isShown: isNotchShown)
        }
    }
}
