import SwiftUI

/// Notch silhouette: top corners flare outwards into the menu bar, bottom corners are rounded.
/// The drawn body is `rect.width - 2 * topRadius` wide.
struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set {
            topRadius = newValue.first
            bottomRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let t = topRadius
        // Continuous ("squircle") bottom corners, like Apple's hardware: the curve starts
        // earlier than a circular arc and eases in, so there's no visible kink.
        let b = min(bottomRadius * 1.28, (rect.height - t) / 2, (rect.width - 2 * t) / 2)
        let k: CGFloat = 0.36 // control-point pull towards the corner
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.minX + t, y: rect.minY + t),
                          control: CGPoint(x: rect.minX + t, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + t, y: rect.maxY - b))
        path.addCurve(to: CGPoint(x: rect.minX + t + b, y: rect.maxY),
                      control1: CGPoint(x: rect.minX + t, y: rect.maxY - b * k),
                      control2: CGPoint(x: rect.minX + t + b * k, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - t - b, y: rect.maxY))
        path.addCurve(to: CGPoint(x: rect.maxX - t, y: rect.maxY - b),
                      control1: CGPoint(x: rect.maxX - t - b * k, y: rect.maxY),
                      control2: CGPoint(x: rect.maxX - t, y: rect.maxY - b * k))
        path.addLine(to: CGPoint(x: rect.maxX - t, y: rect.minY + t))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY),
                          control: CGPoint(x: rect.maxX - t, y: rect.minY))
        path.closeSubpath()
        return path
    }
}
