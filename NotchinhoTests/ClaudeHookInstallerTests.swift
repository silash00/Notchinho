import Foundation
import Testing
@testable import Notchinho

/// Each test runs against its own temporary home folder (see `TemporaryHome`).
@Suite("Hook installer", .temporaryHome)
struct ClaudeHookInstallerTests {
    private var settingsURL: URL { ClaudeHookInstaller.settingsURL }
    private var backupURL: URL {
        settingsURL.deletingLastPathComponent().appendingPathComponent("settings.json.before-notchinho")
    }
    private var scriptExists: Bool { FileManager.default.fileExists(atPath: ClaudeHookInstaller.scriptURL.path) }
    private static let marker = "Notchinho/claude-hook.sh"
    private static var theirHook: [String: Any] { ["type": "command", "command": "/usr/local/bin/their-hook"] }

    private func makeClaudeFolder() throws {
        _ = try temporaryHome() // never the real ~/.claude
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    /// Writes settings.json as the user (or another tool) left it.
    private func writeSettings(_ contents: Data) throws {
        try makeClaudeFolder()
        try contents.write(to: settingsURL)
    }

    private func writeSettings(_ object: Any) throws {
        try writeSettings(try JSONSerialization.data(withJSONObject: object))
    }

    private func readSettings() throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
    }

    private func groups(_ settings: [String: Any], event: String) -> [[String: Any]] {
        (settings["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? []
    }

    private func commands(_ settings: [String: Any], event: String) -> [String] {
        groups(settings, event: event).flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
    }

    /// Our hook entry in the group matching `matcher` for `event`.
    private func ourHook(_ settings: [String: Any], event: String, matcher: String = "") throws -> [String: Any] {
        let group = try #require(groups(settings, event: event).first { $0["matcher"] as? String == matcher })
        let hooks = try #require(group["hooks"] as? [[String: Any]])
        return try #require(hooks.first { ($0["command"] as? String)?.contains(Self.marker) == true })
    }

    // MARK: Installing

    @Test func installsEveryEventAndTheScript() throws {
        try ClaudeHookInstaller.install()
        let settings = try readSettings()
        for event in ClaudeHookInstaller.events {
            #expect(commands(settings, event: event).contains { $0.contains(Self.marker) }, "\(event)")
        }
        #expect(FileManager.default.isExecutableFile(atPath: ClaudeHookInstaller.scriptURL.path))
        #expect(ClaudeHookInstaller.isInstalled)
        #expect(!ClaudeHookInstaller.needsUpgrade)
    }

    /// Claude Code kills a hook after its own default timeout; hooks that wait for the user
    /// must outlast the script's wait so the notch keeps the prompt for the whole time.
    @Test func hooksThatWaitForTheUserOutlastTheApprovalTimeout() throws {
        try ClaudeHookInstaller.install()
        let settings = try readSettings()
        let approval = try ourHook(settings, event: "PermissionRequest")
        let question = try ourHook(settings, event: "PreToolUse", matcher: "AskUserQuestion")
        for hook in [approval, question] {
            #expect(hook["timeout"] as? Int == ClaudeHookInstaller.approvalTimeout + 15)
            #expect((hook["statusMessage"] as? String)?.isEmpty == false)
        }
        #expect((approval["command"] as? String)?.hasSuffix("' PermissionRequest") == true)
        #expect((question["command"] as? String)?.hasSuffix("' AskUserQuestion") == true)
        // Events that don't wait keep Claude Code's default timeout.
        #expect(try ourHook(settings, event: "Stop")["timeout"] == nil)
    }

    @Test func installingTwiceChangesNothing() throws {
        try ClaudeHookInstaller.install()
        let first = try Data(contentsOf: settingsURL)
        try ClaudeHookInstaller.install()
        #expect(try Data(contentsOf: settingsURL) == first)
    }

    // MARK: The user's settings are safe

    @Test func keepsTheUsersOtherSettingsAndHooks() throws {
        try writeSettings([
            "model": "opus",
            "env": ["API_KEY": "secret"],
            "hooks": ["Stop": [["matcher": "", "hooks": [Self.theirHook]]], "PreCompact": [["hooks": [Self.theirHook]]]],
        ])
        try ClaudeHookInstaller.install()
        var settings = try readSettings()
        #expect(settings["model"] as? String == "opus")
        #expect((settings["env"] as? [String: String])?["API_KEY"] == "secret")
        #expect(commands(settings, event: "Stop").contains("/usr/local/bin/their-hook"))
        #expect(commands(settings, event: "PreCompact") == ["/usr/local/bin/their-hook"])

        try ClaudeHookInstaller.uninstall()
        settings = try readSettings()
        #expect(commands(settings, event: "Stop") == ["/usr/local/bin/their-hook"])
        #expect(commands(settings, event: "PreCompact") == ["/usr/local/bin/their-hook"])
        #expect(commands(settings, event: "SessionStart").isEmpty)
        #expect(!ClaudeHookInstaller.isInstalled)
        #expect(!scriptExists)
    }

    /// A user hook added to one of our groups (by hand, or by another tool) survives both
    /// install and uninstall.
    @Test func keepsUserHooksThatShareAGroupWithOurs() throws {
        let ours: [String: Any] = ["type": "command", "command": "'/old/Notchinho/claude-hook.sh' Stop"]
        try writeSettings(["hooks": ["Stop": [["matcher": "", "hooks": [Self.theirHook, ours]]]]])
        try ClaudeHookInstaller.install()
        #expect(commands(try readSettings(), event: "Stop").contains("/usr/local/bin/their-hook"))

        try ClaudeHookInstaller.uninstall()
        #expect(commands(try readSettings(), event: "Stop") == ["/usr/local/bin/their-hook"])
    }

    @Test("Settings in an unexpected shape are left alone, and nothing else is written",
          arguments: [#"{"hooks": "not a dictionary"}"#, #"{"hooks": {"Stop": "not a list"}}"#, "[1, 2]", "{ broken"])
    func refusesUnexpectedSettings(_ contents: String) throws {
        try writeSettings(Data(contents.utf8))
        #expect(throws: (any Error).self) { try ClaudeHookInstaller.install() }
        #expect(try String(contentsOf: settingsURL, encoding: .utf8) == contents)
        #expect(!scriptExists)
        #expect(!FileManager.default.fileExists(atPath: backupURL.path))
    }

    @Test func keepsFilePermissions() throws {
        try writeSettings([:])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
        try ClaudeHookInstaller.install()
        let mode = try FileManager.default.attributesOfItem(atPath: settingsURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func keepsABackupOfTheOriginalSettingsOnce() throws {
        try writeSettings(["model": "opus"])
        try ClaudeHookInstaller.install()
        // Later installs (upgrades, reconnecting) must not replace the original copy.
        var settings = try readSettings()
        settings["model"] = "sonnet"
        try writeSettings(settings)
        try ClaudeHookInstaller.install()

        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: backupURL)) as? [String: Any]
        #expect(saved?["model"] as? String == "opus")
        #expect(saved?["hooks"] == nil)
    }

    /// Dotfile managers keep settings.json as a symlink: we write through it, and the backup
    /// is a copy of the file, not of the link.
    @Test func writesThroughASymlinkAndBacksUpTheFile() throws {
        try makeClaudeFolder()
        let real = try temporaryHome().appendingPathComponent("dotfiles-settings.json")
        try Data(#"{"model":"opus"}"#.utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: settingsURL, withDestinationURL: real)
        try ClaudeHookInstaller.install()

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: settingsURL.path) == real.path)
        #expect(String(decoding: try Data(contentsOf: real), as: UTF8.self).contains("claude-hook.sh"))
        let backupType = try FileManager.default.attributesOfItem(atPath: backupURL.path)[.type] as? FileAttributeType
        #expect(backupType == .typeRegular)
        #expect(try String(contentsOf: backupURL, encoding: .utf8) == #"{"model":"opus"}"#)
    }

    // MARK: Upgrades

    @Test func upgradesTheScriptOfAnOlderVersion() throws {
        try ClaudeHookInstaller.install()
        try "#!/bin/sh\nexit 0\n".write(to: ClaudeHookInstaller.scriptURL, atomically: true, encoding: .utf8)
        #expect(ClaudeHookInstaller.needsUpgrade)

        ClaudeHookInstaller.upgradeIfNeeded()
        #expect(!ClaudeHookInstaller.needsUpgrade)
        #expect(try String(contentsOf: ClaudeHookInstaller.scriptURL, encoding: .utf8).contains("claude.sock"))
    }

    @Test func upgradesHookEntriesOfAnOlderVersion() throws {
        try ClaudeHookInstaller.install()
        // An older version's PermissionRequest hook: no timeout or status message.
        var settings = try readSettings()
        var hooks = try #require(settings["hooks"] as? [String: Any])
        let command = try #require(try ourHook(settings, event: "PermissionRequest")["command"])
        hooks["PermissionRequest"] = [["matcher": "", "hooks": [["type": "command", "command": command]]]]
        settings["hooks"] = hooks
        try writeSettings(settings)
        #expect(ClaudeHookInstaller.needsUpgrade)

        ClaudeHookInstaller.upgradeIfNeeded()
        #expect(!ClaudeHookInstaller.needsUpgrade)
        #expect(try ourHook(try readSettings(), event: "PermissionRequest")["timeout"] as? Int
                == ClaudeHookInstaller.approvalTimeout + 15)
    }

    @Test func neverInstallsWhenTheUserHasNotConnected() throws {
        try writeSettings(["model": "opus"])
        let before = try Data(contentsOf: settingsURL)
        ClaudeHookInstaller.upgradeIfNeeded()
        #expect(try Data(contentsOf: settingsURL) == before)
        #expect(!scriptExists)
    }
}
