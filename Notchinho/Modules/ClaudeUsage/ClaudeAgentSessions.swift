import Foundation

enum AgentStatus: Equatable {
    case idle
    case working(String)
    case waiting(String)
    case finished
    case failed(String)

    var isActive: Bool {
        switch self {
        case .working, .waiting: true
        default: false
        }
    }
}

struct AgentSession: Identifiable, Equatable {
    let id: String
    var project: String
    var status: AgentStatus
    var updatedAt: Date
    var turnStartedAt: Date?
    /// App the session runs in (Terminal, iTerm2, Ghostty, VS Code…), when it could be found.
    var terminalPID: pid_t?
    /// Subagents running now: tool_use_id → what they were asked to do.
    var subagents: [String: String] = [:]
}

/// A tool call waiting for Allow / Deny in the notch.
struct PendingApproval: Identifiable, Equatable {
    let id: ClaudeHookServer.ReplyChannel
    let sessionID: String
    let project: String
    /// Exactly what is being approved (real command or full path).
    let summary: String
    /// Set when the request comes from a subagent.
    let agentID: String?
    let islandID: UUID
}

/// A question Claude asked with `AskUserQuestion`, waiting for an answer in the notch.
struct PendingQuestion: Identifiable, Equatable {
    let id: ClaudeHookServer.ReplyChannel
    let sessionID: String
    let project: String
    let question: AgentHookEvent.Question
    let agentID: String?
    let islandID: UUID
}

/// One Claude Code hook event, decoded from the JSON Claude Code passes to hooks.
struct AgentHookEvent {
    let name: String
    let sessionID: String
    let project: String
    let json: [String: Any]

    init?(name: String, payload: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
        self.name = name
        self.json = json
        sessionID = json["session_id"] as? String ?? "unknown"
        let cwd = json["cwd"] as? String ?? ""
        project = cwd.isEmpty ? "Claude Code" : URL(fileURLWithPath: cwd).lastPathComponent
    }

    var toolName: String { json["tool_name"] as? String ?? "Tool" }
    var toolUseID: String? { json["tool_use_id"] as? String }
    /// Present when the hook fires inside a subagent.
    var agentID: String? { json["agent_id"] as? String }
    var isSubagentLaunch: Bool { name == "PreToolUse" && (toolName == "Task" || toolName == "Agent") }

    /// Short human description of what a tool call does.
    var toolSummary: String {
        let input = json["tool_input"] as? [String: Any] ?? [:]
        func file(_ key: String) -> String? {
            (input[key] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }
        }
        let detail: String? = switch toolName {
        case "Bash": (input["description"] as? String) ?? (input["command"] as? String)
        case "Read", "Edit", "Write", "MultiEdit", "NotebookEdit": file("file_path") ?? file("notebook_path")
        case "Grep", "Glob": input["pattern"] as? String
        case "WebFetch": (input["url"] as? String).flatMap { URL(string: $0)?.host }
        case "WebSearch": input["query"] as? String
        case "Task", "Agent": input["description"] as? String
        default: nil
        }
        guard let detail, !detail.isEmpty else { return toolName }
        let trimmed = detail.replacingOccurrences(of: "\n", with: " ")
        return "\(toolName): \(trimmed.count > 60 ? String(trimmed.prefix(57)) + "…" : trimmed)"
    }

    /// What an approval prompt must show: the actual command or full path, not the agent's
    /// description of it. nil when it's too long to show in full (Claude Code then asks in
    /// the terminal, where the whole input is visible).
    var approvalSummary: String? {
        let input = json["tool_input"] as? [String: Any] ?? [:]
        let detail: String? = switch toolName {
        case "Bash":
            input["command"] as? String
        case "Read", "Edit", "Write", "MultiEdit", "NotebookEdit":
            ((input["file_path"] ?? input["notebook_path"]) as? String).map { ($0 as NSString).abbreviatingWithTildeInPath }
        case "WebFetch":
            input["url"] as? String
        case "Grep", "Glob":
            [input["pattern"] as? String, (input["path"] as? String).map { ($0 as NSString).abbreviatingWithTildeInPath }]
                .compactMap { $0 }.joined(separator: " in ")
        case "WebSearch":
            input["query"] as? String
        default:
            // Other tools (MCP, …): their inputs can't be summarised safely.
            nil
        }
        guard let detail else { return nil }
        let text = "\(toolName): \(detail.replacingOccurrences(of: "\n", with: " ⏎ "))"
        return text.count <= Self.maxApprovalLength ? text : nil
    }

    /// About two lines in the approval island; anything longer goes to the terminal.
    static let maxApprovalLength = 96

    /// A single-choice question short enough to answer with buttons in an island.
    struct Question: Equatable {
        /// Exactly as Claude wrote it: it is the key of the answer.
        let text: String
        let options: [String]
        /// The tool's original `questions` array, sent back with the answer.
        let questionsJSON: Data
    }

    /// The `AskUserQuestion` question, or nil when it doesn't fit buttons (several questions,
    /// multiple choice, long options); Claude Code then asks in the terminal.
    var question: Question? {
        guard toolName == "AskUserQuestion",
              let questions = (json["tool_input"] as? [String: Any])?["questions"] as? [[String: Any]],
              questions.count == 1, let first = questions.first,
              (first["multiSelect"] as? Bool) != true,
              let text = first["question"] as? String, !text.isEmpty, text.count <= Self.maxQuestionLength,
              let rawOptions = first["options"] as? [[String: Any]], (2...4).contains(rawOptions.count),
              let data = try? JSONSerialization.data(withJSONObject: questions) else { return nil }
        let options = rawOptions.compactMap { $0["label"] as? String }
        guard options.count == rawOptions.count,
              options.allSatisfy({ !$0.isEmpty && $0.count <= Self.maxOptionLength }),
              options.reduce(0, { $0 + $1.count }) <= Self.maxOptionsLength else { return nil }
        return Question(text: text, options: options, questionsJSON: data)
    }

    /// Two lines of island subtitle, and buttons that fit one row.
    static let maxQuestionLength = 120
    static let maxOptionLength = 24
    static let maxOptionsLength = 48

    /// First line of Claude's final message (Stop events).
    var lastMessageSnippet: String? {
        guard let text = json["last_assistant_message"] as? String else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let clean = line.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : (clean.count > 80 ? String(clean.prefix(77)) + "…" : clean)
    }
}
