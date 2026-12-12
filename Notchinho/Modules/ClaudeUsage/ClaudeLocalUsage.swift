import Foundation

/// Token totals computed from Claude Code's local transcripts (~/.claude/projects/**/*.jsonl).
/// Nothing leaves the Mac.
struct ClaudeLocalUsage: Sendable, Equatable {
    var tokensToday = 0
    var responsesToday = 0
    var tokensLast5Hours = 0
    /// Tokens per day over the last `historyDays` days, oldest first (today is last).
    var dailyTokens: [Int] = []

    static let historyDays = 30

    /// Tooltip for the history bars.
    var historyHelp: String {
        let total = dailyTokens.reduce(0, +)
        return "Tokens per day, last \(Self.historyDays) days · \(total.compactTokens) in total"
    }

    static var projectsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects", isDirectory: true)
    }
}

/// Scans transcripts off the main thread. Parsed results are cached per file (by size and
/// modification date), so each refresh only re-reads transcripts that changed, and files are
/// memory-mapped instead of loaded into memory as text.
actor ClaudeLocalUsageScanner {
    private struct Record {
        /// Message id + request id; streaming writes the same response more than once.
        let key: String
        let timestamp: Date
        let tokens: Int
    }

    private struct CachedFile {
        let modified: Date
        let size: Int
        let records: [Record]
    }

    private var cache: [URL: CachedFile] = [:]

    /// Totals for today, the last 5 hours and each of the last 30 days.
    func scan(now: Date = Date()) -> ClaudeLocalUsage {
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: now)
        let fiveHoursAgo = now.addingTimeInterval(-5 * 3600)
        // Start of each day in the history, oldest first (calendar days, so DST is handled).
        let dayStarts = (0..<ClaudeLocalUsage.historyDays).reversed().compactMap {
            calendar.date(byAdding: .day, value: -$0, to: startOfDay)
        }
        let since = min(dayStarts.first ?? startOfDay, fiveHoursAgo)

        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: ClaudeLocalUsage.projectsDirectory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) else { return ClaudeLocalUsage() }

        var seenFiles = Set<URL>()
        var seenKeys = Set<String>()
        var usage = ClaudeLocalUsage()
        usage.dailyTokens = Array(repeating: 0, count: dayStarts.count)

        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified >= since else { continue }
            let size = values.fileSize ?? 0
            seenFiles.insert(url)

            let records: [Record]
            if let cached = cache[url], cached.modified == modified, cached.size == size {
                records = cached.records
            } else {
                records = Self.parse(url)
                cache[url] = CachedFile(modified: modified, size: size, records: records)
            }

            for record in records where seenKeys.insert(record.key).inserted {
                if record.timestamp >= startOfDay {
                    usage.tokensToday += record.tokens
                    usage.responsesToday += 1
                }
                if record.timestamp >= fiveHoursAgo {
                    usage.tokensLast5Hours += record.tokens
                }
                if let day = Self.dayIndex(of: record.timestamp, in: dayStarts) {
                    usage.dailyTokens[day] += record.tokens
                }
            }
        }
        cache = cache.filter { seenFiles.contains($0.key) } // forget files no longer in range
        return usage
    }

    /// Index of the day `date` falls in (binary search over the day starts), nil if before.
    private static func dayIndex(of date: Date, in dayStarts: [Date]) -> Int? {
        guard let first = dayStarts.first, date >= first else { return nil }
        var low = 0, high = dayStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if dayStarts[mid] <= date { low = mid } else { high = mid - 1 }
        }
        return low
    }

    private static let usageMarker = Data("\"usage\"".utf8)
    private static let assistantMarker = Data("\"assistant\"".utf8)

    /// Assistant messages with token usage in one transcript.
    private static func parse(_ url: URL) -> [Record] {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return [] }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let decoder = JSONDecoder()
        var records: [Record] = []

        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true)
        where line.range(of: usageMarker) != nil && line.range(of: assistantMarker) != nil {
            guard let entry = try? decoder.decode(Entry.self, from: line),
                  entry.type == "assistant",
                  let message = entry.message, let tokens = message.usage?.total,
                  let timestamp = entry.timestamp.flatMap(formatter.date(from:)) else { continue }
            let key = (message.id ?? UUID().uuidString) + (entry.requestId ?? "")
            records.append(Record(key: key, timestamp: timestamp, tokens: tokens))
        }
        return records
    }

    private struct Entry: Decodable {
        struct Message: Decodable {
            struct Usage: Decodable {
                let input_tokens: Int?
                let output_tokens: Int?
                let cache_creation_input_tokens: Int?
                let cache_read_input_tokens: Int?

                var total: Int {
                    (input_tokens ?? 0) + (output_tokens ?? 0)
                        + (cache_creation_input_tokens ?? 0) + (cache_read_input_tokens ?? 0)
                }
            }
            let id: String?
            let usage: Usage?
        }
        let type: String?
        let timestamp: String?
        let requestId: String?
        let message: Message?
    }
}

extension Int {
    /// 1234 → "1.2K", 3_400_000 → "3.4M".
    var compactTokens: String {
        switch self {
        case 1_000_000...: String(format: "%.1fM", Double(self) / 1_000_000)
        case 1_000...: String(format: "%.1fK", Double(self) / 1_000)
        default: "\(self)"
        }
    }
}
