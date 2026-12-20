import CoreGraphics

/// Which displays get a notch window, and which one gets islands and live activities.
///
/// On a Mac with a notch, only a display that shows the notch counts: with the lid closed
/// there is none, and a mirrored display (e.g. to a TV) is skipped because everything drawn
/// on it shows on the TV too. Macs without a notch get a virtual one on the menu-bar display.
struct DisplayLayout: Equatable {
    struct Display: Equatable {
        let id: CGDirectDisplayID
        let hasNotch: Bool
        /// Part of a mirror set: the same image is on another display.
        let isMirrored: Bool
    }

    /// Gets islands and live activities; nil when no display may show the notch.
    let primary: CGDirectDisplayID?
    /// Displays with a notch window (empty when `primary` is nil).
    let shown: [CGDirectDisplayID]

    /// - Parameters:
    ///   - displays: in `NSScreen.screens` order (the menu-bar display first).
    ///   - macHasNotch: a notch was seen on this Mac, so a missing one means the lid is closed
    ///     or the display is mirrored, not a Mac without a notch.
    init(displays: [Display], showOnAllDisplays: Bool, macHasNotch: Bool) {
        let candidates = displays.filter { !$0.isMirrored }
        guard let primary = candidates.first(where: \.hasNotch) ?? (macHasNotch ? nil : candidates.first) else {
            self.primary = nil
            shown = []
            return
        }
        self.primary = primary.id
        shown = showOnAllDisplays ? candidates.map(\.id) : [primary.id]
    }
}
