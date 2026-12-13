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

/// Scans transcripts off the main thread. Transcripts are append-only, so each file's parsed
/// records are cached with the offset of the last complete line read: a refresh only reads
/// what was appended since (or the whole file again if it shrank or was replaced). Files are
/// read in chunks rather than memory-mapped, so a file truncated mid-read can't crash us.
actor ClaudeLocalUsageScanner {
    private struct Record {
        /// Message id + request id; streaming writes the same response more than once.
        let key: String
        let timestamp: Date
        let tokens: Int
    }

    private struct FileID: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct CachedFile {
        let id: FileID
        let modified: Date
        let size: Int
        /// Bytes parsed so far: the end of the last complete line.
        let offset: UInt64
        let records: [Record]
    }

    private var cache: [URL: CachedFile] = [:]
    /// Where transcripts live; tests pass a temporary folder.
    private let directory: URL
    private let decoder = JSONDecoder()
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let chunkSize = 4 << 20

    init(directory: URL = ClaudeLocalUsage.projectsDirectory) {
        self.directory = directory
    }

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
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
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
            } else if let updated = read(url, modified: modified, size: size, since: since) {
                cache[url] = updated
                records = updated.records
            } else {
                cache[url] = nil
                continue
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

    /// Reads what was appended to `url` since the cached offset, or the whole file when it is
    /// new, shrank, or is a different file now. Records older than `since` are dropped.
    private func read(_ url: URL, modified: Date, size: Int, since: Date) -> CachedFile? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        let id = FileID(device: info.st_dev, inode: info.st_ino)

        var offset: UInt64 = 0
        var records: [Record] = []
        if let cached = cache[url], cached.id == id, size > cached.size, UInt64(info.st_size) >= cached.offset {
            offset = cached.offset
            records = cached.records.filter { $0.timestamp >= since }
        }
        do {
            try handle.seek(toOffset: offset)
            var pending = Data()
            while let chunk = try handle.read(upToCount: Self.chunkSize), !chunk.isEmpty {
                pending.append(chunk)
                // A line still being written stays for the next refresh.
                guard let lastNewline = pending.lastIndex(of: 0x0A) else { continue }
                parseLines(pending[pending.startIndex..<lastNewline], since: since, into: &records)
                offset += UInt64(lastNewline - pending.startIndex + 1)
                pending = Data(pending[(lastNewline + 1)...])
            }
        } catch {
            return nil
        }
        return CachedFile(id: id, modified: modified, size: size, offset: offset, records: records)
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

    /// Assistant messages with token usage in complete transcript lines.
    private func parseLines(_ data: Data, since: Date, into records: inout [Record]) {
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true)
        where line.range(of: Self.usageMarker) != nil && line.range(of: Self.assistantMarker) != nil {
            guard let entry = try? decoder.decode(Entry.self, from: line),
                  entry.type == "assistant",
                  let message = entry.message, let tokens = message.usage?.total,
                  let timestamp = entry.timestamp.flatMap(formatter.date(from:)),
                  timestamp >= since else { continue }
            let key = (message.id ?? UUID().uuidString) + (entry.requestId ?? "")
            records.append(Record(key: key, timestamp: timestamp, tokens: tokens))
        }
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
