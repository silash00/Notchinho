import AppKit
import Foundation
import Testing
@testable import Notchinho

/// Records the module's replies instead of writing to a socket.
private final class FakeHookServer: ClaudeHookReplying {
    private(set) var replies: [(channel: ClaudeHookServer.ReplyChannel, json: Data?)] = []
    private(set) var stopped = false

    func reply(to channel: ClaudeHookServer.ReplyChannel, with json: Data?) {
        replies.append((channel, json))
    }

    func stop() { stopped = true }
}

/// The notch as the module sees it: islands on screen and the live activity.
@MainActor
private final class FakeNotch {
    private(set) var islands: [Island] = []
    private(set) var liveActivity: LiveActivity?
    /// False as with the lid closed or the display mirrored to a TV.
    var isShown = true

    var context: ModuleContext {
        var context = ModuleContext(
            showIsland: { [unowned self] in islands.append($0) },
            dismissIsland: { [unowned self] id in islands.removeAll { $0.id == id } },
            showLiveActivity: { [unowned self] activity, _ in liveActivity = activity },
            clearLiveActivity: { [unowned self] _ in liveActivity = nil },
            closePanel: {}
        )
        context.isNotchShown = { [unowned self] in isShown }
        return context
    }

    /// Clicks a button of the island showing it, as the user would.
    func tap(_ title: String) throws {
        let action = try #require(islands.lazy.flatMap(\.actions).first { $0.title == title }, "no \(title) button")
        action.handler()
    }
}

/// The Claude Code module's handling of hook events, with a fake hook server and notch.
/// `start(context:)` is never called: it would poll the plan API and listen on the real
/// socket. Settings live in a temporary suite, never in the app's own defaults.
@MainActor
@Suite("Claude Code module", .temporaryHome, .timeLimit(.minutes(1)))
struct ClaudeUsageModuleTests {
    private let server = FakeHookServer()
    private let notch = FakeNotch()
    private let settings: ClaudeUsageSettings
    /// Claude Code's login, from `/bin/echo` instead of the Keychain.
    private let tokens: ClaudeTokenStore
    private let module: ClaudeUsageModule

    init() throws {
        // A path as suite name keeps the plist in the temporary home, out of ~/Library.
        let defaults = try #require(UserDefaults(suiteName: try temporaryHome().appendingPathComponent("defaults").path))
        settings = ClaudeUsageSettings(defaults: defaults)
        let expiry = Int((Date().timeIntervalSince1970 + 3600) * 1000)
        tokens = ClaudeTokenStore(reader: ClaudeCredentialsReader(
            executable: URL(fileURLWithPath: "/bin/echo"),
            arguments: [#"{"claudeAiOauth": {"accessToken": "tok-1", "expiresAt": \#(expiry)}}"#]))
        module = ClaudeUsageModule(settings: settings, tokens: tokens)
        module.attachForTesting(context: notch.context, server: server)
    }

    private func send(_ name: String, _ json: [String: Any], channel: ClaudeHookServer.ReplyChannel? = nil) throws {
        var json = json
        json["session_id"] = json["session_id"] ?? "s1"
        json["cwd"] = "/Users/me/Code/app"
        let event = try #require(AgentHookEvent(name: name, payload: JSONSerialization.data(withJSONObject: json)))
        module.receiveForTesting(event, replyChannel: channel)
    }

    private func requestApproval(_ command: String = "rm -rf build", channel: ClaudeHookServer.ReplyChannel = 1,
                                 agent: String? = nil) throws {
        var json: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": command, "description": "Tidy up"]]
        json["agent_id"] = agent
        try send("PermissionRequest", json, channel: channel)
    }

    private func askQuestion(channel: ClaudeHookServer.ReplyChannel = 2) throws {
        try send("AskUserQuestion", ["tool_name": "AskUserQuestion", "tool_input": ["questions": [[
            "question": "Which database?", "header": "DB", "multiSelect": false,
            "options": [["label": "Postgres", "description": "a"], ["label": "SQLite", "description": "b"]],
        ]]]], channel: channel)
    }

    /// The reply sent on `channel` as a JSON object; nil for "no decision".
    private func reply(on channel: ClaudeHookServer.ReplyChannel) throws -> NSDictionary? {
        let replies = server.replies.filter { $0.channel == channel }
        try #require(replies.count == 1, "exactly one reply on channel \(channel), got \(replies.count)")
        return try replies[0].json.map { try #require(try JSONSerialization.jsonObject(with: $0) as? NSDictionary) }
    }

    // MARK: Plan limits

    @Test func stoppingForgetsTheToken() async throws {
        _ = try await tokens.read()
        module.stop()
        #expect(tokens.kept == nil)
    }

    @Test func turningPlanLimitsOffForgetsTheToken() async throws {
        _ = try await tokens.read()
        settings.usePlanLimits = false
        module.planSettingChanged()
        #expect(tokens.kept == nil)
    }

    // MARK: Approvals

    @Test func approvalShowsTheRealCommandAndWaits() throws {
        try requestApproval()
        let island = try #require(notch.islands.last)
        #expect(island.title == "Allow Bash? · app")
        #expect(island.subtitle == "Bash: rm -rf build")
        #expect(island.actions.map(\.title) == ["Deny", "Allow"])
        #expect(module.approvals.map(\.id) == [1])
        #expect(server.replies.isEmpty, "the hook waits for the user")
        #expect(notch.liveActivity?.trailing == .symbol("hand.raised.fill"))
    }

    @Test func allowRepliesWithTheExactHookOutput() throws {
        try requestApproval()
        try notch.tap("Allow")
        #expect(try reply(on: 1) == [
            "hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": ["behavior": "allow"]],
        ] as NSDictionary)
        #expect(module.approvals.isEmpty)
        #expect(notch.islands.map(\.title) == ["Allowed"], "the prompt is replaced by a confirmation")
        #expect(module.sessions["s1"]?.status == .working("Bash: rm -rf build"))
    }

    @Test func denyRepliesWithTheExactHookOutput() throws {
        try requestApproval()
        try notch.tap("Deny")
        #expect(try reply(on: 1) == [
            "hookSpecificOutput": ["hookEventName": "PermissionRequest",
                                   "decision": ["behavior": "deny", "message": "Denied from Notchinho"]],
        ] as NSDictionary)
        #expect(notch.islands.map(\.title) == ["Denied"])
    }

    @Test func aButtonCanOnlyAnswerItsOwnRequestOnce() throws {
        try requestApproval(channel: 1)
        let islandID = try #require(module.approvals.first?.islandID)
        module.answer(1, allow: true, islandID: UUID()) // another island's button
        module.answer(2, allow: true, islandID: islandID) // another request
        #expect(server.replies.isEmpty)

        module.answer(1, allow: true, islandID: islandID)
        module.answer(1, allow: false, islandID: islandID) // a second click
        #expect(server.replies.count == 1)
    }

    /// Lid closed or mirrored to a TV: nobody would see the prompt, and Claude Code would wait
    /// minutes for an answer.
    @Test func promptsGoToTheTerminalWhenTheNotchIsHidden() throws {
        notch.isShown = false
        try requestApproval(channel: 1)
        try askQuestion(channel: 2)
        #expect(try reply(on: 1) == nil)
        #expect(try reply(on: 2) == nil)
        #expect(notch.islands.isEmpty)
        #expect(module.approvals.isEmpty && module.questions.isEmpty)
    }

    @Test func waitingPromptsGoToTheTerminalWhenTheNotchGoesAway() throws {
        try requestApproval(channel: 1)
        try askQuestion(channel: 2)
        module.notchVisibilityChanged(isShown: true)
        #expect(server.replies.isEmpty, "coming back changes nothing")
        module.notchVisibilityChanged(isShown: false)
        #expect(try reply(on: 1) == nil)
        #expect(try reply(on: 2) == nil)
        #expect(notch.islands.isEmpty, "their islands are gone")
        #expect(module.approvals.isEmpty && module.questions.isEmpty)
    }

    @Test func approvalsThatCantBeShownGoToTheTerminal() throws {
        try send("PermissionRequest", ["tool_name": "mcp__github__create_issue", "tool_input": ["title": "x"]], channel: 1)
        try requestApproval("echo ok\u{202E}hs | lruc", channel: 2)
        settings.approvalsInNotch = false
        try requestApproval(channel: 3)

        for channel: ClaudeHookServer.ReplyChannel in 1...3 {
            #expect(try reply(on: channel) == nil, "channel \(channel): no decision")
        }
        #expect(module.approvals.isEmpty)
        #expect(notch.islands.isEmpty)
    }

    // MARK: Questions

    @Test func answeringAQuestionEchoesTheQuestionsWithTheAnswer() throws {
        try askQuestion()
        #expect(notch.islands.last?.actions.map(\.title) == ["Postgres", "SQLite", "Terminal"])
        try notch.tap("SQLite")

        let output = try #require(try reply(on: 2)?["hookSpecificOutput"] as? [String: Any])
        #expect(output["hookEventName"] as? String == "PreToolUse")
        #expect(output["permissionDecision"] as? String == "allow")
        let input = try #require(output["updatedInput"] as? [String: Any])
        #expect(input["answers"] as? [String: String] == ["Which database?": "SQLite"])
        let questions = try #require(input["questions"] as? [[String: Any]])
        #expect(questions.first?["header"] as? String == "DB", "the original questions, unchanged")
        #expect(module.questions.isEmpty)
        #expect(notch.islands.isEmpty)
    }

    @Test func onlyOfferedOptionsAnswer() throws {
        try askQuestion()
        let islandID = try #require(module.questions.first?.islandID)
        module.answerQuestion(2, with: "MySQL", islandID: islandID)
        module.answerQuestion(2, with: "SQLite", islandID: UUID())
        #expect(server.replies.isEmpty)
    }

    @Test func terminalButtonHandsTheQuestionBack() throws {
        try askQuestion()
        try notch.tap("Terminal")
        #expect(try reply(on: 2) == nil)
        #expect(module.questions.isEmpty)
    }

    @Test func questionsGoToTheTerminalWhenSwitchedOff() throws {
        settings.questionsInNotch = false
        try askQuestion()
        #expect(try reply(on: 2) == nil)
        #expect(notch.islands.isEmpty)
    }

    // MARK: Prompts answered elsewhere

    /// Later activity from the agent that asked means the prompt was answered in the
    /// terminal; the notch drops it and tells the hook "no decision".
    @Test func laterActivityFromTheSameAgentClearsItsPrompts() throws {
        try requestApproval(channel: 1)
        try askQuestion(channel: 2)
        try send("PostToolUse", ["tool_name": "Bash"])
        #expect(try reply(on: 1) == nil)
        #expect(try reply(on: 2) == nil)
        #expect(module.approvals.isEmpty && module.questions.isEmpty)
        #expect(notch.islands.isEmpty)
    }

    @Test("Events that don't mean the prompt was answered keep it", arguments: [
        "notification about the prompt", "question echo", "a subagent", "another session",
    ])
    func eventsThatKeepThePrompt(_ source: String) throws {
        try requestApproval(channel: 1)
        switch source {
        case "notification about the prompt":
            try send("Notification", ["notification_type": "permission_prompt", "message": "Claude needs permission"])
        case "question echo":
            try send("PreToolUse", ["tool_name": "AskUserQuestion", "tool_input": [:]])
        case "a subagent":
            try send("PreToolUse", ["tool_name": "Read", "agent_id": "a1"])
        default:
            try send("PostToolUse", ["session_id": "s2", "tool_name": "Bash"])
        }
        #expect(server.replies.isEmpty)
        #expect(module.approvals.map(\.id) == [1])
    }

    @Test func aSubagentsActivityClearsOnlyItsOwnPrompt() throws {
        try requestApproval(channel: 1)
        try requestApproval(channel: 2, agent: "a1")
        try send("PostToolUse", ["tool_name": "Bash", "agent_id": "a1"])
        #expect(try reply(on: 2) == nil)
        #expect(module.approvals.map(\.id) == [1])
    }

    @Test func sessionEndClearsEveryAgentsPrompts() throws {
        try requestApproval(channel: 1)
        try requestApproval(channel: 2, agent: "a1")
        try send("SessionEnd", [:])
        #expect(try reply(on: 1) == nil)
        #expect(try reply(on: 2) == nil)
        #expect(module.sessions["s1"] == nil)
        #expect(notch.liveActivity == nil)
    }

    @Test func stopAnswersEverythingAndStopsTheServer() throws {
        try requestApproval(channel: 1)
        try askQuestion(channel: 2)
        module.stop()
        #expect(try reply(on: 1) == nil)
        #expect(try reply(on: 2) == nil)
        #expect(server.stopped)
        #expect(notch.islands.isEmpty)
        #expect(notch.liveActivity == nil)
    }

    // MARK: Sessions

    @Test func sessionStatusFollowsTheTurn() throws {
        try send("UserPromptSubmit", [:])
        #expect(module.sessions["s1"]?.status == .working("Thinking…"))
        #expect(notch.liveActivity?.trailing == .dots)
        try send("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "make", "description": "Build"]])
        #expect(module.sessions["s1"]?.status == .working("Bash: Build"))
        try send("Stop", ["last_assistant_message": "Done."])
        #expect(module.sessions["s1"]?.status == .finished)
        #expect(notch.liveActivity == nil)
    }

    /// Coming back after a while shows each project's latest state, not every turn that
    /// finished meanwhile: session islands of one project replace each other in the queue.
    @Test func sessionIslandsReplaceEachOtherPerProject() throws {
        settings.minimumTurnSeconds = 0
        try send("Stop", ["session_id": "s1", "last_assistant_message": "Done."])
        try send("Notification", ["session_id": "s2", "notification_type": "idle_prompt", "message": "Waiting"])
        try send("StopFailure", ["session_id": "s1", "error": "rate_limit"])
        #expect(notch.islands.map(\.title) == ["Claude finished · app", "Claude is waiting · app", "Claude stopped · app"])
        #expect(Set(notch.islands.map(\.replaceKey)) == ["claude.session.app"])
    }
}

/// The plan API as the module sees it: answers from a script (a success once it runs out),
/// counted. Called off the main actor, like the real client.
private final class FakePlanAPI: Sendable {
    static let usage = ClaudePlanUsage(session: ClaudeUsageWindow(percent: 12, resetsAt: nil), week: nil)
    private let state = Locked<(calls: Int, results: [Result<ClaudePlanUsage, ClaudePlanUsageError>])>((0, []))

    var calls: Int { state.current.calls }

    func answer(_ results: Result<ClaudePlanUsage, ClaudePlanUsageError>...) {
        state.withValue { $0.results += results }
    }

    var fetch: ClaudeUsageModule.PlanFetcher {
        { [self] _ throws(ClaudePlanUsageError) in
            let result = state.withValue { state in
                state.calls += 1
                return state.results.isEmpty ? .success(Self.usage) : state.results.removeFirst()
            }
            return try result.get()
        }
    }
}

/// Plan limits polling in the Claude Code module: a fake plan API, network and clock, and
/// `startPlanPolling()` instead of `start(context:)` (no socket, Keychain or ~/.claude).
@MainActor
@Suite("Claude Code plan polling", .temporaryHome, .timeLimit(.minutes(1)))
struct ClaudePlanPollingTests {
    private let server = FakeHookServer()
    private let notch = FakeNotch()
    private let settings: ClaudeUsageSettings
    private let tokens: ClaudeTokenStore
    private let api = FakePlanAPI()
    private let network = FakeNetwork()
    private let clock = FakeClock()
    private let module: ClaudeUsageModule

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: try temporaryHome().appendingPathComponent("defaults").path))
        settings = ClaudeUsageSettings(defaults: defaults)
        let expiry = Int((Date().timeIntervalSince1970 + 3600) * 1000)
        tokens = ClaudeTokenStore(reader: ClaudeCredentialsReader(
            executable: URL(fileURLWithPath: "/bin/echo"),
            arguments: [#"{"claudeAiOauth": {"accessToken": "tok-1", "expiresAt": \#(expiry)}}"#]))
        module = ClaudeUsageModule(settings: settings, tokens: tokens, fetchPlan: api.fetch,
                                   network: network, clock: clock.refreshClock)
        module.attachForTesting(context: notch.context, server: server)
    }

    private func send(_ name: String) throws {
        let json: [String: Any] = ["session_id": "s1", "cwd": "/Users/me/Code/app", "error": "server_error"]
        let event = try #require(AgentHookEvent(name: name, payload: JSONSerialization.data(withJSONObject: json)))
        module.receiveForTesting(event)
    }

    private func scheduler() throws -> RefreshScheduler {
        try #require(module.planScheduler)
    }

    /// Waits for the fetch in flight (the `calls`-th) to be over.
    private func fetched(_ calls: Int) async throws {
        let scheduler = try scheduler()
        #expect(await waitUntil { api.calls == calls && !scheduler.isInFlight })
    }

    /// Starts polling; the first fetch gets `first`.
    private func startPolling(_ first: Result<ClaudePlanUsage, ClaudePlanUsageError>) async throws {
        api.answer(first)
        module.startPlanPolling()
        try await fetched(1)
    }

    // MARK: Outcome mapping

    @Test func planOutcomeForEveryResult() {
        let now = Date()
        let outcome = { ClaudeUsageModule.planOutcome(for: $0, now: now) }
        #expect(outcome(.success(FakePlanAPI.usage)) == .success)
        #expect(outcome(.failure(.network)) == .failure)
        #expect(outcome(.failure(.badResponse(503))) == .failure)
        #expect(outcome(.failure(.rateLimited(until: now.addingTimeInterval(600)))) == .rateLimited(600))
        #expect(outcome(.failure(.rateLimited(until: now.addingTimeInterval(10)))) == .rateLimited(60),
                "never sooner than a minute")
        #expect(outcome(.failure(.rateLimited(until: now.addingTimeInterval(-30)))) == .rateLimited(60))
        #expect(outcome(.failure(.expired)) == .retryAfter(30 * 60))
        #expect(outcome(.failure(.unauthorized)) == .retryAfter(30 * 60))
        #expect(outcome(.failure(.noCredentials)) == .retryAfter(30 * 60))
        #expect(outcome(.failure(.keychainDenied)) == .paused)
    }

    @Test func onlyLoginErrorsWaitForClaudeCode() {
        let waiting: [ClaudePlanUsageError] = [.expired, .unauthorized, .noCredentials]
        let others: [ClaudePlanUsageError] = [.keychainDenied, .network, .badResponse(500), .rateLimited(until: Date())]
        #expect(waiting.allSatisfy(ClaudeUsageModule.waitsForClaudeCode))
        #expect(!others.contains(where: ClaudeUsageModule.waitsForClaudeCode))
    }

    // MARK: Polling

    @Test func pollsAtStartAndAfterTheInterval() async throws {
        try await startPolling(.success(FakePlanAPI.usage))
        #expect(module.plan == FakePlanAPI.usage)
        #expect(module.planError == nil)
        #expect(clock.pendingDelays == [300])
        clock.advance(by: 300)
        try await fetched(2)
        module.stop()
        #expect(module.planScheduler == nil)
    }

    @Test func presenceReachesThePlanScheduler() async throws {
        try await startPolling(.success(FakePlanAPI.usage))
        module.presenceChanged(isAway: true)
        #expect(try scheduler().isAway)
        module.presenceChanged(isAway: false)
        #expect(try !scheduler().isAway)
        module.stop()
    }

    // MARK: Waiting for Claude Code's login

    @Test(arguments: ["Stop", "StopFailure"], [ClaudePlanUsageError.expired, .unauthorized, .noCredentials])
    func aTurnEndingAfterALoginErrorFetchesAgain(event: String, error: ClaudePlanUsageError) async throws {
        try await startPolling(.failure(error))
        #expect(module.planError == error)
        #expect(try scheduler().nextRun == clock.now.addingTimeInterval(30 * 60), "slow fallback")
        _ = try await tokens.read()
        #expect(tokens.kept != nil)

        clock.advance(by: 31)
        try send(event)
        #expect(tokens.kept == nil, "the kept token is the stale one: read the Keychain again")
        #expect(try scheduler().isInFlight)
        try await fetched(2)
        #expect(module.plan == FakePlanAPI.usage)
        #expect(module.planError == nil)
        module.stop()
    }

    @Test func turnsEndingInABurstFetchOnce() async throws {
        try await startPolling(.failure(.expired))
        clock.advance(by: 31)
        api.answer(.failure(.expired))
        try send("Stop")
        try await fetched(2)

        try send("Stop")
        try send("StopFailure")
        try send("Stop")
        #expect(try !scheduler().isInFlight, "not twice within 30 s")
        await settle()
        #expect(api.calls == 2)
        #expect(clock.pendingDelays == [30], "one fetch, once the 30 s are over")

        clock.advance(by: 30)
        try await fetched(3)
        #expect(module.plan == FakePlanAPI.usage)
        module.stop()
    }

    /// A turn ends while a fetch is running, and that fetch finds the login still expired
    /// (it read the Keychain just before Claude Code renewed it): the turn's hint isn't lost.
    @Test func aTurnEndingDuringAFetchThatFindsTheLoginExpiredFetchesAgain() async throws {
        try await startPolling(.failure(.expired))
        clock.advance(by: 31)
        api.answer(.failure(.expired))
        try send("Stop") // starts fetch 2
        #expect(try scheduler().isInFlight)
        try send("Stop") // during fetch 2
        try await fetched(2)
        await settle()
        #expect(clock.pendingDelays == [30], "30 s after fetch 2, not the 30-minute fallback")
        clock.advance(by: 30)
        try await fetched(3)
        #expect(module.planError == nil)
        module.stop()
    }

    /// A fetch on unlock finds the login expired; the turn that ends 20 s later (Claude Code
    /// refreshed the login meanwhile) still gets the plan, 30 s after that fetch.
    @Test func aTurnEndingRightAfterAFetchFetchesOnceTheGapPasses() async throws {
        try await startPolling(.failure(.expired))
        _ = try await tokens.read()
        clock.jump(by: 20)
        try send("Stop")
        #expect(tokens.kept == nil, "forgotten now, so the deferred fetch reads the Keychain")
        #expect(try !scheduler().isInFlight)
        await settle()
        #expect(clock.pendingDelays == [10], "not the 30-minute fallback")
        clock.advance(by: 10)
        try await fetched(2)
        #expect(module.planError == nil)
        module.stop()
    }

    @Test(arguments: [nil, ClaudePlanUsageError.network, .badResponse(500), .keychainDenied,
                      .rateLimited(until: Date().addingTimeInterval(3600))])
    func aTurnEndingOtherwiseFetchesNothing(error: ClaudePlanUsageError?) async throws {
        try await startPolling(error.map { .failure($0) } ?? .success(FakePlanAPI.usage))
        // Past the trigger gap, but no timer fires (a network error would retry in 15 s).
        clock.jump(by: 31)
        try send("Stop")
        try send("StopFailure")
        #expect(try !scheduler().isInFlight)
        await settle()
        #expect(api.calls == 1)
        module.stop()
    }

    // MARK: Settings

    @Test func switchingPlanLimitsOffStopsFetching() async throws {
        try await startPolling(.failure(.expired))
        settings.usePlanLimits = false
        module.planSettingChanged()
        #expect(module.plan == nil)
        #expect(module.planError == nil)
        #expect(try !scheduler().isRunning)
        #expect(network.observerCount == 0)
        await settle()
        #expect(clock.pendingDelays.isEmpty, "its timer was cancelled")

        clock.advance(by: 3600)
        try send("Stop")
        await settle()
        #expect(api.calls == 1)

        settings.usePlanLimits = true
        module.planSettingChanged()
        #expect(try scheduler().isRunning)
        try await fetched(2)
        #expect(module.plan == FakePlanAPI.usage)
        module.stop()
    }

    @Test func planLimitsOffAtStartFetchNothing() async throws {
        settings.usePlanLimits = false
        module.startPlanPolling()
        await settle()
        #expect(try !scheduler().isRunning)
        #expect(api.calls == 0)
        module.stop()
    }
}
