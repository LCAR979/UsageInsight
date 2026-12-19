import Foundation

/// Cumulative prompt-cache statistics for one local calendar day.
///
/// Codex writes one record per model response into its local rollout files under
/// `<codex-home>/sessions/YYYY/MM/DD/`. The directories and file names use local
/// time while the record `timestamp` fields are UTC, so the day window is applied
/// to the parsed timestamps, never to the path.
struct CacheHitRate: Equatable, Sendable {
    var promptTokens: Int = 0
    var cachedTokens: Int = 0

    /// Cached share of the day's prompt tokens, or `nil` when nothing has been
    /// recorded yet.
    var percent: Double? {
        guard promptTokens > 0 else { return nil }
        return Double(cachedTokens) / Double(promptTokens) * 100
    }

    mutating func add(promptTokens: Int, cachedTokens: Int) {
        self.promptTokens += promptTokens
        self.cachedTokens += cachedTokens
    }

    mutating func merge(_ other: CacheHitRate) {
        add(promptTokens: other.promptTokens, cachedTokens: other.cachedTokens)
    }
}

/// Best-effort reader for `CacheHitRate`. Every failure mode (missing home,
/// unreadable file, unexpected record shape) is skipped rather than thrown, so a
/// change in Codex's rollout format can never break the usage display.
struct CacheHitRateReader: Sendable {
    let codexHome: URL

    init(codexHome: URL = CacheHitRateReader.defaultCodexHome) {
        self.codexHome = codexHome
    }

    static var defaultCodexHome: URL {
        if let configured = ProcessInfo.processInfo.environment["CODEX_HOME"], !configured.isEmpty {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
    }

    /// Cache reads over prompt tokens for the local calendar day containing `now`.
    func today(now: Date = Date(), timeZone: TimeZone = .current) -> CacheHitRate {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return rate(from: calendar.startOfDay(for: now), to: now, timeZone: timeZone)
    }

    /// Cache reads over prompt tokens for an arbitrary window. Exposed for tests.
    func rate(from start: Date, to end: Date, timeZone: TimeZone = .current) -> CacheHitRate {
        guard start < end else { return CacheHitRate() }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        var totals = CacheHitRate()

        // A session started before midnight keeps writing to the previous day's
        // directory, so start the walk one day early and filter on the parsed
        // record timestamps. Directories use local dates while the record
        // timestamps are UTC, which is what makes the extra day necessary.
        var day = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -1, to: start) ?? start)
        let lastDay = calendar.startOfDay(for: end)
        while day <= lastDay {
            let directory = sessionDirectory(forDay: day, calendar: calendar)
            for file in jsonlFiles(in: directory, modifiedAfter: start) {
                totals.merge(RolloutFile(url: file).cacheHitRate(from: start, to: end))
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }

        // Archived sessions live in one flat directory; only files touched inside
        // the window can hold records from it.
        let archiveRoot = codexHome.appendingPathComponent("archived_sessions", isDirectory: true)
        for file in jsonlFiles(in: archiveRoot, modifiedAfter: start) {
            totals.merge(RolloutFile(url: file).cacheHitRate(from: start, to: end))
        }

        return totals
    }

    private func sessionDirectory(forDay day: Date, calendar: Calendar) -> URL {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        var directory = codexHome.appendingPathComponent("sessions", isDirectory: true)
        if let year = parts.year {
            directory.appendPathComponent(String(format: "%04d", year), isDirectory: true)
        }
        if let month = parts.month {
            directory.appendPathComponent(String(format: "%02d", month), isDirectory: true)
        }
        if let dayOfMonth = parts.day {
            directory.appendPathComponent(String(format: "%02d", dayOfMonth), isDirectory: true)
        }
        return directory
    }

    private func jsonlFiles(in directory: URL, modifiedAfter threshold: Date?) -> [URL] {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries.filter { url in
            guard url.pathExtension == "jsonl" else { return false }
            guard let threshold else { return true }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return modified >= threshold
        }
    }
}

/// One rollout file, parsed into the token usage of a single window.
///
/// Codex has written two record shapes and, since the `token_usage_record` type
/// was introduced, persists every response **twice** in the same file: once as
/// the durable `token_usage_record` and once as the `event_msg`/`token_count`
/// UI event, with identical token counts a fraction of a second apart. Both are
/// parsed and the twins are collapsed, so the legacy-only files still count.
private struct RolloutFile {
    static let sessionMarker = Data("\"token_usage_record\"".utf8)
    static let tokenCountMarker = Data("\"token_count\"".utf8)

    /// Twins are written back to back; anything further apart is a real repeat.
    static let twinTolerance: TimeInterval = 5

    let url: URL

    private struct Event {
        let isSessionRecord: Bool
        let timestamp: Date
        let promptTokens: Int
        let cachedTokens: Int
    }

    func cacheHitRate(from start: Date, to end: Date) -> CacheHitRate {
        let events = parse(from: start, to: end)
        guard !events.isEmpty else { return CacheHitRate() }

        var totals = CacheHitRate()
        var sessionIndices: [Int] = []
        for (index, event) in events.enumerated() where event.isSessionRecord {
            sessionIndices.append(index)
            totals.add(promptTokens: event.promptTokens, cachedTokens: event.cachedTokens)
        }

        // Drop each UI event that is the twin of a durable record already counted.
        var claimed = Set<Int>()
        for event in events where !event.isSessionRecord {
            let twin = sessionIndices.first { index in
                guard !claimed.contains(index) else { return false }
                let candidate = events[index]
                return candidate.promptTokens == event.promptTokens
                    && candidate.cachedTokens == event.cachedTokens
                    && abs(candidate.timestamp.timeIntervalSince(event.timestamp)) <= Self.twinTolerance
            }
            if let twin {
                claimed.insert(twin)
                continue
            }
            totals.add(promptTokens: event.promptTokens, cachedTokens: event.cachedTokens)
        }
        return totals
    }

    private func parse(from start: Date, to end: Date) -> [Event] {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return [] }
        var events: [Event] = []
        // Legacy files repeat the same cumulative totals across consecutive
        // events that consumed nothing; those repeats are not new usage.
        var previousTotals: [String: [Int]] = [:]
        var previousThread = ""

        for line in data.split(separator: 0x0A) {
            let isSessionRecord = line.range(of: Self.sessionMarker) != nil
            guard isSessionRecord || line.range(of: Self.tokenCountMarker) != nil else { continue }
            guard
                let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                let payload = object["payload"] as? [String: Any],
                let timestamp = (object["timestamp"] as? String).flatMap(Self.parseTimestamp),
                timestamp >= start, timestamp < end
            else {
                continue
            }

            if isSessionRecord {
                guard let usage = payload["usage"] as? [String: Any] else { continue }
                previousThread = (payload["thread_id"] as? String) ?? previousThread
                events.append(
                    Event(
                        isSessionRecord: true,
                        timestamp: timestamp,
                        promptTokens: int(usage["input_tokens"]),
                        cachedTokens: int(usage["cached_input_tokens"])
                    )
                )
                continue
            }

            guard (payload["type"] as? String) == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let last = info["last_token_usage"] as? [String: Any] else {
                continue
            }
            let total = info["total_token_usage"] as? [String: Any]
            let thread = (payload["thread_id"] as? String) ?? previousThread
            let signature = [
                int(total?["input_tokens"]),
                int(total?["cached_input_tokens"]),
                int(total?["output_tokens"])
            ]
            if let previous = previousTotals[thread], previous == signature { continue }
            previousTotals[thread] = signature

            events.append(
                Event(
                    isSessionRecord: false,
                    timestamp: timestamp,
                    // Codex bills `input_tokens` as the whole prompt:
                    // `total_tokens` equals `input_tokens + output_tokens`, so the
                    // cached part is already included in `input_tokens`.
                    promptTokens: int(last["input_tokens"]),
                    cachedTokens: int(last["cached_input_tokens"])
                )
            )
        }
        return events
    }

    private func int(_ value: Any?) -> Int {
        if let number = value as? NSNumber { return number.intValue }
        if let number = value as? Int { return number }
        return 0
    }

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let plainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func parseTimestamp(_ text: String) -> Date? {
        fractionalFormatter.date(from: text) ?? plainFormatter.date(from: text)
    }
}
