import AppKit
import SQLite3

/// Follow route changes from the main desktop process, never from a renderer
/// or the most recently written rollout. Keep partial log lines until complete.
struct DesktopRoute {
    private var offsets: [URL: UInt64] = [:]
    private var latest = ""
    private(set) var selected: String?
    private var process: pid_t?

    mutating func read(pid: pid_t, now: Date = Date()) -> String? {
        if process != pid {
            self = DesktopRoute()
            process = pid
        }
        let calendar = Calendar.current
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/com.openai.codex")
        var found = false
        for date in [now.addingTimeInterval(-86400), now] {
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            let path = String(format: "%04d/%02d/%02d", parts.year!, parts.month!, parts.day!)
            let dir = root.appendingPathComponent(path)
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            for file in files.sorted(by: { $0.path < $1.path })
                where file.lastPathComponent.contains("-\(pid)-t0-") && file.pathExtension == "log" {
                found = true
                consume(file)
            }
        }
        if !found { self = DesktopRoute() }
        return selected
    }

    mutating func consume(_ file: URL) {
        guard let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64 else { return }
        var offset = offsets[file] ?? 0
        if size < offset {
            offset = 0
            offsets[file] = 0
            selected = nil
        }
        guard size > offset, let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.readToEnd(), let end = data.lastIndex(of: 10) else { return }
        offsets[file] = offset + UInt64(end + 1)
        let marker = Data("received browser sidebar owner sync ".utf8)
        for line in data[..<end].split(separator: 10).reversed() where line.range(of: marker) != nil {
            let fields = String(decoding: line, as: UTF8.self).split(separator: " ")
            guard let stamp = fields.first, stamp >= latest else { continue }
            latest = String(stamp)
            selected = nil
            if let route = fields.first(where: { $0.hasPrefix("ownerRoutePath=/local/") }) {
                let id = String(route.dropFirst("ownerRoutePath=/local/".count))
                if UUID(uuidString: id) != nil { selected = id }
            }
            break
        }
    }
}

final class ChatIndex {
    private var db: OpaquePointer?

    init?(home: URL) {
        let path = home.appendingPathComponent("state_5.sqlite").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
    }

    deinit { sqlite3_close(db) }

    func rows(_ sql: String, id: String) -> [[String]] {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var rows: [[String]] = []
        while sqlite3_step(query) == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(query)).map { column in
                sqlite3_column_text(query, column).map { String(cString: $0) } ?? ""
            })
        }
        return rows
    }
}

struct SelectedChat: Equatable {
    var id: String
    var context: SessionContext?
    var agents: [ChatAgent]
}

actor SelectionMonitor {
    private var route = DesktopRoute()
    private var cached: SelectedChat?
    private let home = CacheHitRateReader.defaultCodexHome

    func sample(pid: pid_t?) -> SelectedChat? {
        guard let pid, let id = route.read(pid: pid), let db = ChatIndex(home: home),
              let path = db.rows("SELECT rollout_path FROM threads WHERE id = ?", id: id).first?.first else {
            cached = nil
            return nil
        }
        let url = URL(fileURLWithPath: path)
        let previous = cached?.id == id ? cached : nil
        let agents = db.agents(for: id, previous: previous?.agents ?? [])
        if let last = previous?.context,
           (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) == last.updatedAt {
            cached?.agents = agents
            return cached
        }
        cached = SelectedChat(id: id, context: SessionContextReader().read(url), agents: agents)
        return cached
    }

    @MainActor static var desktopPID: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first?.processIdentifier
    }
}
