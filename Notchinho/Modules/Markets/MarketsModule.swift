import SwiftUI

/// Bitcoin (R$ and US$) and the dollar in reais, with the day's change.
/// Data: AwesomeAPI (economia.awesomeapi.com.br), free and keyless; responses are
/// cached for 5 minutes on their side, so we refresh at the same pace.
@MainActor
@Observable
final class MarketsModule: NotchModule {
    let id = "markets"
    let name = "Markets"
    let symbol = "chart.line.uptrend.xyaxis"
    var cardWidth: CardWidth { .full }
    var cardHeight: CGFloat { 44 }

    struct Pair: Identifiable {
        let id: String // AwesomeAPI key, e.g. "USDBRL"
        let asset: String
        let currency: String // ISO code of the quote currency
        let decimals: Int
    }

    struct Quote: Equatable {
        let value: Double
        let changePercent: Double
    }

    static let pairs = [
        Pair(id: "BTCBRL", asset: "BTC", currency: "BRL", decimals: 0),
        Pair(id: "BTCUSD", asset: "BTC", currency: "USD", decimals: 0),
        Pair(id: "USDBRL", asset: "USD", currency: "BRL", decimals: 2),
    ]

    private(set) var quotes: [String: Quote] = [:]
    private(set) var lastUpdated: Date?
    private(set) var failed = false

    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private static let interval: TimeInterval = 5 * 60
    private static let endpoint = URL(string: "https://economia.awesomeapi.com.br/json/last/"
        + pairs.map { "\($0.id.prefix(3))-\($0.id.suffix(3))" }.joined(separator: ","))!

    func start(context: ModuleContext) {
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    func makeCard() -> AnyView? { AnyView(MarketsCard(module: self)) }

    func refreshNow() {
        Task { await refresh() }
    }

    private func refresh() async {
        struct Raw: Decodable {
            let bid: String
            let pctChange: String
        }
        var request = URLRequest(url: Self.endpoint)
        request.timeoutInterval = 15
        request.setValue("Notchinho (macOS)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let raw = try JSONDecoder().decode([String: Raw].self, from: data)
            var updated: [String: Quote] = [:]
            for (key, value) in raw {
                guard let bid = Double(value.bid), let change = Double(value.pctChange) else { continue }
                updated[key] = Quote(value: bid, changePercent: change)
            }
            quotes = updated
            lastUpdated = Date()
            failed = false
        } catch {
            failed = true // keep showing the last values
            notchLog.notice("markets refresh failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

private struct MarketsCard: View {
    let module: MarketsModule

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(MarketsModule.pairs.enumerated()), id: \.element.id) { index, pair in
                if index > 0 {
                    Rectangle()
                        .fill(.white.opacity(0.12))
                        .frame(width: 1)
                        .padding(.vertical, 4)
                }
                QuoteView(pair: pair, quote: module.quotes[pair.id])
                    .frame(maxWidth: .infinity)
            }
        }
        .moduleCardStyle(height: module.cardHeight)
        .contentShape(Rectangle())
        .onTapGesture(perform: module.refreshNow)
        .help(helpText)
    }

    private var helpText: String {
        guard let updated = module.lastUpdated else { return "Loading… Click to refresh" }
        let time = updated.formatted(date: .omitted, time: .shortened)
        return module.failed ? "Offline · last update \(time)" : "Updated \(time) · click to refresh"
    }
}

private struct QuoteView: View {
    let pair: MarketsModule.Pair
    let quote: MarketsModule.Quote?

    private static let locale = Locale(identifier: "pt_BR")

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            // Line 1: pair and the day's change.
            HStack(spacing: 4) {
                Text("\(pair.asset) · \(pair.currency)")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                Spacer(minLength: 2)
                if let quote {
                    let isUp = quote.changePercent >= 0
                    HStack(spacing: 2) {
                        Image(systemName: isUp ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                            .font(.system(size: 6))
                        Text(quote.changePercent.formatted(.number.precision(.fractionLength(2)).sign(strategy: .always()).locale(Self.locale)) + "%")
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(isUp ? .green : .red)
                }
            }
            // Line 2: value.
            Text(quote.map { formatted($0.value) } ?? "–")
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
    }

    private func formatted(_ value: Double) -> String {
        value.formatted(.currency(code: pair.currency)
            .precision(.fractionLength(pair.decimals))
            .locale(Self.locale))
    }
}

#if DEBUG
extension MarketsModule {
    /// Fake state for README screenshots (`--demo`).
    func applyDemo(_ quotes: [String: Quote]) {
        self.quotes = quotes
        lastUpdated = Date()
    }
}
#endif
