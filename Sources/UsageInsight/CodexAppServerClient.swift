import Darwin
import Foundation

enum UsageClientError: LocalizedError {
    case couldNotStart(String)
    case timedOut
    case serverStopped
    case malformedResponse
    case noRateLimit
    case rpc(code: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .couldNotStart(let message):
            return "Could not start Codex CLI: \(message)"
        case .timedOut:
            return "Codex did not return usage data within 15 seconds."
        case .serverStopped:
            return "Codex stopped before returning usage data."
        case .malformedResponse:
            return "Codex returned usage data in an unexpected format."
        case .noRateLimit:
            return "No ChatGPT usage window is available. Make sure Codex is signed in with ChatGPT rather than an API key."
        case .rpc(_, let message):
            return "Codex could not load usage: \(message)"
        }
    }
}

struct CodexAppServerClient {
    private let locator: CodexLocator
    private let timeout: TimeInterval

    init(locator: CodexLocator = CodexLocator(), timeout: TimeInterval = 15) {
        self.locator = locator
        self.timeout = timeout
    }

    func fetchUsage() async throws -> UsageSnapshot {
        let executable = try locator.locate()
        return try await Task.detached(priority: .utility) {
            try Self.fetchSynchronously(executable: executable, timeout: timeout)
        }.value
    }

    private static func fetchSynchronously(executable: URL, timeout: TimeInterval) throws -> UsageSnapshot {
        let process = Process()
        let input = Pipe()
        let output = Pipe()

        process.executableURL = executable
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        var environment = ProcessInfo.processInfo.environment
        let executableDirectory = executable.deletingLastPathComponent().path
        let inheritedPath = environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "\(executableDirectory):\(inheritedPath)"
        process.environment = environment

        do {
            try process.run()
        } catch {
            throw UsageClientError.couldNotStart(error.localizedDescription)
        }

        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning {
                process.terminate()
            }
        }

        try sendRequests(to: input.fileHandleForWriting)
        return try readRateLimits(
            from: output.fileHandleForReading,
            process: process,
            timeout: timeout
        )
    }

    private static func sendRequests(to handle: FileHandle) throws {
        let requests: [[String: Any]] = [
            [
                "method": "initialize",
                "id": 1,
                "params": [
                    "clientInfo": [
                        "name": "usage_insight",
                        "title": "UsageInsight",
                        "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.2.1"
                    ]
                ]
            ],
            ["method": "initialized", "params": [:]],
            ["method": "account/read", "id": 2, "params": ["refreshToken": true]],
            ["method": "account/rateLimits/read", "id": 3]
        ]

        for request in requests {
            var data = try JSONSerialization.data(withJSONObject: request)
            data.append(0x0A)
            try handle.write(contentsOf: data)
        }
    }

    private static func readRateLimits(
        from handle: FileHandle,
        process: Process,
        timeout: TimeInterval
    ) throws -> UsageSnapshot {
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        let descriptor = handle.fileDescriptor

        while Date() < deadline {
            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let pollResult = Darwin.poll(&pollDescriptor, 1, 250)

            if pollResult < 0 {
                if errno == EINTR { continue }
                throw UsageClientError.serverStopped
            }

            if pollResult > 0, pollDescriptor.revents & Int16(POLLIN) != 0 {
                // FileHandle.read(upToCount:) may wait for the requested byte
                // count on a live pipe. POSIX read returns the bytes currently
                // available after poll reports the descriptor as readable.
                var bytes = [UInt8](repeating: 0, count: 8_192)
                let bytesRead = Darwin.read(descriptor, &bytes, bytes.count)
                guard bytesRead > 0 else {
                    if !process.isRunning { throw UsageClientError.serverStopped }
                    continue
                }
                buffer.append(contentsOf: bytes.prefix(bytesRead))

                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard !line.isEmpty else { continue }

                    let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
                    guard let id = object?["id"] as? Int, id == 3 else { continue }

                    let envelope: RateLimitsEnvelope
                    do {
                        envelope = try JSONDecoder().decode(RateLimitsEnvelope.self, from: line)
                    } catch {
                        throw UsageClientError.malformedResponse
                    }

                    if let rpcError = envelope.error {
                        throw UsageClientError.rpc(code: rpcError.code, message: rpcError.message)
                    }
                    guard let result = envelope.result,
                          let bucket = result.preferredBucket,
                          bucket.primary != nil || bucket.secondary != nil else {
                        throw UsageClientError.noRateLimit
                    }
                    return UsageSnapshot(
                        bucket: bucket,
                        availableResetCredits: result.rateLimitResetCredits?.availableCount,
                        fetchedAt: Date()
                    )
                }
            }

            if !process.isRunning {
                throw UsageClientError.serverStopped
            }
        }

        throw UsageClientError.timedOut
    }
}
