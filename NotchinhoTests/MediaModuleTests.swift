import AppKit
import Testing
@testable import Notchinho

/// The track-change island waits briefly for the artwork, so it doesn't show the generic
/// colour when the player sends the artwork a moment after the title.
@MainActor
@Suite("Now Playing island", .timeLimit(.minutes(1)))
final class MediaModuleTests {
    private let module = MediaModule()
    private var islands: [Island] = []

    init() {
        module.attachForTesting(context: ModuleContext(
            showIsland: { [unowned self] in islands.append($0) },
            dismissIsland: { _ in },
            showLiveActivity: { _, _ in },
            clearLiveActivity: { _ in },
            closePanel: {}
        ))
    }

    private func track(_ title: String, artwork: NSImage? = nil, playing: Bool = true) -> NowPlaying {
        NowPlaying(title: title, artist: "Artist", album: "Album", artwork: artwork,
                   bundleIdentifier: "com.spotify.client", isPlaying: playing,
                   duration: 200, elapsed: 0, timestamp: Date(), playbackRate: 1)
    }

    private let cover = NSImage(size: NSSize(width: 8, height: 8))

    @Test func showsRightAwayWhenTheArtworkIsThere() {
        module.debugInject(track("Song", artwork: cover))
        #expect(islands.count == 1)
        #expect(islands.first?.image != nil)
    }

    @Test func waitsForArtworkThatArrivesLater() {
        module.debugInject(track("Song"))
        #expect(islands.isEmpty, "held while the artwork is on its way")
        module.debugInject(track("Song", artwork: cover))
        #expect(islands.count == 1)
        #expect(islands.first?.image != nil)
        #expect(islands.first?.title == "Song")
    }

    @Test func showsWithoutArtworkAfterTheWait() async {
        module.debugInject(track("Song"))
        #expect(await waitUntil(timeout: 3) { self.islands.count == 1 })
        #expect(islands.first?.image == nil)
    }

    @Test func aNewTrackReplacesTheOneWaiting() async {
        module.debugInject(track("First"))
        module.debugInject(track("Second", artwork: cover))
        #expect(islands.map(\.title) == ["Second"])
        try? await Task.sleep(for: .seconds(1.5))
        #expect(islands.map(\.title) == ["Second"], "the first track's wait was cancelled")
    }

    @Test func stoppingCancelsTheWait() async {
        module.debugInject(track("Song"))
        module.debugInject(nil)
        try? await Task.sleep(for: .seconds(1.5))
        #expect(islands.isEmpty)
    }
}
