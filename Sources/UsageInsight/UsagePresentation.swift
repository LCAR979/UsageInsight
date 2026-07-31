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
        guard let resetDate = window.resetDate else {
            return prefix
        }

        let resetText: String
        switch mode {
        case .date:
            resetText = absoluteReset(resetDate, locale: locale, timeZone: timeZone)
        case .countdown:
            resetText = countdown(to: resetDate, now: now)
        }
        return "\(prefix) · \(resetText)"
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
