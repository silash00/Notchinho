import AppKit
import ImageIO
import SwiftUI

/// Now-playing state of whichever app currently owns the system media session.
struct NowPlaying: Equatable {
    var title: String
    var artist: String?
    var album: String?
    var artwork: NSImage?
    var bundleIdentifier: String
    var isPlaying: Bool
    var duration: Double?
    var elapsed: Double?
    /// When `elapsed` was measured.
    var timestamp: Date?
    var playbackRate: Double
    /// Dominant colour of the artwork, used to tint the card and island.
    var accent: Color? = nil

    /// Elapsed seconds right now, extrapolated while playing.
    func position(at date: Date = Date()) -> Double? {
        guard let elapsed else { return nil }
        guard isPlaying, let timestamp else { return elapsed }
        let value = elapsed + date.timeIntervalSince(timestamp) * playbackRate
        return duration.map { min(value, $0) } ?? value
    }

    /// Same track (ignores playback position and artwork).
    func isSameTrack(as other: NowPlaying?) -> Bool {
        guard let other else { return false }
        return title == other.title && artist == other.artist && album == other.album
            && bundleIdentifier == other.bundleIdentifier
    }
}

/// Talks to the system media session through ungive/mediaremote-adapter
/// (bundled in Resources/MediaRemoteAdapter). Since macOS 15.4 MediaRemote only
/// works from entitled system binaries, so the adapter runs inside /usr/bin/perl
/// and streams JSON lines to us.
@MainActor
final class MediaRemoteAdapter {
    enum Command: Int {
        case togglePlayPause = 2
        case nextTrack = 4
        case previousTrack = 5
    }

    var onChange: ((NowPlaying?) -> Void)?

    private let script: URL
    private let framework: URL
    private var process: Process?
    /// Identifies the current stream: output and exit notices from an older one are ignored.
    private var streamID = 0
    private var restartTask: Task<Void, Never>?
    private var restartDelay: TimeInterval = 1
    private var launchedAt = Date.distantPast
    private var stopped = true
    /// The artwork currently shown, so an update with the same artwork reuses the image.
    private var artwork: (id: Int, image: NSImage)?

    /// The adapter's script and framework, or nil when they aren't bundled (run `make vendor`).
    private static let files: (script: URL, framework: URL)? = {
        guard let directory = Bundle.main.url(forResource: "MediaRemoteAdapter", withExtension: nil) else {
            notchLog.notice("media adapter not bundled")
            return nil
        }
        let script = directory.appendingPathComponent("mediaremote-adapter.pl")
        let framework = directory.appendingPathComponent("MediaRemoteAdapter.framework")
        guard FileManager.default.fileExists(atPath: script.path),
              FileManager.default.fileExists(atPath: framework.path) else {
            notchLog.error("media adapter bundle is incomplete")
            return nil
        }
        return (script, framework)
    }()

    static var isBundled: Bool { files != nil }

    init?() {
        guard let files = Self.files else { return nil }
        script = files.script
        framework = files.framework
    }

    func start() {
        stopped = false
        killOrphanedStreams()
        launchStream()
    }

    /// Streams left behind by a previous run that was killed (their parent is now launchd).
    private func killOrphanedStreams() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        // pkill takes a regex; match the path literally. `-P 1` only matches processes whose
        // parent is launchd, so the stream we're about to start is never affected (no wait needed).
        task.arguments = ["-P", "1", "-f", NSRegularExpression.escapedPattern(for: framework.path)]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
    }

    func stop() {
        stopped = true
        restartTask?.cancel()
        restartTask = nil
        streamID &+= 1
        process?.terminate()
        process = nil
        artwork = nil
    }

    func send(_ command: Command) {
        run(["send", String(command.rawValue)])
    }

    /// Jumps to `seconds` into the current track (the adapter takes microseconds).
    func seek(to seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        run(["seek", String(Int64(seconds * 1_000_000))])
    }

    /// One-shot adapter command; the stream reports the result.
    private func run(_ arguments: [String]) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        task.arguments = [script.path, framework.path] + arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
    }

    // MARK: - Stream

    private func launchStream() {
        guard !stopped else { return }
        streamID &+= 1
        let stream = streamID
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        // --micros: exact epoch timestamps (the default string has whole seconds only).
        task.arguments = [script.path, framework.path, "stream", "--debounce=80", "--micros"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        let decoder = MediaStreamDecoder()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            // JSON, base64 and artwork decoding stay on this background queue; each state is
            // complete, so only the newest one of a chunk needs to reach the main thread.
            guard let state = decoder.consume(chunk) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.apply(state, stream: stream) }
            }
        }
        task.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.streamEnded(stream) }
            }
        }

        // Set before launching so a failing launch also backs off (see `streamEnded`).
        launchedAt = Date()
        do {
            try task.run()
            process = task
            notchLog.notice("media adapter started")
        } catch {
            notchLog.error("media adapter failed to start: \(error.localizedDescription, privacy: .public)")
            streamEnded(stream)
        }
    }

    private func streamEnded(_ stream: Int) {
        guard stream == streamID else { return } // an older stream, already replaced or stopped
        process = nil
        guard !stopped else { return }
        // Restart with back-off; the adapter can exit if the media daemon restarts. A stream
        // that ran for a while was healthy, so start over from a short delay.
        if Date().timeIntervalSince(launchedAt) > 30 { restartDelay = 1 }
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, 60)
        notchLog.notice("media adapter exited, restarting in \(delay, privacy: .public)s")
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.launchStream()
        }
    }

    private func apply(_ state: MediaStreamDecoder.State, stream: Int) {
        guard stream == streamID else { return }
        guard let track = state.track else {
            artwork = nil
            onChange?(nil)
            return
        }
        if let decoded = track.artwork {
            if artwork?.id != decoded.id {
                // Points = pixels / 2: the thumbnail is made for Retina at its largest use.
                let size = NSSize(width: CGFloat(decoded.image.width) / 2, height: CGFloat(decoded.image.height) / 2)
                artwork = (decoded.id, NSImage(cgImage: decoded.image, size: size))
            }
        } else {
            artwork = nil
        }
        onChange?(NowPlaying(
            title: track.title,
            artist: track.artist,
            album: track.album,
            artwork: artwork?.image,
            bundleIdentifier: track.bundleIdentifier,
            isPlaying: track.isPlaying,
            duration: track.duration,
            elapsed: track.elapsed,
            timestamp: track.timestamp,
            playbackRate: track.playbackRate,
            accent: track.artwork?.accent
        ))
    }
}

/// Turns the adapter's JSON lines into now-playing states. Only used from the pipe's
/// serial readability queue (one decoder per stream), hence `@unchecked Sendable`.
private final class MediaStreamDecoder: @unchecked Sendable {
    struct Artwork: Sendable {
        /// Changes whenever new artwork is decoded.
        let id: Int
        let image: CGImage
        let accent: Color?
    }

    struct Track: Sendable {
        var title: String
        var artist: String?
        var album: String?
        var bundleIdentifier: String
        var isPlaying: Bool
        var duration: Double?
        var elapsed: Double?
        var timestamp: Date?
        var playbackRate: Double
        var artwork: Artwork?
    }

    struct State: Sendable {
        /// Nil when nothing is playing.
        let track: Track?
    }

    /// Artwork is shown at most 40 pt wide: 80 px covers Retina. Album art arrives at up to
    /// a few thousand pixels, which would otherwise be kept decoded in memory.
    private static let artworkPixels = 80

    private var buffer = Data()
    private var payload: [String: Any] = [:]
    private var artwork: Artwork?
    private var artworkCount = 0
    private let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let iso = ISO8601DateFormatter()

    /// Adds a chunk of output; returns the state after its last complete line, if any.
    func consume(_ chunk: Data) -> State? {
        // Only the new bytes can hold the next newline (artwork lines span many chunks).
        var searchStart = buffer.startIndex + buffer.count
        buffer.append(chunk)
        var latest: State?
        while let newline = buffer[searchStart...].firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            if !line.isEmpty, let state = handle(line: Data(line)) { latest = state }
            buffer.removeSubrange(buffer.startIndex...newline)
            searchStart = buffer.startIndex
        }
        return latest
    }

    private func handle(line: Data) -> State? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let update = object["payload"] as? [String: Any] else { return nil }

        let isDiff = object["diff"] as? Bool ?? false
        let previousAlbum = payload["album"] as? String
        let previousApp = bundleIdentifier
        if !isDiff { payload = [:] }
        for (key, value) in update where key != "artworkData" {
            if value is NSNull {
                payload.removeValue(forKey: key)
            } else {
                payload[key] = value
            }
        }

        if let base64 = update["artworkData"] as? String {
            artwork = Self.decodeArtwork(base64).map { image in
                artworkCount += 1
                return Artwork(id: artworkCount, image: image, accent: image.accentColor)
            }
        } else if !isDiff || update["artworkData"] is NSNull {
            artwork = nil
        } else if payload["album"] as? String != previousAlbum || bundleIdentifier != previousApp {
            // Another album or player without new artwork in the same update: the old cover
            // is wrong for it (the new one, if any, follows in a later update).
            artwork = nil
        }
        return State(track: track)
    }

    /// The app to show and open: for web players the adapter reports a helper process
    /// and the browser as its parent.
    private var bundleIdentifier: String? {
        if let parent = payload["parentApplicationBundleIdentifier"] as? String, !parent.isEmpty { return parent }
        return payload["bundleIdentifier"] as? String
    }

    private var track: Track? {
        guard let title = payload["title"] as? String, !title.isEmpty,
              let bundle = bundleIdentifier else { return nil }
        return Track(
            title: title,
            artist: (payload["artist"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            album: (payload["album"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            bundleIdentifier: bundle,
            isPlaying: payload["playing"] as? Bool ?? false,
            duration: seconds("durationMicros", fallback: "duration"),
            elapsed: seconds("elapsedTimeMicros", fallback: "elapsedTime"),
            timestamp: timestamp,
            playbackRate: (payload["playbackRate"] as? NSNumber)?.doubleValue ?? 1,
            artwork: artwork
        )
    }

    private func seconds(_ microsKey: String, fallback key: String) -> Double? {
        if let micros = payload[microsKey] as? NSNumber { return micros.doubleValue / 1_000_000 }
        return (payload[key] as? NSNumber)?.doubleValue
    }

    private var timestamp: Date? {
        if let micros = payload["timestampEpochMicros"] as? NSNumber {
            return Date(timeIntervalSince1970: micros.doubleValue / 1_000_000)
        }
        // Without --micros (older adapters): an ISO 8601 string.
        guard let string = payload["timestamp"] as? String else { return nil }
        return isoFractional.date(from: string) ?? iso.date(from: string)
    }

    private static func decodeArtwork(_ base64: String) -> CGImage? {
        guard let data = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: artworkPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

extension CGImage {
    /// Average colour of the image, nudged to be vivid enough for an accent
    /// (drawn into a 1×1 bitmap, so it's cheap). Safe off the main thread.
    var accentColor: Color? {
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(self, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn, pixel[3] > 0 else { return nil }
        let alpha = CGFloat(pixel[3])
        let average = NSColor(deviceRed: CGFloat(pixel[0]) / alpha, green: CGFloat(pixel[1]) / alpha,
                              blue: CGFloat(pixel[2]) / alpha, alpha: 1)
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, opacity: CGFloat = 0
        average.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &opacity)
        return Color(hue: hue, saturation: min(max(saturation, 0.45), 0.9), brightness: max(brightness, 0.75))
    }
}

extension NSImage {
    /// See `CGImage.accentColor`.
    var accentColor: Color? {
        cgImage(forProposedRect: nil, context: nil, hints: nil)?.accentColor
    }
}
