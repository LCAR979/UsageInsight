import AppKit
import Darwin

@main
enum UsageInsightApplication {
    @MainActor
    static func main() async {
        if CommandLine.arguments.contains("--self-test") {
            do {
                try SelfCheck.run()
            } catch {
                let message = "Self-test failed: \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(message.utf8))
                Darwin.exit(1)
            }
            return
        }

        if CommandLine.arguments.contains("--print-usage") {
            do {
                let snapshot = try await CodexAppServerClient().fetchUsage()
                guard let window = snapshot.primaryWindow else {
                    throw UsageClientError.noRateLimit
                }
                print("Plan: \(snapshot.bucket.planType ?? "unknown")")
                print("Remaining: \(UsagePresentation.remainingPercentage(for: window.usedPercent))")
                print("Window: \(UsagePresentation.windowLabel(minutes: window.windowDurationMins))")
                if let resetDate = window.resetDate {
                    print("Reset date: \(UsagePresentation.detailedReset(resetDate))")
                    print("Countdown: \(UsagePresentation.countdown(to: resetDate))")
                }
            } catch {
                let message = "Live usage check failed: \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(message.utf8))
                Darwin.exit(1)
            }
            return
        }

        if CommandLine.arguments.contains("--check-announcements") {
            let monitor = ResetAnnouncementMonitor()
            let result = await monitor.fetchAnnouncements()
            print("Fetched \(result.posts.count) reset announcement(s) at \(UsagePresentation.detailedReset(result.fetchedAt))")
            for post in result.posts {
                let snippet = post.text.replacingOccurrences(of: "\n", with: " ")
                let trimmed = snippet.count > 140 ? String(snippet.prefix(137)) + "…" : snippet
                print("  - [\(post.source)] \(post.authorName) (@\(post.handle)) · \(UsagePresentation.detailedReset(post.publishedAt)) · signal \(post.signalStrength)")
                print("      \(trimmed)")
                print("      \(post.url)")
            }
            if !result.aggregatorNotes.isEmpty {
                print("Aggregator notes:")
                for note in result.aggregatorNotes {
                    print("  - \(note)")
                }
            }
            if !result.sourceErrors.isEmpty {
                print("Source errors:")
                for error in result.sourceErrors {
                    print("  - \(error)")
                }
            }
            return
        }

        let application = NSApplication.shared
        let applicationDelegate = AppDelegate()
        application.delegate = applicationDelegate
        application.setActivationPolicy(.accessory)
        application.run()
    }
}
