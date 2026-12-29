import AppKit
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

        func menu(_ states: [ChatAgent.State]) -> String? {
            UsagePresentation.agentMenuTitle(states.map {
                ChatAgent(id: UUID().uuidString, name: "Test", state: $0, updated: nil)
            })
        }
        try require(menu([]) == nil, "Empty agent menu")
        try require(menu([.done]) == nil, "Completed agent left the menu visible")
        try require(menu([.stopped, .failed, .done]) == nil, "All agents finished")
        try require(menu([.done, .working]) == "Agents (1/2 working)", "Missing active agent or incorrect count")
        try require(menu([.done, .quiet]) != nil, "Quiet agent hidden")
        try require(menu([.unknown]) != nil, "Unknown agent hidden")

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
        let details = UsagePresentation.resetDetails(for: window, now: now)
        try require(details.map { $0.1 } == [UsagePresentation.absoluteReset(reset), "2d 6h"], "Expected reset date and countdown together")
        try require(UsagePresentation.countdown(to: now, now: now) == "now", "Expired countdown")
        try require(UsagePresentation.countdown(to: now.addingTimeInterval(3900), now: now) == "1h 5m", "Short countdown")
        try require(UsagePresentation.contextColor(74) == .systemBlue, "Normal context color")
        try require(UsagePresentation.quotaColor(20) == .systemOrange, "Low quota color")

        let font = NSFont.menuFont(ofSize: 0)
        let longName = UsagePresentation.agentMenuName(String(repeating: "测试", count: 30), font: font)
        try require(longName.hasSuffix("…") && longName.size(withAttributes: [.font: font]).width <= 134,
                    "Long agent name exceeds the menu budget")
        try require(UsagePresentation.agentMenuName("Agent\nOne", font: font) == "Agent One", "Agent name spans multiple lines")

        let short = RateLimitWindow(usedPercent: 90.5, windowDurationMins: 300, resetsAt: nil)
        try require(UsagePresentation.resetDetails(for: short).isEmpty, "Unexpected reset with missing date")
        func title(_ tokens: Int?, windows: [RateLimitWindow]) -> NSAttributedString {
            let context = tokens.map { SessionContext(promptTokens: $0, contextWindow: 1000) }
            return UsagePresentation.menuBarTitle(windows: windows, context: context)
        }
        func color(_ text: NSAttributedString, _ offset: Int) -> NSColor? {
            text.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor
        }
        try require(title(nil, windows: [window]).string == "68%", "Expected only weekly remaining quota")
        try require(title(749, windows: [window]).string == "68%", "Context appeared below 75%")
        let stale = UsagePresentation.menuBarTitle(windows: [window], context: nil, stale: true)
        try require(stale.string == "68%" && color(stale, 0) == .systemGray, "Stale quota should keep the value in gray")
        let midnight = Date(timeIntervalSince1970: 16 * 3600 + 5 * 60)
        func alertTitle(_ secondsLeft: Double) -> String {
            UsagePresentation.menuBarTitle(
                windows: [window], context: nil, earlyReset: .scheduled(midnight),
                now: midnight.addingTimeInterval(-secondsLeft)
            ).string
        }
        try require(alertTitle(86401) == "68% \u{fffc}", "Distant reset should show only the hourglass")
        try require(alertTitle(86400) == "68% \u{fffc}00:05", "24-hour boundary should show UTC+8")
        try require(alertTitle(600) == alertTitle(60), "Clock must stay fixed across midnight")
        try require(alertTitle(0) == "68%" && alertTitle(-1) == "68%", "Expired reset should disappear")
        let undated = UsagePresentation.menuBarTitle(windows: [window], context: nil, earlyReset: .undated)
        try require(undated.string == "68% \u{fffc}", "Undated announcement should show only the hourglass")
        let warning = title(750, windows: [window])
        try require(warning.string == "75% 68%", "Expected context before quota")
        try require(color(warning, 0) == .systemOrange && color(warning, 4) == .systemGreen, "Wrong warning or quota color")
        let critical = title(850, windows: [short, window])
        try require(critical.string == "85% 10% 68%", "Incorrect window order")
        try require(color(critical, 0) == .systemRed && color(critical, 4) == .systemRed && color(critical, 8) == .systemGreen, "Incorrect critical or window colors")
        try require(title(1001, windows: [window]).string == "100% 68%", "Context overflow")
        try require(title(200, windows: [short, window]).string == "10% 68%", "Context stayed visible after compaction")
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

        let posted = try requireDate("2026-08-29T20:43:53Z")
        for (text, iso) in [
            ("Reset lands at 6pm PST", "2026-08-30T02:00:00Z"),
            ("Landing 2:30pm PST", "2026-08-29T22:30:00Z"),
            ("Reset lands around 6 p.m. PT today", "2026-08-30T01:00:00Z"),
            ("Reset before 23:15 UTC", "2026-08-29T23:15:00Z"),
            ("Reset at Aug 31 2026 5pm PDT", "2026-09-01T00:00:00Z"),
            ("Reset lands in the next hour.", "2026-08-29T21:43:53Z"),
            ("Reset within the next two hours", "2026-08-29T22:43:53Z"),
            ("Reset in 15 minutes", "2026-08-29T20:58:53Z")
        ] {
            let expected = try requireDate(iso)
            let parsed = ResetAnnouncementMonitor.parseEffectiveResetDate(from: text, publishedAt: posted, now: posted)
            try require(parsed == expected, "Incorrect deadline for \(text): \(String(describing: parsed))")
            try require(ResetAnnouncementMonitor.parseEffectiveResetDate(
                from: text, publishedAt: posted, now: expected
            ) == nil, "Expired deadline rolled forward")
        }
        for text in ["Reset tomorrow by EOD", "Reset at 12pm PST", "Reset landed yesterday at 6pm PST",
                     "Reset complete. Outage from 2am to 4am PST", "Reset in the next hour or so",
                     "Reset at 3pm PT or 4pm PT", "Reset in a few hours", "Reset in minutes", "Reset Friday at 6pm PT", "Reset at 4pm"] {
            try require(ResetAnnouncementMonitor.parseEffectiveResetDate(
                from: text, publishedAt: posted, now: posted
            ) == nil, "Uncertain deadline: \(text)")
        }

        // Saturday evening in California is already Sunday in Beijing.
        let published = try requireDate("2026-12-27T01:21:52Z")
        let deadline = try requireDate("2026-12-28T00:00:00Z")
        let message = "Reset completed. Tomorrow there is another one. Lands by 4pm PST."
        for offset in [-3600.0, -1, 0, 3600] {
            let result = ResetAnnouncementMonitor.parseEffectiveResetDate(
                from: message, publishedAt: published, now: deadline.addingTimeInterval(offset)
            )
            try require(result == (offset < 0 ? deadline : nil), "Relative deadline drifted with polling time")
        }
        let summer = try requireDate("2026-07-02T18:00:00Z")
        let noon = try requireDate("2026-07-02T19:15:00Z")
        try require(ResetAnnouncementMonitor.parseEffectiveResetDate(
            from: "Reset by 12:15pm PDT today", publishedAt: summer, now: summer
        ) == noon, "Incorrect PDT noon")
        for ambiguous in ["Tomorrow there is another reset", "Reset tomorrow at 4pm", "Reset today or tomorrow by 4pm PST"] {
            try require(ResetAnnouncementMonitor.parseEffectiveResetDate(
                from: ambiguous, publishedAt: published, now: published
            ) == nil, "Ambiguous relative deadline should be hidden")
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

        func flagsEarly(_ candidate: AnnouncementPost, duration: Int? = 10080) -> Bool {
            ResetAnnouncementMonitor.assessLevel(posts: [candidate], theoreticalResetAt: theoretical,
                                                 windowDurationMins: duration, now: now) == .early
        }
        var mirror = post
        mirror.source = "bluesky mirror"
        mirror.authorName = "Tibo [UNOFFICIAL]"
        for handle in ResetAnnouncementMonitor.tiboMirrors {
            mirror.handle = handle
            let cached = try JSONDecoder().decode(AnnouncementPost.self, from: JSONEncoder().encode(mirror))
            try require(cached.displayAuthor == "Tibo" && cached == mirror, "Mirror attribution lost on cache read")
        }
        mirror.handle = "another.example"
        try require(mirror.displayAuthor == mirror.authorName, "Unrelated author renamed")
        var uncertain = post
        uncertain.effectiveResetAt = nil
        try require(!flagsEarly(uncertain), "Publication time cannot establish a reset")
        let eodPosted = try requireDate("2026-12-02T04:44:12Z")
        let eodExpiry = try requireDate("2026-12-03T08:00:00Z")
        func undatedAlert(_ text: String, at time: Date = eodPosted) -> Bool {
            var candidate = post
            candidate.text = text
            candidate.publishedAt = eodPosted
            candidate.effectiveResetAt = nil
            return ResetAnnouncementMonitor.assessLevel(
                posts: [candidate], theoreticalResetAt: eodPosted.addingTimeInterval(5 * 86400),
                windowDurationMins: 10080, now: time
            ) == .early
        }
        let eod = "All done. Tomorrow, we reset again. By EOD, no specific time."
        var notice = uncertain
        notice.text = eod
        notice.publishedAt = eodPosted
        let weekly = RateLimitWindow(usedPercent: 35, windowDurationMins: 10080,
                                     resetsAt: eodPosted.timeIntervalSince1970 + 5 * 86400)
        let hourly = RateLimitWindow(usedPercent: 20, windowDurationMins: 300,
                                     resetsAt: eodPosted.timeIntervalSince1970 + 7200)
        let dual = UsageSnapshot(bucket: RateLimitBucket(limitId: "codex", limitName: nil, planType: "test",
                                 primary: hourly, secondary: weekly, rateLimitReachedType: nil),
                                 availableResetCredits: nil, fetchedAt: eodPosted)
        let shortDetails = UsagePresentation.resetDetails(for: hourly, in: dual, announcement: notice, now: eodPosted)
        try require(shortDetails.map { $0.1 } == UsagePresentation.resetDetails(for: hourly, now: eodPosted).map { $0.1 },
                    "Weekly announcement replaced short window")
        func readings(at time: Date) -> [String] {
            UsagePresentation.resetDetails(for: weekly, in: dual, announcement: notice, now: time).map { $0.1 }
        }
        // Dec 2 PT spans Dec 2 16:00 through Dec 3 16:00 in UTC+8.
        let first = readings(at: eodPosted)
        let midnight = try requireDate("2026-12-02T16:00:00Z")
        let second = readings(at: midnight)
        try require(first.count == 2 && first[0].contains("2") && first[0].contains("3")
                    && first[1] == "≤28h", "Missing UTC+8 date range")
        try require(readings(at: midnight.addingTimeInterval(-1)) == [first[0], "≤17h"] && second[1] == "≤16h"
                    && !second[0].contains("Dec 2") && [second[0], "≤1h"] == readings(at: eodExpiry.addingTimeInterval(-1)),
                    "Local date range did not narrow at UTC+8 midnight")
        let timing = EarlyResetTiming(post: notice)
        func bar(_ seconds: Double) -> String {
            UsagePresentation.menuBarTitle(windows: [weekly], context: nil, earlyReset: timing,
                                           now: eodExpiry.addingTimeInterval(-seconds)).string
        }
        try require(bar(86401).hasSuffix("\u{fffc}") && bar(86400).hasSuffix("≤24h")
                    && bar(21 * 3600 + 1).hasSuffix("≤22h") && bar(21 * 3600).hasSuffix("≤21h")
                    && bar(1).hasSuffix("≤1h") && bar(0) == "65%", "Date-only menu clock boundary")
        for hour in 0..<28 {
            let values = readings(at: eodPosted.addingTimeInterval(Double(hour) * 3600))
            let left = eodExpiry.timeIntervalSince(eodPosted) - Double(hour) * 3600
            if left <= 86400 {
                try require(bar(left).hasSuffix(values[1]), "Menu and details disagree")
            }
            try require(values.count == 2 && values[1].count <= 5, "Date-only countdown exceeds menu budget")
        }
        let exact = UsagePresentation.absoluteReset(midnight, locale: Locale(identifier: "en_GB"))
        try require(exact.contains("00:00") && exact.contains("3"), "Wrong UTC+8 reset clock")
        notice.text = "Global reset coming soon"
        try require(readings(at: eodPosted) == ["Soon", "—"], "Undated reset showed weekly schedule")
        notice.effectiveResetAt = eodPosted.addingTimeInterval(3900)
        try require(readings(at: eodPosted) == [UsagePresentation.absoluteReset(eodPosted.addingTimeInterval(3900)), "1h 5m"],
                    "Timed reset did not replace both readings")
        try require(undatedAlert(eod, at: eodExpiry.addingTimeInterval(-1)), "Confirmed next-day announcement lost")
        try require(!undatedAlert(eod, at: eodExpiry), "Expired EOD announcement resurfaced")
        for text in ["Reset tomorrow by EOD", "We’ll reset usage limits for all paid users", "Global reset coming soon",
                     "Reset landing in the next hour or so"] {
            try require(undatedAlert(text), "Missing confirmed undated reset: \(text)")
        }
        for text in ["Might reset tomorrow", "Will we reset tomorrow?", "No reset tomorrow", "Reset complete",
                     "We have reset limits. Tomorrow we ship fixes.", "Banked reset tomorrow",
                     "Reset tomorrow by 4pm PST", "Reset landing in the next hour", "I hope we will reset tomorrow", "Reset failed"] {
            try require(!undatedAlert(text), "False undated alert: \(text)")
        }
        uncertain.effectiveResetAt = now
        try require(!flagsEarly(uncertain), "Elapsed reset should disappear")
        uncertain.effectiveResetAt = theoretical.addingTimeInterval(-3600)
        try require(!flagsEarly(uncertain), "One hour early is below the alert threshold")
        try require(!flagsEarly(post, duration: nil) && !flagsEarly(post, duration: 300), "Unknown or unrelated window")
        uncertain = post
        uncertain.signalStrength = 10
        try require(!flagsEarly(uncertain), "Weak signal should not alert")

        func reading(_ used: Double, reset: Date, minutes: Int = 10080) -> UsageSnapshot {
            let window = RateLimitWindow(usedPercent: used, windowDurationMins: minutes, resetsAt: reset.timeIntervalSince1970)
            let bucket = RateLimitBucket(limitId: "codex", limitName: nil, planType: "test",
                                         primary: window, secondary: nil, rateLimitReachedType: nil)
            return UsageSnapshot(bucket: bucket, availableResetCredits: nil, fetchedAt: now)
        }
        let previous = reading(26, reset: theoretical)
        let renewed = now.addingTimeInterval(7 * 86400)
        try require(reading(0, reset: theoretical).observedReset(since: previous), "Full recovery missed")
        try require(reading(2, reset: renewed).observedReset(since: previous), "Renewed window missed")
        try require(!reading(25, reset: theoretical).observedReset(since: previous), "Small correction hid alert")
        try require(!reading(0, reset: renewed, minutes: 300).observedReset(since: previous), "Mixed windows")
        try require(!reading(0, reset: theoretical).observedReset(since: nil), "First reading is not a reset")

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
        try require(UsagePresentation.cacheRatePercentage(percent) == "73.8%", "Cache rate was \(UsagePresentation.cacheRatePercentage(percent)), expected 73.8%")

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

        let afterMidnight = try requireDate("2026-03-05T16:01:00Z")
        try require(reader.today(now: afterMidnight).percent == nil, "Cache did not roll over at UTC+8 midnight")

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
        try require(UsagePresentation.cacheRatePercentage(97.89) == "97.9%", "Cache rate does not round to one decimal")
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
        try require(UsagePresentation.contextPercentage(percent) == "84.5%", "Context percentage was \(UsagePresentation.contextPercentage(percent))")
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
        try require(UsagePresentation.contextPercentage(140) == "100.0%", "Context percentage did not clamp high values")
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
