import AppKit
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
    private var payload: [String: Any] = [:]
    private var artwork: NSImage?
    private var artworkAccent: Color?
    private var restartDelay: TimeInterval = 1
    private var launchedAt = Date.distantPast
    private var stopped = true

    /// Nil when the adapter isn't bundled (run `make vendor`).
    init?() {
        guard let directory = Bundle.main.url(forResource: "MediaRemoteAdapter", withExtension: nil) else { return nil }
        script = directory.appendingPathComponent("mediaremote-adapter.pl")
        framework = directory.appendingPathComponent("MediaRemoteAdapter.framework")
        guard FileManager.default.fileExists(atPath: script.path),
              FileManager.default.fileExists(atPath: framework.path) else { return nil }
    }

    static var isBundled: Bool {
        Bundle.main.url(forResource: "MediaRemoteAdapter", withExtension: nil) != nil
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
        process?.terminate()
        process = nil
    }

    func send(_ command: Command) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        task.arguments = [script.path, framework.path, "send", String(command.rawValue)]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
    }

    // MARK: - Stream

    private func launchStream() {
        guard !stopped else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        task.arguments = [script.path, framework.path, "stream", "--debounce=80"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        let lines = LineSplitter()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            for line in lines.append(chunk) {
                // Main-queue blocks run in order, so updates are applied in the order received.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.handle(line: line) }
                }
            }
        }
        task.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.streamEnded() }
            }
        }

        do {
            try task.run()
            process = task
            launchedAt = Date()
            notchLog.notice("media adapter started")
        } catch {
            notchLog.error("media adapter failed to start: \(error.localizedDescription, privacy: .public)")
            streamEnded()
        }
    }

    private func streamEnded() {
        process = nil
        guard !stopped else { return }
        // Restart with back-off; the adapter can exit if the media daemon restarts. A stream
        // that ran for a while was healthy, so start over from a short delay.
        if Date().timeIntervalSince(launchedAt) > 30 { restartDelay = 1 }
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, 60)
        notchLog.notice("media adapter exited, restarting in \(delay, privacy: .public)s")
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.launchStream()
        }
    }

    private func handle(line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let update = object["payload"] as? [String: Any] else { return }

        let isDiff = object["diff"] as? Bool ?? false
        if !isDiff {
            payload = [:]
            artwork = nil
            artworkAccent = nil
        }
        for (key, value) in update {
            if value is NSNull {
                payload.removeValue(forKey: key)
                if key == "artworkData" { artwork = nil; artworkAccent = nil }
            } else {
                payload[key] = value
                if key == "artworkData", let base64 = value as? String {
                    artwork = Data(base64Encoded: base64).flatMap(NSImage.init(data:))
                    artworkAccent = artwork?.accentColor // once per track
                }
            }
        }
        onChange?(nowPlaying)
    }

    private var nowPlaying: NowPlaying? {
        guard let title = payload["title"] as? String, !title.isEmpty,
              let bundle = payload["bundleIdentifier"] as? String else { return nil }
        return NowPlaying(
            title: title,
            artist: (payload["artist"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            album: (payload["album"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            artwork: artwork,
            bundleIdentifier: bundle,
            isPlaying: payload["playing"] as? Bool ?? false,
            duration: (payload["duration"] as? NSNumber)?.doubleValue,
            elapsed: (payload["elapsedTime"] as? NSNumber)?.doubleValue,
            timestamp: Self.date(payload["timestamp"]),
            playbackRate: (payload["playbackRate"] as? NSNumber)?.doubleValue ?? 1,
            accent: artworkAccent
        )
    }

    private static func date(_ value: Any?) -> Date? {
        if let string = value as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
        }
        if let number = value as? NSNumber {
            let seconds = number.doubleValue
            // Seconds or milliseconds since 1970.
            return Date(timeIntervalSince1970: seconds > 1e11 ? seconds / 1000 : seconds)
        }
        return nil
    }
}

/// Splits a byte stream into newline-terminated lines. Only used from the pipe's
/// serial readability queue.
private final class LineSplitter: @unchecked Sendable {
    private var buffer = Data()

    func append(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            if !line.isEmpty { lines.append(Data(line)) }
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        return lines
    }
}

extension NSImage {
    /// Average colour of the image, nudged to be vivid enough for an accent
    /// (drawn into a 1×1 bitmap, so it's cheap).
    var accentColor: Color? {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .medium
        draw(in: NSRect(x: 0, y: 0, width: 1, height: 1))
        NSGraphicsContext.restoreGraphicsState()
        guard let average = bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB) else { return nil }
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        average.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return Color(hue: hue, saturation: min(max(saturation, 0.45), 0.9), brightness: max(brightness, 0.75))
    }
}
