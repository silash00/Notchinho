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

    struct Meeting: Identifiable, Equatable {
        let id: String
        let title: String
        let start: Date
        let end: Date
        let color: Color
        let joinURL: URL?
    }

    let settings = CalendarSettings()
    private(set) var access: Access = .unknown
    /// Upcoming (not yet ended) events from now until the end of tomorrow.
    private(set) var meetings: [Meeting] = []

    @ObservationIgnored private let store = EKEventStore()
    @ObservationIgnored private var context: ModuleContext?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var changeObserver: NSObjectProtocol?
    @ObservationIgnored private var announced = Set<String>()

    func start(context: ModuleContext) {
        self.context = context
        changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        tickTask = Task { [weak self] in
            await self?.requestAccess()
            while !Task.isCancelled {
                self?.reload()
                self?.announceUpcoming()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func stop() {
        tickTask?.cancel()
        tickTask = nil
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
        changeObserver = nil
        context = nil
    }

    func makeCard() -> AnyView? { AnyView(CalendarCard(module: self)) }
    func makeSettings() -> AnyView? { AnyView(CalendarSettingsView(settings: settings)) }

    var nextMeeting: Meeting? { meetings.first }

    var remainingToday: Int {
        meetings.filter { Calendar.current.isDateInToday($0.start) }.count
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

    private func requestAccess() async {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            access = .granted
        case .notDetermined:
            let granted = (try? await store.requestFullAccessToEvents()) ?? false
            access = granted ? .granted : .denied
        default:
            access = .denied
        }
    }

    private func reload() {
        guard access == .granted else { return }
        let now = Date()
        let calendar = Calendar.current
        guard let endOfTomorrow = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: now)) else { return }
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-12 * 3600), end: endOfTomorrow, calendars: nil)
        meetings = store.events(matching: predicate)
            .filter { $0.endDate > now }
            .filter { settings.includeAllDay || !$0.isAllDay }
            .filter { !Self.isDeclined($0) }
            .sorted { $0.startDate < $1.startDate }
            .map { event in
                Meeting(id: "\(event.calendarItemIdentifier)-\(event.startDate.timeIntervalSince1970)",
                        title: event.title ?? "Untitled",
                        start: event.startDate,
                        end: event.endDate,
                        color: Color(nsColor: event.calendar?.color ?? .systemBlue),
                        joinURL: Self.joinURL(in: event))
            }
    }

    private func announceUpcoming() {
        guard settings.alertMinutes > 0, let context else { return }
        let now = Date()
        for meeting in meetings where !announced.contains(meeting.id) {
            let secondsToStart = meeting.start.timeIntervalSince(now)
            guard secondsToStart > 0, secondsToStart <= Double(settings.alertMinutes) * 60 else { continue }
            announced.insert(meeting.id)
            var island = Island(symbol: "calendar", tint: meeting.color, title: meeting.title,
                                subtitle: "Starts \(meeting.start.formatted(.relative(presentation: .named))) · \(meeting.start.formatted(date: .omitted, time: .shortened))",
                                duration: 12, priority: .high)
            if let url = meeting.joinURL {
                island.actions = [IslandAction(title: "Join", role: .primary) { NSWorkspace.shared.open(url) }]
            }
            context.showIsland(island)
        }
    }

    private static func isDeclined(_ event: EKEvent) -> Bool {
        event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false
    }

    /// First video-call link found in the event's URL, location or notes.
    private static func joinURL(in event: EKEvent) -> URL? {
        let hosts = ["meet.google.com", "zoom.us", "teams.microsoft.com", "teams.live.com",
                     "webex.com", "whereby.com", "facetime.apple.com", "chime.aws"]
        func isCall(_ url: URL) -> Bool {
            guard let host = url.host?.lowercased() else { return false }
            return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
        }
        if let url = event.url, isCall(url) { return url }
        let text = [event.location, event.notes].compactMap { $0 }.joined(separator: "\n")
        guard !text.isEmpty, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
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
                    MeetingRow(meeting: meeting, remainingToday: module.remainingToday)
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

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(meeting.color)
                    .frame(width: 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(meeting.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(timeText(now: context.date))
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
    }

    private func timeText(now: Date) -> String {
        let range = "\(meeting.start.formatted(date: .omitted, time: .shortened))–\(meeting.end.formatted(date: .omitted, time: .shortened))"
        if meeting.start <= now { return "Now · until \(meeting.end.formatted(date: .omitted, time: .shortened))" }
        let day = Calendar.current.isDateInToday(meeting.start) ? "" : "Tomorrow "
        return "\(day)\(range) · \(meeting.start.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))"
    }
}

private struct CalendarSettingsView: View {
    @Bindable var settings: CalendarSettings

    var body: some View {
        Picker("Remind me before meetings", selection: $settings.alertMinutes) {
            Text("Off").tag(0)
            Text("1 minute").tag(1)
            Text("5 minutes").tag(5)
            Text("10 minutes").tag(10)
            Text("15 minutes").tag(15)
        }
        Toggle("Include all-day events", isOn: $settings.includeAllDay)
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
