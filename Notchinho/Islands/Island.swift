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

    static func == (lhs: Island, rhs: Island) -> Bool { lhs.id == rhs.id }
}
