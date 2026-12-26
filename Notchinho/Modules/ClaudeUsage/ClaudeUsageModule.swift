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

    let settings: ClaudeUsageSettings
    private(set) var plan: ClaudePlanUsage?
    private(set) var planError: ClaudePlanUsageError?
    private(set) var local = ClaudeLocalUsage()
    private(set) var sessions: [String: AgentSession] = [:]
    private(set) var approvals: [PendingApproval] = []
    private(set) var questions: [PendingQuestion] = []
    private(set) var hooksConnected = ClaudeHookInstaller.isInstalled

    @ObservationIgnored private var context: ModuleContext?
    /// Local usage scan and session pruning (the plan has its own scheduler).
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var manualRefreshTask: Task<Void, Never>?
    /// Polls the plan API. One run at a time, so `security` (and any Keychain prompt it
    /// shows) never runs twice at once. Nil until `startPlanPolling()`; running only while
    /// plan limits are on.
    @ObservationIgnored private(set) var planScheduler: RefreshScheduler?
    @ObservationIgnored private let tokens: ClaudeTokenStore
    @ObservationIgnored private let fetchPlan: PlanFetcher
    @ObservationIgnored private let network: any NetworkStatus
    @ObservationIgnored private let clock: RefreshClock
    @ObservationIgnored private var server: (any ClaudeHookReplying)?
    @ObservationIgnored private var expiryTasks: [ClaudeHookServer.ReplyChannel: Task<Void, Never>] = [:]
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private let localScanner = ClaudeLocalUsageScanner()

    typealias PlanFetcher = @Sendable (ClaudeTokenStore) async throws(ClaudePlanUsageError) -> ClaudePlanUsage

    /// Tests pass a fake `fetchPlan`, network and clock: the defaults read the Keychain and
    /// call the usage API.
    init(settings: ClaudeUsageSettings = ClaudeUsageSettings(),
         tokens: ClaudeTokenStore = .shared,
         fetchPlan: @escaping PlanFetcher = { tokens throws(ClaudePlanUsageError) in
             try await ClaudePlanUsageClient.fetch(tokens: tokens)
         },
         network: any NetworkStatus = NetworkMonitor.shared,
         clock: RefreshClock = .system) {
        self.settings = settings
        self.tokens = tokens
        self.fetchPlan = fetchPlan
        self.network = network
        self.clock = clock
    }

    private static let planInterval: TimeInterval = 5 * 60
    /// Fallback while the login is expired or missing: the Stop hook usually catches the
    /// refresh much sooner (see `loginMayHaveChanged()`).
    private static let waitForLoginInterval: TimeInterval = 30 * 60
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
        observeTerminalActivation()
        offerConnectionOnce()
        startPlanPolling()
        // Weak between ticks, so the loop never keeps the module alive across the sleep.
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(Self.tickInterval))
            }
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        manualRefreshTask?.cancel()
        manualRefreshTask = nil
        planScheduler?.stop()
        planScheduler = nil
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        handPendingToTerminal()
        server?.stop()
        server = nil
        context?.clearLiveActivity(id)
        context = nil
        // Switched off: Claude Code's token doesn't stay in memory.
        tokens.invalidate()
    }

    func makeCard() -> AnyView? { AnyView(ClaudeCard(module: self)) }
    func makeSettings() -> AnyView? { AnyView(ClaudeSettingsView(module: self)) }

    func presenceChanged(isAway: Bool) {
        planScheduler?.presenceChanged(isAway: isAway)
    }

    /// Clicking the card. Local totals always refresh; the plan API at most every 30 s (the
    /// scheduler's trigger gap), which also resumes it after a pause.
    func refreshNow() {
        manualRefreshTask?.cancel()
        manualRefreshTask = Task { [weak self] in
            await self?.refreshLocal()
        }
        refreshPlanManually()
    }

    /// Plan limits were switched on or off in Settings.
    func planSettingChanged() {
        // Off: the token doesn't stay in memory. On: read afresh.
        tokens.invalidate()
        if settings.usePlanLimits {
            // Not while the module is switched off (no scheduler then).
            guard let planScheduler, let context else { return }
            if planScheduler.isRunning {
                planScheduler.refreshNow()
            } else {
                planScheduler.start(isAway: context.isUserAway())
            }
        } else {
            planScheduler?.stop()
            plan = nil
            planError = nil
        }
    }

    /// Creates the plan scheduler and, with plan limits on, starts it. `start(context:)`
    /// calls it; tests call it after `attachForTesting` (with a fake `fetchPlan`).
    func startPlanPolling() {
        guard planScheduler == nil else { return }
        let scheduler = RefreshScheduler(interval: Self.planInterval, network: network, clock: clock) { [weak self] in
            await self?.refreshPlan() ?? .paused
        }
        planScheduler = scheduler
        if settings.usePlanLimits {
            scheduler.start(isAway: context?.isUserAway() ?? false)
        }
    }

    private func tick() async {
        await refreshLocal()
        pruneSessions()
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
            onEvent: { [weak self] raw in
                // Decoded here, on the server's queue: payloads can be megabytes (tool output,
                // file contents) and must not be parsed on the main thread.
                let event = AgentHookEvent(name: raw.name, payload: raw.payload)
                let channel = raw.replyChannel
                let ancestors = raw.ancestors
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.handle(event, replyChannel: channel, ancestors: ancestors) }
                }
            },
            onReplyChannelClosed: { [weak self] channel in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.pendingAbandoned(channel) } }
            }
        )
        do {
            try server.start()
            self.server = server
        } catch is ClaudeHookServer.AlreadyRunning {
            notchLog.error("claude hook server not started: another Notchinho is already listening on the socket; quit it to get Claude Code events here")
        } catch {
            notchLog.error("claude hook server failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Agent events

    private func handle(_ event: AgentHookEvent?, replyChannel: ClaudeHookServer.ReplyChannel?, ancestors: [pid_t]) {
        // Events queued just before stop() must not create prompts nobody can see.
        guard context != nil, let event else {
            if let replyChannel { server?.reply(to: replyChannel, with: nil) }
            return
        }
        notchLog.debug("claude hook \(event.name, privacy: .public) \(event.project, privacy: .private(mask: .hash))")

        // Later activity from the same agent means its pending prompt was answered elsewhere.
        // Not notifications (Claude Code sends them about the very prompt that is waiting),
        // and not the generic PreToolUse hook for AskUserQuestion, which runs alongside the
        // question's own hook.
        let isQuestionEcho = event.name == "PreToolUse" && event.toolName == "AskUserQuestion"
        if !ClaudeHookServer.replyEvents.contains(event.name), event.name != "Notification", !isQuestionEcho {
            clearPending(for: event.sessionID, agentID: event.agentID)
        }

        var session = sessions[event.sessionID]
            ?? AgentSession(id: event.sessionID, project: event.project, status: .idle, updatedAt: Date())
        session.project = event.project
        session.updatedAt = Date()
        if session.terminalPID == nil {
            session.terminalPID = Self.terminalApp(from: ancestors)
        }
        let quiet = terminalInFront(session)

        switch event.name {
        case "SessionStart":
            session.status = .idle
        case "UserPromptSubmit":
            session.status = .working("Thinking…")
            session.turnStartedAt = Date()
        case "PreToolUse":
            // The question's own event sets "Question for you"; this echo may arrive after it.
            if !isQuestionEcho { session.status = .working(event.toolSummary) }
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
            if let replyChannel {
                requestApproval(event, channel: replyChannel, quiet: quiet)
            }
        case "AskUserQuestion":
            session.status = .waiting("Question for you")
            if let replyChannel {
                ask(event, channel: replyChannel, quiet: quiet)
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
            loginMayHaveChanged()
        case "StopFailure":
            let error = (event.json["error"] as? String ?? "error").replacingOccurrences(of: "_", with: " ")
            session.status = .failed(error)
            session.turnStartedAt = nil
            session.subagents.removeAll()
            if !quiet {
                show(Island(symbol: "exclamationmark.triangle.fill", tint: .red,
                            title: "Claude stopped · \(event.project)", subtitle: error, priority: .high),
                     for: session, sound: .failed)
            }
            loginMayHaveChanged()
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
    /// One per project: a newer one replaces it, so coming back after a while shows each
    /// project's latest state instead of every turn that finished meanwhile.
    private func show(_ island: Island, for session: AgentSession, sound: Sound?) {
        var island = island
        island.replaceKey = "claude.session.\(session.project)"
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

    /// With the lid closed or the display mirrored, nobody would see a prompt in the notch and
    /// Claude Code would wait minutes for it: it asks in the terminal instead.
    private var notchShown: Bool { context?.isNotchShown() ?? true }

    /// Prompts already waiting when the notch went away go to the terminal too.
    func notchVisibilityChanged(isShown: Bool) {
        guard !isShown, !pendingChannels.isEmpty else { return }
        handPendingToTerminal()
        updateLiveActivity()
    }

    private func requestApproval(_ event: AgentHookEvent, channel: ClaudeHookServer.ReplyChannel, quiet: Bool) {
        // What gets approved must be shown in full: the real command or path, never the
        // agent's own description of it. If it doesn't fit, or the session's terminal is in
        // front, Claude Code asks in the terminal.
        guard settings.approvalsInNotch, !quiet, notchShown, let summary = event.approvalSummary else {
            server?.reply(to: channel, with: nil)
            return
        }
        // The subtitle is the summary alone, so nothing else competes with it for space.
        var island = Island(symbol: "hand.raised.fill", tint: .orange,
                            title: "Allow \(event.toolName)? · \(event.project)",
                            subtitle: summary, duration: .infinity, priority: .high)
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
        expireWhenHookGivesUp(channel)
    }

    /// Only the notch's buttons call this, with the island (or card) they belong to: a stale
    /// button can never answer another request.
    func answer(_ channel: ClaudeHookServer.ReplyChannel, allow: Bool, islandID: UUID) {
        guard let approval = approvals.first(where: { $0.id == channel && $0.islandID == islandID }) else { return }
        let decision: [String: Any] = allow
            ? ["behavior": "allow"]
            : ["behavior": "deny", "message": "Denied from Notchinho"]
        let output = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
        server?.reply(to: channel, with: try? JSONSerialization.data(withJSONObject: output))
        notchLog.notice("claude approval \(allow ? "allowed" : "denied", privacy: .public) \(approval.summary, privacy: .private(mask: .hash))")

        forgetPending(channel)
        // Brief confirmation of what was decided, unless another prompt is waiting: it would
        // queue behind that one and show up later, out of context.
        if pendingChannels.isEmpty {
            context?.showIsland(Island(
                symbol: allow ? "checkmark.circle.fill" : "xmark.circle.fill",
                tint: allow ? .green : .red,
                title: allow ? "Allowed" : "Denied",
                subtitle: "\(approval.project) · \(approval.summary)",
                duration: 2,
                priority: .high
            ))
        }
        if var session = sessions[approval.sessionID] {
            session.status = allow ? .working(approval.summary) : .working("Thinking…")
            sessions[approval.sessionID] = session
        }
        updateLiveActivity()
    }

    // MARK: - Questions

    private func ask(_ event: AgentHookEvent, channel: ClaudeHookServer.ReplyChannel, quiet: Bool) {
        // Questions that don't fit buttons (or with the terminal in front) are asked there.
        guard settings.questionsInNotch, !quiet, notchShown, let question = event.question else {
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
        expireWhenHookGivesUp(channel)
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
        forgetPending(channel)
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
        forgetPending(channel)
        focusTerminal(pending.sessionID)
        updateLiveActivity()
    }

    // MARK: - Pending prompts

    private var pendingChannels: [ClaudeHookServer.ReplyChannel] {
        approvals.map(\.id) + questions.map(\.id)
    }

    /// The hook gives up after its timeout and Claude Code asks in the terminal; drop ours too.
    private func expireWhenHookGivesUp(_ channel: ClaudeHookServer.ReplyChannel) {
        expiryTasks[channel] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(ClaudeHookInstaller.approvalTimeout)))
            guard !Task.isCancelled, let self else { return }
            self.server?.reply(to: channel, with: nil)
            self.pendingAbandoned(channel)
        }
    }

    /// The hook went away (answered in the terminal, cancelled, timed out).
    private func pendingAbandoned(_ channel: ClaudeHookServer.ReplyChannel) {
        guard pendingChannels.contains(channel) else { return }
        forgetPending(channel)
        updateLiveActivity()
    }

    /// Answers every waiting prompt with "no decision": Claude Code asks in the terminal.
    private func handPendingToTerminal() {
        for channel in pendingChannels {
            server?.reply(to: channel, with: nil)
            forgetPending(channel)
        }
    }

    /// Removes a pending prompt: its island, its expiry timer and its entry. Replying to the
    /// hook is up to the caller.
    private func forgetPending(_ channel: ClaudeHookServer.ReplyChannel) {
        let islands = approvals.filter { $0.id == channel }.map(\.islandID)
            + questions.filter { $0.id == channel }.map(\.islandID)
        approvals.removeAll { $0.id == channel }
        questions.removeAll { $0.id == channel }
        expiryTasks.removeValue(forKey: channel)?.cancel()
        islands.forEach { context?.dismissIsland($0) }
    }

    /// Drops a session's pending prompts from `agentID` (nil = the main agent), answering
    /// "no decision" so Claude Code falls back to its own prompt if it's still waiting.
    private func clearPending(for sessionID: String, agentID: String?, allAgents: Bool = false) {
        func matches(_ session: String, _ agent: String?) -> Bool {
            session == sessionID && (allAgents || agent == agentID)
        }
        let channels = approvals.filter { matches($0.sessionID, $0.agentID) }.map(\.id)
            + questions.filter { matches($0.sessionID, $0.agentID) }.map(\.id)
        for channel in channels {
            server?.reply(to: channel, with: nil)
            forgetPending(channel)
        }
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

    /// In quiet mode, switching to a session's terminal hands its waiting prompts back to
    /// Claude Code, so they can be answered there instead of blocking until the timeout.
    private func observeTerminalActivation() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { self?.terminalActivated(pid) }
        }
    }

    private func terminalActivated(_ pid: pid_t?) {
        guard settings.quietWhenFocused, let pid, !pendingChannels.isEmpty else { return }
        let sessionIDs = sessions.values.filter { $0.terminalPID == pid }.map(\.id)
        guard !sessionIDs.isEmpty else { return }
        sessionIDs.forEach { clearPending(for: $0, agentID: nil, allAgents: true) }
        updateLiveActivity()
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
        // Nobody at the Mac: the island waits for them, the sound would play to an empty room.
        guard settings.sounds, context?.isUserAway() != true else { return }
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
                                                  trailing: .symbol("hand.raised.fill"), isActive: true), 30)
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

    /// A click on the card: also retries after a pause, but not more often than every 30 s
    /// (a click within that runs once it's over), and never before a rate limit is over.
    private func refreshPlanManually() {
        guard settings.usePlanLimits, let planScheduler else { return }
        if case .rateLimited(let until) = planError, until > clock.now() { return }
        // Picks up a new login (signed out, other account) without waiting for the token to
        // expire. Forgotten now, so the run (even a deferred one) reads the Keychain again.
        tokens.invalidate()
        planScheduler.trigger()
    }

    /// A turn ended (`Stop` / `StopFailure`). Claude Code refreshes its login when it talks to
    /// the API, so by now the Keychain holds a fresh token if ours had expired or was missing:
    /// fetch again instead of waiting for the 30-minute fallback. Within 30 s of the last
    /// fetch (say, one on unlock that found the login expired) it fetches once that's over.
    private func loginMayHaveChanged() {
        guard settings.usePlanLimits, let planError, Self.waitsForClaudeCode(planError),
              let planScheduler else { return }
        // The kept token (if any) is the stale one: the run, even a deferred one, reads the
        // Keychain again.
        tokens.invalidate()
        planScheduler.trigger()
    }

    /// Errors only Claude Code can fix (by refreshing or creating its login).
    static func waitsForClaudeCode(_ error: ClaudePlanUsageError) -> Bool {
        switch error {
        case .expired, .unauthorized, .noCredentials: true
        default: false
        }
    }

    /// When to fetch the plan again after `result`.
    static func planOutcome(for result: Result<ClaudePlanUsage, ClaudePlanUsageError>,
                            now: Date = Date()) -> RefreshOutcome {
        switch result {
        case .success:
            return .success
        case .failure(let error):
            switch error {
            case .network, .badResponse:
                return .failure
            case .rateLimited(let until):
                // Never sooner than a minute, whatever the header said.
                return .rateLimited(max(until.timeIntervalSince(now), 60))
            case .expired, .unauthorized, .noCredentials:
                // Claude Code renews it, usually caught by the Stop hook; this is the fallback.
                return .retryAfter(waitForLoginInterval)
            case .keychainDenied:
                // Asking again would show a Keychain prompt every few minutes: wait for a click.
                return .paused
            }
        }
    }

    /// The plan scheduler's work.
    private func refreshPlan() async -> RefreshOutcome {
        guard settings.usePlanLimits else {
            plan = nil
            planError = nil
            return .paused
        }
        defer {
            // Stopped or switched off while the Keychain was being read: that read mustn't
            // leave the token in memory.
            if context == nil || !settings.usePlanLimits { tokens.invalidate() }
        }
        let result: Result<ClaudePlanUsage, ClaudePlanUsageError>
        do {
            result = .success(try await fetchPlan(tokens))
        } catch {
            result = .failure(error)
        }
        // Stopped or switched off meanwhile: show nothing from this run.
        guard context != nil, settings.usePlanLimits, !Task.isCancelled else { return .failure }
        switch result {
        case .success(let usage):
            plan = usage
            planError = nil
            announceThresholds(usage)
        case .failure(let error):
            planError = error
            notchLog.notice("claude usage error \(error.message, privacy: .public)")
        }
        return Self.planOutcome(for: result, now: clock.now())
    }

    private func announceThresholds(_ usage: ClaudePlanUsage) {
        guard settings.alerts, let context else { return }
        let windows: [(name: String, window: ClaudeUsageWindow?)] = [("session", usage.session), ("week", usage.week)]
        for (name, window) in windows {
            guard let window, let threshold = Self.thresholds.first(where: { window.percent >= $0 }) else { continue }
            // Remember per reset period, so each threshold is announced once per window.
            let prefix = "claude.alerted.\(name)."
            let period = window.resetsAt.map { String(Int($0.timeIntervalSince1970)) } ?? "unknown"
            let key = prefix + period
            let defaults = UserDefaults.standard
            guard defaults.double(forKey: key) < threshold else { continue }
            defaults.set(threshold, forKey: key)
            // Earlier periods of this window are over: don't let their keys pile up.
            for old in defaults.dictionaryRepresentation().keys where old.hasPrefix(prefix) && old != key {
                defaults.removeObject(forKey: old)
            }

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
    @ObservationIgnored private let defaults: UserDefaults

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

    /// Tests pass their own suite so they never change the user's settings.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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

#if DEBUG
extension ClaudeUsageModule {
    /// Fake state for README screenshots (`--demo`).
    func applyDemo(plan: ClaudePlanUsage, local: ClaudeLocalUsage, sessions: [AgentSession]) {
        self.plan = plan
        self.local = local
        self.sessions = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        hooksConnected = true
    }

    /// Tests: connects the module to a fake notch and hook server without `start(context:)`,
    /// which would also poll the plan API, scan ~/.claude and listen on the real socket.
    func attachForTesting(context: ModuleContext, server: any ClaudeHookReplying) {
        self.context = context
        self.server = server
    }

    /// Tests: an event as the hook server delivers it (from a process with no terminal app).
    func receiveForTesting(_ event: AgentHookEvent, replyChannel: ClaudeHookServer.ReplyChannel? = nil) {
        handle(event, replyChannel: replyChannel, ancestors: [])
    }
}
#endif
