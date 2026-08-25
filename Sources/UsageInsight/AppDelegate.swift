import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let displayModeKey = "resetDisplayMode"
    private static let resetFocusKey = "menuBarResetWindowIndex"
    private static let refreshInterval: TimeInterval = 5 * 60
    private static let monitorEnabledKey = "resetMonitorEnabled"
    private static let monitorAccountsKey = "resetMonitorAccounts"
    private static let announcementCacheKey = "resetAnnouncementCache"

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let client = CodexAppServerClient()
    private let defaults = UserDefaults.standard

    private var snapshot: UsageSnapshot?
    private var displayMode: ResetDisplayMode
    private var latestError: Error?
    private var isRefreshing = false
    private var refreshTimer: Timer?
    private var displayTimer: Timer?

    private var announcement: ResetAnnouncement?
    private var announcementLevel: ResetAlertLevel = .none
    private var monitorTimer: Timer?
    private var isCheckingAnnouncements = false

    override init() {
        displayMode = ResetDisplayMode(
            rawValue: UserDefaults.standard.string(forKey: Self.displayModeKey) ?? ""
        ) ?? .date
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureStatusItem()
        scheduleTimers()
        loadCachedAnnouncement()
        scheduleMonitor()
        refreshUsage()
        checkAnnouncements()
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        displayTimer?.invalidate()
        monitorTimer?.invalidate()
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
        if announcementLevel == .early {
            showAnnouncementDetails()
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
                updateAnnouncementLevel()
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

        guard let snapshot else {
            setStatusTitle("GPT !")
            button.toolTip = latestError?.localizedDescription ?? "ChatGPT usage is unavailable."
            return
        }

        let windows = snapshot.allWindows
        guard !windows.isEmpty else {
            setStatusTitle("GPT !")
            button.toolTip = latestError?.localizedDescription ?? "ChatGPT usage is unavailable."
            return
        }

        let focusedIndex = effectiveResetFocusIndex(windowCount: windows.count)
        let focusedWindow = windows[focusedIndex]
        let baseTitle = UsagePresentation.menuBarTitle(
            windows: windows,
            mode: displayMode,
            resetWindow: focusedWindow
        )
        let title = announcementLevel == .early ? "⚠ \(baseTitle)" : baseTitle

        let colorings = windows.map { window in
            (UsagePresentation.menuBarNumber(for: window),
             UsagePresentation.remainingPercent(for: window.usedPercent))
        }
        setStatusTitle(title, colorings: colorings, alertLevel: announcementLevel)

        let details = windows.enumerated().map { index, window in
            let label = UsagePresentation.windowLabel(minutes: window.windowDurationMins)
            let remaining = UsagePresentation.remainingPercentage(for: window.usedPercent)
            let focused = index == focusedIndex ? " (menu-bar reset)" : ""
            if let resetDate = window.resetDate {
                return "\(label) window\(focused): \(remaining) remaining, resets \(UsagePresentation.detailedReset(resetDate))"
            }
            return "\(label) window\(focused): \(remaining) remaining"
        }
        let prefix: String
        switch announcementLevel {
        case .early:
            prefix = "⚠ Early Codex reset announced — click for details. "
        case .info:
            prefix = "Reset announcement detected — see right-click menu. "
        case .none:
            prefix = ""
        }
        button.toolTip = prefix + details.joined(separator: "; ") +
            ". Left-click to switch reset display; right-click for details."
    }

    private func clamp(_ value: Int, to bound: Int) -> Int {
        min(max(value, 0), bound)
    }

    private func setStatusTitle(
        _ title: String,
        colorings: [(String, Double)] = [],
        alertLevel: ResetAlertLevel = .none
    ) {
        guard let button = statusItem.button else { return }

        let attributedTitle = NSMutableAttributedString(
            string: title,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(
                    ofSize: NSFont.systemFontSize,
                    weight: .medium
                ),
                .foregroundColor: NSColor.labelColor
            ]
        )

        for (text, remainingPercent) in colorings where !text.isEmpty {
            for range in ranges(of: text, in: title) {
                attributedTitle.addAttribute(
                    .foregroundColor,
                    value: usageColor(for: remainingPercent),
                    range: range
                )
            }
        }

        if alertLevel == .early {
            let markerRange = (title as NSString).range(of: "⚠")
            if markerRange.location != NSNotFound {
                attributedTitle.addAttribute(
                    .foregroundColor,
                    value: NSColor.systemOrange,
                    range: markerRange
                )
            }
        }

        button.attributedTitle = attributedTitle
    }

    private func ranges(of needle: String, in text: String) -> [NSRange] {
        let full = (text as NSString)
        var ranges: [NSRange] = []
        var location = 0
        while location < full.length {
            let found = full.range(of: needle, options: [], range: NSRange(location: location, length: full.length - location))
            if found.location == NSNotFound { break }
            ranges.append(found)
            location = found.location + found.length
        }
        return ranges
    }

    /// Index of the window whose reset is shown in the menu bar. Defaults to the
    /// **weekly/longest** window for plans with more than one quota, because the
    /// next-week reset is what's most relevant for planning. An explicit choice
    /// via the right-click menu is remembered.
    private func effectiveResetFocusIndex(windowCount: Int) -> Int {
        guard windowCount > 0 else { return 0 }
        if let stored = defaults.object(forKey: Self.resetFocusKey) as? Int,
           stored >= 0, stored < windowCount {
            return stored
        }
        return windowCount - 1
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

            if snapshot.allWindows.count > 1 {
                let focusMenu = NSMenu()
                let currentFocus = effectiveResetFocusIndex(windowCount: snapshot.allWindows.count)
                for (index, window) in snapshot.allWindows.enumerated() {
                    let label = UsagePresentation.windowLabel(minutes: window.windowDurationMins)
                    let resetText = window.resetDate.map {
                        UsagePresentation.detailedReset($0)
                    } ?? "unknown"
                    let item = actionItem("\(label) window — resets \(resetText)", action: #selector(setResetFocus(_:)))
                    item.tag = index
                    item.state = currentFocus == index ? .on : .off
                    focusMenu.addItem(item)
                }
                let focusItem = NSMenuItem(title: "Menu bar reset shows", action: nil, keyEquivalent: "")
                focusItem.submenu = focusMenu
                menu.addItem(focusItem)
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

        if let announcement, announcementLevel != .none, let post = announcement.newestResetPost {
            menu.addItem(.separator())
            let header = informationalItem(announcementLevel == .early
                ? "⚠ Early reset announced"
                : "Reset announcement detected")
            header.attributedTitle = NSAttributedString(
                string: header.title,
                attributes: [.foregroundColor: NSColor.systemOrange]
            )
            menu.addItem(header)
            menu.addItem(informationalItem("By: \(post.authorName) (@\(post.handle))"))
            if let announced = announcement.announcedResetAt {
                menu.addItem(informationalItem("Announced reset: \(UsagePresentation.detailedReset(announced))"))
            }
            if let theoretical = snapshot?.primaryWindow?.resetDate {
                menu.addItem(informationalItem("Your scheduled reset: \(UsagePresentation.detailedReset(theoretical))"))
            }
            menu.addItem(informationalItem("Posted: \(timeOnly(post.publishedAt)) · \(post.source)"))
            for note in announcement.aggregatorNotes.prefix(2) {
                menu.addItem(informationalItem(note))
            }
            menu.addItem(actionItem("Open Announcement", action: #selector(openAnnouncement)))
        }

        menu.addItem(.separator())
        let monitorItem = NSMenuItem(title: "Reset Monitor", action: nil, keyEquivalent: "")
        monitorItem.submenu = buildResetMonitorMenu()
        menu.addItem(monitorItem)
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

    @objc private func setResetFocus(_ sender: NSMenuItem) {
        guard let snapshot, sender.tag >= 0, sender.tag < snapshot.allWindows.count else {
            return
        }
        defaults.set(sender.tag, forKey: Self.resetFocusKey)
        updateStatusItem()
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

    // MARK: - Reset announcement monitor

    private var monitorEnabled: Bool {
        get { defaults.object(forKey: Self.monitorEnabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.monitorEnabledKey) }
    }

    private var monitoredAccounts: [String] {
        let stored = defaults.stringArray(forKey: Self.monitorAccountsKey) ?? []
        return stored.isEmpty ? ResetAnnouncementMonitor.defaultAccounts : stored
    }

    private func scheduleMonitor() {
        monitorTimer = Timer.scheduledTimer(
            timeInterval: 10 * 60,
            target: self,
            selector: #selector(monitorTimerFired),
            userInfo: nil,
            repeats: true
        )
    }

    @objc private func monitorTimerFired() {
        checkAnnouncements()
    }

    private func checkAnnouncements() {
        guard monitorEnabled else {
            announcementLevel = .none
            updateStatusItem()
            return
        }
        guard !isCheckingAnnouncements else { return }
        isCheckingAnnouncements = true

        let monitor = ResetAnnouncementMonitor(accounts: monitoredAccounts)
        Task { [weak self] in
            let result = await monitor.fetchAnnouncements()
            guard let self else { return }
            announcement = result
            updateAnnouncementLevel()
            cacheAnnouncement()
            updateStatusItem()
            isCheckingAnnouncements = false
        }
    }

    private func updateAnnouncementLevel() {
        guard monitorEnabled else {
            announcementLevel = .none
            return
        }
        announcementLevel = ResetAnnouncementMonitor.assessLevel(
            posts: announcement?.posts ?? [],
            theoreticalResetAt: snapshot?.primaryWindow?.resetDate,
            windowDurationMins: snapshot?.primaryWindow?.windowDurationMins
        )
    }

    private func loadCachedAnnouncement() {
        guard let data = defaults.data(forKey: Self.announcementCacheKey),
              let cached = try? JSONDecoder().decode(ResetAnnouncement.self, from: data) else {
            return
        }
        announcement = cached
        updateAnnouncementLevel()
    }

    private func cacheAnnouncement() {
        guard let announcement else {
            defaults.removeObject(forKey: Self.announcementCacheKey)
            return
        }
        if let data = try? JSONEncoder().encode(announcement) {
            defaults.set(data, forKey: Self.announcementCacheKey)
        }
    }

    @objc private func refreshAnnouncementsNow() {
        checkAnnouncements()
    }

    @objc private func toggleMonitorEnabled() {
        monitorEnabled.toggle()
        if monitorEnabled {
            checkAnnouncements()
        } else {
            announcementLevel = .none
        }
        updateStatusItem()
    }

    @objc private func editMonitoredAccounts() {
        let alert = NSAlert()
        alert.messageText = "Reset announcement monitor accounts"
        alert.informativeText = "Bluesky handles to watch, comma-separated. They mirror the X accounts that announce Codex/ChatGPT usage resets (default: two mirrors of Tibo, @thsottiaux)."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.stringValue = monitoredAccounts.joined(separator: ", ")
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let handles = field.stringValue
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        defaults.set(handles, forKey: Self.monitorAccountsKey)
        checkAnnouncements()
    }

    @objc private func openAnnouncement() {
        guard let url = announcement?.newestResetPost.flatMap({ URL(string: $0.url) }) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func showAnnouncementDetails() {
        guard let announcement, let post = announcement.newestResetPost else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Early Codex reset announced"
        alert.addButton(withTitle: "Open Announcement")
        alert.addButton(withTitle: "OK")

        var info = "A reset was announced that is earlier than your scheduled reset — your usage plan may reset sooner than expected.\n\n"
        if let announced = announcement.announcedResetAt {
            info += "• Announced reset: \(UsagePresentation.detailedReset(announced))\n"
        }
        if let theoretical = snapshot?.primaryWindow?.resetDate {
            info += "• Your scheduled reset: \(UsagePresentation.detailedReset(theoretical))\n"
        }
        info += "• Source: \(post.authorName) (@\(post.handle)) · \(post.source)\n"
        info += "• Posted: \(UsagePresentation.detailedReset(post.publishedAt))\n\n"
        info += "\"\(post.text)\""
        for note in announcement.aggregatorNotes {
            info += "\n\n\(note)"
        }
        alert.informativeText = info

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let url = URL(string: post.url) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func buildResetMonitorMenu() -> NSMenu {
        let menu = NSMenu()

        let enabledItem = NSMenuItem(title: "Monitor reset announcements", action: #selector(toggleMonitorEnabled), keyEquivalent: "")
        enabledItem.target = self
        enabledItem.state = monitorEnabled ? .on : .off
        menu.addItem(enabledItem)

        let refreshItem = actionItem("Refresh Announcements Now", action: #selector(refreshAnnouncementsNow))
        refreshItem.isEnabled = !isCheckingAnnouncements
        menu.addItem(refreshItem)
        menu.addItem(actionItem("Edit Monitored Accounts…", action: #selector(editMonitoredAccounts)))

        if let announcement {
            menu.addItem(.separator())
            menu.addItem(informationalItem("Updated: \(timeOnly(announcement.fetchedAt))"))
            if announcement.sourceErrors.isEmpty {
                menu.addItem(informationalItem("All sources healthy"))
            } else {
                for error in announcement.sourceErrors.prefix(2) {
                    menu.addItem(informationalItem(error))
                }
            }
        }
        return menu
    }

    @objc private func quitApplication() {
        NSApplication.shared.terminate(nil)
    }
}
