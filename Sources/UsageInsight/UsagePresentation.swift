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
        guard windows.count > 1 else {
            return menuBarTitle(
                for: windows.first ?? RateLimitWindow(usedPercent: 0, windowDurationMins: nil, resetsAt: nil),
                mode: mode,
                now: now,
                locale: locale,
                timeZone: timeZone
            )
        }
        let numberParts = windows.map { menuBarNumber(for: $0) }
        let countdownPart = resetText(for: resetWindow ?? windows[0], mode: mode, now: now, locale: locale, timeZone: timeZone)
        guard !countdownPart.isEmpty else {
            return numberParts.joined(separator: " | ")
        }
        return "\(numberParts.joined(separator: " | ")) · \(countdownPart)"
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
