import SwiftUI

/// Content of the expanded notch: clock plus the cards of running modules,
/// laid out in rows (full-width cards alone, half-width cards in pairs).
struct HomeView: View {
    var onClose: () -> Void
    /// Drives the staggered entrance (only animates while the panel opens).
    @State private var appeared = false
    /// Static renders (README screenshots) skip the entrance.
    @Environment(\.skipsEntrance) private var skipsEntrance
    /// Static renders show this time instead of the clock, so they come out the same every run.
    @Environment(\.fixedClockDate) private var fixedClockDate
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func makeRows() -> [[ModuleCardItem]] {
        ModuleRegistry.shared.cardRows.map { row in
            row.compactMap { module in
                module.makeCard().map {
                    ModuleCardItem(id: module.id, view: $0, weight: module.cardWidth.weight, height: module.cardHeight)
                }
            }
        }
    }

    var body: some View {
        let rows = makeRows()
        let shown = appeared || skipsEntrance || reduceMotion
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                if let fixedClockDate {
                    ClockText(date: fixedClockDate)
                } else {
                    TimelineView(.everyMinute) { context in
                        ClockText(date: context.date)
                    }
                }
                Spacer()
                // Small header accessories from modules (e.g. favourite apps): no extra height.
                ForEach(ModuleRegistry.shared.activeModules.compactMap { module in
                    module.makeHeaderAccessory().map { ModuleCardItem(id: module.id, view: $0, weight: 1, height: 0) }
                }) { $0.view }
                    .padding(.trailing, 6)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                #if DEBUG
                HeaderButton(symbol: "bell.badge", help: "Show a test island") {
                    NotchManager.shared.showTestIsland()
                }
                #endif
                HeaderButton(symbol: "xmark", help: "Close", action: onClose)
            }
            .entrance(shown, index: 0)

            if rows.isEmpty {
                Text("Turn on modules in Settings.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
            }
            // Rows are identified by their modules, so a card appearing (AirPods connecting)
            // doesn't give every later row a new identity and reset its state.
            ForEach(Array(rows.enumerated()), id: \.element.rowID) { index, row in
                CardRow(items: row)
                    .entrance(shown, index: index + 1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 8)
        .onAppear { appeared = true }
    }
}

private struct ClockText: View {
    let date: Date

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(date, format: .dateTime.hour().minute())
                .font(.system(size: 26, weight: .semibold, design: .rounded))
            Text(date, format: .dateTime.weekday(.wide).day().month(.wide))
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.6))
        }
    }
}

extension EnvironmentValues {
    @Entry var skipsEntrance = false
    @Entry var fixedClockDate: Date? = nil
}

private extension Array where Element == ModuleCardItem {
    var rowID: String { map(\.id).joined(separator: "+") }
}

private extension View {
    /// Fades and lifts a row into place, each row a little after the previous one.
    func entrance(_ appeared: Bool, index: Int) -> some View {
        opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 8)
            .animation(.spring(response: 0.38, dampingFraction: 0.85).delay(0.035 * Double(index)), value: appeared)
    }
}

private struct ModuleCardItem: Identifiable {
    let id: String
    let view: AnyView
    let weight: CGFloat
    let height: CGFloat
}

/// Cards side by side, each sized by its weight.
private struct CardRow: View {
    let items: [ModuleCardItem]
    private let spacing: CGFloat = 10

    var body: some View {
        GeometryReader { proxy in
            let totalWeight = items.map(\.weight).reduce(0, +)
            let available = proxy.size.width - spacing * CGFloat(items.count - 1)
            HStack(spacing: spacing) {
                ForEach(items) { item in
                    item.view.frame(width: available * item.weight / totalWeight)
                }
            }
        }
        .frame(height: items.map(\.height).max() ?? 56)
    }
}

private struct HeaderButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .frame(width: 24, height: 24)
                .background(.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

extension View {
    /// Shared look for cards in the open notch: soft gradient, hairline border,
    /// slight brighten on hover. `tint` washes the card in an accent colour.
    func moduleCardStyle(height: CGFloat = 56, tint: Color? = nil) -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
            .modifier(CardSurface(tint: tint))
    }
}

private struct CardSurface: ViewModifier {
    let tint: Color?
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .background {
                ZStack {
                    shape.fill(LinearGradient(colors: [.white.opacity(hovering ? 0.12 : 0.09),
                                                       .white.opacity(hovering ? 0.08 : 0.05)],
                                              startPoint: .top, endPoint: .bottom))
                    if let tint {
                        shape.fill(LinearGradient(colors: [tint.opacity(0.28), tint.opacity(0.0)],
                                                  startPoint: .leading, endPoint: .trailing))
                    }
                }
            }
            .overlay(shape.strokeBorder(.white.opacity(0.06), lineWidth: 1))
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}
