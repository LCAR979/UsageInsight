import Foundation

// MARK: - Models

/// A single reset-related public post found by the monitor.
struct AnnouncementPost: Codable, Equatable, Sendable {
    var source: String
    var authorName: String

    var displayAuthor: String {
        ResetAnnouncementMonitor.tiboMirrors.contains(handle.lowercased()) ? "Tibo" : authorName
    }

    var handle: String
    var text: String
    var url: String
    var publishedAt: Date
    /// Heuristic 0–100 strength of the reset signal in the text.
    var signalStrength: Int
    /// Best-effort time the announced reset took place / is expected to take place.
    var effectiveResetAt: Date?

    static let announcementCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()

    var resetDay: DateInterval? {
        let lower = text.lowercased()
        let tomorrow = lower.contains(#/\btomorrow\b/#)
        let today = lower.contains(#/\b(today|tonight)\b/#)
        guard !(tomorrow && today),
              tomorrow || today || lower.contains(#/\b(eod|end of day)\b/#) else { return nil }
        let calendar = Self.announcementCalendar
        guard let date = calendar.date(byAdding: .day, value: tomorrow ? 1 : 0, to: publishedAt) else { return nil }
        return calendar.dateInterval(of: .day, for: date)
    }
}

/// The merged result of one monitoring pass over all public sources.
struct ResetAnnouncement: Codable, Equatable, Sendable {
    var posts: [AnnouncementPost]
    var aggregatorNotes: [String]
    var fetchedAt: Date
    var sourceErrors: [String]

    var newestResetPost: AnnouncementPost? {
        posts.max { $0.publishedAt < $1.publishedAt }
    }
}

/// How strongly the UI should react to the current announcements.
enum ResetAlertLevel: String, Codable, Equatable {
    /// No relevant recent announcements.
    case none
    /// A recent reset-related announcement exists, but timing is unknown or on-schedule.
    case info
    /// A reset was announced that is earlier than the user's scheduled reset.
    case early
}

// MARK: - Monitor

/// Watches public, unauthenticated sources for Codex/ChatGPT usage-reset
/// announcements (primarily Tibo, @thsottiaux, and the trackers that follow him):
///
///   1. Bluesky mirrors of the X accounts (public `app.bsky.feed.getAuthorFeed`).
///   2. WillTiboReset (`willcodexquotareset.com/api/forecast` + committed
///      `output/prediction.json`), which publishes Tibo's posts, structured
///      reset announcements, and survival-model probabilities.
///   3. CodexResetMonitor (`KyleStay/codex-reset-monitor` `snapshot.json`),
///      which publishes administrator-approved reset announcements with
///      canonical X URLs.
///
/// Every source is best-effort: a failing source never breaks usage display.
struct ResetAnnouncementMonitor {
    static let tiboMirrors = [
        "thsottiaux-mirr.selfhosted.social",
        "thsottiaux-bot.eurosky.social"
    ]

    static let defaultAccounts = tiboMirrors
    static let resetThreshold = 60

    let accounts: [String]
    private let session: URLSession

    init(accounts: [String] = defaultAccounts, timeout: TimeInterval = 8) {
        self.accounts = accounts.isEmpty ? Self.defaultAccounts : accounts
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = [
            "User-Agent": "UsageInsight/0.2 (reset announcement monitor)"
        ]
        session = URLSession(configuration: configuration)
    }

    // MARK: Public API

    func fetchAnnouncements(now: Date = Date()) async -> ResetAnnouncement {
        var posts: [AnnouncementPost] = []
        var notes: [String] = []
        var errors: [String] = []

        for handle in accounts {
            do {
                posts.append(contentsOf: try await fetchBluesky(handle: handle, now: now))
            } catch {
                errors.append("Bluesky \(handle): \(error.localizedDescription)")
            }
        }

        do {
            let (forecastPosts, forecastNotes) = try await fetchWillTiboReset(now: now)
            posts.append(contentsOf: forecastPosts)
            notes.append(contentsOf: forecastNotes)
        } catch {
            errors.append("WillTiboReset: \(error.localizedDescription)")
        }

        do {
            let (snapshotPosts, snapshotNotes) = try await fetchKyleStaySnapshot(now: now)
            posts.append(contentsOf: snapshotPosts)
            notes.append(contentsOf: snapshotNotes)
        } catch {
            errors.append("CodexResetMonitor: \(error.localizedDescription)")
        }

        // Deduplicate by canonical URL, and by (handle + ~2-minute timestamp
        // bucket) so an announcement mirrored across X and Bluesky counts once.
        var seenURLs = Set<String>()
        var seenKeys = Set<String>()
        let unique = posts.filter { post in
            if seenURLs.contains(post.url) { return false }
            seenURLs.insert(post.url)
            let key = "\(post.handle)|\(Int(post.publishedAt.timeIntervalSince1970 / 120))"
            if seenKeys.contains(key) { return false }
            seenKeys.insert(key)
            return true
        }

        // Secondary dedupe by normalized text, keeping the most informative
        // source (canonical X link + effective reset time when available).
        var bestByText: [String: AnnouncementPost] = [:]
        for post in unique.sorted(by: { Self.informativeness($0) > Self.informativeness($1) }) {
            let key = Self.normalizedText(post.text)
            if bestByText[key] == nil { bestByText[key] = post }
        }
        let deduped = Array(bestByText.values)
            .sorted { $0.publishedAt > $1.publishedAt }

        return ResetAnnouncement(
            posts: deduped,
            aggregatorNotes: notes,
            fetchedAt: now,
            sourceErrors: errors
        )
    }

    /// Higher is better when choosing which copy of a duplicated announcement to keep.
    private static func informativeness(_ post: AnnouncementPost) -> Int {
        var score = post.signalStrength
        if post.effectiveResetAt != nil { score += 50 }
        if post.url.hasPrefix("https://x.com/") || post.url.hasPrefix("https://twitter.com/") {
            score += 30
        }
        return score
    }

    private static func normalizedText(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Decides how strongly the UI should react.
    ///
    /// A confirmed announcement may precede a precise delivery time.
    static func assessLevel(
        posts: [AnnouncementPost],
        theoreticalResetAt: Date?,
        windowDurationMins: Int?,
        now: Date = Date()
    ) -> ResetAlertLevel {
        guard let newest = posts.max(by: { $0.publishedAt < $1.publishedAt }) else {
            return .none
        }

        // Only fresh announcements are actionable (default: 4 days).
        let freshness: TimeInterval = 96 * 3600
        guard newest.publishedAt.timeIntervalSince(now) > -freshness else {
            return .none
        }

        guard newest.publishedAt <= now, newest.signalStrength >= resetThreshold,
              let theoretical = theoreticalResetAt,
              let minutes = windowDurationMins, minutes > 0,
              theoretical.addingTimeInterval(-Double(minutes) * 60) <= now else {
            return .info
        }

        guard let announced = newest.effectiveResetAt else {
            if let day = newest.resetDay, day.start >= theoretical { return .info }
            guard theoretical > now, newest.publishedAt >= theoretical.addingTimeInterval(-Double(minutes) * 60),
                  let expiry = undatedExpiry(for: newest), now < expiry else { return .info }
            return .early
        }
        if announced > now && announced.timeIntervalSince(theoretical) < -3600 {
            return .early
        }
        return .info
    }

    // An expiry bounds the lifetime of the notice. It is never a forecast.
    private static func undatedExpiry(for post: AnnouncementPost) -> Date? {
        let text = post.text.lowercased().replacingOccurrences(of: "’", with: "'")
        guard !text.contains("?"),
              !text.contains(#/\b(maybe|might|could|should|if|hope|wish|no reset|not reset|won't|not going to|banked|yesterday|failed|cancelled|canceled)\b/#),
              // Re-fetching a timed notice after expiry must not turn it into an open-ended one.
              parseEffectiveResetDate(from: text, publishedAt: post.publishedAt, now: post.publishedAt) == nil,
              !text.contains(#/\b[0-9]{1,2}(:[0-9]{2}|\s*[ap]\.?m\b)/#),
              text.contains(#/\b(we('ll| will) (also )?(do a (full )?)?reset|tomorrow,? we reset|reset (is |will be )?(coming|landing|tomorrow|today|tonight|soon|by eod|scheduled|confirmed)|reset will (land|happen|roll out))\b/#)
        else { return nil }

        return post.resetDay?.end ?? post.publishedAt.addingTimeInterval(24 * 3600)
    }

    // MARK: Text classification

    /// Reset-related keywords. "reset" already matches "resets"/"resetting";
    /// 提前/重置 cover Chinese announcements.
    private static let strongSignals = ["reset", "重置", "提前"]
    private static let mediumSignals = [
        "quota", "usage limit", "usage-limits", "allowance",
        "compensation", "额度", "on the house"
    ]

    static func signalStrength(of text: String) -> Int {
        let lower = text.lowercased()
        var score = 0
        if strongSignals.contains(where: { lower.contains($0) }) { score += 60 }
        if mediumSignals.contains(where: { lower.contains($0) }) { score += 30 }
        if ["have been reset", "has been reset", "it is done", "is done", "on the house"]
            .contains(where: { lower.contains($0) }) { score += 20 }
        return min(100, score)
    }

    static func isResetRelated(_ text: String) -> Bool {
        signalStrength(of: text) >= resetThreshold
    }

    // MARK: Date parsing

    static func parseISO8601(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    private static func isVagueOrHistorical(_ lower: String) -> Bool {
        lower.contains("banked reset") || lower.contains("yesterday") ||
            lower.contains("last night") || lower.contains("or so") || lower.contains("eod")
    }

    /// Resolve all clocks from the publication instant, never the polling date.
    static func parseEffectiveResetDate(from text: String, publishedAt: Date, now: Date) -> Date? {
        let lower = text.lowercased()
        guard !isVagueOrHistorical(lower) else { return nil }

        let days = lower.matches(of: #/\b(today|tomorrow)\b/#)
        let clocks = lower.matches(of: #/\b([01]?[0-9]|2[0-3])(?::([0-5][0-9]))?\s*(?:([ap])\.?m\.?)?\s*(pst|pdt|pt|utc|gmt|pacific time)\b/#)
        let durations = lower.matches(of: #/\b(?:in|within)\s+(?:the\s+)?(?:next\s+)?(?:(an?|one|two|three|[0-9]{1,3})\s+)?(hours?|minutes?|mins?)\b/#)
        if let duration = durations.first {
            guard durations.count == 1, days.isEmpty, clocks.isEmpty else { return nil }
            guard duration.1 != nil || duration.0.hasSuffix("next hour") else { return nil }
            let amount = String(duration.1 ?? "one")
            let words = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3]
            guard let value = words[amount] ?? Int(amount), value > 0 else { return nil }
            let seconds = value * (duration.2.hasPrefix("hour") ? 3600 : 60)
            let deadline = publishedAt.addingTimeInterval(Double(seconds))
            return seconds <= 86400 && deadline > now ? deadline : nil
        }

        guard days.count <= 1, clocks.count == 1, let time = clocks.first,
              var hour = Int(time.1) else { return nil }
        if let meridiem = time.3 {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (meridiem == "p" ? 12 : 0)
        } else if time.2 == nil { return nil }
        let minute = time.2.flatMap { Int($0) } ?? 0
        var calendar = Calendar(identifier: .gregorian)
        switch time.4 {
        case "pst": calendar.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
        case "pdt": calendar.timeZone = TimeZone(secondsFromGMT: -7 * 3600)!
        case "pt", "pacific time": calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        default: calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        }

        let dates = lower.matches(of: #/\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\s+([0-9]{1,2})(?:st|nd|rd|th)?\b(?:,?\s+(20[0-9]{2}))?/#)
        let offset = days.first?.1 == "tomorrow" ? 1 : 0
        guard let day = calendar.date(byAdding: .day, value: offset, to: publishedAt) else { return nil }
        var parts = calendar.dateComponents([.year, .month, .day], from: day)
        if dates.isEmpty && lower.contains(#/\b(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|[0-9]+[\/-][0-9]+)\b/#) {
            return nil
        }
        if let date = dates.first {
            let months = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"]
            guard days.isEmpty, dates.count == 1, let month = months.firstIndex(of: String(date.1)) else { return nil }
            if let year = date.3 { parts.year = Int(year) }
            else if parts.month == 12 && month == 0 { parts.year = (parts.year ?? 0) + 1 }
            parts.month = month + 1
            parts.day = Int(date.2)
        }
        parts.hour = hour
        parts.minute = minute
        guard let date = calendar.date(from: parts), calendar.date(date, matchesComponents: parts),
              date > now, date > publishedAt, date.timeIntervalSince(publishedAt) <= 30 * 86400 else { return nil }
        return date
    }

    // MARK: Sources

    private func fetchBluesky(handle: String, now: Date) async throws -> [AnnouncementPost] {
        var components = URLComponents(string: "https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed")!
        components.queryItems = [
            URLQueryItem(name: "actor", value: handle),
            URLQueryItem(name: "limit", value: "30")
        ]
        guard let url = components.url else { return [] }
        let (data, _) = try await session.data(from: url)
        let feed = try JSONDecoder().decode(BlueskyFeed.self, from: data)

        return feed.feed.compactMap { item -> AnnouncementPost? in
            let post = item.post
            guard let text = post.record.text, !text.isEmpty else { return nil }
            guard let createdAt = Self.parseISO8601(post.record.createdAt)
                    ?? Self.parseISO8601(post.indexedAt) else { return nil }
            let strength = Self.signalStrength(of: text)
            guard strength >= Self.resetThreshold else { return nil }
            let rkey = post.uri.split(separator: "/").last.map(String.init) ?? "post"
            return AnnouncementPost(
                source: "bluesky mirror",
                authorName: post.author.displayName ?? post.author.handle,
                handle: handle,
                text: text,
                url: "https://bsky.app/profile/\(handle)/post/\(rkey)",
                publishedAt: createdAt,
                signalStrength: strength,
                effectiveResetAt: Self.parseEffectiveResetDate(from: text, publishedAt: createdAt, now: now)
            )
        }
    }

    private func fetchWillTiboReset(now: Date) async throws -> ([AnnouncementPost], [String]) {
        var posts: [AnnouncementPost] = []
        var notes: [String] = []

        let forecastURL = URL(string: "https://willcodexquotareset.com/api/forecast")!
        let (forecastData, _) = try await session.data(from: forecastURL)
        let forecast = try JSONDecoder().decode(WillTiboForecast.self, from: forecastData)

        // Structured reset announcements from the aggregator: completed ones,
        // the full list, and pending/advance notices (预告) when Tibo posts them.
        let announcementLists = [
            forecast.tiboSignal?.resetAnnouncements ?? [],
            forecast.tiboSignal?.completedResetAnnouncements ?? [],
            forecast.tiboSignal?.pendingResetAnnouncements ?? []
        ]
        for list in announcementLists {
            for event in list {
                if let post = Self.announcementPost(from: event, now: now) {
                    posts.append(post)
                }
            }
        }
        // Raw Tibo posts — catches advance notices the classifier may miss.
        for raw in forecast.tiboPosts ?? [] {
            if let post = Self.announcementPost(from: raw, now: now) {
                posts.append(post)
            }
        }

        if let info = forecast.forecast {
            var note = "WillTiboReset: \(info.score ?? 0) pts"
            if let hours = info.hoursSinceReset {
                note += " · \(String(format: "%.0f", hours))h since last reset"
            }
            if let latest = Self.parseISO8601(info.latestResetAt) {
                note += " (latest \(UsagePresentation.detailedReset(latest)))"
            }
            if info.resetAnnounced == true { note += " — reset announced" }
            notes.append(note)
        }
        if let fetched = Self.parseISO8601(forecast.fetchedAt) {
            notes.append("WillTiboReset data: \(UsagePresentation.detailedReset(fetched))")
        }
        if let sourceErrors = forecast.sourceErrors?.messages, !sourceErrors.isEmpty {
            notes.append("WillTiboReset warnings: \(sourceErrors.prefix(3).joined(separator: "; "))")
        }

        // Survival-model probabilities from the committed prediction.json
        // (optional enrichment; failures are ignored).
        do {
            let predictionURL = URL(string: "https://raw.githubusercontent.com/EvanProgramming/willtiboreset/main/output/prediction.json")!
            let (predictionData, _) = try await session.data(from: predictionURL)
            let prediction = try JSONDecoder().decode(WillTiboPrediction.self, from: predictionData)
            if let window = prediction.prediction {
                let p24 = window.within_24h.map { String(format: "%.0f%%", $0 * 100) } ?? "?"
                var note = "WillTiboReset model: \(p24) reset within 24h"
                if let expected = Self.parseISO8601(prediction.next_reset?.expected_time) {
                    note += " · next ~\(UsagePresentation.detailedReset(expected))"
                }
                if let status = prediction.next_reset?.status, !status.isEmpty {
                    note += " (\(status))"
                }
                notes.append(note)
            }
        } catch {
            // Optional; ignore.
        }

        return (posts, notes)
    }

    private static func announcementPost(from post: WTRPost, now: Date) -> AnnouncementPost? {
        let text = (post.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = post.link, !url.isEmpty else { return nil }
        guard let published = Self.parseISO8601(post.pubDate)
            ?? Self.parseISO8601(post.announcedAt)
            ?? Self.parseISO8601(post.publishedAt)
            ?? Self.parseISO8601(post.activationAt) else { return nil }

        let linkedReply = post.resetProvenance == "reply-context" && post.completionPolicy == "scheduled-delivery"
            && Self.isResetRelated(post.context ?? "")
        let category = post.tweetAssessment?.category
        guard category != "none" else { return nil }
        let strength = linkedReply ? Self.resetThreshold : Self.signalStrength(of: text)
        guard strength >= Self.resetThreshold else { return nil }

        // activationAt may equal publication. Only use a delivery timestamp
        // for a scheduled event, never a completion or a vague estimate.
        let completed = post.completionPolicy == "observed"
            || (category == "reset_completed" && post.completionPolicy != "scheduled-delivery")
        let scheduled = post.completionPolicy == "scheduled-delivery" ? Self.parseISO8601(post.effectiveAt) : nil
        var effective: Date?
        if !completed {
            effective = Self.parseEffectiveResetDate(from: text, publishedAt: published, now: now)
            if effective == nil, let scheduled, scheduled > now, scheduled > published,
               !Self.isVagueOrHistorical(text.lowercased()) {
                effective = scheduled
            }
        }
        return AnnouncementPost(
            source: "WillTiboReset (Tibo)",
            authorName: "Tibo",
            handle: "thsottiaux",
            text: text,
            url: url,
            publishedAt: published,
            signalStrength: completed ? 0 : strength,
            effectiveResetAt: effective
        )
    }

    private func fetchKyleStaySnapshot(now: Date) async throws -> ([AnnouncementPost], [String]) {
        let url = URL(string: "https://raw.githubusercontent.com/KyleStay/codex-reset-monitor/main/data/generated/snapshot.json")!
        let (data, _) = try await session.data(from: url)
        let snapshot = try JSONDecoder().decode(KyleStaySnapshot.self, from: data)

        var posts: [AnnouncementPost] = []
        for source in snapshot.approvedPublicSources ?? [] {
            guard let canonical = source.canonicalUrl,
                  let published = Self.parseISO8601(source.publicationTimeUtc) else { continue }
            let text = [source.title, source.excerpt]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let strength = Self.signalStrength(of: text)
            guard !text.isEmpty, strength >= Self.resetThreshold else { continue }
            let handle = Self.handle(from: canonical) ?? "unknown"
            posts.append(AnnouncementPost(
                source: "CodexResetMonitor (approved)",
                authorName: handle == "thsottiaux" ? "Tibo" : handle,
                handle: handle,
                text: text,
                url: canonical,
                publishedAt: published,
                signalStrength: strength,
                effectiveResetAt: Self.parseEffectiveResetDate(from: text, publishedAt: published, now: now)
            ))
        }

        var notes: [String] = []
        if let incidents = snapshot.officialIncidents {
            let active = incidents.filter { $0.normalizedFeatures?.active == true }.count
            notes.append("OpenAI status: \(active) active Codex incident(s)")
        }
        if let generated = Self.parseISO8601(snapshot.generatedAtUtc) {
            notes.append("CodexResetMonitor data: \(UsagePresentation.detailedReset(generated))")
        }
        return (posts, notes)
    }

    private static func handle(from url: String) -> String? {
        guard let components = URL(string: url)?.pathComponents.filter({ $0 != "/" }) else {
            return nil
        }
        return components.first
    }

}

// MARK: - Decoding shims

private struct BlueskyFeed: Decodable {
    let feed: [BlueskyFeedItem]
}

private struct BlueskyFeedItem: Decodable {
    let post: BlueskyPost
}

private struct BlueskyPost: Decodable {
    let uri: String
    let author: BlueskyAuthor
    let record: BlueskyRecord
    let indexedAt: String?
}

private struct BlueskyAuthor: Decodable {
    let handle: String
    let displayName: String?
}

private struct BlueskyRecord: Decodable {
    let text: String?
    let createdAt: String?
}

private struct WillTiboForecast: Decodable {
    let fetchedAt: String?
    let tiboPosts: [WTRPost]?
    let tiboSignal: WTRAnalysis?
    let forecast: WTRForecastInfo?
    let sourceErrors: WTRSourceErrors?
}

/// `sourceErrors` is an array when present, but `{}` when empty — accept both.
private struct WTRSourceErrors: Decodable {
    let messages: [String]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let array = try? container.decode([String].self) {
            messages = array
        } else {
            messages = []
        }
    }
}

private struct WTRAnalysis: Decodable {
    let completedResetAnnouncements: [WTRPost]?
    let resetAnnouncements: [WTRPost]?
    let pendingResetAnnouncements: [WTRPost]?
}

private struct WTRForecastInfo: Decodable {
    let score: Int?
    let hoursSinceReset: Double?
    let latestResetAt: String?
    let resetAnnounced: Bool?
}

private struct WTRPost: Decodable {
    let title: String?
    let link: String?
    let pubDate: String?
    let announcedAt: String?
    let activationAt: String?
    let effectiveAt: String?
    let completionPolicy: String?
    let resetProvenance: String?
    let context: String?
    let publishedAt: String?
    let activityType: String?
    let tweetAssessment: WTRAssessment?
}

private struct WTRAssessment: Decodable {
    let category: String?
}

private struct WillTiboPrediction: Decodable {
    let updated_at: String?
    let prediction: WTRPredictionWindow?
    let next_reset: WTRNextReset?
    let confidence: String?
}

private struct WTRPredictionWindow: Decodable {
    let within_5h: Double?
    let within_24h: Double?
    let within_48h: Double?
}

private struct WTRNextReset: Decodable {
    let expected_time: String?
    let status: String?
}

private struct KyleStaySnapshot: Decodable {
    let generatedAtUtc: String?
    let approvedPublicSources: [KylePublicSource]?
    let officialIncidents: [KyleIncident]?
}

private struct KylePublicSource: Decodable {
    let canonicalUrl: String?
    let publicationTimeUtc: String?
    let title: String?
    let excerpt: String?
    let sourceKind: String?
}

private struct KyleIncident: Decodable {
    let normalizedFeatures: KyleIncidentFeatures?
}

private struct KyleIncidentFeatures: Decodable {
    let active: Bool?
}
