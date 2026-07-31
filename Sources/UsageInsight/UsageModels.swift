import Foundation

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

    var primaryWindow: RateLimitWindow? {
        bucket.primary ?? bucket.secondary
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
