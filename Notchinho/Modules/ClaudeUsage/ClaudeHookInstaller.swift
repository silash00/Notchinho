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

    /// Home folder every path below is built from. Tests bind a temporary folder for the
    /// duration of one test (`$home.withValue`), so parallel tests can't see each other's.
    @TaskLocal static var home = FileManager.default.homeDirectoryForCurrentUser

    static var supportDirectory: URL {
        home.appendingPathComponent("Library/Application Support/Notchinho", isDirectory: true)
    }
    static var scriptURL: URL { supportDirectory.appendingPathComponent("claude-hook.sh") }
    static var socketPath: String { supportDirectory.appendingPathComponent("claude.sock").path }
    static var settingsURL: URL {
        home.appendingPathComponent(".claude/settings.json")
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

    /// The path is single-quoted for the shell Claude Code runs hooks with (a `'` in it is
    /// closed, escaped and reopened). It still contains the `Notchinho/claude-hook.sh` marker.
    private static func command(for event: String) -> String {
        let quoted = scriptURL.path.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(quoted)' \(event)"
    }

    /// Our hook groups for one event.
    private static func groups(for event: String) -> [[String: Any]] {
        func hook(_ name: String) -> [String: Any] {
            ["type": "command", "command": command(for: name)]
        }
        /// A hook that waits for the user: says so in Claude Code's spinner, and lets the
        /// script's own `nc` timeout end the wait before Claude Code would kill it.
        func waitingHook(_ name: String, status: String) -> [String: Any] {
            var entry = hook(name)
            entry["statusMessage"] = status
            entry["timeout"] = approvalTimeout + 15
            return entry
        }
        switch event {
        case "PermissionRequest":
            return [["matcher": "", "hooks": [waitingHook(event, status: "Waiting for approval in the notch…")]]]
        case "PreToolUse":
            return [
                ["matcher": "", "hooks": [hook(event)]],
                ["matcher": questionEvent, "hooks": [waitingHook(questionEvent, status: "Waiting for your answer in the notch…")]],
            ]
        default:
            return [["matcher": "", "hooks": [hook(event)]]]
        }
    }

    private static func isOurs(_ hook: [String: Any]) -> Bool {
        (hook["command"] as? String)?.contains("Notchinho/claude-hook.sh") == true
    }

    /// True when hooks are installed by an older Notchinho: the script, or our hook groups
    /// for any event, differ from what this version installs.
    static var needsUpgrade: Bool {
        guard isInstalled, let hooks = (try? readSettings())?["hooks"] as? [String: Any] else { return false }
        let installedScript = try? String(contentsOf: scriptURL, encoding: .utf8)
        guard installedScript == script else { return true }
        return events.contains { event in
            let installed = ((hooks[event] as? [[String: Any]]) ?? []).filter { group in
                ((group["hooks"] as? [[String: Any]]) ?? []).contains(where: isOurs)
            }
            return !(installed as NSArray).isEqual(to: groups(for: event))
        }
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
        try refuseRealHomeUnderTests()
        // Check the settings first: settings in a shape we don't expect are left alone, and
        // so is everything else (no script, no backup).
        var settings = try readSettings()
        guard settings["hooks"] == nil || settings["hooks"] is [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        for event in events where hooks[event] != nil && !(hooks[event] is [[String: Any]]) {
            throw CocoaError(.fileReadCorruptFile)
        }

        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        backupOnce()
        for event in events {
            hooks[event] = removingOurs(from: hooks[event] as? [[String: Any]] ?? []) + groups(for: event)
        }
        settings["hooks"] = hooks
        try writeSettings(settings)
    }

    static func uninstall() throws {
        try refuseRealHomeUnderTests()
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
        let target = settingsURL.resolvingSymlinksInPath()
        // Keep the file's permissions: settings.json can hold API keys in `env`, and a plain
        // atomic write would recreate it with the default (world-readable) mode.
        var info = stat()
        let mode: mode_t = stat(target.path, &info) == 0 ? info.st_mode & 0o7777 : 0o644
        let temp = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).notchinho-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        fchmod(fd, mode) // open() applies the umask
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            unlink(temp.path)
            throw error
        }
        guard rename(temp.path, target.path) == 0 else {
            let code = errno
            unlink(temp.path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// Keeps a copy of the user's settings from before Notchinho first touched them.
    private static func backupOnce() {
        let backup = settingsURL.deletingLastPathComponent().appendingPathComponent("settings.json.before-notchinho")
        guard !FileManager.default.fileExists(atPath: backup.path),
              FileManager.default.fileExists(atPath: settingsURL.path) else { return }
        // Copy the file itself: copying a symlink (dotfile managers) would only copy the link,
        // and the "backup" would then show the settings as we changed them.
        try? FileManager.default.copyItem(at: settingsURL.resolvingSymlinksInPath(), to: backup)
    }

    /// Unit tests run inside the app and must bind a temporary `home`; a test that forgot to
    /// fails here instead of editing the real ~/.claude. Does nothing outside tests.
    private static func refuseRealHomeUnderTests() throws {
        #if DEBUG
        if AppDelegate.isRunningTests,
           home.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL {
            throw CocoaError(.fileWriteNoPermission)
        }
        #endif
    }
}
