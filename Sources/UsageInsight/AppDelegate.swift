import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let displayModeKey = "resetDisplayMode"
    private static let refreshInterval: TimeInterval = 5 * 60

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let client = CodexAppServerClient()
    private let defaults = UserDefaults.standard

    private var snapshot: UsageSnapshot?
    private var displayMode: ResetDisplayMode
    private var latestError: Error?
    private var isRefreshing = false
    private var refreshTimer: Timer?
    private var displayTimer: Timer?

    override init() {
        displayMode = ResetDisplayMode(
            rawValue: UserDefaults.standard.string(forKey: Self.displayModeKey) ?? ""
        ) ?? .date
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureStatusItem()
        scheduleTimers()
        refreshUsage()
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        displayTimer?.invalidate()
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }

        button.image = nil
        button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        setStatusTitle("GPT …")
        button.toolTip = "Loading ChatGPT usage…"
        button.target = self
        button.action = #selector(statusItemPressed(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func scheduleTimers() {
        refreshTimer = Timer.scheduledTimer(
            timeInterval: Self.refreshInterval,
            target: self,
            selector: #selector(refreshNow),
            userInfo: nil,
            repeats: true
        )
        displayTimer = Timer.scheduledTimer(
            timeInterval: 30,
            target: self,
            selector: #selector(updateDisplayTimerFired),
            userInfo: nil,
            repeats: true
        )
    }

    @objc private func statusItemPressed(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu(relativeTo: sender)
            return
        }
        toggleDisplayMode()
    }

    @objc private func updateDisplayTimerFired() {
        updateStatusItem()
    }

    @objc private func refreshNow() {
        refreshUsage()
    }

    private func refreshUsage() {
        guard !isRefreshing else { return }
        isRefreshing = true
        if snapshot == nil {
            setStatusTitle("GPT …")
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                let freshSnapshot = try await client.fetchUsage()
                snapshot = freshSnapshot
                latestError = nil
            } catch {
                latestError = error
            }
            isRefreshing = false
            updateStatusItem()
        }
    }

    private func toggleDisplayMode() {
        displayMode = displayMode.toggled
        defaults.set(displayMode.rawValue, forKey: Self.displayModeKey)
        updateStatusItem()
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }

        if let window = snapshot?.primaryWindow {
            let remainingPercent = UsagePresentation.remainingPercent(for: window.usedPercent)
            setStatusTitle(
                UsagePresentation.menuBarTitle(for: window, mode: displayMode),
                remainingPercent: remainingPercent
            )
            let resetDescription = window.resetDate.map {
                UsagePresentation.detailedReset($0)
            } ?? "unknown"
            button.toolTip = "Codex usage: \(UsagePresentation.percentage(remainingPercent)) remaining. Resets \(resetDescription). Left-click to switch reset display; right-click for details."
        } else {
            setStatusTitle("GPT !")
            button.toolTip = latestError?.localizedDescription ?? "ChatGPT usage is unavailable."
        }
    }

    private func setStatusTitle(_ title: String, remainingPercent: Double? = nil) {
        guard let button = statusItem.button else { return }

        let font = NSFont.monospacedDigitSystemFont(
            ofSize: NSFont.systemFontSize,
            weight: .medium
        )
        let attributedTitle = NSMutableAttributedString(
            string: title,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor
            ]
        )

        if let remainingPercent {
            let percentage = UsagePresentation.percentage(remainingPercent)
            let range = (title as NSString).range(of: percentage)
            if range.location != NSNotFound {
                attributedTitle.addAttribute(
                    .foregroundColor,
                    value: usageColor(for: remainingPercent),
                    range: range
                )
            }
        }

        button.attributedTitle = attributedTitle
    }

    private func usageColor(for remainingPercent: Double) -> NSColor {
        switch remainingPercent {
        case 50...:
            return .systemGreen
        case 20...:
            return .systemOrange
        default:
            return .systemRed
        }
    }

    private func showContextMenu(relativeTo button: NSStatusBarButton) {
        let menu = buildContextMenu()
        menu.popUp(
            positioning: nil,
            at: NSPoint(x: 0, y: button.bounds.minY - 4),
            in: button
        )
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if let snapshot {
            let title = snapshot.bucket.limitName ?? "ChatGPT / Codex usage"
            menu.addItem(informationalItem(title))

            for (index, window) in snapshot.allWindows.enumerated() {
                let name = snapshot.allWindows.count > 1
                    ? "\(index == 0 ? "Primary" : "Secondary") (\(UsagePresentation.windowLabel(minutes: window.windowDurationMins)))"
                    : "\(UsagePresentation.windowLabel(minutes: window.windowDurationMins)) window"
                menu.addItem(informationalItem("\(name): \(UsagePresentation.remainingPercentage(for: window.usedPercent)) remaining"))
                if let resetDate = window.resetDate {
                    menu.addItem(informationalItem("  Resets: \(UsagePresentation.detailedReset(resetDate))"))
                    menu.addItem(informationalItem("  Remaining: \(UsagePresentation.countdown(to: resetDate))"))
                }
            }

            if let planType = snapshot.bucket.planType, !planType.isEmpty {
                menu.addItem(informationalItem("Plan: \(planType.capitalized)"))
            }
            if let count = snapshot.availableResetCredits, count > 0 {
                menu.addItem(informationalItem("Available reset credits: \(count)"))
            }
            menu.addItem(informationalItem("Updated: \(timeOnly(snapshot.fetchedAt))"))
        } else if let latestError {
            menu.addItem(informationalItem("Usage unavailable"))
            menu.addItem(informationalItem(latestError.localizedDescription))
        } else {
            menu.addItem(informationalItem("Loading ChatGPT usage…"))
        }

        menu.addItem(.separator())

        let toggleTitle = displayMode == .date
            ? "Show reset countdown"
            : "Show reset date"
        menu.addItem(actionItem(toggleTitle, action: #selector(toggleDisplayModeFromMenu)))

        let refreshItem = actionItem("Refresh Now", action: #selector(refreshNow))
        refreshItem.keyEquivalent = "r"
        refreshItem.isEnabled = !isRefreshing
        menu.addItem(refreshItem)

        menu.addItem(actionItem("Open Usage Dashboard", action: #selector(openUsageDashboard)))
        menu.addItem(actionItem("Locate Codex CLI…", action: #selector(locateCodexCLI)))

        menu.addItem(.separator())
        menu.addItem(actionItem("Quit UsageInsight", action: #selector(quitApplication)))
        return menu
    }

    private func informationalItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = true
        return item
    }

    private func timeOnly(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }

    @objc private func toggleDisplayModeFromMenu() {
        toggleDisplayMode()
    }

    @objc private func openUsageDashboard() {
        guard let url = URL(string: "https://chatgpt.com/codex/settings/usage") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func locateCodexCLI() {
        let panel = NSOpenPanel()
        panel.title = "Locate the Codex CLI executable"
        panel.message = "Choose the codex executable. The path is stored locally in UserDefaults."
        panel.prompt = "Choose Codex"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true

        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                latestError = UsageClientError.couldNotStart("The selected file is not executable.")
                updateStatusItem()
                return
            }
            CodexLocator().save(url: url)
            snapshot = nil
            latestError = nil
            refreshUsage()
        }
    }

    @objc private func quitApplication() {
        NSApplication.shared.terminate(nil)
    }
}
