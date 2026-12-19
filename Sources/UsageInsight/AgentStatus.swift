import Foundation

struct ChatAgent: Equatable {
    enum State: String {
        case working = "Working", done = "Done", stopped = "Stopped"
        case failed = "Failed", quiet = "No recent activity", unknown = "Unknown"
    }

    let id: String
    let name: String
    let state: State
    let updated: Date?

    // An open edge survives a completed turn. Prefer the last actual event.
    static func activity(_ data: Data) -> State {
        let marker = Data("\"type\":\"event_msg\"".utf8)
        for line in data.split(separator: 10).reversed() where line.range(of: marker) != nil {
            guard let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let event = record["payload"] as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "task_complete": return .done
            case "turn_aborted", "task_aborted": return .stopped
            case "task_failed": return .failed
            case "task_started", "item_completed", "token_count": return .working
            default: continue
            }
        }
        return .unknown
    }

    static func read(_ url: URL) -> State {
        guard let file = try? FileHandle(forReadingFrom: url) else { return .unknown }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(),
              (try? file.seek(toOffset: size - min(size, 131072))) != nil,
              let data = try? file.readToEnd() else { return .unknown }
        return activity(data)
    }
}

extension ChatIndex {
    func agents(for id: String, previous: [ChatAgent], now: Date = Date()) -> [ChatAgent] {
        let children = rows("""
            WITH RECURSIVE children(id) AS (
              SELECT child_thread_id FROM thread_spawn_edges WHERE parent_thread_id = ?
              UNION
              SELECT child_thread_id FROM thread_spawn_edges JOIN children ON parent_thread_id = children.id
            )
            SELECT t.id, t.agent_nickname, t.agent_role, t.rollout_path, e.status
            FROM children JOIN threads t ON t.id = children.id
            JOIN thread_spawn_edges e ON e.child_thread_id = t.id
            ORDER BY t.created_at DESC, t.id
            """, id: id)
        let known = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        return children.compactMap { row in
            guard UUID(uuidString: row[0]) != nil else { return nil }
            let file = URL(fileURLWithPath: row[3])
            let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let name = [row[1], row[2]].first { !$0.isEmpty } ?? "Agent \(row[0].suffix(6))"
            var state: ChatAgent.State
            if let last = known[row[0]], modified == last.updated {
                state = last.state
            } else {
                state = ChatAgent.read(file)
            }
            if row[4] == "closed" && state != .done && state != .failed { state = .stopped }
            if state == .working && now.timeIntervalSince(modified ?? .distantPast) > 120 { state = .quiet }
            return ChatAgent(id: row[0], name: name, state: state, updated: modified)
        }
    }
}
