import Foundation
import Testing
@testable import Notchinho

@Suite("Local usage scanner")
final class ClaudeLocalUsageScannerTests {
    private let folder: URL
    private let scanner: ClaudeLocalUsageScanner
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init() throws {
        folder = try makeTemporaryFolder().appendingPathComponent("projects/-Users-me-app", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        scanner = ClaudeLocalUsageScanner(directory: folder.deletingLastPathComponent())
    }

    deinit {
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent().deletingLastPathComponent())
    }

    /// One assistant response as Claude Code writes it to a transcript.
    private func line(id: String, request: String = "req", at date: Date, input: Int = 0, output: Int = 0,
                      cacheRead: Int = 0, cacheWrite: Int = 0) -> String {
        let usage = "{\"input_tokens\":\(input),\"output_tokens\":\(output),\"cache_read_input_tokens\":\(cacheRead),\"cache_creation_input_tokens\":\(cacheWrite)}"
        return "{\"type\":\"assistant\",\"timestamp\":\"\(formatter.string(from: date))\",\"requestId\":\"\(request)\",\"message\":{\"id\":\"\(id)\",\"role\":\"assistant\",\"usage\":\(usage)}}\n"
    }

    private func write(_ text: String, to name: String = "session.jsonl") throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }

    private func append(_ text: String, to name: String = "session.jsonl") throws {
        let handle = try FileHandle(forWritingTo: folder.appendingPathComponent(name))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    @Test func countsTodaysResponsesAndAllTokenKinds() async throws {
        let now = Date()
        try write(line(id: "m1", at: now, input: 10, output: 20, cacheRead: 300, cacheWrite: 4000)
                  + line(id: "m2", at: now, output: 5)
                  + "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"usage\"}}\n")
        let usage = await scanner.scan(now: now)
        #expect(usage.tokensToday == 4335)
        #expect(usage.responsesToday == 2)
        #expect(usage.tokensLast5Hours == 4335)
    }

    @Test func countsAStreamedResponseOnceEvenAcrossFiles() async throws {
        let now = Date()
        try write(line(id: "m1", at: now, output: 100) + line(id: "m1", at: now, output: 100))
        try write(line(id: "m1", at: now, output: 100), to: "resumed.jsonl")
        let usage = await scanner.scan(now: now)
        #expect(usage.tokensToday == 100)
        #expect(usage.responsesToday == 1)
    }

    /// A response is identified by message id and request id together.
    @Test func sameMessageIDInAnotherRequestCountsAgain() async throws {
        let now = Date()
        try write(line(id: "m1", request: "r1", at: now, output: 100) + line(id: "m1", request: "r2", at: now, output: 50))
        let usage = await scanner.scan(now: now)
        #expect(usage.tokensToday == 150)
        #expect(usage.responsesToday == 2)
    }

    @Test func groupsTokensByDayForThirtyDays() async throws {
        let calendar = Calendar.current
        let now = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        let threeDaysAgo = calendar.date(byAdding: .day, value: -3, to: now)!
        let tooOld = calendar.date(byAdding: .day, value: -40, to: now)!
        try write(line(id: "today", at: now, output: 7)
                  + line(id: "earlier", at: threeDaysAgo, output: 11)
                  + line(id: "old", at: tooOld, output: 1000))
        let usage = await scanner.scan(now: now)
        #expect(usage.dailyTokens.count == ClaudeLocalUsage.historyDays)
        #expect(usage.dailyTokens.last == 7)
        #expect(usage.dailyTokens[ClaudeLocalUsage.historyDays - 4] == 11)
        #expect(usage.dailyTokens.reduce(0, +) == 18, "older than 30 days is ignored")
        #expect(usage.tokensToday == 7)
    }

    @Test func readsWhatIsAppendedAndWaitsForUnfinishedLines() async throws {
        let now = Date()
        try write(line(id: "m1", at: now, output: 1))
        #expect(await scanner.scan(now: now).tokensToday == 1)

        let next = line(id: "m2", at: now, output: 2)
        let half = next.index(next.startIndex, offsetBy: next.count / 2)
        try append(String(next[..<half]))
        #expect(await scanner.scan(now: now).tokensToday == 1, "half a line isn't counted yet")

        try append(String(next[half...]))
        #expect(await scanner.scan(now: now).tokensToday == 3)
    }

    /// Transcripts are append-only, so a refresh reads only the bytes after the last complete
    /// line it parsed: a change earlier in the file (which never happens for real) isn't seen.
    @Test func readsOnlyWhatWasAppended() async throws {
        let now = Date()
        try write(line(id: "m1", at: now, output: 1))
        #expect(await scanner.scan(now: now).tokensToday == 1)

        // Same length, different count, at the start of the file; then a new line.
        let handle = try FileHandle(forWritingTo: folder.appendingPathComponent("session.jsonl"))
        try handle.write(contentsOf: Data(line(id: "m1", at: now, output: 9).utf8))
        try handle.close()
        try append(line(id: "m2", at: now, output: 2))
        #expect(await scanner.scan(now: now).tokensToday == 3)
    }

    @Test func rereadsAFileThatShrank() async throws {
        let now = Date()
        try write(line(id: "m1", at: now, output: 10) + line(id: "m2", at: now, output: 20))
        #expect(await scanner.scan(now: now).tokensToday == 30)
        try write(line(id: "m3", at: now, output: 5))
        #expect(await scanner.scan(now: now).tokensToday == 5)
    }

    @Test func forgetsDeletedFiles() async throws {
        let now = Date()
        try write(line(id: "m1", at: now, output: 10))
        #expect(await scanner.scan(now: now).tokensToday == 10)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("session.jsonl"))
        #expect(await scanner.scan(now: now).tokensToday == 0)
    }

    @Test func ignoresMalformedLines() async throws {
        let now = Date()
        try write("{\"type\":\"assistant\",\"usage\" broken\n" + line(id: "m1", at: now, output: 3) + "\n\n")
        #expect(await scanner.scan(now: now).tokensToday == 3)
    }

    @Test func emptyWhenThereAreNoTranscripts() async {
        let usage = await ClaudeLocalUsageScanner(directory: folder.appendingPathComponent("missing")).scan()
        #expect(usage.tokensToday == 0)
    }
}
