import AppKit
import EventKit
import SwiftUI

/// Next event, today's agenda count, and a heads-up island before meetings with a Join button.
@MainActor
@Observable
final class CalendarModule: NotchModule {
    let id = "calendar"
    let name = "Calendar"
    let symbol = "calendar"
    var cardWidth: CardWidth { .wide }

    enum Access { case unknown, granted, denied }

    struct Meeting: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let start: Date
        let end: Date
        let color: Color
        let joinURL: URL?
        var isAllDay = false
    }

    let settings = CalendarSettings()
    private(set) var access: Access = .unknown
    /// Upcoming (not yet ended) events from now until the end of tomorrow.
    private(set) var meetings: [Meeting] = []

    /// Created in `start()`: nothing talks to the calendar daemon while the module is off.
    @ObservationIgnored private var fetcher: CalendarFetcher?
    @ObservationIgnored private var context: ModuleContext?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastFetch = Date.distantPast
    /// Bumped by every fetch so an older, slower one can't overwrite a newer result.
    @ObservationIgnored private var fetchGeneration = 0
    /// Meetings already announced, with their end, so the set is pruned once they're over.
    @ObservationIgnored private var announced: [String: Date] = [:]

    /// Announcements are checked often (cheap, in memory); the calendar is re-read on
    /// changes and otherwise only this often.
    private static let tick: Duration = .seconds(30)
    private static let refetchInterval: TimeInterval = 5 * 60

    func start(context: ModuleContext) {
        self.context = context
        fetcher = CalendarFetcher()
        observeChanges()
        tickTask = Task { [weak self] in
            await self?.requestAccess()
            self?.reload()
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tick)
                guard let self, !Task.isCancelled else { return }
                self.tickNow()
            }
        }
    }

    func stop() {
        tickTask?.cancel()
        tickTask = nil
        reloadTask?.cancel()
        reloadTask = nil
        fetchGeneration &+= 1
        let center = NotificationCenter.default
        observers.forEach(center.removeObserver)
        observers.removeAll()
        fetcher = nil
        context = nil
    }

    func makeCard() -> AnyView? { AnyView(CalendarCard(module: self)) }
    func makeSettings() -> AnyView? {
        AnyView(CalendarSettingsView(settings: settings) { [weak self] in self?.reload() })
    }

    var nextMeeting: Meeting? { meetings.first }

    /// Meetings still to come (or under way) on the same day as `now`.
    func remainingToday(now: Date) -> Int {
        meetings.filter { Calendar.current.isDate($0.start, inSameDayAs: now) }.count
    }

    func openCalendarApp() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
    }

    // MARK: - Data

    private func observeChanges() {
        let center = NotificationCenter.default
        let reload: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReload() }
        }
        if let store = fetcher?.store {
            observers.append(center.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main, using: reload))
        }
        // "Today" and "Tomorrow" move at midnight and with the time zone.
        observers.append(center.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main, using: reload))
        observers.append(center.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main, using: reload))
    }

    private func requestAccess() async {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            access = .granted
        case .notDetermined:
            let granted = (try? await fetcher?.store.requestFullAccessToEvents()) ?? false
            access = granted ? .granted : .denied
        default:
            access = .denied
        }
    }

    /// Picks up access granted or revoked in System Settings while running.
    private func updateAccess() {
        let granted = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        guard granted != (access == .granted), access != .unknown else { return }
        access = granted ? .granted : .denied
        if granted {
            // A store created without access stays empty: start over with a new one.
            fetcher = CalendarFetcher()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            observeChanges()
            reload()
        } else {
            meetings = []
        }
    }

    private func tickNow() {
        let now = Date()
        if now.timeIntervalSince(lastFetch) >= Self.refetchInterval {
            updateAccess()
            reload()
        } else if access != .granted {
            updateAccess()
        }
        let current = meetings.filter { $0.end > now }
        if current.count != meetings.count { meetings = current }
        announceUpcoming()
    }

    /// Store changes come in bursts while calendars sync: re-read once they settle.
    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    private func reload() {
        guard access == .granted, let fetcher else { return }
        fetchGeneration &+= 1
        let generation = fetchGeneration
        let includeAllDay = settings.includeAllDay
        lastFetch = Date()
        Task { [weak self] in
            // EventKit fetches are synchronous; Apple suggests running them off the main thread.
            let meetings = await Task.detached(priority: .utility) {
                fetcher.upcoming(includeAllDay: includeAllDay)
            }.value
            guard let self, generation == self.fetchGeneration else { return }
            if meetings != self.meetings { self.meetings = meetings }
            self.announceUpcoming()
        }
    }

    private func announceUpcoming() {
        let now = Date()
        announced = announced.filter { $0.value > now }
        guard settings.alertMinutes > 0, let context else { return }
        // All-day events "start" at midnight: no heads-up for those.
        for meeting in meetings where !meeting.isAllDay && announced[meeting.id] == nil {
            let secondsToStart = meeting.start.timeIntervalSince(now)
            guard secondsToStart > 0, secondsToStart <= Double(settings.alertMinutes) * 60 else { continue }
            announced[meeting.id] = meeting.end
            var island = Island(symbol: "calendar", tint: meeting.color, title: meeting.title,
                                subtitle: "Starts \(meeting.start.formatted(.relative(presentation: .named))) · \(meeting.start.formatted(date: .omitted, time: .shortened))",
                                duration: 12, priority: .high)
            // Waits for the user if nobody is at the Mac, but not past the start.
            island.expiresAt = meeting.start
            if let url = meeting.joinURL {
                island.actions = [IslandAction(title: "Join", role: .primary) { NSWorkspace.shared.open(url) }]
            }
            context.showIsland(island)
        }
    }
}

/// Reads events off the main thread. EventKit's store may be used from any thread; the
/// join-link cache is only touched under the lock, hence `@unchecked Sendable`.
private final class CalendarFetcher: @unchecked Sendable {
    let store = EKEventStore()
    private let lock = NSLock()
    /// Join link per event version: scanning long invite notes on every fetch is wasteful.
    private var joinLinks: [String: URL?] = [:]

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let callHosts = ["meet.google.com", "zoom.us", "teams.microsoft.com", "teams.live.com",
                                    "webex.com", "whereby.com", "facetime.apple.com", "chime.aws"]
    /// Web links, plus the apps' own schemes. Anything else (an arbitrary app's URL scheme in
    /// an invite someone sent) is never offered behind a "Join" button.
    private static let callSchemes: Set<String> = ["https", "http", "zoommtg", "msteams"]

    func upcoming(includeAllDay: Bool) -> [CalendarModule.Meeting] {
        lock.withLock {
            let now = Date()
            let calendar = Calendar.current
            guard let endOfTomorrow = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: now)) else { return [] }
            let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-12 * 3600), end: endOfTomorrow, calendars: nil)
            var links: [String: URL?] = [:]
            let meetings = store.events(matching: predicate)
                .filter { $0.endDate > now }
                .filter { includeAllDay || !$0.isAllDay }
                .filter { $0.status != .canceled && !Self.isDeclined($0) }
                .sorted { $0.startDate < $1.startDate }
                .map { event in
                    let id = "\(event.calendarItemIdentifier)-\(event.startDate.timeIntervalSince1970)"
                    let version = "\(id)-\(event.lastModifiedDate?.timeIntervalSince1970 ?? 0)"
                    let link = joinLinks[version] ?? Self.joinURL(in: event)
                    links[version] = link
                    return CalendarModule.Meeting(id: id,
                                                  title: event.title ?? "Untitled",
                                                  start: event.startDate,
                                                  end: event.endDate,
                                                  color: Color(nsColor: event.calendar?.color ?? .systemBlue),
                                                  joinURL: link,
                                                  isAllDay: event.isAllDay)
                }
            joinLinks = links // keeps only events still in range
            return meetings
        }
    }

    private static func isDeclined(_ event: EKEvent) -> Bool {
        event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false
    }

    /// First video-call link found in the event's URL, location or notes.
    private static func joinURL(in event: EKEvent) -> URL? {
        func isCall(_ url: URL) -> Bool {
            guard let scheme = url.scheme?.lowercased(), callSchemes.contains(scheme),
                  let host = url.host?.lowercased() else { return false }
            return callHosts.contains { host == $0 || host.hasSuffix("." + $0) }
        }
        if let url = event.url, isCall(url) { return url }
        let text = [event.location, event.notes].compactMap { $0 }.joined(separator: "\n")
        guard !text.isEmpty, let detector else { return nil }
        return detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap(\.url)
            .first(where: isCall)
    }
}

@MainActor
@Observable
final class CalendarSettings {
    @ObservationIgnored private let defaults = UserDefaults.standard

    /// Minutes before an event to show the island; 0 turns it off.
    var alertMinutes: Int { didSet { defaults.set(alertMinutes, forKey: Key.alert) } }
    var includeAllDay: Bool { didSet { defaults.set(includeAllDay, forKey: Key.allDay) } }

    private enum Key {
        static let alert = "calendar.alertMinutes"
        static let allDay = "calendar.includeAllDay"
    }

    init() {
        defaults.register(defaults: [Key.alert: 5, Key.allDay: false])
        alertMinutes = defaults.integer(forKey: Key.alert)
        includeAllDay = defaults.bool(forKey: Key.allDay)
    }
}

private struct CalendarCard: View {
    let module: CalendarModule
    /// Set by `--demo` so README images don't depend on when they were made.
    @Environment(\.fixedClockDate) private var fixedClockDate

    var body: some View {
        Group {
            switch module.access {
            case .denied:
                Button(action: module.openPrivacySettings) {
                    Label("Allow Calendar access in System Settings", systemImage: "calendar.badge.exclamationmark")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .buttonStyle(.plain)
            case .unknown:
                Label("Loading calendar…", systemImage: "calendar")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
            case .granted:
                if let meeting = module.nextMeeting {
                    TimelineView(.periodic(from: .now, by: 30)) { timeline in
                        let now = fixedClockDate ?? timeline.date
                        MeetingRow(meeting: meeting, remainingToday: module.remainingToday(now: now), now: now)
                    }
                } else {
                    Label("No more events today or tomorrow", systemImage: "calendar")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .moduleCardStyle()
        .contentShape(Rectangle())
        .onTapGesture(perform: module.openCalendarApp)
        .help("Open Calendar")
    }
}

private struct MeetingRow: View {
    let meeting: CalendarModule.Meeting
    let remainingToday: Int
    let now: Date

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(meeting.color)
                .frame(width: 4)
            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(timeText)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                if remainingToday > 1 {
                    Text("+\(remainingToday - 1) more today")
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            Spacer(minLength: 6)
            if let url = meeting.joinURL {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label("Join", systemImage: "video.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.blue, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var timeText: String {
        let calendar = Calendar.current
        if meeting.start <= now {
            // A multi-day event ends on another day: say which.
            let end = calendar.isDate(meeting.end, inSameDayAs: now)
                ? meeting.end.formatted(date: .omitted, time: .shortened)
                : meeting.end.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            return "Now · until \(end)"
        }
        let range = "\(meeting.start.formatted(date: .omitted, time: .shortened))–\(meeting.end.formatted(date: .omitted, time: .shortened))"
        let day = calendar.isDate(meeting.start, inSameDayAs: now) ? "" : "Tomorrow "
        let relative = RelativeDateTimeFormatter()
        relative.dateTimeStyle = .named
        relative.unitsStyle = .abbreviated
        return "\(day)\(range) · \(relative.localizedString(for: meeting.start, relativeTo: now))"
    }
}

private struct CalendarSettingsView: View {
    @Bindable var settings: CalendarSettings
    let onIncludeAllDayChanged: () -> Void

    var body: some View {
        Picker("Remind me before meetings", selection: $settings.alertMinutes) {
            Text("Off").tag(0)
            Text("1 minute").tag(1)
            Text("5 minutes").tag(5)
            Text("10 minutes").tag(10)
            Text("15 minutes").tag(15)
        }
        Toggle("Include all-day events", isOn: $settings.includeAllDay)
            .onChange(of: settings.includeAllDay) { onIncludeAllDayChanged() }
    }
}

#if DEBUG
extension CalendarModule {
    /// Fake state for README screenshots (`--demo`).
    func applyDemo(_ meetings: [Meeting]) {
        access = .granted
        self.meetings = meetings
    }
}
#endif
