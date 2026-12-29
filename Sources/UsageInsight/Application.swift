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
                guard !snapshot.allWindows.isEmpty else {
                    throw UsageClientError.noRateLimit
                }
                print("Plan: \(snapshot.bucket.planType ?? "unknown")")
                for (index, window) in snapshot.allWindows.enumerated() {
                    let label = snapshot.allWindows.count > 1
                        ? "\(index == 0 ? "Primary" : "Secondary") window (\(UsagePresentation.windowLabel(minutes: window.windowDurationMins)))"
                        : "Window (\(UsagePresentation.windowLabel(minutes: window.windowDurationMins)))"
                    print("\(label): \(UsagePresentation.remainingPercentage(for: window.usedPercent)) remaining")
                    if let resetDate = window.resetDate {
                        print("  Reset date: \(UsagePresentation.detailedReset(resetDate))")
                        print("  Countdown: \(UsagePresentation.countdown(to: resetDate))")
                    }
                }
            } catch {
                let message = "Live usage check failed: \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(message.utf8))
                Darwin.exit(1)
            }
            return
        }

        if CommandLine.arguments.contains("--print-context") {
            if let context = await SelectionMonitor().sample(pid: SelectionMonitor.desktopPID)?.context, let percent = context.percent {
                print("Selected chat context: \(UsagePresentation.contextPercentage(percent))")
                print("  Prompt tokens: \(context.promptTokens)")
                print("  Context window: \(context.contextWindow)")
                print("  Last activity: \(UsagePresentation.detailedReset(context.updatedAt))")
                if context.reachedWarningThreshold() {
                    print("  Near auto-compaction — consider handing off to a new session.")
                }
            } else {
                print("No context available for the selected Codex chat.")
            }
            return
        }

        if CommandLine.arguments.contains("--print-cache-rate") {
            let rate = CacheHitRateReader().today()
            if let percent = rate.percent {
                print("Cache hit rate today: \(UsagePresentation.cacheRatePercentage(percent))")
                print("  Prompt tokens: \(rate.promptTokens)")
                print("  Cached reads: \(rate.cachedTokens)")
            } else {
                print("No cache activity recorded today yet.")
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
                print("  - [\(post.source)] \(post.displayAuthor) (@\(post.handle)) · \(UsagePresentation.detailedReset(post.publishedAt)) · signal \(post.signalStrength)")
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
