// Renders the Notchinho app icon and writes a complete AppIcon.appiconset.
// Usage: swift Scripts/make-icon.swift Notchinho/Assets.xcassets/AppIcon.appiconset
import AppKit
import SwiftUI

extension Color {
    init(_ hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

/// A notch hanging from the top edge: flared top corners, rounded bottom.
struct NotchShape: Shape {
    var width: CGFloat
    var height: CGFloat
    var flare: CGFloat
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let x0 = rect.midX - width / 2, x1 = rect.midX + width / 2
        let y0 = rect.minY, y1 = y0 + height, r = min(radius, height, width / 2)
        var p = Path()
        p.move(to: CGPoint(x: x0 - flare, y: y0))
        p.addQuadCurve(to: CGPoint(x: x0, y: y0 + flare), control: CGPoint(x: x0, y: y0))
        p.addLine(to: CGPoint(x: x0, y: y1 - r))
        p.addQuadCurve(to: CGPoint(x: x0 + r, y: y1), control: CGPoint(x: x0, y: y1))
        p.addLine(to: CGPoint(x: x1 - r, y: y1))
        p.addQuadCurve(to: CGPoint(x: x1, y: y1 - r), control: CGPoint(x: x1, y: y1))
        p.addLine(to: CGPoint(x: x1, y: y0 + flare))
        p.addQuadCurve(to: CGPoint(x: x1 + flare, y: y0), control: CGPoint(x: x1, y: y0))
        p.closeSubpath()
        return p
    }
}

/// "Ondas": a black notch on a near-black tile, its outline rippling outwards in a
/// warm gradient, as if it were expanding.
struct AppIcon: View {
    // Apple's macOS icon grid: 824 pt squircle centred on a 1024 pt canvas.
    private let tile: CGFloat = 824
    private let corner: CGFloat = 185
    private let warm = LinearGradient(colors: [Color(0x8B5CF6), Color(0xF472B6), Color(0xFB923C)],
                                      startPoint: .leading, endPoint: .trailing)
    /// (width, height, opacity) of each ripple, outermost first.
    private let ripples: [(CGFloat, CGFloat, Double)] = [(560, 420, 0.35), (470, 320, 0.6), (380, 225, 0.85)]

    var body: some View {
        ZStack {
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(0x1D1C24), Color(0x0A0A0E)], startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [Color.white.opacity(0.05), .clear], center: .top, startRadius: 0, endRadius: 600)
                ForEach(Array(ripples.enumerated()), id: \.offset) { _, ripple in
                    NotchShape(width: ripple.0, height: ripple.1, flare: 36, radius: ripple.1 * 0.42)
                        .stroke(warm, lineWidth: 14)
                        .opacity(ripple.2)
                }
                NotchShape(width: 290, height: 130, flare: 30, radius: 56)
                    .fill(Color.black)
                    .shadow(color: Color(0xF472B6).opacity(0.6), radius: 24)
            }
            .frame(width: tile, height: tile)
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.03)],
                                             startPoint: .top, endPoint: .bottom), lineWidth: 2))
            .shadow(color: .black.opacity(0.35), radius: 22, y: 12)
        }
        .frame(width: 1024, height: 1024)
    }
}

@MainActor
func render(to directory: URL) throws {
    let renderer = ImageRenderer(content: AppIcon())
    renderer.scale = 1
    guard let cgImage = renderer.cgImage else { throw CocoaError(.fileWriteUnknown) }
    let master = directory.appendingPathComponent("icon_1024.png")
    let rep = NSBitmapImageRep(cgImage: cgImage)
    try rep.representation(using: .png, properties: [:])!.write(to: master)

    // (file name, pixel size) for every slot macOS uses.
    let slots: [(String, Int, String, String)] = [
        ("icon_16x16.png", 16, "16x16", "1x"), ("icon_16x16@2x.png", 32, "16x16", "2x"),
        ("icon_32x32.png", 32, "32x32", "1x"), ("icon_32x32@2x.png", 64, "32x32", "2x"),
        ("icon_128x128.png", 128, "128x128", "1x"), ("icon_128x128@2x.png", 256, "128x128", "2x"),
        ("icon_256x256.png", 256, "256x256", "1x"), ("icon_256x256@2x.png", 512, "256x256", "2x"),
        ("icon_512x512.png", 512, "512x512", "1x"), ("icon_512x512@2x.png", 1024, "512x512", "2x"),
    ]
    var images: [[String: String]] = []
    for (name, pixels, size, scale) in slots {
        let target = directory.appendingPathComponent(name)
        // Draw into a bitmap with an exact pixel size (lockFocus would use the screen's 2x scale).
        guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { continue }
        context.imageInterpolation = .high
        context.cgContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        try bitmap.representation(using: .png, properties: [:])!.write(to: target)
        images.append(["idiom": "mac", "size": size, "scale": scale, "filename": name])
    }
    try FileManager.default.removeItem(at: master)

    let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
    let json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    try json.write(to: directory.appendingPathComponent("Contents.json"))
}

let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "AppIcon.appiconset", isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
try MainActor.assumeIsolated { try render(to: output) }
print("Wrote \(output.path)")
