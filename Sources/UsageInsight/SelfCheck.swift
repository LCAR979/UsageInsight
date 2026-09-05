import Foundation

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
        print("All UsageInsight self-checks passed.")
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
}
