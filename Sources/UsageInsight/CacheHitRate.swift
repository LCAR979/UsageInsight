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

/// Keep file cursors across refreshes and serialize scans off the main actor.
actor CacheMonitor {
    private let reader = CacheHitRateReader()

    func today() -> CacheHitRate { reader.today() }
}

/// Best-effort reader for `CacheHitRate`. Every failure mode (missing home,
/// unreadable file, unexpected record shape) is skipped rather than thrown, so a
/// change in Codex's rollout format can never break the usage display.
final class CacheHitRateReader {
    private var files: [URL: RolloutFile] = [:]
    private var window: Range<Date>?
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

        if window?.lowerBound != start || (window?.upperBound ?? end) > end {
            files.removeAll()
        }
        window = start..<end
        var current: [URL: RolloutFile] = [:]
        var totals = CacheHitRate()
        func include(_ file: URL) {
            let rollout = files[file] ?? RolloutFile()
            if let rate = rollout.refresh(file, from: start, to: end) {
                totals.merge(rate)
                current[file] = rollout
            }
        }

        // A session started before midnight keeps writing to the previous day's
        // directory, so start the walk one day early and filter on the parsed
        // record timestamps. Directories use local dates while the record
        // timestamps are UTC, which is what makes the extra day necessary.
        var day = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -1, to: start) ?? start)
        let lastDay = calendar.startOfDay(for: end)
        while day <= lastDay {
            let directory = sessionDirectory(forDay: day, calendar: calendar)
            for file in jsonlFiles(in: directory, modifiedAfter: start) {
                include(file)
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }

        // Archived sessions live in one flat directory; only files touched inside
        // the window can hold records from it.
        let archiveRoot = codexHome.appendingPathComponent("archived_sessions", isDirectory: true)
        for file in jsonlFiles(in: archiveRoot, modifiedAfter: start) {
            include(file)
        }

        files = current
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
private final class RolloutFile {
    static let sessionMarker = Data("\"token_usage_record\"".utf8)
    static let tokenCountMarker = Data("\"token_count\"".utf8)

    /// Twins are written back to back; anything further apart is a real repeat.
    static let twinTolerance: TimeInterval = 5

    private var inode: UInt64?
    private var modified: Date?
    private var size: UInt64 = 0
    private var offset: UInt64 = 0
    private var skippingLine = false
    private var nextTimestamp = Date.distantFuture
    private var events: [Event] = []
    private var previousTotals: [String: [Int]] = [:]
    private var previousThread = ""
    private var cached = CacheHitRate()

    private struct Event {
        let isSessionRecord: Bool
        let timestamp: Date
        let promptTokens: Int
        let cachedTokens: Int
    }

    func refresh(_ url: URL, from start: Date, to end: Date) -> CacheHitRate? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let id = attributes[.systemFileNumber] as? UInt64,
              let length = attributes[.size] as? UInt64,
              let date = attributes[.modificationDate] as? Date else { return nil }

        if inode != id || length < size || (length == size && date != modified) || nextTimestamp < end {
            offset = 0
            skippingLine = false
            cached = CacheHitRate()
            events.removeAll()
            previousTotals.removeAll()
            previousThread = ""
            nextTimestamp = .distantFuture
        } else if length == size {
            return cached
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let originalCount = events.count
        do {
            try handle.seek(toOffset: offset)
            try scan(handle, through: length, from: start, to: end)
        } catch {
            return nil // Reader drops this cursor, so a failed read cannot commit partial totals.
        }
        inode = id
        size = length
        modified = date
        if events.count != originalCount { cached = summarize() }
        return cached
    }

    private func summarize() -> CacheHitRate {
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

    // Read only the snapshot length. A concurrent append belongs to the next refresh.
    // Usage records are small. Discard oversized lines (e.g. inline image payloads)
    // through their newline without buffering the rest of the attachment.
    private func scan(_ handle: FileHandle, through length: UInt64, from start: Date, to end: Date) throws {
        let limit = 1024 * 1024
        var line = Data()
        var position = offset
        while position < length {
            let count = Int(min(256 * 1024, length - position))
            // FileHandle also autoreleases the read buffer. Drain it inside each iteration.
            try autoreleasepool {
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else {
                    throw CocoaError(.fileReadUnknown)
                }
                chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                    guard let base = bytes.baseAddress else { return }
                    var index = 0
                    while index < bytes.count {
                        let newline = memchr(base + index, 10, bytes.count - index)
                        let stop = newline.map { base.distance(to: $0) } ?? bytes.count
                        if line.count + stop - index > limit { skippingLine = true }
                        if !skippingLine { line.append(chunk[index..<stop]) }
                        if newline != nil {
                            if !skippingLine { consume(line, from: start, to: end) }
                            line.removeAll(keepingCapacity: true)
                            skippingLine = false
                            offset = position + UInt64(stop + 1)
                        }
                        index = stop + 1
                    }
                }
                position += UInt64(chunk.count)
            }
        }
        // A valid final line without LF counts immediately. Revisit incomplete
        // JSON on append, but never count a complete record twice.
        if skippingLine {
            offset = length
        } else if !line.isEmpty {
            let before = events.count
            consume(line, from: start, to: end)
            if events.count > before { offset = length }
        }
    }

    private func consume(_ line: Data, from start: Date, to end: Date) {
        let isSessionRecord = line.range(of: Self.sessionMarker) != nil
        guard isSessionRecord || line.range(of: Self.tokenCountMarker) != nil else { return }
        guard
            let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let payload = object["payload"] as? [String: Any],
            let timestamp = (object["timestamp"] as? String).flatMap(Self.parseTimestamp),
            timestamp >= start
        else {
            return
        }

        guard timestamp < end else {
            nextTimestamp = min(nextTimestamp, timestamp)
            return
        }
        if isSessionRecord {
            guard let usage = payload["usage"] as? [String: Any] else { return }
            previousThread = (payload["thread_id"] as? String) ?? previousThread
            events.append(
                Event(
                    isSessionRecord: true,
                    timestamp: timestamp,
                    promptTokens: int(usage["input_tokens"]),
                    cachedTokens: int(usage["cached_input_tokens"])
                )
            )
            return
        }

        guard (payload["type"] as? String) == "token_count",
              let info = payload["info"] as? [String: Any],
              let last = info["last_token_usage"] as? [String: Any] else {
            return
        }
        let total = info["total_token_usage"] as? [String: Any]
        let thread = (payload["thread_id"] as? String) ?? previousThread
        let signature = [
            int(total?["input_tokens"]),
            int(total?["cached_input_tokens"]),
            int(total?["output_tokens"])
        ]
        if let previous = previousTotals[thread], previous == signature { return }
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
