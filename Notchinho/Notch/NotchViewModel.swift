import AppKit
import Observation
import OSLog
import SwiftUI

enum NotchState: String, Equatable {
    case closed
    case island
    case open
}

/// Something ongoing shown beside the closed notch ("ears"), e.g. the playing track.
struct LiveActivity: Equatable {
    /// What the right ear shows.
    enum Trailing: Equatable {
        /// Animated bars, for audio.
        case equalizer
        /// Pulsing dots, for "working on it".
        case dots
        case symbol(String)
    }

    var id: String
    var image: NSImage?
    var symbol: String
    var tint: Color = .white
    var trailing: Trailing = .equalizer
    /// Animates the trailing indicator.
    var isActive: Bool
}

let notchLog = Logger(subsystem: "com.silash00.Notchinho", category: "notch")

@MainActor
@Observable
final class NotchViewModel {
    var state: NotchState = .closed {
        didSet { if state != oldValue { notchLog.debug("state \(oldValue.rawValue, privacy: .public) -> \(self.state.rawValue, privacy: .public)") } }
    }
    var island: Island? {
        didSet { if island?.id != oldValue?.id { notchLog.debug("island \(self.island?.title ?? "none", privacy: .private(mask: .hash))") } }
    }
    var liveActivity: LiveActivity?
    var isHovering = false

    let closedSize: CGSize
    @ObservationIgnored private let registry: ModuleRegistry

    /// Open panel: header plus each row of module cards (row height + 10 pt spacing).
    /// Cheap enough for the pointer path: `cardRows` is cached by the registry.
    var openSize: CGSize {
        let rows = registry.cardRows.map { row in row.map(\.cardHeight).max() ?? 56 }
        return Self.openSize(rowHeights: rows)
    }

    /// Largest the open panel can get (every module in its own row); sizes the window.
    static var maximumOpenSize: CGSize {
        openSize(rowHeights: ModuleRegistry.shared.modules.map(\.cardHeight))
    }

    private static func openSize(rowHeights: [CGFloat]) -> CGSize {
        let rows = rowHeights.isEmpty ? [56] : rowHeights
        return CGSize(width: 600, height: 90 + rows.reduce(0) { $0 + $1 + 10 })
    }

    init(closedSize: CGSize, registry: ModuleRegistry = .shared) {
        self.closedSize = closedSize
        self.registry = registry
    }

    /// Width of each "ear" beside the closed notch while a live activity runs.
    var earWidth: CGFloat { closedSize.height + 10 }

    /// Closed surface, widened by the ears when a live activity is shown.
    var closedSurfaceSize: CGSize {
        guard liveActivity != nil else { return closedSize }
        return CGSize(width: closedSize.width + 2 * earWidth, height: closedSize.height)
    }

    var islandSize: CGSize {
        let actions = island?.actions.count ?? 0
        // More than two buttons go on a row of their own, under the text.
        if actions > Island.maxInlineActions {
            return CGSize(width: max(closedSize.width + 360, 560), height: closedSize.height + 84)
        }
        // Islands with buttons need room for the text and the buttons side by side.
        let width = actions > 0 ? max(closedSize.width + 320, 500) : max(closedSize.width + 160, 360)
        return CGSize(width: width, height: closedSize.height + 46)
    }

    /// Size of the black surface (without the top flare) for the current state.
    var surfaceSize: CGSize {
        switch state {
        case .closed: closedSurfaceSize
        case .island: islandSize
        case .open: openSize
        }
    }
}
