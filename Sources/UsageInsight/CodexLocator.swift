import Foundation

enum CodexLocatorError: LocalizedError {
    case notFound

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "Codex CLI was not found. Install Codex, sign in with ChatGPT, then choose Locate Codex CLI from the right-click menu."
        }
    }
}

struct CodexLocator {
    static let savedPathKey = "codexExecutablePath"

    private let fileManager: FileManager
    private let defaults: UserDefaults

    init(fileManager: FileManager = .default, defaults: UserDefaults = .standard) {
        self.fileManager = fileManager
        self.defaults = defaults
    }

    func locate() throws -> URL {
        for candidate in candidateURLs() where isExecutable(candidate) {
            // Keep the original symlink path. nvm's `codex` launcher uses
            // `/usr/bin/env node`, so its sibling `node` must stay on PATH.
            return candidate
        }

        if let shellResult = locateWithLoginShell(), isExecutable(shellResult) {
            return shellResult
        }

        throw CodexLocatorError.notFound
    }

    func save(url: URL) {
        defaults.set(url.path, forKey: Self.savedPathKey)
    }

    private func candidateURLs() -> [URL] {
        let home = fileManager.homeDirectoryForCurrentUser
        var paths: [String] = []

        if let saved = defaults.string(forKey: Self.savedPathKey), !saved.isEmpty {
            paths.append(saved)
        }
        if let configured = ProcessInfo.processInfo.environment["CODEX_PATH"], !configured.isEmpty {
            paths.append(configured)
        }

        let environmentPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        paths.append(contentsOf: environmentPath
            .split(separator: ":")
            .map { String($0) + "/codex" })

        paths.append(contentsOf: [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            home.appendingPathComponent(".local/bin/codex").path
        ])

        let nvmVersions = home.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        if let versionDirectories = try? fileManager.contentsOfDirectory(
            at: nvmVersions,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            let newestFirst = versionDirectories.sorted { left, right in
                let leftDate = (try? left.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rightDate = (try? right.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return leftDate > rightDate
            }
            paths.append(contentsOf: newestFirst.map { $0.appendingPathComponent("bin/codex").path })
        }

        var seen = Set<String>()
        return paths.compactMap { path in
            guard seen.insert(path).inserted else { return nil }
            return URL(fileURLWithPath: path)
        }
    }

    private func isExecutable(_ url: URL) -> Bool {
        fileManager.isExecutableFile(atPath: url.path)
    }

    private func locateWithLoginShell() -> URL? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lic", "command -v codex"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let text = String(decoding: data, as: UTF8.self)
            guard let path = text
                .split(whereSeparator: \Character.isNewline)
                .map(String.init)
                .last(where: { $0.hasPrefix("/") }) else {
                return nil
            }
            return URL(fileURLWithPath: path)
        } catch {
            return nil
        }
    }
}
