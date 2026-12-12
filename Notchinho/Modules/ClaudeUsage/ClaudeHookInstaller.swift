import Foundation

/// Installs / removes Notchinho's hook entries in ~/.claude/settings.json.
/// Other hooks (yours, iTerm2's…) are left untouched.
enum ClaudeHookInstaller {
    static let events = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
        "PermissionRequest", "Notification", "Stop", "StopFailure", "SessionEnd",
    ]

    /// Pseudo-event for a `PreToolUse` hook that only matches `AskUserQuestion`, so the
    /// question can be answered from the notch (the generic `PreToolUse` hook doesn't wait).
    static let questionEvent = "AskUserQuestion"

    static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Notchinho", isDirectory: true)
    }
    static var scriptURL: URL { supportDirectory.appendingPathComponent("claude-hook.sh") }
    static var socketPath: String { supportDirectory.appendingPathComponent("claude.sock").path }
    static var settingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    /// How long a pending approval waits in the notch before Claude Code falls back
    /// to its own prompt.
    static let approvalTimeout = 300

    private static var script: String {
        """
        #!/bin/sh
        # Notchinho ⇄ Claude Code bridge (installed by Notchinho; remove it from Notchinho's Settings).
        # Always exits 0. Only PermissionRequest and AskUserQuestion print something: the
        # decision or answer given in the notch.
        SOCK="$HOME/Library/Application Support/Notchinho/claude.sock"
        [ -S "$SOCK" ] || exit 0
        PAYLOAD=$(/usr/bin/base64 | /usr/bin/tr -d '\\n')
        if [ "$1" = "PermissionRequest" ] || [ "$1" = "AskUserQuestion" ]; then
          printf 'EVENT %s %s\\n' "$1" "$PAYLOAD" | /usr/bin/nc -U -w \(approvalTimeout) "$SOCK" 2>/dev/null
        else
          printf 'EVENT %s %s\\n' "$1" "$PAYLOAD" | /usr/bin/nc -U -w 1 "$SOCK" >/dev/null 2>&1
        fi
        exit 0

        """
    }

    private static func command(for event: String) -> String {
        "\"\(scriptURL.path)\" \(event)"
    }

    /// Our hook groups for one event.
    private static func groups(for event: String) -> [[String: Any]] {
        func hook(_ name: String, status: String? = nil) -> [String: Any] {
            var hook: [String: Any] = ["type": "command", "command": command(for: name)]
            hook["statusMessage"] = status // shown in Claude Code's spinner while we wait
            return hook
        }
        switch event {
        case "PermissionRequest":
            return [["matcher": "", "hooks": [hook(event, status: "Waiting for approval in the notch…")]]]
        case "PreToolUse":
            return [
                ["matcher": "", "hooks": [hook(event)]],
                ["matcher": questionEvent, "hooks": [hook(questionEvent, status: "Waiting for your answer in the notch…")]],
            ]
        default:
            return [["matcher": "", "hooks": [hook(event)]]]
        }
    }

    private static func isOurs(_ hook: [String: Any]) -> Bool {
        (hook["command"] as? String)?.contains("Notchinho/claude-hook.sh") == true
    }

    /// True when hooks are installed by an older Notchinho: the script or the hook list
    /// is out of date.
    private static var needsUpgrade: Bool {
        guard isInstalled else { return false }
        let installedScript = try? String(contentsOf: scriptURL, encoding: .utf8)
        let preToolUse = ((try? readSettings())?["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]] ?? []
        let hasQuestionHook = preToolUse.contains { group in
            ((group["hooks"] as? [[String: Any]]) ?? []).contains {
                ($0["command"] as? String) == command(for: questionEvent)
            }
        }
        return installedScript != script || !hasQuestionHook
    }

    /// Brings hooks installed by an older version up to date. Only runs when they are
    /// already installed (the user connected Claude Code), and changes only our entries.
    static func upgradeIfNeeded() {
        guard needsUpgrade else { return }
        do {
            try install()
            notchLog.notice("claude hooks upgraded")
        } catch {
            notchLog.error("claude hooks upgrade failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    static var isInstalled: Bool {
        guard let hooks = (try? readSettings())?["hooks"] as? [String: Any] else { return false }
        return events.allSatisfy { event in
            ((hooks[event] as? [[String: Any]]) ?? []).contains { group in
                ((group["hooks"] as? [[String: Any]]) ?? []).contains(where: isOurs)
            }
        }
    }

    static func install() throws {
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        var settings = try readSettings()
        backupOnce()
        guard settings["hooks"] == nil || settings["hooks"] is [String: Any] else {
            throw CocoaError(.fileReadCorruptFile) // unexpected format: don't touch it
        }
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        for event in events {
            if hooks[event] != nil, !(hooks[event] is [[String: Any]]) {
                throw CocoaError(.fileReadCorruptFile)
            }
            hooks[event] = removingOurs(from: hooks[event] as? [[String: Any]] ?? []) + groups(for: event)
        }
        settings["hooks"] = hooks
        try writeSettings(settings)
    }

    static func uninstall() throws {
        var settings = try readSettings()
        guard var hooks = settings["hooks"] as? [String: Any] else { return }
        for (event, value) in hooks {
            // Leave entries in a shape we don't recognise exactly as they are.
            guard let original = value as? [[String: Any]] else { continue }
            let groups = removingOurs(from: original)
            guard !original.isEmpty else { continue }
            hooks[event] = groups.isEmpty ? nil : groups
        }
        settings["hooks"] = hooks.isEmpty ? nil : hooks
        try writeSettings(settings)
        try? FileManager.default.removeItem(at: scriptURL)
    }

    private static func removingOurs(from groups: [[String: Any]]) -> [[String: Any]] {
        groups.compactMap { group in
            var group = group
            guard let entries = group["hooks"] as? [[String: Any]] else { return group } // not ours to judge
            let kept = entries.filter { !isOurs($0) }
            guard !kept.isEmpty || entries.isEmpty else { return nil }
            group["hooks"] = kept
            return group
        }
    }

    private static func readSettings() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return [:] }
        let data = try Data(contentsOf: settingsURL)
        guard !data.isEmpty else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }

    private static func writeSettings(_ settings: [String: Any]) throws {
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        // Write through a symlink (dotfile managers) instead of replacing it with a file.
        try data.write(to: settingsURL.resolvingSymlinksInPath(), options: .atomic)
    }

    /// Keeps a copy of the user's settings from before Notchinho first touched them.
    private static func backupOnce() {
        let backup = settingsURL.deletingLastPathComponent().appendingPathComponent("settings.json.before-notchinho")
        guard !FileManager.default.fileExists(atPath: backup.path),
              FileManager.default.fileExists(atPath: settingsURL.path) else { return }
        try? FileManager.default.copyItem(at: settingsURL, to: backup)
    }
}
