#if DEBUG
import AppKit
import SwiftUI

/// `Notchinho --demo <dir>` renders README screenshots with made-up data (no real
/// calendar, sessions or usage) and quits. Favourite apps come from the
/// `-apps.favorites` launch argument, so nothing is saved.
@MainActor
enum DemoRenderer {
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--demo"), args.indices.contains(flag + 1) else { return false }
        let dir = URL(fileURLWithPath: args[flag + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let artwork = Self.artwork()
        loadDemoData(artwork: artwork)

        // Panel open with every module.
        let open = model(state: .open)
        if let hero = image(Scene(model: open, height: open.openSize.height + 60)) {
            save(Grid(images: [hero], columns: 1, cell: hero.size, padding: 0), to: dir, name: "hero")
        }

        // Islands.
        let islands: [Island] = [
            {
                var island = Island(symbol: "hand.raised.fill", tint: .orange, title: "Allow Bash?",
                                    subtitle: "notchinho · Bash: Run the test suite", duration: .infinity, priority: .high)
                island.actions = [IslandAction(title: "Deny") {}, IslandAction(title: "Allow", role: .primary) {}]
                island.needsAttention = true
                return island
            }(),
            Island(symbol: "music.note", image: artwork, tint: artwork.accentColor ?? .pink, title: "Midnight City",
                   subtitle: "M83 — Hurry Up, We're Dreaming"),
            {
                var island = Island(symbol: "calendar", tint: .blue, title: "Design review",
                                    subtitle: "Starts in 5 minutes · 15:30", priority: .high)
                island.actions = [IslandAction(title: "Join", role: .primary) {}]
                return island
            }(),
            Island(symbol: AirPodsModule.symbol(forProductID: 0x2024), title: "AirPods Pro",
                   subtitle: "L 85% · R 90% · Case 60%"),
            Island(symbol: "checkmark.circle.fill", tint: .green, title: "Claude finished · notchinho",
                   subtitle: "All 42 tests passed and the app is installed."),
            Island(symbol: "sparkle", tint: .orange, title: "Claude session limit at 80%",
                   subtitle: "Resets 17:30"),
        ]
        let strips = islands.map { island -> NSImage? in
            let model = model(state: .island)
            model.island = island
            return image(Scene(model: model, height: 112, width: 900))
        }
        // A question from Claude is taller (buttons on their own row): a full-width strip below.
        let question: NSImage? = {
            var island = Island(symbol: "questionmark.bubble.fill", tint: .orange, title: "Claude asks · notchinho",
                                subtitle: "Which database should the sync service use?", duration: .infinity, priority: .high)
            island.actions = ["PostgreSQL", "SQLite", "Keep files"].map { IslandAction(title: $0, role: .primary) {} }
                + [IslandAction(title: "Terminal") {}]
            island.needsAttention = true
            let model = model(state: .island)
            model.island = island
            return image(Scene(model: model, height: model.islandSize.height + 30, width: 2 * 900 + 16))
        }()
        save(Grid(images: strips.compactMap { $0 }, columns: 2, cell: CGSize(width: 900, height: 112), footer: question),
             to: dir, name: "islands")

        // Live activities beside the closed notch.
        let ears = [
            LiveActivity(id: "media", image: artwork, symbol: "music.note", isActive: true),
            LiveActivity(id: "claude", symbol: "sparkle", tint: Color(red: 0.85, green: 0.47, blue: 0.34),
                         trailing: .dots, isActive: true),
            LiveActivity(id: "claude", symbol: "sparkle", tint: .orange, trailing: .symbol("hand.raised.fill"), isActive: true),
        ].compactMap { activity -> NSImage? in
            let model = model(state: .closed)
            model.liveActivity = activity
            return image(Scene(model: model, height: 52, width: 720))
        }
        save(Grid(images: ears, columns: 1, cell: CGSize(width: 720, height: 52)), to: dir, name: "live-activities")

        // The modules were never started: don't let `applicationWillTerminate` stop them.
        ModuleRegistry.shared.demoActivate([])
        NSApp.terminate(nil)
        return true
    }

    // MARK: - Data

    private static func loadDemoData(artwork: NSImage) {
        let registry = ModuleRegistry.shared
        registry.demoActivate(["apps", "media", "battery", "claude-usage", "calendar", "weather", "markets"])
        let now = Date()
        let calendar = Calendar.current

        (registry.module(id: "apps") as? AppsModule)?.applyDemo(running: ["com.googlecode.iterm2", "com.microsoft.VSCode", "com.apple.finder"])
        (registry.module(id: "media") as? MediaModule)?.debugInject(NowPlaying(
            title: "Midnight City", artist: "M83", album: "Hurry Up, We're Dreaming", artwork: artwork,
            bundleIdentifier: "com.apple.Music", isPlaying: true, duration: 243, elapsed: 96,
            timestamp: now, playbackRate: 0, accent: artwork.accentColor))
        (registry.module(id: "battery") as? BatteryModule)?.apply(BatteryStatus(
            percent: 84, isPluggedIn: false, isCharging: false, isCharged: false, minutesRemaining: 372))

        let sessionReset = calendar.date(bySettingHour: 17, minute: 30, second: 0, of: now) ?? now
        let weekReset = calendar.nextDate(after: now, matching: DateComponents(hour: 11, weekday: 5),
                                          matchingPolicy: .nextTime) ?? now
        (registry.module(id: "claude-usage") as? ClaudeUsageModule)?.applyDemo(
            plan: ClaudePlanUsage(session: ClaudeUsageWindow(percent: 42, resetsAt: sessionReset),
                                  week: ClaudeUsageWindow(percent: 18, resetsAt: weekReset)),
            local: ClaudeLocalUsage(tokensToday: 2_400_000, responsesToday: 140, tokensLast5Hours: 900_000,
                                   dailyTokens: [0, 0, 1_200_000, 3_100_000, 2_000_000, 0, 400_000, 5_200_000, 4_100_000,
                                                 2_600_000, 0, 0, 3_300_000, 6_000_000, 4_400_000, 1_900_000, 2_800_000,
                                                 0, 700_000, 3_900_000, 5_100_000, 4_600_000, 2_200_000, 0, 0,
                                                 3_000_000, 4_800_000, 5_600_000, 3_700_000, 2_400_000]),
            sessions: [
                AgentSession(id: "a", project: "notchinho", status: .working("Bash: Run the test suite"), updatedAt: now,
                             subagents: ["1": "Review the hook server", "2": "Find usages"]),
                AgentSession(id: "b", project: "api-server", status: .finished, updatedAt: now.addingTimeInterval(-360)),
            ])
        // Relative to the fixed clock the card reads in demos ("in 12 min", "15:54–16:24").
        let clock = clockDate
        (registry.module(id: "calendar") as? CalendarModule)?.applyDemo([
            .init(id: "1", title: "Design review", start: clock.addingTimeInterval(12 * 60),
                  end: clock.addingTimeInterval(42 * 60), color: .blue, joinURL: URL(string: "https://meet.google.com/abc-defg-hij")),
            .init(id: "2", title: "1:1", start: clock.addingTimeInterval(3 * 3600),
                  end: clock.addingTimeInterval(3.5 * 3600), color: .purple, joinURL: nil),
            .init(id: "3", title: "Sprint planning", start: clock.addingTimeInterval(5 * 3600),
                  end: clock.addingTimeInterval(6 * 3600), color: .orange, joinURL: nil),
        ])
        (registry.module(id: "weather") as? WeatherModule)?.applyDemo(WeatherModule.Weather(
            temperature: 24, apparent: 26, code: 2, isDay: true, high: 27, low: 18, rainChance: 20, place: "São Paulo"))
        (registry.module(id: "markets") as? MarketsModule)?.applyDemo([
            "BTCBRL": .init(value: 512_340, changePercent: 2.41),
            "BTCUSD": .init(value: 92_180, changePercent: 1.87),
            "USDBRL": .init(value: 5.56, changePercent: -0.32),
        ])
    }

    /// Abstract cover art (not a real album).
    private static func artwork() -> NSImage {
        let view = ZStack {
            LinearGradient(colors: [Color(red: 0.35, green: 0.2, blue: 0.9), Color(red: 0.95, green: 0.35, blue: 0.6)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(Color(red: 1, green: 0.75, blue: 0.35)).frame(width: 90).offset(x: 40, y: 35).blur(radius: 2)
            Circle().stroke(.white.opacity(0.5), lineWidth: 6).frame(width: 120).offset(x: -40, y: -30)
        }
        .frame(width: 200, height: 200)
        .clipped()
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        return renderer.nsImage ?? NSImage()
    }

    private static func model(state: NotchState) -> NotchViewModel {
        let model = NotchViewModel(closedSize: CGSize(width: 185, height: 32))
        model.state = state
        return model
    }

    // MARK: - Rendering

    /// Rendered at 2x, sized in points (the grids lay the images out by `size`).
    private static func image<V: View>(_ view: V) -> NSImage? {
        guard let image = DebugImage.render(view) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width / 2, height: image.height / 2))
    }

    private static func save<V: View>(_ view: V, to dir: URL, name: String) {
        DebugImage.writePNG(view, to: dir.appendingPathComponent("\(name).png"))
    }

    /// The clock in the open notch, fixed so `make demo` output only changes when the UI
    /// does. Matches the fake menu bar ("Sat 15:42").
    fileprivate static let clockDate: Date = {
        let components = DateComponents(year: 2026, month: 3, day: 14, hour: 15, minute: 42)
        return Calendar.current.date(from: components) ?? Date(timeIntervalSince1970: 0)
    }()
}

/// A slice of a Mac screen: wallpaper, menu bar and the notch on top.
private struct Scene: View {
    let model: NotchViewModel
    var height: CGFloat
    var width: CGFloat = 1100

    var body: some View {
        ZStack(alignment: .top) {
            Wallpaper()
            MenuBar()
            NotchView(model: model, onTap: {}, onClose: {})
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .environment(\.colorScheme, .dark)
        .environment(\.skipsEntrance, true)
        .environment(\.fixedClockDate, DemoRenderer.clockDate)
    }
}

private struct Wallpaper: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.12, green: 0.1, blue: 0.3), Color(red: 0.33, green: 0.13, blue: 0.55),
                                    Color(red: 0.75, green: 0.25, blue: 0.5)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.5), .clear],
                           center: UnitPoint(x: 0.12, y: 0.95), startRadius: 0, endRadius: 650)
            RadialGradient(colors: [Color(red: 0.98, green: 0.62, blue: 0.24).opacity(0.35), .clear],
                           center: UnitPoint(x: 0.92, y: 0.9), startRadius: 0, endRadius: 550)
        }
    }
}

private struct MenuBar: View {
    var body: some View {
        HStack(spacing: 18) {
            Image(systemName: "apple.logo")
            Text("Finder").fontWeight(.bold)
            Text("File")
            Text("Edit")
            Text("View")
            Spacer()
            Image(systemName: "wifi")
            Image(systemName: "battery.75percent")
            Text("Sat 15:42")
        }
        .font(.system(size: 13))
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 32)
        .background(.black.opacity(0.22))
    }
}

/// Images laid out in a grid on a dark background.
private struct Grid: View {
    let images: [NSImage]
    let columns: Int
    let cell: CGSize
    var padding: CGFloat = 16
    /// Full-width image under the rows, at its own size.
    var footer: NSImage? = nil

    var body: some View {
        let rows = stride(from: 0, to: images.count, by: columns).map { Array(images[$0..<min($0 + columns, images.count)]) }
        VStack(spacing: 16) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 16) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, image in
                        Image(nsImage: image).resizable().frame(width: cell.width, height: cell.height)
                    }
                }
            }
            if let footer {
                Image(nsImage: footer).resizable().frame(width: footer.size.width, height: footer.size.height)
            }
        }
        .padding(padding)
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
    }
}
#endif
