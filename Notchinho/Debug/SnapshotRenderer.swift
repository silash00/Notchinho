#if DEBUG
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Debug helper: `Notchinho --snapshot <dir>` renders each notch state to PNG and quits.
/// Lets you check the visuals without screen-recording permission.
@MainActor
enum SnapshotRenderer {
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--snapshot"), args.indices.contains(flag + 1) else { return false }
        let dir = URL(fileURLWithPath: args[flag + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let notch = CGSize(width: 185, height: 32)
        let island = Island(symbol: "calendar", tint: .orange, title: "Design review", subtitle: "Starts in 5 min")
        for state in [NotchState.closed, .island, .open] {
            let model = NotchViewModel(closedSize: notch)
            model.island = island
            model.state = state
            let view = NotchView(model: model, onTap: {}, onClose: {})
                .frame(width: NotchViewModel.maximumOpenSize.width + 60, height: NotchViewModel.maximumOpenSize.height + 40)
                .background(Color(white: 0.85))
                .environment(\.colorScheme, .dark)
            DebugImage.writePNG(view, to: dir.appendingPathComponent("notch-\(state.rawValue).png"))
        }
        NSApp.terminate(nil)
        return true
    }
}

/// Rendering helpers shared by `--snapshot` and `--demo`.
@MainActor
enum DebugImage {
    /// Renders `view` at 2x.
    static func render<V: View>(_ view: V) -> CGImage? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        return renderer.cgImage
    }

    /// Writes `view` as an 8-bit sRGB PNG. `ImageRenderer` can hand back 16-bit images
    /// (gradients, shadows), which doubles the size of the README images for nothing.
    static func writePNG<V: View>(_ view: V, to url: URL) {
        guard let image = render(view) else { return }
        writePNG(image, to: url)
    }

    static func writePNG(_ image: CGImage, to url: URL) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let flattened = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, flattened, nil)
        CGImageDestinationFinalize(destination)
    }
}
#endif
