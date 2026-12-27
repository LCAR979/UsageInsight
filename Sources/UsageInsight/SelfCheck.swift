import Foundation
import SQLite3

enum SelfCheckError: LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): return message
        }
    }
}

enum SelfCheck {
    static func run() throws {
        try checkResponseDecoding()
        try checkFormatting()
        try checkAnnouncementLogic()
        try checkCacheHitRate()
        try checkSessionContext()
        try checkAgentActivity()
        print("All UsageInsight self-checks passed.")
    }

    private static func checkAgentActivity() throws {
        func events(_ types: String...) -> Data {
            Data(types.map { "{\"type\":\"event_msg\",\"payload\":{\"type\":\"\($0)\"}}" }.joined(separator: "\n").utf8)
        }
        try require(ChatAgent.activity(events("task_started", "task_complete")) == .done, "Completed agent still active")
        try require(ChatAgent.activity(events("task_complete", "task_started")) == .working, "Follow-up ignored")
        try require(ChatAgent.activity(events("item_completed", "turn_aborted")) == .stopped, "Abort ignored")
        try require(ChatAgent.activity(Data()) == .unknown, "No evidence of agent activity")

        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let child = UUID().uuidString, nested = UUID().uuidString
        let active = home.appendingPathComponent("agent.jsonl")
        let completed = home.appendingPathComponent("nested.jsonl")
        try events("task_started").write(to: active)
        try events("task_complete").write(to: completed)
        var fixture: OpaquePointer?
        defer { sqlite3_close(fixture) }
        let sql = """
            CREATE TABLE threads (id TEXT, agent_nickname TEXT, agent_role TEXT, rollout_path TEXT, created_at INT);
            CREATE TABLE thread_spawn_edges(parent_thread_id TEXT, child_thread_id TEXT, status TEXT);
            INSERT INTO threads VALUES ('\(child)','Review','','\(active.path)',1), ('\(nested)','Tests','','\(completed.path)',2);
            INSERT INTO thread_spawn_edges VALUES ('root','\(child)','open'), ('\(child)','\(nested)','open');
            """
        guard sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &fixture) == SQLITE_OK,
              sqlite3_exec(fixture, sql, nil, nil, nil) == SQLITE_OK,
              let db = ChatIndex(home: home) else { throw SelfCheckError.failed("Agent fixture unavailable") }
        let list = db.agents(for: "root", previous: [])
        try require(list.map(\.state) == [.done, .working], "Nested status did not follow rollout events")
        try require(db.agents(for: "other", previous: list).isEmpty, "Unrelated chat inherited agents")
        let idle = db.agents(for: "root", previous: list, now: Date().addingTimeInterval(130))
        try require(idle.map(\.state) == [.done, .quiet], "Quiet agent still shown working")
        try events("task_complete").write(to: active)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(140)], ofItemAtPath: active.path)
        try require(db.agents(for: "root", previous: idle).allSatisfy { $0.state == .done }, "Completion missed")

    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw SelfCheckError.failed(message) }
    }

    private static func checkResponseDecoding() throws {
        let json = """
        {
          "id": 3,
          "result": {
            "rateLimits": {
              "limitId": "codex",
              "limitName": null,
              "planType": "plus",
              "primary": {
                "usedPercent": 34,
                "windowDurationMins": 10080,
                "resetsAt": 1786087835
              },
              "secondary": null,
              "rateLimitReachedType": null
            },
            "rateLimitsByLimitId": {},
            "rateLimitResetCredits": {
              "availableCount": 2,
              "credits": []
            }
          }
        }
        """

        let envelope = try JSONDecoder().decode(RateLimitsEnvelope.self, from: Data(json.utf8))
        try require(envelope.id == 3, "JSON-RPC response ID was not decoded")
        try require(envelope.result?.preferredBucket?.limitId == "codex", "Codex rate-limit bucket was not selected")
        try require(envelope.result?.preferredBucket?.primary?.usedPercent == 34, "Usage percentage was not decoded")
        try require(envelope.result?.preferredBucket?.primary?.windowDurationMins == 10_080, "Window duration was not decoded")
        try require(envelope.result?.rateLimitResetCredits?.availableCount == 2, "Reset credit count was not decoded")
    }

    private static func checkFormatting() throws {
        try require(UsagePresentation.windowLabel(minutes: 10_080) == "7d", "Weekly window label is incorrect")
        try require(UsagePresentation.windowLabel(minutes: 300) == "5h", "Five-hour window label is incorrect")
        try require(UsagePresentation.percentage(12.5) == "12.5%", "Percentage formatting is incorrect")
        try require(UsagePresentation.remainingPercentage(for: 34) == "66%", "Remaining percentage is incorrect")

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let reset = now.addingTimeInterval((2 * 24 * 60 * 60) + (6 * 60 * 60))
        let window = RateLimitWindow(
            usedPercent: 32,
            windowDurationMins: 10_080,
            resetsAt: reset.timeIntervalSince1970
        )
        let countdownTitle = UsagePresentation.menuBarTitle(
            for: window,
            mode: .countdown,
            now: now,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let dateTitle = UsagePresentation.menuBarTitle(
            for: window,
            mode: .date,
            now: now,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )

        try require(countdownTitle == "68% · 2d 6h", "Countdown title is incorrect")
        try require(dateTitle.hasPrefix("68% · "), "Date title is incorrect")
        try require(dateTitle != countdownTitle, "Click modes should produce different titles")

        // Two-quota menu-bar title (5h window + 7d weekly window).
        let fiveHour = RateLimitWindow(usedPercent: 11, windowDurationMins: 300, resetsAt: now.addingTimeInterval(4 * 3600).timeIntervalSince1970)
        let weekly = RateLimitWindow(usedPercent: 2, windowDurationMins: 10_080, resetsAt: reset.timeIntervalSince1970)
        let dualCountdown = UsagePresentation.menuBarTitle(
            windows: [fiveHour, weekly],
            mode: .countdown,
            now: now,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let dualDate = UsagePresentation.menuBarTitle(
            windows: [fiveHour, weekly],
            mode: .date,
            resetWindow: weekly,
            now: now,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        try require(dualCountdown == "89 | 98 · 4h", "Dual-window countdown title is incorrect: \(dualCountdown)")
        try require(dualDate.contains("89 | 98"), "Dual-window date title missing both numbers: \(dualDate)")
        try require(UsagePresentation.menuBarNumber(for: fiveHour) == "89", "Menu-bar number rendering is incorrect")
        try require(dualDate.hasSuffix(UsagePresentation.absoluteReset(reset, locale: Locale(identifier: "en_US_POSIX"), timeZone: TimeZone(secondsFromGMT: 0)!)), "Dual-window reset target was not honored: \(dualDate)")
        try require(UsagePresentation.menuBarTitle(windows: [fiveHour], mode: .countdown, now: now) != dualCountdown, "Two-window title should differ from single-window title")
        try require(dualCountdown.contains(" | "), "Dual-window title should separate numbers with a pipe")

        // Exact number ranges: a trailing "10" must not be located inside a
        // leading "100" (regression for the miscolored-last-digit bug).
        let full = RateLimitWindow(usedPercent: 0, windowDurationMins: 300, resetsAt: now.addingTimeInterval(4 * 3600).timeIntervalSince1970)
        let nearlyUsed = RateLimitWindow(usedPercent: 90, windowDurationMins: 10_080, resetsAt: reset.timeIntervalSince1970)
        let prefixParts = UsagePresentation.menuBarTitleParts(
            windows: [full, nearlyUsed],
            mode: .countdown,
            now: now,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        try require(prefixParts.title == "100 | 10 · 4h", "Prefix-number title is incorrect: \(prefixParts.title)")
        try require(prefixParts.numberRanges.count == 2, "Expected exactly two number ranges")
        if prefixParts.numberRanges.count == 2 {
            try require(prefixParts.numberRanges[0] == NSRange(location: 0, length: 3), "First range must cover exactly '100': \(prefixParts.numberRanges[0])")
            try require(prefixParts.numberRanges[1] == NSRange(location: 6, length: 2), "Second range must cover exactly '10', not '10' inside '100': \(prefixParts.numberRanges[1])")
        }
        // Date mode: number ranges must never bleed into the reset date/time
        // (the date is locale-formatted and full of digits, e.g. "Aug 30 14:00").
        let dateParts = UsagePresentation.menuBarTitleParts(
            windows: [full, nearlyUsed],
            mode: .date,
            now: now,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let separator = (dateParts.title as NSString).range(of: " · ")
        try require(separator.location != NSNotFound, "Date-mode title missing ' · ' separator: \(dateParts.title)")
        for range in dateParts.numberRanges {
            try require(range.location + range.length <= separator.location,
                        "Number range bleeds into reset date/time: \(range) in \(dateParts.title)")
        }

        let singleParts = UsagePresentation.menuBarTitleParts(
            windows: [fiveHour],
            mode: .countdown,
            now: now,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        try require(singleParts.numberRanges == [NSRange(location: 0, length: 2)], "Single-window range should be the leading number: \(singleParts.numberRanges)")

        // Decimal carry: rounding can gain a digit (9.5 → "10"), but the range
        // must cover only the digits actually rendered ("9.5%"), never the dot.
        let carryUp = RateLimitWindow(usedPercent: 90.5, windowDurationMins: 300, resetsAt: now.addingTimeInterval(4 * 3600).timeIntervalSince1970)
        let carryParts = UsagePresentation.menuBarTitleParts(
            windows: [carryUp],
            mode: .countdown,
            now: now,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        try require(carryParts.title.hasPrefix("9.5%"), "Decimal-carry title should render the fractional percentage: \(carryParts.title)")
        try require(carryParts.numberRanges == [NSRange(location: 0, length: 1)], "Decimal-carry range must cover only '9', not '9.': \(carryParts.numberRanges)")
        let carryUpWide = RateLimitWindow(usedPercent: 0.5, windowDurationMins: 300, resetsAt: now.addingTimeInterval(4 * 3600).timeIntervalSince1970)
        let carryWideParts = UsagePresentation.menuBarTitleParts(
            windows: [carryUpWide],
            mode: .countdown,
            now: now,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        try require(carryWideParts.title.hasPrefix("99.5%"), "Wide decimal-carry title is incorrect: \(carryWideParts.title)")
        try require(carryWideParts.numberRanges == [NSRange(location: 0, length: 2)], "Wide decimal-carry range must cover only '99', not '99.': \(carryWideParts.numberRanges)")

    }

    private static func checkAnnouncementLogic() throws {
        // Keyword classification.
        try require(
            ResetAnnouncementMonitor.isResetRelated("Usage limits have been reset for all paid ChatGPT Work and Codex users."),
            "Completed-reset post was not detected"
        )
        try require(
            ResetAnnouncementMonitor.isResetRelated("We are giving all Codex users a usage reset on the house."),
            "On-the-house reset post was not detected"
        )
        try require(
            !ResetAnnouncementMonitor.isResetRelated("Enjoying the weekend sun at the beach."),
            "Unrelated post was flagged as a reset"
        )
        try require(
            !ResetAnnouncementMonitor.isResetRelated("New model shipped with 20% efficiency gains."),
            "Release post was flagged as a reset"
        )

        // Date extraction from announcement text.
        let parsed = ResetAnnouncementMonitor.dates(in: "usage resets at Aug 11 2026 5pm")
        try require(!parsed.isEmpty, "No date parsed from announcement text")
        if let first = parsed.first {
            let components = Calendar.current.dateComponents([.year, .month, .day], from: first)
            try require(
                components.year == 2026 && components.month == 8 && components.day == 11,
                "Parsed date components are incorrect: \(first)"
            )
        }

        // Early-reset level assessment.
        let now = Date()
        let theoretical = now.addingTimeInterval(48 * 3600)
        let post = AnnouncementPost(
            source: "test",
            authorName: "Tibo",
            handle: "thsottiaux",
            text: "usage reset on the house",
            url: "https://x.com/thsottiaux/status/1",
            publishedAt: now.addingTimeInterval(-3600),
            signalStrength: 90,
            effectiveResetAt: now.addingTimeInterval(2 * 3600)
        )
        try require(
            ResetAnnouncementMonitor.assessLevel(
                posts: [post],
                theoreticalResetAt: theoretical,
                windowDurationMins: 7 * 24 * 60
            ) == .early,
            "Early reset was not flagged"
        )

        let onSchedule = AnnouncementPost(
            source: "test",
            authorName: "Tibo",
            handle: "thsottiaux",
            text: "usage reset",
            url: "https://x.com/thsottiaux/status/2",
            publishedAt: now.addingTimeInterval(-3600),
            signalStrength: 90,
            effectiveResetAt: now.addingTimeInterval(50 * 3600)
        )
        try require(
            ResetAnnouncementMonitor.assessLevel(
                posts: [onSchedule],
                theoreticalResetAt: theoretical,
                windowDurationMins: 7 * 24 * 60
            ) == .info,
            "On-schedule announcement was flagged as early"
        )

        try require(
            ResetAnnouncementMonitor.assessLevel(
                posts: [],
                theoreticalResetAt: theoretical,
                windowDurationMins: nil
            ) == .none,
            "Empty announcements produced a level other than none"
        )

        let stale = AnnouncementPost(
            source: "test",
            authorName: "Tibo",
            handle: "thsottiaux",
            text: "usage reset",
            url: "https://x.com/thsottiaux/status/3",
            publishedAt: now.addingTimeInterval(-200 * 3600),
            signalStrength: 90,
            effectiveResetAt: nil
        )
        try require(
            ResetAnnouncementMonitor.assessLevel(
                posts: [stale],
                theoreticalResetAt: theoretical,
                windowDurationMins: 7 * 24 * 60
            ) == .none,
            "Stale announcement was flagged"
        )
    }

    /// The cache reader has to cope with both rollout shapes Codex has written,
    /// with records that spill past midnight into the previous day's directory,
    /// and with repeated legacy totals that must not be counted twice.
    private static func checkCacheHitRate() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("usageinsight-cache-selfcheck-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }

        func write(_ lines: [String], to relativePath: String) throws {
            let url = root.appendingPathComponent(relativePath)
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try lines.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
        }

        func sessionRecord(_ timestamp: String, input: Int, cached: Int) -> String {
            """
            {"timestamp":"\(timestamp)","type":"token_usage_record","payload":{"thread_id":"t1","usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),"cache_write_input_tokens":0,"output_tokens":5,"reasoning_output_tokens":0,"total_tokens":\(input + 5)}}}
            """
        }

        func legacyRecord(_ timestamp: String, lastInput: Int, lastCached: Int, totalInput: Int, totalCached: Int) -> String {
            """
            {"timestamp":"\(timestamp)","type":"event_msg","payload":{"type":"token_count","thread_id":"t2","info":{"total_token_usage":{"input_tokens":\(totalInput),"cached_input_tokens":\(totalCached),"output_tokens":5},"last_token_usage":{"input_tokens":\(lastInput),"cached_input_tokens":\(lastCached),"cache_write_input_tokens":0,"output_tokens":5,"total_tokens":\(lastInput + 5)}}}}
            """
        }

        // A durable record and its UI twin: counted once. Plus a legacy-only
        // event that has no twin, and an out-of-window record that is ignored.
        try write(
            [
                sessionRecord("2026-03-05T03:00:00.000Z", input: 1000, cached: 900),
                legacyRecord("2026-03-05T03:00:00.400Z", lastInput: 1000, lastCached: 900, totalInput: 1000, totalCached: 900),
                legacyRecord("2026-03-05T03:30:00.000Z", lastInput: 300, lastCached: 150, totalInput: 1300, totalCached: 1050),
                sessionRecord("2026-03-05T13:00:00.000Z", input: 1000, cached: 0)
            ],
            to: "sessions/2026/03/05/rollout-2026-03-05T03-00-00-test.jsonl"
        )
        // Legacy-only file: the repeated cumulative total consumed nothing, so the
        // second event must be skipped while the third one counts.
        try write(
            [
                legacyRecord("2026-03-05T04:00:00.000Z", lastInput: 200, lastCached: 100, totalInput: 200, totalCached: 100),
                legacyRecord("2026-03-05T04:00:10.000Z", lastInput: 200, lastCached: 100, totalInput: 200, totalCached: 100),
                legacyRecord("2026-03-05T05:00:00.000Z", lastInput: 200, lastCached: 100, totalInput: 400, totalCached: 200)
            ],
            to: "sessions/2026/03/05/rollout-2026-03-05T04-00-00-test.jsonl"
        )
        // A session that started before midnight keeps writing to the previous
        // day's directory; its in-window record still belongs to this window.
        try write(
            [sessionRecord("2026-03-05T01:00:00.000Z", input: 400, cached: 300)],
            to: "sessions/2026/03/04/rollout-2026-03-04T23-30-00-test.jsonl"
        )
        try write([], to: "archived_sessions/empty.jsonl")

        let timeZone = TimeZone(identifier: "UTC") ?? .current
        let start = try requireDate("2026-03-05T00:00:00Z")
        let end = try requireDate("2026-03-05T12:00:00Z")
        let reader = CacheHitRateReader(codexHome: root)
        func read(_ until: Date) -> CacheHitRate {
            reader.rate(from: start, to: until, timeZone: timeZone)
        }
        let rate = read(end)

        try require(rate.promptTokens == 2100, "Cache prompt tokens were \(rate.promptTokens), expected 2100")
        try require(rate.cachedTokens == 1550, "Cache read tokens were \(rate.cachedTokens), expected 1550")
        guard let percent = rate.percent else {
            throw SelfCheckError.failed("Cache hit rate was not computed")
        }
        try require(abs(percent - 73.809) < 0.01, "Cache hit rate was \(percent), expected 73.8")
        try require(UsagePresentation.cacheRateBadge(percent) == "CH73.8%", "Cache badge was \(UsagePresentation.cacheRateBadge(percent)), expected CH73.8%")

        let path = "archived_sessions/append.jsonl"
        let file = root.appendingPathComponent(path)
        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }
        let record = sessionRecord("2026-03-05T06:00:00Z", input: 70, cached: 30)
        let twin = legacyRecord("2026-03-05T06:00:01Z", lastInput: 70, lastCached: 30, totalInput: 70, totalCached: 30)
        try write([String(repeating: "x", count: 2_000_000), twin], to: path)
        let added = CacheHitRate(promptTokens: 2170, cachedTokens: 1580)
        try require(read(end) == added, "Lost record after oversized line")
        try append(String(record.prefix(30)))
        try require(read(end) == added, "Counted partial record")
        try append(String(record.dropFirst(30)) + "\n" + twin + "\n" + record)
        try require(read(end) == CacheHitRate(promptTokens: 2240, cachedTokens: 1610), "Split twins or unterminated line miscounted")
        try append("\n")
        try require(read(end).promptTokens == 2240, "Final line counted twice")
        try write([record], to: path)
        try require(read(end) == added, "Replaced file retained old totals")
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.close()
        try require(read(end) == rate, "Truncated file retained old totals")
        try append(String(repeating: "x", count: 1_100_000))
        try require(read(end) == rate, "Oversized partial line changed totals")
        try append(record + "\n" + record + "\n")
        try require(read(end) == added, "Parsed a suffix of an oversized line")
        try fileManager.removeItem(at: file)
        try require(read(end) == rate, "Deleted file retained totals")
        try require(read(end.addingTimeInterval(7200)).promptTokens == 3100, "Future record never became visible")
        try require(read(end) == rate, "Earlier window retained future records")

        // Same-day rollouts that recorded nothing must not report a rate.
        let emptyStart = try requireDate("2026-03-06T00:00:00Z")
        let emptyEnd = try requireDate("2026-03-06T12:00:00Z")
        let empty = reader
            .rate(from: emptyStart, to: emptyEnd, timeZone: timeZone)
        try require(empty.percent == nil, "Empty window reported a cache hit rate")
        try require(CacheHitRate().percent == nil, "Empty totals reported a cache hit rate")
        try require(UsagePresentation.cacheRatePercentage(-3) == "0.0%", "Cache percentage did not clamp low values")
        try require(UsagePresentation.cacheRatePercentage(140) == "100.0%", "Cache percentage did not clamp high values")
        try require(UsagePresentation.cacheRatePercentage(97) == "97.0%", "Cache percentage is not showing one decimal")
        try require(UsagePresentation.cacheRateBadge(97.89) == "CH97.9%", "Cache badge does not round to one decimal")
    }

    /// The context reader must take both numbers from the newest `token_count`
    /// event, use the session's effective window rather than the model catalog's,
    /// and follow navigation even for idle chats.
    private static func checkSessionContext() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("usageinsight-context-selfcheck-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }

        func tokenCountLine(_ input: Int, window: Int) -> String {
            """
            {"timestamp":"2026-09-14T02:13:43.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(input)},"last_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(input - 800)},"model_context_window":\(window)}}}
            """
        }

        var calendar = Calendar(identifier: .gregorian)
        let timeZone = TimeZone(identifier: "UTC") ?? .current
        calendar.timeZone = timeZone
        let now = Date()

        func write(_ lines: [String], dayOffset: Int, name: String, modified: Date) throws -> URL {
            let day = calendar.date(byAdding: .day, value: -dayOffset, to: now) ?? now
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            let directory = root
                .appendingPathComponent("sessions", isDirectory: true)
                .appendingPathComponent(String(format: "%04d", parts.year ?? 0), isDirectory: true)
                .appendingPathComponent(String(format: "%02d", parts.month ?? 0), isDirectory: true)
                .appendingPathComponent(String(format: "%02d", parts.day ?? 0), isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(name)
            try lines.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url
        }

        // Older record first: the reader must return the newest one. The leading
        // fragment imitates a file whose start was cut off by the tail read.
        let newer = try write(
            [
                "{\"timestamp\":\"2026-09-14T02:00:00.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",",
                tokenCountLine(100_000, window: 258_400),
                tokenCountLine(218_423, window: 258_400)
            ],
            dayOffset: 0,
            name: "rollout-today.jsonl",
            modified: now
        )
        let older = try write(
            [tokenCountLine(50_760, window: 258_400)],
            dayOffset: 1,
            name: "rollout-yesterday.jsonl",
            modified: now.addingTimeInterval(-120)
        )

        let context = SessionContextReader().read(newer)
        guard let context else {
            throw SelfCheckError.failed("Active session context was not read")
        }
        try require(context.promptTokens == 218_423, "Context prompt tokens were \(context.promptTokens), expected the newest record 218423")
        try require(context.contextWindow == 258_400, "Context window was \(context.contextWindow), expected 258400")
        guard let percent = context.percent else {
            throw SelfCheckError.failed("Context percentage was not computed")
        }
        try require(abs(percent - 84.529) < 0.01, "Context percentage was \(percent), expected 84.5")
        try require(context.reachedWarningThreshold(), "84.5% did not reach the warning threshold")
        try require(UsagePresentation.contextBadge(percent) == "CXT84.5%", "Context badge was \(UsagePresentation.contextBadge(percent))")
        try require(
            UsagePresentation.contextDetail(promptTokens: 218_423, contextWindow: 258_400) == "218k / 258k",
            "Context detail was \(UsagePresentation.contextDetail(promptTokens: 218_423, contextWindow: 258_400))"
        )

        let log = root.appendingPathComponent("desktop.log")
        let first = UUID().uuidString, second = UUID().uuidString
        let files = [first: newer, second: older]
        var route = DesktopRoute()
        var logText = ""
        func select(_ path: String, complete: Bool = true) throws -> Int? {
            logText += "2026-12-19T00:00:00Z received browser sidebar owner sync conversationId=irrelevant ownerRoutePath=\(path) windowId=1"
            if complete { logText += "\n" }
            try logText.write(to: log, atomically: true, encoding: .utf8)
            route.consume(log)
            return route.selected.flatMap { files[$0] }.flatMap { SessionContextReader().read($0) }?.promptTokens
        }
        try fileManager.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: older.path)
        let idle = try select("/local/\(second)")
        try require(idle == 50_760, "Selected idle chat lost to newer background file")
        let partial = try select("/local/\(first)", complete: false)
        try require(partial == idle, "Incomplete route changed selection")
        logText += "\n"
        try logText.write(to: log, atomically: true, encoding: .utf8)
        route.consume(log)
        try require(route.selected == first, "Did not switch back")
        let unknown = try select("/settings")
        try require(unknown == nil && route.selected == nil, "Non-chat route retained context")

        try require(SessionContext().percent == nil, "Empty context reported a percentage")
        try require(UsagePresentation.contextBadge(140) == "CXT100.0%", "Context badge did not clamp high values")
        try require(UsagePresentation.contextPercentage(-3) == "0.0%", "Context percentage did not clamp low values")
        try require(!SessionContext(promptTokens: 193_000, contextWindow: 258_400).reachedWarningThreshold(), "74.7% reached the warning threshold")
        try require(SessionContext(promptTokens: 193_800, contextWindow: 258_400).reachedWarningThreshold(), "75.0% did not reach the warning threshold")
        try require(UsagePresentation.tokenCount(950) == "950", "Small token counts are formatted incorrectly")
        try require(UsagePresentation.tokenCount(1_500_000) == "1.50M", "Large token counts are formatted incorrectly")
    }

    private static func requireDate(_ text: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: text) else {
            throw SelfCheckError.failed("Could not parse test date \(text)")
        }
        return date
    }
}
