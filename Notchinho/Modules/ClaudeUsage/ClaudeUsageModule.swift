import SwiftUI

/// Claude Code in the notch:
/// - plan limits (session / week) from the usage API and today's tokens from local transcripts;
/// - live agent activity from Claude Code hooks: what each session is doing, islands when
///   it finishes or needs you, and Allow / Deny for permission requests.
@MainActor
@Observable
final class ClaudeUsageModule: NotchModule {
    let id = "claude-usage"
    let name = "Claude Code"
    let symbol = "sparkle"
    var cardWidth: CardWidth { .full }

    let settings = ClaudeUsageSettings()
    private(set) var plan: ClaudePlanUsage?
    private(set) var planError: ClaudePlanUsageError?
    private(set) var local = ClaudeLocalUsage()
    private(set) var sessions: [String: AgentSession] = [:]
    private(set) var approvals: [PendingApproval] = []
    private(set) var questions: [PendingQuestion] = []
    private(set) var hooksConnected = ClaudeHookInstaller.isInstalled

    @ObservationIgnored private var context: ModuleContext?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var blockedUntil: Date?
    @ObservationIgnored private var server: ClaudeHookServer?
    @ObservationIgnored private let localScanner = ClaudeLocalUsageScanner()

    private static let planInterval: TimeInterval = 5 * 60
    private static let tickInterval: TimeInterval = 60
    private static let thresholds = [95.0, 80.0]
    static let accent = Color(red: 0.85, green: 0.47, blue: 0.34)

    var isAvailable: Bool {
        FileManager.default.fileExists(atPath: ClaudeLocalUsage.projectsDirectory.path)
    }

    /// Sessions worth showing: active ones first, then recently finished.
    var visibleSessions: [AgentSession] {
        sessions.values
            .filter { $0.status.isActive || Date().timeIntervalSince($0.updatedAt) < 15 * 60 }
            .sorted { lhs, rhs in
                if lhs.status.isActive != rhs.status.isActive { return lhs.status.isActive }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    func start(context: ModuleContext) {
        self.context = context
        ClaudeHookInstaller.upgradeIfNeeded()
        startServer()
        offerConnectionOnce()
        refreshTask = Task { [weak self] in
            var lastPlanFetch = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshLocal()
                if Date().timeIntervalSince(lastPlanFetch) >= Self.planInterval {
                    lastPlanFetch = Date()
                    await self.refreshPlan()
                }
                self.pruneSessions()
                try? await Task.sleep(for: .seconds(Self.tickInterval))
            }
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        for approval in approvals {
            server?.reply(to: approval.id, with: nil)
            context?.dismissIsland(approval.islandID)
        }
        approvals.removeAll()
        for question in questions {
            server?.reply(to: question.id, with: nil)
            context?.dismissIsland(question.islandID)
        }
        questions.removeAll()
        server?.stop()
        server = nil
        context?.clearLiveActivity(id)
        context = nil
    }

    func makeCard() -> AnyView? { AnyView(ClaudeCard(module: self)) }
    func makeSettings() -> AnyView? { AnyView(ClaudeSettingsView(module: self)) }

    func refreshNow() {
        Task {
            await refreshLocal()
            await refreshPlan()
        }
    }

    // MARK: - Hooks connection

    func setHooksConnected(_ connect: Bool) throws {
        if connect {
            try ClaudeHookInstaller.install()
        } else {
            try ClaudeHookInstaller.uninstall()
        }
        hooksConnected = ClaudeHookInstaller.isInstalled
    }

    /// First run with Claude Code installed: offer to connect from the notch instead of
    /// making people find the switch in Settings.
    private func offerConnectionOnce() {
        let key = "claude.connectOffered"
        guard !hooksConnected, !UserDefaults.standard.bool(forKey: key), let context else { return }
        UserDefaults.standard.set(true, forKey: key)

        var island = Island(symbol: "sparkle", tint: Self.accent, title: "Connect Claude Code?",
                            subtitle: "See what agents are doing and approve permissions here",
                            duration: 20)
        let islandID = island.id
        island.actions = [
            IslandAction(title: "Not now") { context.dismissIsland(islandID) },
            IslandAction(title: "Connect", role: .primary) { [weak self] in
                context.dismissIsland(islandID)
                do {
                    try self?.setHooksConnected(true)
                    context.showIsland(Island(symbol: "checkmark.circle.fill", tint: .green,
                                              title: "Claude Code connected",
                                              subtitle: "New sessions will show up here", duration: 4))
                } catch {
                    context.showIsland(Island(symbol: "exclamationmark.triangle.fill", tint: .orange,
                                              title: "Couldn't connect Claude Code",
                                              subtitle: "Try again in Settings → Modules", duration: 6))
                }
            },
        ]
        context.showIsland(island)
    }

    private func startServer() {
        try? FileManager.default.createDirectory(at: ClaudeHookInstaller.supportDirectory, withIntermediateDirectories: true)
        let server = ClaudeHookServer(
            path: ClaudeHookInstaller.socketPath,
            onEvent: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event) } }
            },
            onReplyChannelClosed: { [weak self] channel in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.pendingAbandoned(channel) } }
            }
        )
        do {
            try server.start()
            self.server = server
        } catch {
            notchLog.error("claude hook server failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Agent events

    private func handle(_ raw: ClaudeHookServer.Event) {
        // Events queued just before stop() must not create prompts nobody can see.
        guard context != nil, let event = AgentHookEvent(name: raw.name, payload: raw.payload) else {
            if let channel = raw.replyChannel { server?.reply(to: channel, with: nil) }
            return
        }
        notchLog.notice("claude hook \(event.name, privacy: .public) \(event.project, privacy: .private(mask: .hash))")

        // Later activity from the same agent means its pending prompt was answered elsewhere.
        // The generic PreToolUse hook for AskUserQuestion runs alongside the question's own
        // hook, so it says nothing about the question.
        let isQuestionEcho = event.name == "PreToolUse" && event.toolName == "AskUserQuestion"
        if !ClaudeHookServer.replyEvents.contains(event.name), !isQuestionEcho {
            clearPending(for: event.sessionID, agentID: event.agentID)
        }

        var session = sessions[event.sessionID]
            ?? AgentSession(id: event.sessionID, project: event.project, status: .idle, updatedAt: Date())
        session.project = event.project
        session.updatedAt = Date()
        if session.terminalPID == nil {
            session.terminalPID = Self.terminalApp(from: raw.ancestors)
        }
        let quiet = terminalInFront(session)

        switch event.name {
        case "SessionStart":
            session.status = .idle
        case "UserPromptSubmit":
            session.status = .working("Thinking…")
            session.turnStartedAt = Date()
        case "PreToolUse":
            session.status = .working(event.toolSummary)
            if event.isSubagentLaunch, let toolUseID = event.toolUseID {
                let input = event.json["tool_input"] as? [String: Any]
                session.subagents[toolUseID] = (input?["description"] as? String)
                    ?? (input?["subagent_type"] as? String) ?? "Subagent"
            }
        case "PostToolUse":
            session.status = .working("Thinking…")
            if let toolUseID = event.toolUseID { session.subagents[toolUseID] = nil }
        case "PermissionRequest":
            session.status = .waiting("Needs approval")
            if let channel = raw.replyChannel {
                requestApproval(event, channel: channel, quiet: quiet)
            }
        case "AskUserQuestion":
            session.status = .waiting("Question for you")
            if let channel = raw.replyChannel {
                ask(event, channel: channel, quiet: quiet)
            }
        case "Notification":
            let type = event.json["notification_type"] as? String
            if type == "idle_prompt" || type == "agent_needs_input" || type == "elicitation_dialog" {
                session.status = .waiting("Waiting for you")
                if settings.notifyWaiting, !quiet {
                    show(Island(symbol: "hand.raised.fill", tint: .yellow,
                                title: "Claude is waiting · \(event.project)",
                                subtitle: event.json["message"] as? String),
                         for: session, sound: .attention)
                }
            }
        case "Stop":
            let elapsed = session.turnStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            session.status = .finished
            session.turnStartedAt = nil
            session.subagents.removeAll()
            if settings.notifyFinished, elapsed >= settings.minimumTurnSeconds, !quiet {
                show(Island(symbol: "checkmark.circle.fill", tint: .green,
                            title: "Claude finished · \(event.project)",
                            subtitle: event.lastMessageSnippet),
                     for: session, sound: .finished)
            }
        case "StopFailure":
            let error = (event.json["error"] as? String ?? "error").replacingOccurrences(of: "_", with: " ")
            session.status = .failed(error)
            session.turnStartedAt = nil
            session.subagents.removeAll()
            show(Island(symbol: "exclamationmark.triangle.fill", tint: .red,
                        title: "Claude stopped · \(event.project)", subtitle: error, priority: .high),
                 for: session, sound: quiet ? nil : .failed)
        case "SessionEnd":
            clearPending(for: event.sessionID, agentID: nil, allAgents: true)
            sessions[event.sessionID] = nil
            updateLiveActivity()
            return
        default:
            break
        }
        sessions[event.sessionID] = session
        updateLiveActivity()
    }

    /// Shows a session island; clicking it brings the session's terminal to the front.
    private func show(_ island: Island, for session: AgentSession, sound: Sound?) {
        var island = island
        if session.terminalPID != nil {
            let islandID = island.id
            let sessionID = session.id
            island.onTap = { [weak self] in
                self?.context?.dismissIsland(islandID)
                self?.focusTerminal(sessionID)
            }
        }
        context?.showIsland(island)
        if let sound { play(sound) }
    }

    private func requestApproval(_ event: AgentHookEvent, channel: ClaudeHookServer.ReplyChannel, quiet: Bool) {
        // What gets approved must be shown in full: the real command or path, never the
        // agent's own description of it. If it doesn't fit, or the session's terminal is in
        // front, Claude Code asks in the terminal.
        guard settings.approvalsInNotch, !quiet, let summary = event.approvalSummary else {
            server?.reply(to: channel, with: nil)
            return
        }
        var island = Island(symbol: "hand.raised.fill", tint: .orange,
                            title: "Allow \(event.toolName)?",
                            subtitle: "\(event.project) · \(summary)", duration: .infinity, priority: .high)
        let islandID = island.id
        island.actions = [
            IslandAction(title: "Deny", role: .normal) { [weak self] in self?.answer(channel, allow: false, islandID: islandID) },
            IslandAction(title: "Allow", role: .primary) { [weak self] in self?.answer(channel, allow: true, islandID: islandID) },
        ]
        island.needsAttention = true
        // Keep the island id so it can be dismissed when answered elsewhere.
        approvals.append(PendingApproval(id: channel, sessionID: event.sessionID, project: event.project,
                                         summary: summary, agentID: event.agentID, islandID: islandID))
        context?.showIsland(island)
        play(.attention)
        expireWhenHookGivesUp(channel, islandID: islandID)
    }

    /// `islandID`, when given, must match: a stale island can never answer another request.
    func answer(_ channel: ClaudeHookServer.ReplyChannel, allow: Bool, islandID: UUID? = nil) {
        guard let approval = approvals.first(where: { $0.id == channel && (islandID == nil || $0.islandID == islandID) }) else { return }
        let decision: [String: Any] = allow
            ? ["behavior": "allow"]
            : ["behavior": "deny", "message": "Denied from Notchinho"]
        let output = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
        server?.reply(to: channel, with: try? JSONSerialization.data(withJSONObject: output))
        notchLog.notice("claude approval \(allow ? "allowed" : "denied", privacy: .public) \(approval.summary, privacy: .private(mask: .hash))")

        approvals.removeAll { $0.id == channel }
        context?.dismissIsland(approval.islandID)
        // Brief confirmation of what was decided.
        context?.showIsland(Island(
            symbol: allow ? "checkmark.circle.fill" : "xmark.circle.fill",
            tint: allow ? .green : .red,
            title: allow ? "Allowed" : "Denied",
            subtitle: "\(approval.project) · \(approval.summary)",
            duration: 2,
            priority: .high
        ))
        if var session = sessions[approval.sessionID] {
            session.status = allow ? .working(approval.summary) : .working("Thinking…")
            sessions[approval.sessionID] = session
        }
        updateLiveActivity()
    }

    // MARK: - Questions

    private func ask(_ event: AgentHookEvent, channel: ClaudeHookServer.ReplyChannel, quiet: Bool) {
        // Questions that don't fit buttons (or with the terminal in front) are asked there.
        guard settings.questionsInNotch, !quiet, let question = event.question else {
            server?.reply(to: channel, with: nil)
            return
        }
        var island = Island(symbol: "questionmark.bubble.fill", tint: .orange,
                            title: "Claude asks · \(event.project)",
                            subtitle: question.text.replacingOccurrences(of: "\n", with: " "),
                            duration: .infinity, priority: .high)
        let islandID = island.id
        island.actions = question.options.map { option in
            IslandAction(title: option, role: .primary) { [weak self] in
                self?.answerQuestion(channel, with: option, islandID: islandID)
            }
        } + [IslandAction(title: "Terminal") { [weak self] in
            self?.answerQuestionInTerminal(channel, islandID: islandID)
        }]
        island.needsAttention = true
        questions.append(PendingQuestion(id: channel, sessionID: event.sessionID, project: event.project,
                                         question: question, agentID: event.agentID, islandID: islandID))
        context?.showIsland(island)
        play(.attention)
        expireWhenHookGivesUp(channel, islandID: islandID)
    }

    /// Sends one of the offered options as the answer. Only the notch's buttons call this.
    func answerQuestion(_ channel: ClaudeHookServer.ReplyChannel, with option: String, islandID: UUID) {
        guard let pending = questions.first(where: { $0.id == channel && $0.islandID == islandID }),
              pending.question.options.contains(option),
              let original = try? JSONSerialization.jsonObject(with: pending.question.questionsJSON) else { return }
        // Claude Code needs the original questions back, plus the answer keyed by question.
        let output: [String: Any] = ["hookSpecificOutput": [
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
            "updatedInput": ["questions": original, "answers": [pending.question.text: option]],
        ]]
        server?.reply(to: channel, with: try? JSONSerialization.data(withJSONObject: output))
        notchLog.notice("claude question answered")
        questions.removeAll { $0.id == channel }
        context?.dismissIsland(pending.islandID)
        if var session = sessions[pending.sessionID] {
            session.status = .working("Thinking…")
            sessions[pending.sessionID] = session
        }
        updateLiveActivity()
    }

    /// Hands the question back to Claude Code's own prompt and shows the terminal.
    func answerQuestionInTerminal(_ channel: ClaudeHookServer.ReplyChannel, islandID: UUID) {
        guard let pending = questions.first(where: { $0.id == channel && $0.islandID == islandID }) else { return }
        server?.reply(to: channel, with: nil)
        questions.removeAll { $0.id == channel }
        context?.dismissIsland(pending.islandID)
        focusTerminal(pending.sessionID)
        updateLiveActivity()
    }

    // MARK: - Pending prompts

    /// The hook gives up after its timeout and Claude Code asks in the terminal; drop ours too.
    private func expireWhenHookGivesUp(_ channel: ClaudeHookServer.ReplyChannel, islandID: UUID) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(ClaudeHookInstaller.approvalTimeout)))
            guard let self,
                  self.approvals.contains(where: { $0.islandID == islandID })
                    || self.questions.contains(where: { $0.islandID == islandID }) else { return }
            self.server?.reply(to: channel, with: nil)
            self.pendingAbandoned(channel)
        }
    }

    private func pendingAbandoned(_ channel: ClaudeHookServer.ReplyChannel) {
        let islands = approvals.filter { $0.id == channel }.map(\.islandID)
            + questions.filter { $0.id == channel }.map(\.islandID)
        guard !islands.isEmpty else { return }
        approvals.removeAll { $0.id == channel }
        questions.removeAll { $0.id == channel }
        islands.forEach { context?.dismissIsland($0) }
        updateLiveActivity()
    }

    /// Drops a session's pending prompts from `agentID` (nil = the main agent), answering
    /// "no decision" so Claude Code falls back to its own prompt if it's still waiting.
    private func clearPending(for sessionID: String, agentID: String?, allAgents: Bool = false) {
        func matches(_ session: String, _ agent: String?) -> Bool {
            session == sessionID && (allAgents || agent == agentID)
        }
        for approval in approvals where matches(approval.sessionID, approval.agentID) {
            server?.reply(to: approval.id, with: nil)
            context?.dismissIsland(approval.islandID)
        }
        for question in questions where matches(question.sessionID, question.agentID) {
            server?.reply(to: question.id, with: nil)
            context?.dismissIsland(question.islandID)
        }
        approvals.removeAll { matches($0.sessionID, $0.agentID) }
        questions.removeAll { matches($0.sessionID, $0.agentID) }
    }

    // MARK: - Terminal

    /// The first GUI app among the hook's ancestors: the terminal (or editor) running Claude Code.
    private static func terminalApp(from ancestors: [pid_t]) -> pid_t? {
        ancestors.first { pid in
            NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
        }
    }

    /// Whether to stay out of the way: the session's terminal is the app in front.
    private func terminalInFront(_ session: AgentSession) -> Bool {
        guard settings.quietWhenFocused, let pid = session.terminalPID else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    func canFocusTerminal(_ sessionID: String) -> Bool {
        sessions[sessionID]?.terminalPID.flatMap(NSRunningApplication.init(processIdentifier:)) != nil
    }

    /// Brings the app running the session to the front.
    func focusTerminal(_ sessionID: String) {
        guard let pid = sessions[sessionID]?.terminalPID,
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        if !app.activate(), let url = app.bundleURL {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    // MARK: - Sounds

    enum Sound: String {
        case finished = "Glass"
        case attention = "Ping"
        case failed = "Basso"
    }

    private func play(_ sound: Sound) {
        guard settings.sounds else { return }
        NSSound(named: NSSound.Name(sound.rawValue))?.play()
    }

    private func updateLiveActivity() {
        guard settings.showActivity, let context else {
            context?.clearLiveActivity(id)
            return
        }
        let statuses = sessions.values.map(\.status)
        if !approvals.isEmpty || !questions.isEmpty || statuses.contains(where: { if case .waiting = $0 { true } else { false } }) {
            context.showLiveActivity(LiveActivity(id: id, symbol: "sparkle", tint: .orange,
                                                  trailing: .symbol("hand.raised.fill"), isActive: false), 30)
        } else if statuses.contains(where: { if case .working = $0 { true } else { false } }) {
            context.showLiveActivity(LiveActivity(id: id, symbol: "sparkle", tint: Self.accent,
                                                  trailing: .dots, isActive: true), 20)
        } else {
            context.clearLiveActivity(id)
        }
    }

    func settingsChanged() {
        updateLiveActivity()
    }

    /// Drops ended or stale sessions (e.g. a terminal closed without SessionEnd).
    private func pruneSessions() {
        let now = Date()
        for (key, session) in sessions {
            let age = now.timeIntervalSince(session.updatedAt)
            if session.status.isActive ? age > 30 * 60 : age > 60 * 60 {
                sessions[key] = nil
            }
        }
        updateLiveActivity()
    }

    // MARK: - Usage

    private func refreshLocal() async {
        local = await localScanner.scan()
    }

    private func refreshPlan() async {
        guard settings.usePlanLimits else {
            plan = nil
            planError = nil
            return
        }
        if let blockedUntil, blockedUntil > Date() { return }
        do {
            let usage = try await ClaudePlanUsageClient.fetch()
            plan = usage
            planError = nil
            blockedUntil = nil
            announceThresholds(usage)
        } catch {
            planError = error
            if case .rateLimited(let until) = error { blockedUntil = until }
            notchLog.notice("claude usage error \(error.message, privacy: .public)")
        }
    }

    private func announceThresholds(_ usage: ClaudePlanUsage) {
        guard settings.alerts, let context else { return }
        let windows: [(name: String, window: ClaudeUsageWindow?)] = [("session", usage.session), ("week", usage.week)]
        for (name, window) in windows {
            guard let window, let threshold = Self.thresholds.first(where: { window.percent >= $0 }) else { continue }
            // Remember per reset period, so each threshold is announced once per window.
            let period = window.resetsAt.map { String(Int($0.timeIntervalSince1970)) } ?? "unknown"
            let key = "claude.alerted.\(name).\(period)"
            guard UserDefaults.standard.double(forKey: key) < threshold else { continue }
            UserDefaults.standard.set(threshold, forKey: key)

            context.showIsland(Island(
                symbol: "sparkle",
                tint: threshold >= 95 ? .red : .orange,
                title: "Claude \(name == "session" ? "session" : "weekly") limit at \(Int(window.percent))%",
                subtitle: window.resetsAt.map { "Resets \(Self.resetText($0))" },
                priority: threshold >= 95 ? .high : .normal
            ))
        }
    }

    static func resetText(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

@MainActor
@Observable
final class ClaudeUsageSettings {
    @ObservationIgnored private let defaults = UserDefaults.standard

    var usePlanLimits: Bool { didSet { defaults.set(usePlanLimits, forKey: Key.plan) } }
    var alerts: Bool { didSet { defaults.set(alerts, forKey: Key.alerts) } }
    var approvalsInNotch: Bool { didSet { defaults.set(approvalsInNotch, forKey: Key.approvals) } }
    var notifyFinished: Bool { didSet { defaults.set(notifyFinished, forKey: Key.finished) } }
    var notifyWaiting: Bool { didSet { defaults.set(notifyWaiting, forKey: Key.waiting) } }
    var showActivity: Bool { didSet { defaults.set(showActivity, forKey: Key.activity) } }
    var minimumTurnSeconds: Double { didSet { defaults.set(minimumTurnSeconds, forKey: Key.minimumTurn) } }
    var questionsInNotch: Bool { didSet { defaults.set(questionsInNotch, forKey: Key.questions) } }
    var quietWhenFocused: Bool { didSet { defaults.set(quietWhenFocused, forKey: Key.quiet) } }
    var sounds: Bool { didSet { defaults.set(sounds, forKey: Key.sounds) } }

    private enum Key {
        static let plan = "claude.usePlanLimits"
        static let alerts = "claude.alerts"
        static let approvals = "claude.approvalsInNotch"
        static let finished = "claude.notifyFinished"
        static let waiting = "claude.notifyWaiting"
        static let activity = "claude.showActivity"
        static let minimumTurn = "claude.minimumTurnSeconds"
        static let questions = "claude.questionsInNotch"
        static let quiet = "claude.quietWhenFocused"
        static let sounds = "claude.sounds"
    }

    init() {
        defaults.register(defaults: [
            Key.plan: true, Key.alerts: true, Key.approvals: true, Key.finished: true,
            Key.waiting: true, Key.activity: true, Key.minimumTurn: 20.0,
            Key.questions: true, Key.quiet: true, Key.sounds: false,
        ])
        usePlanLimits = defaults.bool(forKey: Key.plan)
        alerts = defaults.bool(forKey: Key.alerts)
        approvalsInNotch = defaults.bool(forKey: Key.approvals)
        notifyFinished = defaults.bool(forKey: Key.finished)
        notifyWaiting = defaults.bool(forKey: Key.waiting)
        showActivity = defaults.bool(forKey: Key.activity)
        minimumTurnSeconds = defaults.double(forKey: Key.minimumTurn)
        questionsInNotch = defaults.bool(forKey: Key.questions)
        quietWhenFocused = defaults.bool(forKey: Key.quiet)
        sounds = defaults.bool(forKey: Key.sounds)
    }
}

// MARK: - Card

private struct ClaudeCard: View {
    let module: ClaudeUsageModule

    var body: some View {
        HStack(spacing: 14) {
            UsageSection(module: module)
                .contentShape(Rectangle())
                .onTapGesture(perform: module.refreshNow)
                .help("Click to refresh usage")

            Rectangle()
                .fill(.white.opacity(0.12))
                .frame(width: 1)
                .padding(.vertical, 2)

            AgentsSection(module: module)
                .frame(width: 230)
        }
        .moduleCardStyle()
    }
}

private struct UsageSection: View {
    let module: ClaudeUsageModule

    var body: some View {
        HStack(spacing: 14) {
            if module.settings.usePlanLimits {
                if let plan = module.plan {
                    LimitColumn(title: "Session", window: plan.session)
                    LimitColumn(title: "Week", window: plan.week)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Plan usage", systemImage: "sparkle")
                            .font(.system(size: 11, weight: .semibold))
                        Text(module.planError?.message ?? "Loading…")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Today")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                Text(module.local.tokensToday.compactTokens)
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
                DailyBars(values: module.local.dailyTokens)
            }
            .fixedSize()
            .help(module.local.historyHelp)
        }
    }
}

private struct AgentsSection: View {
    let module: ClaudeUsageModule

    var body: some View {
        if let approval = module.approvals.first {
            VStack(alignment: .leading, spacing: 3) {
                Text("Allow \(approval.summary)?")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(approval.summary)
                HStack(spacing: 6) {
                    Text(approval.project)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    SmallButton(title: "Deny", color: .white.opacity(0.15)) {
                        module.answer(approval.id, allow: false, islandID: approval.islandID)
                    }
                    SmallButton(title: "Allow", color: .blue) {
                        module.answer(approval.id, allow: true, islandID: approval.islandID)
                    }
                }
            }
        } else if let pending = module.questions.first {
            QuestionPrompt(module: module, pending: pending)
        } else if !module.hooksConnected {
            VStack(alignment: .leading, spacing: 2) {
                Text("Agent activity")
                    .font(.system(size: 11, weight: .semibold))
                Text("Connect Claude Code in Settings → Modules")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if module.visibleSessions.isEmpty {
            Label("No active sessions", systemImage: "moon.zzz")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(module.visibleSessions.prefix(2)) { session in
                    SessionRow(session: session)
                        .contentShape(Rectangle())
                        .onTapGesture { module.focusTerminal(session.id) }
                        .help(module.canFocusTerminal(session.id) ? "Click to open the terminal" : "")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SessionRow: View {
    let session: AgentSession

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(session.project)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)
            if !session.subagents.isEmpty {
                Label("\(session.subagents.count)", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 9, weight: .semibold))
                    .labelStyle(CompactLabelStyle())
                    .foregroundStyle(ClaudeUsageModule.accent)
                    .help(session.subagents.values.sorted().joined(separator: "\n"))
                    .fixedSize()
            }
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
        }
    }

    private var color: Color {
        switch session.status {
        case .working: ClaudeUsageModule.accent
        case .waiting: .yellow
        case .finished: .green
        case .failed: .red
        case .idle: .white.opacity(0.4)
        }
    }

    private var detail: String {
        switch session.status {
        case .working(let what): what
        case .waiting(let why): why
        case .finished: "Done · \(session.updatedAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))"
        case .failed(let error): error
        case .idle: "Idle"
        }
    }
}

/// "⑂ 2": icon and text tight together.
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 2) {
            configuration.icon
            configuration.title
        }
    }
}

/// A question from Claude, answered with its options (or a menu when they don't fit).
private struct QuestionPrompt: View {
    let module: ClaudeUsageModule
    let pending: PendingQuestion

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(pending.question.text)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(2)
                .help(pending.question.text)
            HStack(spacing: 6) {
                Text(pending.project)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Spacer(minLength: 4)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        ForEach(pending.question.options, id: \.self) { option in
                            SmallButton(title: option, color: .blue) { answer(option) }
                        }
                        terminalButton
                    }
                    HStack(spacing: 6) {
                        Menu {
                            ForEach(pending.question.options, id: \.self) { option in
                                Button(option) { answer(option) }
                            }
                        } label: {
                            Text("Answer")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(.blue, in: Capsule())
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        terminalButton
                    }
                }
            }
        }
    }

    private var terminalButton: some View {
        SmallButton(title: "Terminal", color: .white.opacity(0.15)) {
            module.answerQuestionInTerminal(pending.id, islandID: pending.islandID)
        }
    }

    private func answer(_ option: String) {
        module.answerQuestion(pending.id, with: option, islandID: pending.islandID)
    }
}

/// Tokens per day as tiny bars, today highlighted.
private struct DailyBars: View {
    let values: [Int]

    var body: some View {
        let peak = max(values.max() ?? 0, 1)
        HStack(alignment: .bottom, spacing: 0.5) {
            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                Rectangle()
                    .fill(index == values.count - 1 ? ClaudeUsageModule.accent : .white.opacity(0.35))
                    .frame(width: 1.5, height: max(1, 12 * CGFloat(value) / CGFloat(peak)))
            }
        }
        .frame(height: 12, alignment: .bottom)
    }
}

private struct SmallButton: View {
    let title: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(color, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct LimitColumn: View {
    let title: String
    let window: ClaudeUsageWindow?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title)
                    .foregroundStyle(.white.opacity(0.55))
                Spacer(minLength: 2)
                Text(window.map { "\(Int($0.percent.rounded()))%" } ?? "–")
                    .fontWeight(.semibold)
                    .monospacedDigit()
            }
            .font(.system(size: 11))

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12))
                    Capsule()
                        .fill(color)
                        .frame(width: proxy.size.width * CGFloat((window?.percent ?? 0) / 100))
                }
            }
            .frame(height: 5)

            Text(window?.resetsAt.map { "resets \(ClaudeUsageModule.resetText($0))" } ?? " ")
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private var color: Color {
        switch window?.percent ?? 0 {
        case 95...: .red
        case 80...: .orange
        default: ClaudeUsageModule.accent
        }
    }
}

// MARK: - Settings

private struct ClaudeSettingsView: View {
    let module: ClaudeUsageModule
    @State private var hookError: String?

    var body: some View {
        @Bindable var settings = module.settings

        Toggle("Connect to Claude Code", isOn: Binding(
            get: { module.hooksConnected },
            set: { connect in
                do {
                    try module.setHooksConnected(connect)
                    hookError = nil
                } catch {
                    hookError = error.localizedDescription
                }
            }
        ))
        Text("Adds Notchinho hooks to ~/.claude/settings.json (a backup is kept as settings.json.before-notchinho). Your other hooks are not changed. Start new Claude Code sessions to pick them up.")
            .font(.caption)
            .foregroundStyle(.secondary)
        if let hookError {
            Text(hookError).font(.caption).foregroundStyle(.red)
        }

        Group {
            Toggle("Approve tool permissions from the notch", isOn: $settings.approvalsInNotch)
            Toggle("Answer Claude's questions from the notch", isOn: $settings.questionsInNotch)
            Toggle("Stay quiet while the session's terminal is in front", isOn: $settings.quietWhenFocused)
            Text("No islands or sounds for a session whose terminal you're already looking at; approvals and questions are asked there. Click a session or its island to bring its terminal to the front.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Show activity beside the notch", isOn: $settings.showActivity)
                .onChange(of: settings.showActivity) { module.settingsChanged() }
            Toggle("Island when Claude is waiting for you", isOn: $settings.notifyWaiting)
            Toggle("Island when a task finishes", isOn: $settings.notifyFinished)
            Stepper("Only for tasks longer than \(Int(settings.minimumTurnSeconds)) s",
                    value: $settings.minimumTurnSeconds, in: 0...300, step: 10)
                .disabled(!settings.notifyFinished)
            Toggle("Play sounds", isOn: $settings.sounds)
        }
        .disabled(!module.hooksConnected)

        Toggle("Show plan limits (session and week)", isOn: $settings.usePlanLimits)
        Text("Reads Claude Code's login from the Keychain and asks api.anthropic.com for your usage, like /usage. The endpoint is undocumented and may change. Token counts always come from local transcripts.")
            .font(.caption)
            .foregroundStyle(.secondary)
        Toggle("Alert at 80% and 95%", isOn: $settings.alerts)
            .disabled(!settings.usePlanLimits)
    }
}

#if DEBUG
extension ClaudeUsageModule {
    /// Fake state for README screenshots (`--demo`).
    func applyDemo(plan: ClaudePlanUsage, local: ClaudeLocalUsage, sessions: [AgentSession]) {
        self.plan = plan
        self.local = local
        self.sessions = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        hooksConnected = true
    }
}
#endif
