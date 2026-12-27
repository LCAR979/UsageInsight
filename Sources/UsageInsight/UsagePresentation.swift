import AppKit

enum EarlyResetTiming {
    case undated
    case scheduled(Date)
}

struct UsagePresentation {
    static let clockHorizon: TimeInterval = 24 * 3600
    private static let hourglass = NSImage(systemSymbolName: "hourglass", accessibilityDescription: "Early reset")?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .medium).applying(.init(paletteColors: [.systemOrange])))

    static func menuBarTitle(
        windows: [RateLimitWindow], context: SessionContext?, stale: Bool = false,
        earlyReset: EarlyResetTiming? = nil, now: Date = Date(), timeZone: TimeZone = .current
    ) -> NSAttributedString {
        let title = NSMutableAttributedString()
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        func append(_ text: String, color: NSColor) {
            let separator = title.length == 0 ? "" : " "
            title.append(NSAttributedString(string: separator + text, attributes: [
                .font: font, .foregroundColor: color
            ]))
        }

        if let context, context.reachedWarningThreshold(), let percent = context.percent {
            append("\(Int(min(percent, 100).rounded()))%",
                   color: contextColor(percent))
        }
        for window in windows {
            let remaining = remainingPercent(for: window.usedPercent)
            append("\(Int(remaining.rounded()))%", color: quotaColor(remaining, stale: stale))
        }
        if case .scheduled(let date) = earlyReset, date <= now { return title }
        if let earlyReset, let image = hourglass {
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = NSRect(x: 0, y: (font.capHeight - image.size.height) / 2,
                                       width: image.size.width, height: image.size.height)
            title.append(NSAttributedString(string: " ", attributes: [.font: font]))
            title.append(NSAttributedString(attachment: attachment))
            if case .scheduled(let date) = earlyReset, date.timeIntervalSince(now) <= clockHorizon {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = timeZone
                formatter.dateFormat = "HH:mm"
                title.append(NSAttributedString(string: formatter.string(from: date),
                                                attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            }
        }
        return title
    }

    static func agentMenuTitle(_ agents: [ChatAgent]) -> String? {
        guard agents.contains(where: { agent in
            switch agent.state {
            case .working, .quiet, .unknown: return true
            case .done, .stopped, .failed: return false
            }
        }) else { return nil }
        let count = agents.filter { $0.state == .working }.count
        return "Agents (\(count)/\(agents.count) working)"
    }

    static func agentMenuName(_ name: String, font: NSFont) -> String {
        let line = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        guard line.size(withAttributes: attributes).width > 134 else { return line }
        var prefix = ""
        for character in line {
            let next = prefix + String(character)
            if (next + "…").size(withAttributes: attributes).width > 134 { break }
            prefix = next
        }
        return prefix + "…"
    }

    static func quotaColor(_ remaining: Double, stale: Bool = false) -> NSColor {
        if stale { return .systemGray }
        switch remaining {
        case 50...: return .systemGreen
        case 20...: return .systemOrange
        default: return .systemRed
        }
    }

    static func contextColor(_ percent: Double) -> NSColor {
        switch percent {
        case SessionContext.criticalPercent...: return .systemRed
        case SessionContext.warningPercent...: return .systemOrange
        default: return .systemBlue
        }
    }

    static func resetDetails(for window: RateLimitWindow, now: Date = Date()) -> [(String, String)] {
        guard let reset = window.resetDate else { return [] }
        return [("Resets", absoluteReset(reset)), ("Time left", countdown(to: reset, now: now))]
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

    static func cacheRatePercentage(_ percent: Double) -> String {
        String(format: "%.1f%%", min(max(percent, 0), 100))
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
