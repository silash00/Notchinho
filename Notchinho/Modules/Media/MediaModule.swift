import SwiftUI

/// Now Playing for any app: card with controls, an island on track change,
/// and artwork + equalizer beside the closed notch while playing.
@MainActor
@Observable
final class MediaModule: NotchModule {
    let id = "media"
    let name = "Now Playing"
    let symbol = "music.note"
    var cardWidth: CardWidth { .wide }

    let settings = MediaSettings()
    private(set) var nowPlaying: NowPlaying?

    @ObservationIgnored private var adapter: MediaRemoteAdapter?
    @ObservationIgnored private var context: ModuleContext?
    @ObservationIgnored private var receivedFirstUpdate = false
    /// A new track whose island waits for its artwork (players often send it a moment later).
    @ObservationIgnored private var trackAwaitingArtwork: NowPlaying?
    @ObservationIgnored private var artworkWaitTask: Task<Void, Never>?

    /// How long a track-change island waits for the artwork before showing without it.
    static let artworkWait: Duration = .seconds(1)

    var isAvailable: Bool { MediaRemoteAdapter.isBundled }

    func start(context: ModuleContext) {
        self.context = context
        guard let adapter = MediaRemoteAdapter() else { return }
        adapter.onChange = { [weak self] value in self?.update(value) }
        adapter.start()
        self.adapter = adapter
    }

    func stop() {
        stopWaitingForArtwork()
        adapter?.stop()
        adapter = nil
        context?.clearLiveActivity(id)
        context = nil
        nowPlaying = nil
        receivedFirstUpdate = false
    }

    func makeCard() -> AnyView? {
        AnyView(MediaCard(module: self))
    }

    func makeSettings() -> AnyView? {
        AnyView(MediaSettingsView(settings: settings) { [weak self] in self?.settingsChanged() })
    }

    func send(_ command: MediaRemoteAdapter.Command) {
        adapter?.send(command)
    }

    /// Jumps to a position in the current track. The bar moves right away; the player's
    /// own update follows through the stream.
    func seek(to seconds: Double) {
        guard let duration = nowPlaying?.duration, duration > 0 else { return }
        let position = min(max(seconds, 0), duration)
        adapter?.seek(to: position)
        nowPlaying?.elapsed = position
        nowPlaying?.timestamp = Date()
    }

    func openPlayer() {
        guard let bundle = nowPlaying?.bundleIdentifier,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    private func update(_ new: NowPlaying?) {
        let old = nowPlaying
        nowPlaying = new

        // Island when a new track starts (not for the state found at launch).
        if receivedFirstUpdate, settings.trackIslands, let new, new.isPlaying, !new.isSameTrack(as: old) {
            stopWaitingForArtwork()
            if new.artwork != nil {
                showTrackIsland(new)
            } else {
                waitForArtwork(new)
            }
        } else if let waiting = trackAwaitingArtwork {
            if let new, new.isSameTrack(as: waiting) {
                if new.artwork != nil {
                    stopWaitingForArtwork()
                    showTrackIsland(new)
                }
            } else {
                stopWaitingForArtwork() // stopped, or something else took over
            }
        }
        receivedFirstUpdate = true

        if settings.showEars, let new, new.isPlaying {
            context?.showLiveActivity(LiveActivity(id: id, image: new.artwork, symbol: "music.note", isActive: true), 10)
        } else {
            context?.clearLiveActivity(id)
        }
    }

    private func showTrackIsland(_ track: NowPlaying) {
        context?.showIsland(Island(
            symbol: "music.note", image: track.artwork, tint: track.accent ?? .pink,
            title: track.title,
            subtitle: [track.artist, track.album].compactMap { $0 }.joined(separator: " — "),
            duration: 3,
            replaceKey: "media.track",
            // Held behind an approval or while nobody was at the Mac, the song may be over.
            expiresAt: Date().addingTimeInterval(10)
        ))
    }

    /// Shows the island once the artwork arrives, or without it after `artworkWait`.
    private func waitForArtwork(_ track: NowPlaying) {
        trackAwaitingArtwork = track
        artworkWaitTask = Task { [weak self] in
            try? await Task.sleep(for: Self.artworkWait)
            guard !Task.isCancelled, let self, let waiting = self.trackAwaitingArtwork,
                  let current = self.nowPlaying, current.isSameTrack(as: waiting) else { return }
            self.stopWaitingForArtwork()
            self.showTrackIsland(current)
        }
    }

    private func stopWaitingForArtwork() {
        artworkWaitTask?.cancel()
        artworkWaitTask = nil
        trackAwaitingArtwork = nil
    }

    /// Re-apply the ears after a settings change.
    func settingsChanged() {
        update(nowPlaying)
    }

    #if DEBUG
    /// Tests: connects the module to a fake notch without starting the adapter.
    func attachForTesting(context: ModuleContext) {
        self.context = context
        receivedFirstUpdate = true
    }

    /// Feeds a fake track, for testing the UI without a player.
    func debugInject(_ track: NowPlaying?) {
        receivedFirstUpdate = true
        update(track)
    }
    #endif
}

@MainActor
@Observable
final class MediaSettings {
    @ObservationIgnored private let defaults = UserDefaults.standard

    var trackIslands: Bool { didSet { defaults.set(trackIslands, forKey: Key.islands) } }
    var showEars: Bool { didSet { defaults.set(showEars, forKey: Key.ears) } }

    private enum Key {
        static let islands = "media.trackIslands"
        static let ears = "media.showEars"
    }

    init() {
        defaults.register(defaults: [Key.islands: true, Key.ears: true])
        trackIslands = defaults.bool(forKey: Key.islands)
        showEars = defaults.bool(forKey: Key.ears)
    }
}

private struct MediaCard: View {
    let module: MediaModule

    var body: some View {
        if let track = module.nowPlaying {
            HStack(spacing: 12) {
                Button(action: module.openPlayer) {
                    Artwork(track: track)
                }
                .buttonStyle(.plain)
                .help("Open player")

                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(track.artist ?? track.album ?? " ")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                    ProgressBar(track: track) { module.seek(to: $0) }
                }

                HStack(spacing: 14) {
                    ControlButton(symbol: "backward.fill", size: 13) { module.send(.previousTrack) }
                    ControlButton(symbol: track.isPlaying ? "pause.fill" : "play.fill", size: 18) {
                        module.send(.togglePlayPause)
                    }
                    ControlButton(symbol: "forward.fill", size: 13) { module.send(.nextTrack) }
                }
                .padding(.leading, 6)
            }
            .moduleCardStyle(tint: track.accent)
        } else {
            HStack(spacing: 10) {
                Image(systemName: "music.note")
                    .font(.system(size: 16))
                    .frame(width: 40, height: 40)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text("Nothing playing")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
            }
            .moduleCardStyle()
        }
    }
}

private struct Artwork: View {
    let track: NowPlaying

    var body: some View {
        Group {
            if let artwork = track.artwork {
                Image(nsImage: artwork).resizable().aspectRatio(contentMode: .fill)
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: track.bundleIdentifier) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
            } else {
                Image(systemName: "music.note").font(.system(size: 16))
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Elapsed / total time with a bar you can click or drag to seek.
private struct ProgressBar: View {
    let track: NowPlaying
    let onSeek: (Double) -> Void

    /// Where the pointer is while dragging (0…1); the bar follows it instead of playback.
    @State private var dragFraction: Double?
    @State private var isHovering = false

    private var canSeek: Bool { (track.duration ?? 0) > 0 }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let fraction = dragFraction ?? playbackFraction(at: context.date)
            let shownPosition = dragFraction.flatMap { fraction in track.duration.map { $0 * fraction } }
                ?? track.position(at: context.date)
            let active = canSeek && (isHovering || dragFraction != nil)
            HStack(spacing: 6) {
                Text(Self.format(shownPosition))
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(active ? 0.25 : 0.15))
                            .frame(height: active ? 6 : 3)
                        Capsule().fill(.white.opacity(active ? 1 : 0.8))
                            .frame(width: proxy.size.width * fraction, height: active ? 6 : 3)
                        // Playhead knob: shown while hovering or dragging, so it's clear where
                        // the bar can be grabbed.
                        Circle()
                            .fill(.white)
                            .shadow(color: .black.opacity(0.5), radius: 2)
                            .frame(width: 12, height: 12)
                            .scaleEffect(active ? (dragFraction != nil ? 1.15 : 1) : 0.01)
                            .opacity(active ? 1 : 0)
                            .offset(x: proxy.size.width * fraction - 6) // after scaling, so it stays on the playhead
                    }
                    .frame(maxHeight: .infinity) // centred in a taller, easier-to-grab area
                    .contentShape(Rectangle())
                    .gesture(seekGesture(width: proxy.size.width), including: canSeek ? .all : .none)
                }
                .frame(height: 14)
                .onHover { isHovering = $0 }
                .animation(.easeOut(duration: 0.15), value: active)
                Text(Self.format(track.duration))
            }
            .font(.system(size: 9).monospacedDigit())
            .foregroundStyle(.white.opacity(0.5))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(Self.format(track.position())) of \(Self.format(track.duration))")
    }

    /// Click or drag anywhere on the bar; the seek is sent once, when the pointer is released.
    private func seekGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                dragFraction = Self.clamp(value.location.x / max(width, 1))
            }
            .onEnded { value in
                let fraction = Self.clamp(value.location.x / max(width, 1))
                dragFraction = nil
                if let duration = track.duration { onSeek(duration * fraction) }
            }
    }

    private func playbackFraction(at date: Date) -> CGFloat {
        guard let position = track.position(at: date), let duration = track.duration, duration > 0 else { return 0 }
        return Self.clamp(position / duration)
    }

    private static func clamp(_ value: Double) -> CGFloat {
        CGFloat(min(max(value, 0), 1))
    }

    private static func format(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "–:––" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct ControlButton: View {
    let symbol: String
    let size: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct MediaSettingsView: View {
    @Bindable var settings: MediaSettings
    let onEarsChanged: () -> Void

    var body: some View {
        Toggle("Show an island when the track changes", isOn: $settings.trackIslands)
        Toggle("Show artwork beside the notch while playing", isOn: $settings.showEars)
            .onChange(of: settings.showEars) { onEarsChanged() }
        Text("Works with any app that reports Now Playing (Music, Spotify, browsers…) through ungive/mediaremote-adapter.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
