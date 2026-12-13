import SwiftUI

struct NotchView: View {
    let model: NotchViewModel
    var onTap: () -> Void
    var onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var topRadius: CGFloat { model.state == .closed ? 6 : 10 }

    private var bottomRadius: CGFloat {
        switch model.state {
        case .closed: 8
        case .island: 16
        case .open: 26
        }
    }

    var body: some View {
        let size = model.surfaceSize
        ZStack(alignment: .top) {
            // Pure black in every state, so the hardware notch never shows through.
            NotchShape(topRadius: topRadius, bottomRadius: bottomRadius)
                .fill(.black)
            content
                .padding(.horizontal, topRadius)
        }
        .frame(width: size.width + 2 * topRadius, height: size.height)
        .clipShape(NotchShape(topRadius: topRadius, bottomRadius: bottomRadius))
        .overlay {
            if model.state != .closed {
                // Hairline of light along the lower edge.
                NotchShape(topRadius: topRadius, bottomRadius: bottomRadius)
                    .stroke(LinearGradient(colors: [.clear, .clear, .white.opacity(0.10)],
                                           startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if model.state == .island, let island = model.island {
                if island.needsAttention {
                    AttentionGlow(color: island.tint, topRadius: topRadius, bottomRadius: bottomRadius)
                } else {
                    AccentEdge(color: island.tint, topRadius: topRadius, bottomRadius: bottomRadius)
                }
            }
        }
        .shadow(color: .black.opacity(model.state == .closed ? 0 : 0.4), radius: 14, y: 6)
        .scaleEffect(model.isHovering && model.state != .open && !reduceMotion ? 1.04 : 1, anchor: .top)
        .contentShape(Rectangle())
        .onTapGesture { if model.state != .open { onTap() } }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.state)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.liveActivity?.id)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: model.isHovering)
        .animation(.easeInOut(duration: 0.2), value: model.island?.id)
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .closed:
            if let activity = model.liveActivity {
                EarsView(activity: activity, earWidth: model.earWidth)
                    .frame(height: model.closedSize.height)
                    .transition(.opacity)
            }
        case .island:
            if let island = model.island {
                IslandView(island: island)
                    .padding(.top, model.closedSize.height)
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .top)))
                    .id(island.id)
            }
        case .open:
            HomeView(onClose: onClose)
                .padding(.top, model.closedSize.height)
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
        }
    }
}

/// Artwork on the left of the notch, activity indicator on the right.
private struct EarsView: View {
    let activity: LiveActivity
    let earWidth: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if let image = activity.image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: activity.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(activity.tint)
                }
            }
            .frame(width: earWidth - 16, height: earWidth - 16)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .frame(width: earWidth)

            Spacer(minLength: 0)

            Group {
                switch activity.trailing {
                case .equalizer:
                    EqualizerView(isActive: activity.isActive)
                case .dots:
                    WorkingDotsView(isActive: activity.isActive)
                case .symbol(let name):
                    Image(systemName: name)
                        .font(.system(size: 12, weight: .semibold))
                        .symbolEffect(.pulse, isActive: activity.isActive)
                }
            }
            .foregroundStyle(activity.tint)
            .frame(width: earWidth)
        }
    }
}

// Activity indicators use SF Symbol effects: the system animates them, so an idle
// notch with music playing or an agent working costs next to no CPU.

/// Sound waves pulsing (audio playing).
private struct EqualizerView: View {
    let isActive: Bool

    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: 12, weight: .semibold))
            .symbolEffect(.variableColor.iterative.reversing, options: .repeating, isActive: isActive)
            .opacity(isActive ? 0.9 : 0.4)
    }
}

/// Dots lighting up in sequence ("working on it…").
private struct WorkingDotsView: View {
    let isActive: Bool

    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 13, weight: .bold))
            .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating, isActive: isActive)
    }
}

/// Static, soft glow along an island's lower edge in its accent colour.
private struct AccentEdge: View {
    let color: Color
    let topRadius: CGFloat
    let bottomRadius: CGFloat

    var body: some View {
        NotchShape(topRadius: topRadius, bottomRadius: bottomRadius)
            .stroke(LinearGradient(colors: [.clear, .clear, color.opacity(0.55)], startPoint: .top, endPoint: .bottom),
                    lineWidth: 1.5)
            .shadow(color: color.opacity(0.35), radius: 10, y: 4)
            .allowsHitTesting(false)
    }
}

/// Outline drawn around the notch while an island needs attention. It pulses a few times
/// as the island appears, then stays lit: such islands (approvals) can wait for hours, and
/// a never-ending SwiftUI animation would redraw every frame all that time.
private struct AttentionGlow: View {
    let color: Color
    let topRadius: CGFloat
    let bottomRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bright = false

    /// Odd, so the autoreversing pulse ends lit.
    private static let pulses = 5

    var body: some View {
        let lit = bright || reduceMotion
        NotchShape(topRadius: topRadius, bottomRadius: bottomRadius)
            .stroke(color.opacity(lit ? 1 : 0.45), lineWidth: 2)
            .shadow(color: color.opacity(lit ? 0.6 : 0), radius: 8)
            .animation(.easeInOut(duration: 0.8).repeatCount(Self.pulses, autoreverses: true), value: bright)
            .onAppear { bright = true }
            .allowsHitTesting(false)
    }
}

private struct IslandView: View {
    let island: Island

    var body: some View {
        if island.actions.count > Island.maxInlineActions {
            VStack(alignment: .leading, spacing: 8) {
                summary
                HStack(spacing: 6) {
                    buttons
                }
                .padding(.leading, 42) // under the text, past the icon
            }
            .padding(.horizontal, 16)
            .frame(maxHeight: .infinity)
        } else {
            HStack(spacing: 12) {
                summary
                Spacer(minLength: 0)
                buttons
            }
            .padding(.horizontal, 16)
            .frame(maxHeight: .infinity)
        }
    }

    private var buttons: some View {
        ForEach(island.actions) { action in
            Button(action.title) { action.handler() }
                .buttonStyle(IslandButtonStyle(role: action.role))
                .lineLimit(1)
                .fixedSize()
                .armedAfterAppear()
        }
    }

    private var summary: some View {
        HStack(spacing: 12) {
            Group {
                if let image = island.image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 30, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                } else {
                    Image(systemName: island.symbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(island.tint)
                }
            }
            .frame(width: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(island.title)
                    .font(.system(size: 13, weight: .semibold))
                if let subtitle = island.subtitle {
                    if island.actions.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        // Islands with buttons (approvals, questions) show their detail in
                        // full on up to two lines, scaled down rather than truncated: for an
                        // approval it is exactly what gets allowed.
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                    }
                }
            }
            .lineLimit(1)
        }
    }
}

private struct IslandButtonStyle: ButtonStyle {
    let role: IslandAction.Role

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(background.opacity(configuration.isPressed ? 0.7 : 1), in: Capsule())
            .foregroundStyle(.white)
    }

    private var background: Color {
        switch role {
        case .primary: .blue
        case .destructive: .red.opacity(0.8)
        case .normal: .white.opacity(0.15)
        }
    }
}

extension View {
    /// Ignores clicks for a moment after appearing, so a prompt that pops up under the
    /// pointer, or replaces the one just answered, can't be answered by the same click.
    func armedAfterAppear(_ delay: Duration = .milliseconds(600)) -> some View {
        modifier(ArmedAfterAppear(delay: delay))
    }
}

private struct ArmedAfterAppear: ViewModifier {
    let delay: Duration
    @State private var armed = false

    func body(content: Content) -> some View {
        content
            .disabled(!armed)
            .opacity(armed ? 1 : 0.6)
            .task {
                try? await Task.sleep(for: delay)
                if !Task.isCancelled { armed = true }
            }
    }
}
