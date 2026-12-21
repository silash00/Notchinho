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
