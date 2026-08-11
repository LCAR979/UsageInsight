import Foundation

// MARK: - Models

/// A single reset-related public post found by the monitor.
struct AnnouncementPost: Codable, Equatable, Sendable {
    var source: String
    var authorName: String
    var handle: String
    var text: String
    var url: String
    var publishedAt: Date
    /// Heuristic 0–100 strength of the reset signal in the text.
    var signalStrength: Int
    /// Best-effort time the announced reset took place / is expected to take place.
    var effectiveResetAt: Date?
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

    /// The time the newest announcement says the reset happened / will happen.
    var announcedResetAt: Date? {
        guard let newest = newestResetPost else { return nil }
        return newest.effectiveResetAt ?? newest.publishedAt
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
    static let defaultAccounts = [
        "thsottiaux-mirr.selfhosted.social",
        "thsottiaux-bot.eurosky.social"
    ]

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
    /// Rules:
    ///  - No fresh posts → `.none`.
    ///  - No theoretical reset (usage unavailable) → `.info`.
    ///  - The announced reset falls outside the current quota window (previous
    ///    cycle) → `.info`.
    ///  - The announced reset is more than 1 hour earlier than the scheduled
    ///    reset → `.early`.
    ///  - Otherwise → `.info`.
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

        let announced = newest.effectiveResetAt ?? newest.publishedAt
        guard let theoretical = theoreticalResetAt else {
            return .info
        }

        // The announced reset must fall inside the current quota window;
        // otherwise it belongs to a previous cycle and is not actionable.
        let windowSeconds = TimeInterval(max(windowDurationMins ?? 7 * 24 * 60, 1)) * 60
        let windowStart = theoretical.addingTimeInterval(-windowSeconds)
        guard announced.timeIntervalSince(windowStart) > -2 * 3600 else {
            return .info
        }

        if announced.timeIntervalSince(theoretical) < -3600 {
            return .early
        }
        return .info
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

    /// Every date NSDataDetector finds in the text (uses the user's locale and
    /// time zone, which matches how announcements are written).
    static func dates(in text: String) -> [Date] {
        guard let detector = try? NSDataDetector(
            types: NSTextCheckingResult.CheckingType.date.rawValue
        ) else { return [] }
        var found: [Date] = []
        let nsRange = NSRange(text.startIndex..., in: text)
        detector.enumerateMatches(in: text, range: nsRange) { match, _, _ in
            if let date = match?.date { found.append(date) }
        }
        return found
    }

    /// If the post names an explicit future reset time ("will reset at Aug 13
    /// 5pm PDT"), use it as the effective reset time.
    static func parseEffectiveResetDate(from text: String, now: Date) -> Date? {
        let horizon = now.addingTimeInterval(30 * 24 * 3600)
        return dates(in: text)
            .filter { $0 > now && $0 < horizon }
            .min()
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
                effectiveResetAt: Self.parseEffectiveResetDate(from: text, now: now)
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
                note += " (latest \(Self.shortDate(latest)))"
            }
            if info.resetAnnounced == true { note += " — reset announced" }
            notes.append(note)
        }
        if let fetched = Self.parseISO8601(forecast.fetchedAt) {
            notes.append("WillTiboReset data: \(Self.shortDate(fetched))")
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
                    note += " · next ~\(Self.shortDate(expected))"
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

        let strength = post.tweetAssessment?.resetSignalStrength ?? Self.signalStrength(of: text)
        guard strength >= Self.resetThreshold else { return nil }

        let effective = Self.parseISO8601(post.activationAt)
            ?? Self.parseISO8601(post.announcedAt)
            ?? Self.parseEffectiveResetDate(from: text, now: now)
        return AnnouncementPost(
            source: "WillTiboReset (Tibo)",
            authorName: "Tibo",
            handle: "thsottiaux",
            text: text,
            url: url,
            publishedAt: published,
            signalStrength: strength,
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
                effectiveResetAt: Self.parseEffectiveResetDate(from: text, now: now)
            ))
        }

        var notes: [String] = []
        if let incidents = snapshot.officialIncidents {
            let active = incidents.filter { $0.normalizedFeatures?.active == true }.count
            notes.append("OpenAI status: \(active) active Codex incident(s)")
        }
        if let generated = Self.parseISO8601(snapshot.generatedAtUtc) {
            notes.append("CodexResetMonitor data: \(Self.shortDate(generated))")
        }
        return (posts, notes)
    }

    private static func handle(from url: String) -> String? {
        guard let components = URL(string: url)?.pathComponents.filter({ $0 != "/" }) else {
            return nil
        }
        return components.first
    }

    static func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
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
    let publishedAt: String?
    let activityType: String?
    let tweetAssessment: WTRAssessment?
}

private struct WTRAssessment: Decodable {
    let category: String?
    let resetSignalStrength: Int?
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
