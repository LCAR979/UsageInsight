import Foundation

/// How full the context window of the selected Codex session is.
///
/// Codex writes both numbers into every `token_count` event: the size of the
/// prompt it just sent (`info.last_token_usage.input_tokens`, which is the live
/// context size) and the effective window it is measured against
/// (`info.model_context_window`). The latter is smaller than the model catalog's
/// window — Codex reserves headroom — so it is the only correct denominator.
struct SessionContext: Equatable, Sendable {
    /// Menu-bar marker prefix, kept distinct from the cache badge's `CH`.
    static let badgePrefix = "CXT"

    /// When the marker starts appearing in the title.
    static let warningPercent: Double = 75

    /// Where automatic compaction has been observed to kick in.
    static let criticalPercent: Double = 85

    var promptTokens: Int = 0
    var contextWindow: Int = 0
    var updatedAt: Date = .distantPast

    /// Context window fill, or `nil` when nothing has been recorded yet.
    var percent: Double? {
        guard contextWindow > 0 else { return nil }
        return Double(promptTokens) / Double(contextWindow) * 100
    }

    func reachedWarningThreshold() -> Bool {
        guard let percent else { return false }
        return percent >= Self.warningPercent
    }
}

struct SessionContextReader: Sendable {
    static let marker = Data("\"model_context_window\"".utf8)
    static let tailBytes = 512 * 1024

    func read(_ url: URL) -> SessionContext? {
        guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              var context = lastContextRecord(in: url) else { return nil }
        context.updatedAt = modified
        return context
    }

    private func lastContextRecord(in url: URL) -> SessionContext? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let size = (try? handle.seekToEnd()) ?? 0
        let offset = size > UInt64(Self.tailBytes) ? size - UInt64(Self.tailBytes) : 0
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.readToEnd(),
              !data.isEmpty else {
            return nil
        }

        let lines = data.split(separator: 0x0A)
        for line in lines.reversed() {
            guard line.range(of: Self.marker) != nil else { continue }
            guard
                let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                let payload = object["payload"] as? [String: Any],
                let info = payload["info"] as? [String: Any],
                let contextWindow = int(info["model_context_window"]),
                let usage = info["last_token_usage"] as? [String: Any],
                let promptTokens = int(usage["input_tokens"])
            else {
                continue
            }
            return SessionContext(promptTokens: promptTokens, contextWindow: contextWindow)
        }
        return nil
    }

    private func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let number = value as? Int { return number }
        return nil
    }
}
