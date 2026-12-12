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
}

/// A tool call waiting for Allow / Deny in the notch.
struct PendingApproval: Identifiable, Equatable {
    let id: ClaudeHookServer.ReplyChannel
    let sessionID: String
    let project: String
    /// Exactly what is being approved (real command or full path).
    let summary: String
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

    /// First line of Claude's final message (Stop events).
    var lastMessageSnippet: String? {
        guard let text = json["last_assistant_message"] as? String else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let clean = line.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : (clean.count > 80 ? String(clean.prefix(77)) + "…" : clean)
    }
}
