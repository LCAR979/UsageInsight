import Foundation

enum UsageTime {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return calendar
    }()
}

struct RateLimitWindow: Decodable, Equatable, Sendable {
    let usedPercent: Double
    let windowDurationMins: Int?
    let resetsAt: TimeInterval?

    var resetDate: Date? {
        resetsAt.map(Date.init(timeIntervalSince1970:))
    }
}

struct RateLimitBucket: Decodable, Equatable, Sendable {
    let limitId: String?
    let limitName: String?
    let planType: String?
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?
    let rateLimitReachedType: String?
}

struct RateLimitResetCredits: Decodable, Equatable, Sendable {
    let availableCount: Int
}

struct RateLimitsResult: Decodable, Equatable, Sendable {
    let rateLimits: RateLimitBucket?
    let rateLimitsByLimitId: [String: RateLimitBucket]?
    let rateLimitResetCredits: RateLimitResetCredits?

    var preferredBucket: RateLimitBucket? {
        if let rateLimits {
            return rateLimits
        }
        if let codex = rateLimitsByLimitId?["codex"] {
            return codex
        }
        return rateLimitsByLimitId?.values.first
    }
}

struct UsageSnapshot: Equatable, Sendable {
    let bucket: RateLimitBucket
    let availableResetCredits: Int?
    let fetchedAt: Date

    func observedReset(since previous: UsageSnapshot?) -> Bool {
        guard let previous, bucket.planType == previous.bucket.planType,
              bucket.limitId == previous.bucket.limitId,
              let old = previous.announcementWindow, let current = announcementWindow,
              let minutes = current.windowDurationMins, minutes == old.windowDurationMins,
              let oldEnd = old.resetDate, let newEnd = current.resetDate,
              oldEnd > fetchedAt, newEnd >= oldEnd,
              current.usedPercent < old.usedPercent else { return false }
        // A request may have consumed some of the new allowance before polling.
        return current.usedPercent == 0 || newEnd.timeIntervalSince(oldEnd) > 60
    }

    var announcementWindow: RateLimitWindow? {
        allWindows.first { $0.windowDurationMins == 10_080 } ?? allWindows.first
    }

    var allWindows: [RateLimitWindow] {
        [bucket.primary, bucket.secondary].compactMap { $0 }
    }
}

struct JSONRPCErrorPayload: Decodable, Error, Equatable, Sendable {
    let code: Int
    let message: String
}

struct RateLimitsEnvelope: Decodable, Sendable {
    let id: Int?
    let result: RateLimitsResult?
    let error: JSONRPCErrorPayload?
}
