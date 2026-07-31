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
    }
}
