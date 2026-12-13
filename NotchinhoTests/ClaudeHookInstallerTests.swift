import Foundation
import Testing
@testable import Notchinho

/// Runs against a temporary home folder; serialized because the installer's home is global.
extension InstallerHomeSuites {
@Suite("Hook installer")
final class ClaudeHookInstallerTests {
    private let home: URL
    private let originalHome = ClaudeHookInstaller.home
    private var settingsURL: URL { ClaudeHookInstaller.settingsURL }

    init() throws {
        home = try makeTemporaryFolder()
        ClaudeHookInstaller.home = home
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
    }

    deinit {
        ClaudeHookInstaller.home = originalHome
        try? FileManager.default.removeItem(at: home)
    }

    private func writeSettings(_ object: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: settingsURL)
    }

    private func readSettings() throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
    }

    private func commands(_ settings: [String: Any], event: String) -> [String] {
        let groups = (settings["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? []
        return groups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
    }

    @Test func installsEveryEventAndTheScript() throws {
        try ClaudeHookInstaller.install()
        let settings = try readSettings()
        for event in ClaudeHookInstaller.events {
            #expect(commands(settings, event: event).contains { $0.contains("Notchinho/claude-hook.sh") }, "\(event)")
        }
        // The question hook only matches AskUserQuestion and waits for an answer.
        let preToolUse = (settings["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]] ?? []
        #expect(preToolUse.contains { $0["matcher"] as? String == "AskUserQuestion" })

        let script = ClaudeHookInstaller.scriptURL.path
        #expect(FileManager.default.isExecutableFile(atPath: script))
        #expect(ClaudeHookInstaller.isInstalled)
        #expect(!ClaudeHookInstaller.needsUpgrade)
    }

    @Test func keepsTheUsersOtherSettingsAndHooks() throws {
        let theirs: [String: Any] = ["type": "command", "command": "/usr/local/bin/their-hook"]
        try writeSettings([
            "model": "opus",
            "env": ["API_KEY": "secret"],
            "hooks": ["Stop": [["matcher": "", "hooks": [theirs]]], "PreCompact": [["hooks": [theirs]]]],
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
        #expect(!FileManager.default.fileExists(atPath: ClaudeHookInstaller.scriptURL.path))
    }

    @Test func installingTwiceChangesNothing() throws {
        try ClaudeHookInstaller.install()
        let first = try Data(contentsOf: settingsURL)
        try ClaudeHookInstaller.install()
        #expect(try Data(contentsOf: settingsURL) == first)
    }

    @Test func refusesSettingsInAnUnexpectedShape() throws {
        try writeSettings(["hooks": "not a dictionary"])
        let before = try Data(contentsOf: settingsURL)
        #expect(throws: (any Error).self) { try ClaudeHookInstaller.install() }
        #expect(try Data(contentsOf: settingsURL) == before)

        try writeSettings(["hooks": ["Stop": "not a list"]])
        #expect(throws: (any Error).self) { try ClaudeHookInstaller.install() }
    }

    @Test func refusesSettingsThatAreNotJSON() throws {
        try Data("{ broken".utf8).write(to: settingsURL)
        #expect(throws: (any Error).self) { try ClaudeHookInstaller.install() }
        #expect(try String(contentsOf: settingsURL, encoding: .utf8) == "{ broken")
    }

    @Test func keepsFilePermissions() throws {
        try writeSettings([:])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
        try ClaudeHookInstaller.install()
        let mode = try FileManager.default.attributesOfItem(atPath: settingsURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func writesThroughASymlink() throws {
        let real = home.appendingPathComponent("dotfiles-settings.json")
        try Data("{}".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: settingsURL, withDestinationURL: real)
        try ClaudeHookInstaller.install()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: settingsURL.path) == real.path)
        #expect(String(decoding: try Data(contentsOf: real), as: UTF8.self).contains("claude-hook.sh"))
    }

    @Test func keepsABackupOfTheOriginalSettings() throws {
        try writeSettings(["model": "opus"])
        try ClaudeHookInstaller.install()
        let backup = settingsURL.deletingLastPathComponent().appendingPathComponent("settings.json.before-notchinho")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: backup)) as? [String: Any]
        #expect(saved?["model"] as? String == "opus")
        #expect(saved?["hooks"] == nil)
    }

    @Test func upgradesHooksInstalledByAnOlderVersion() throws {
        try ClaudeHookInstaller.install()
        // An older version's script, and its PermissionRequest hook without timeout.
        try "#!/bin/sh\nexit 0\n".write(to: ClaudeHookInstaller.scriptURL, atomically: true, encoding: .utf8)
        #expect(ClaudeHookInstaller.needsUpgrade)

        ClaudeHookInstaller.upgradeIfNeeded()
        #expect(!ClaudeHookInstaller.needsUpgrade)
        #expect(try String(contentsOf: ClaudeHookInstaller.scriptURL, encoding: .utf8).contains("claude.sock"))
    }

    @Test func neverInstallsWhenTheUserHasNotConnected() throws {
        try writeSettings(["model": "opus"])
        let before = try Data(contentsOf: settingsURL)
        ClaudeHookInstaller.upgradeIfNeeded()
        #expect(try Data(contentsOf: settingsURL) == before)
    }
}
}
