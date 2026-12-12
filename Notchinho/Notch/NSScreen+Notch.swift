import AppKit

extension NSScreen {
    /// Size of the physical camera housing, or nil when the display has no notch.
    ///
    /// The notch is the gap between the two auxiliary top areas; its height is the
    /// top safe-area inset. It is always horizontally centred on the display.
    var notchSize: CGSize? {
        guard safeAreaInsets.top > 0,
              let left = auxiliaryTopLeftArea,
              let right = auxiliaryTopRightArea else { return nil }
        let width = right.minX - left.maxX
        guard width > 0 else { return nil }
        return CGSize(width: width, height: safeAreaInsets.top)
    }

    var hasNotch: Bool { notchSize != nil }

    /// Height of the menu bar on this display (falls back to 24 pt when it is hidden).
    var menuBarHeight: CGFloat {
        max(frame.maxY - visibleFrame.maxY, 24)
    }

    /// Size used for the closed state: the physical notch, or a virtual one on notchless displays.
    var closedNotchSize: CGSize {
        notchSize ?? CGSize(width: 200, height: menuBarHeight)
    }

    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
