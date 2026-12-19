import Foundation

enum ResetDisplayMode: String, CaseIterable {
    case date
    case countdown

    var toggled: ResetDisplayMode {
        self == .date ? .countdown : .date
    }
}

struct UsagePresentation {
    static func menuBarTitle(
        for window: RateLimitWindow,
        mode: ResetDisplayMode,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let prefix = remainingPercentage(for: window.usedPercent)
        guard window.resetDate != nil else {
            return prefix
        }
        return "\(prefix) · \(resetText(for: window, mode: mode, now: now, locale: locale, timeZone: timeZone))"
    }

    /// Menu-bar title for the (now common) two-quota situation — e.g. a 5-hour
    /// window plus a 7-day weekly window. Renders the two remaining amounts as
    /// plain numbers `x | Y` (per `menuBarNumber`), then the reset of the
    /// `resetWindow` (defaults to the first window).
    static func menuBarTitle(
        windows: [RateLimitWindow],
        mode: ResetDisplayMode,
        resetWindow: RateLimitWindow? = nil,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        menuBarTitleParts(
            windows: windows,
            mode: mode,
            resetWindow: resetWindow,
            now: now,
            locale: locale,
            timeZone: timeZone
        ).title
    }

    /// The menu-bar title together with the exact `NSRange` of each window's
    /// number inside it. Callers use the ranges to color each number precisely
    /// — substring re-searching is ambiguous when one number is a prefix of
    /// another (e.g. a trailing `10` would otherwise match inside a leading
    /// `100`, miscoloring the last digit of `100`).
    static func menuBarTitleParts(
        windows: [RateLimitWindow],
        mode: ResetDisplayMode,
        resetWindow: RateLimitWindow? = nil,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> (title: String, numberRanges: [NSRange]) {
        guard windows.count > 1 else {
            let window = windows.first ?? RateLimitWindow(usedPercent: 0, windowDurationMins: nil, resetsAt: nil)
            let title = menuBarTitle(
                for: window,
                mode: mode,
                now: now,
                locale: locale,
                timeZone: timeZone
            )
            // In the single-window case the number is the leading integer of
            // the `remainingPercentage` prefix, so it always starts at index 0.
            // Derive the length from the actually rendered prefix instead of
            // `menuBarNumber`: rounding can gain a digit (e.g. 9.5 → "10"),
            // which would otherwise color the decimal point of "9.5%".
            let prefix = remainingPercentage(for: window.usedPercent)
            let digitCount = prefix.prefix(while: { $0.isASCII && $0.isNumber }).utf16.count
            return (title, [NSRange(location: 0, length: digitCount)])
        }

        let numberParts = windows.map { menuBarNumber(for: $0) }
        let joined = numberParts.joined(separator: " | ")
        let countdownPart = resetText(for: resetWindow ?? windows[0], mode: mode, now: now, locale: locale, timeZone: timeZone)
        let title = countdownPart.isEmpty ? joined : "\(joined) · \(countdownPart)"

        // Walk the layout `number | number` to record each number's exact range.
        var ranges: [NSRange] = []
        var location = 0
        for (index, part) in numberParts.enumerated() {
            ranges.append(NSRange(location: location, length: (part as NSString).length))
            if index < numberParts.count - 1 {
                location += (part as NSString).length + " | ".count
            }
        }
        return (title, ranges)
    }

    /// The integer remaining amount a window renders as in the menu bar, e.g.
    /// `89` for 11% used. Matches `menuBarTitle(windows:...)` so callers can
    /// color the same substrings they display.
    static func menuBarNumber(for window: RateLimitWindow) -> String {
        "\(Int(remainingPercent(for: window.usedPercent).rounded()))"
    }

    static func resetText(
        for window: RateLimitWindow,
        mode: ResetDisplayMode,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        guard let resetDate = window.resetDate else {
            return ""
        }
        switch mode {
        case .date:
            return absoluteReset(resetDate, locale: locale, timeZone: timeZone)
        case .countdown:
            return countdown(to: resetDate, now: now)
        }
    }

    static func windowLabel(minutes: Int?) -> String {
        guard let minutes, minutes > 0 else {
            return "Usage"
        }
        if minutes.isMultiple(of: 1_440) {
            return "\(minutes / 1_440)d"
        }
        if minutes.isMultiple(of: 60) {
            return "\(minutes / 60)h"
        }
        return "\(minutes)m"
    }

    static func percentage(_ value: Double) -> String {
        let clamped = min(max(value, 0), 100)
        if clamped.rounded() == clamped {
            return "\(Int(clamped))%"
        }
        return String(format: "%.1f%%", clamped)
    }

    /// Compact menu-bar badge for the day's cumulative cache hit rate, e.g. `CH97.9%`.
    /// The `CH` prefix keeps it distinct from the context badge (`CXT…`) and from
    /// the bare quota numbers next to them.
    static func cacheRateBadge(_ percent: Double) -> String {
        "CH\(cacheRatePercentage(percent))"
    }

    /// Always one decimal: a rounded integer hides the difference between a 96%
    /// and a 98% day, and those differ tenfold in fresh input tokens.
    static func cacheRatePercentage(_ percent: Double) -> String {
        String(format: "%.1f%%", min(max(percent, 0), 100))
    }

    /// Compact menu-bar badge for the active session's context fill.
    static func contextBadge(_ percent: Double) -> String {
        "\(SessionContext.badgePrefix)\(contextPercentage(percent))"
    }

    static func contextPercentage(_ percent: Double) -> String {
        String(format: "%.1f%%", min(max(percent, 0), 100))
    }

    /// Compact `218k/258k` detail for the tooltip and menu, where there is room.
    static func contextDetail(promptTokens: Int, contextWindow: Int) -> String {
        "\(tokenCount(promptTokens)) / \(tokenCount(contextWindow))"
    }

    static func tokenCount(_ count: Int) -> String {
        if count < 1_000 {
            return "\(count)"
        }
        if count < 1_000_000 {
            return "\(Int((Double(count) / 1_000).rounded()))k"
        }
        return String(format: "%.2fM", Double(count) / 1_000_000)
    }

    static func remainingPercent(for usedPercent: Double) -> Double {
        100 - min(max(usedPercent, 0), 100)
    }

    static func remainingPercentage(for usedPercent: Double) -> String {
        percentage(remainingPercent(for: usedPercent))
    }

    static func absoluteReset(
        _ date: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMM d HH:mm")
        return formatter.string(from: date)
    }

    static func detailedReset(
        _ date: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func countdown(to resetDate: Date, now: Date = Date()) -> String {
        let seconds = max(0, resetDate.timeIntervalSince(now))
        if seconds <= 0 {
            return "now"
        }

        let totalMinutes = max(1, Int(ceil(seconds / 60)))
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }
}
