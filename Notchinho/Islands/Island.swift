import AppKit
import SwiftUI

/// A button shown on an island (e.g. Allow / Deny).
struct IslandAction: Identifiable {
    enum Role { case normal, primary, destructive }

    let id = UUID()
    var title: String
    var role: Role = .normal
    var handler: @MainActor () -> Void
}

/// A short-lived activity shown under the notch (track changed, meeting soon, battery…).
struct Island: Identifiable, Equatable {
    enum Priority: Int, Comparable {
        case low, normal, high

        static func < (lhs: Priority, rhs: Priority) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let id = UUID()
    var symbol: String
    /// Shown instead of the symbol when set (e.g. album artwork).
    var image: NSImage? = nil
    var tint: Color = .white
    var title: String
    var subtitle: String?
    /// Seconds on screen; nil uses the duration from Settings, `.infinity` stays until dismissed.
    var duration: TimeInterval? = nil
    var priority: Priority = .normal
    var actions: [IslandAction] = []
    /// Outlines the notch with a pulsing glow in `tint` (e.g. waiting for approval).
    var needsAttention = false
    /// Runs when the island itself is clicked, instead of opening the panel
    /// (e.g. jump to the terminal of a Claude Code session).
    var onTap: (@MainActor () -> Void)? = nil
    /// A new island with the same key replaces this one, whether it is showing or still
    /// waiting (e.g. "media.track": only the latest track is worth showing).
    var replaceKey: String? = nil
    /// Dropped if it hasn't shown by then: it waited (behind other islands, or while nobody
    /// was at the Mac) until it was old news, like a track that has since ended.
    var expiresAt: Date? = nil
    /// Module that posted the island, set by its `ModuleContext` so the registry can
    /// remove what a module left behind when it stops.
    var owner: String? = nil

    /// Up to this many buttons sit beside the text; more get a row of their own.
    static let maxInlineActions = 2

    static func == (lhs: Island, rhs: Island) -> Bool { lhs.id == rhs.id }
}
