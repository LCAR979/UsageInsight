import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let displayModeKey = "resetDisplayMode"
    private static let resetFocusKey = "menuBarResetWindowIndex"
    private static let refreshInterval: TimeInterval = 30
    private static let monitorEnabledKey = "resetMonitorEnabled"
    private static let monitorAccountsKey = "resetMonitorAccounts"
    private static let announcementCacheKey = "resetAnnouncementCache"

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let client = CodexAppServerClient()
    private let defaults = UserDefaults.standard

    private var snapshot: UsageSnapshot?
    private var cacheHitRate: CacheHitRate?
    private let selectionMonitor = SelectionMonitor()
    private var selectedChat: SelectedChat?
    private var sessionContext: SessionContext? { selectedChat?.context }
    private var selectionTask: Task<Void, Never>?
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
        selectionTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                let chat = await selectionMonitor.sample(pid: SelectionMonitor.desktopPID)
                if selectedChat != chat {
                    selectedChat = chat
                    updateStatusItem()
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        loadCachedAnnouncement()
        scheduleMonitor()
        refreshUsage()
        checkAnnouncements()
    }

    func applicationWillTerminate(_ notification: Notification) {
        selectionTask?.cancel()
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
            selector: #selector(refreshUsage),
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

    @objc private func refreshUsage() {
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
            cacheHitRate = await Task.detached(priority: .utility) {
                CacheHitRateReader().today()
            }.value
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
            setStatusTitle(latestError == nil ? "GPT …" : "GPT !")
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
        let parts = UsagePresentation.menuBarTitleParts(
            windows: windows,
            mode: displayMode,
            resetWindow: focusedWindow
        )
        let baseTitle = parts.title
        // Leading markers keep the quota numbers first, so their highlight ranges
        // stay at a fixed offset from the start of the title. The context badge is
        // only added once the session is close enough to compaction to act on.
        var titlePrefix = announcementLevel == .early ? "⚠ " : ""
        if let percent = cacheHitRate?.percent {
            titlePrefix += "\(UsagePresentation.cacheRateBadge(percent)) "
        }
        let prefixLength = (titlePrefix as NSString).length
        var contextRange: NSRange?
        if let context = sessionContext, let percent = context.percent, context.reachedWarningThreshold() {
            let badge = "\(UsagePresentation.contextBadge(percent)) "
            contextRange = NSRange(location: prefixLength, length: (badge as NSString).length - 1)
            titlePrefix += badge
        }
        let title = titlePrefix + baseTitle

        // The markers prepend text, so exact ranges shift right by that amount.
        let offset = (title as NSString).length - (baseTitle as NSString).length
        var colorings: [(NSRange, NSColor)] = parts.numberRanges.enumerated().map { index, range in
            let color = usageColor(for: UsagePresentation.remainingPercent(for: windows[index].usedPercent))
            return (NSRange(location: range.location + offset, length: range.length), color)
        }
        if let contextRange, let percent = sessionContext?.percent {
            colorings.append((contextRange, contextColor(for: percent)))
        }
        setStatusTitle(title, colorings: colorings, alertLevel: announcementLevel)

        var details = windows.map { window in
            let label = UsagePresentation.windowLabel(minutes: window.windowDurationMins)
            let left = UsagePresentation.remainingPercentage(for: window.usedPercent)
            return "\(label)   \(left) left   \(UsagePresentation.resetText(for: window, mode: displayMode.toggled))"
        }
        if let percent = cacheHitRate?.percent {
            details.append("Cache today   \(UsagePresentation.cacheRatePercentage(percent))")
        }
        details.append("Context   " + (sessionContext?.percent.map { UsagePresentation.contextPercentage($0) } ?? "—"))
        if announcementLevel == .early { details.append("Click for early reset details") }
        button.toolTip = details.joined(separator: "\n")
    }

    /// Context warns earlier than the quota colors do: compaction was measured to
    /// start around 85% of the window, so 75% is where it becomes worth acting on.
    private func contextColor(for percent: Double) -> NSColor {
        percent >= SessionContext.criticalPercent ? .systemRed : .systemOrange
    }

    private func clamp(_ value: Int, to bound: Int) -> Int {
        min(max(value, 0), bound)
    }

    private func setStatusTitle(
        _ title: String,
        colorings: [(NSRange, NSColor)] = [],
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

        for (range, color) in colorings where range.length > 0 {
            attributedTitle.addAttribute(
                .foregroundColor,
                value: color,
                range: range
            )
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
        let dashboard = actionItem("Usage Dashboard", action: #selector(openUsageDashboard))

        if let snapshot {
            let windows = snapshot.allWindows
            let focus = effectiveResetFocusIndex(windowCount: windows.count)
            for (index, window) in windows.enumerated() {
                let label = UsagePresentation.windowLabel(minutes: window.windowDurationMins)
                let left = UsagePresentation.remainingPercentage(for: window.usedPercent)
                let reset = UsagePresentation.resetText(for: window, mode: displayMode)
                let title = "\(label)    \(left) left" + (reset.isEmpty ? "" : "    ·    Reset \(reset)")
                let row = actionItem(title, action: #selector(setResetFocus(_:)))
                row.state = index == focus ? .on : .off
                row.toolTip = "Show this reset in the menu bar"
                row.tag = index
                menu.addItem(row)
            }
            var details = [snapshot.bucket.planType?.capitalized, "Updated \(timeOnly(snapshot.fetchedAt))"].compactMap { $0 }
            if let count = snapshot.availableResetCredits, count > 0 { details.append("Reset credits: \(count)") }
            dashboard.toolTip = details.joined(separator: " · ")
        }
        if let latestError {
            let error = informationalItem(snapshot == nil ? "Usage unavailable" : "Showing last known usage")
            error.toolTip = latestError.localizedDescription
            menu.addItem(error)
        } else if snapshot == nil {
            menu.addItem(informationalItem("Loading usage…"))
        }

        menu.addItem(.separator())
        if let context = sessionContext, let percent = context.percent {
            let detail = UsagePresentation.contextDetail(promptTokens: context.promptTokens, contextWindow: context.contextWindow)
            menu.addItem(informationalItem("Context    \(UsagePresentation.contextPercentage(percent))    ·    \(detail)"))
        } else {
            menu.addItem(informationalItem("Context    —"))
        }
        if let agents = selectedChat?.agents, !agents.isEmpty {
            let count = agents.filter { $0.state == .working }.count
            let item = NSMenuItem(title: "Agents    \(count) working · \(agents.count) total", action: nil, keyEquivalent: "")
            let list = NSMenu()
            for agent in agents {
                let row = actionItem("\(agent.name.prefix(38))    ·    \(agent.state.rawValue)", action: #selector(openAgent(_:)))
                row.representedObject = agent.id
                row.toolTip = agent.updated.map { "Last activity: \(UsagePresentation.detailedReset($0))" }
                list.addItem(row)
            }
            item.submenu = list
            menu.addItem(item)
        }
        if announcementLevel != .none, announcement?.newestResetPost != nil {
            let text = announcementLevel == .early ? "⚠ Early reset…" : "Reset announcement…"
            menu.addItem(actionItem(text, action: #selector(showAnnouncementDetails)))
        }

        menu.addItem(.separator())
        menu.addItem(dashboard)
        let settings = NSMenu()
        settings.autoenablesItems = false
        let countdown = actionItem("Reset countdown", action: #selector(toggleDisplayModeFromMenu))
        countdown.state = displayMode == .countdown ? .on : .off
        settings.addItem(countdown)
        let monitor = actionItem("Monitor reset announcements", action: #selector(toggleMonitorEnabled))
        monitor.state = monitorEnabled ? .on : .off
        if monitorEnabled, let announcement {
            let status = announcement.sourceErrors.isEmpty ? "All sources healthy" : announcement.sourceErrors.joined(separator: "\n")
            monitor.toolTip = "Updated \(timeOnly(announcement.fetchedAt))\n\(status)"
        }
        settings.addItem(monitor)
        let options = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        options.submenu = settings
        menu.addItem(options)
        menu.addItem(actionItem("Quit", action: #selector(quitApplication)))
        return menu
    }

    @objc private func openAgent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, UUID(uuidString: id) != nil,
              let url = URL(string: "codex://threads/\(id)") else { return }
        NSWorkspace.shared.open(url)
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

    @objc private func toggleMonitorEnabled() {
        monitorEnabled.toggle()
        if monitorEnabled {
            checkAnnouncements()
        } else {
            announcementLevel = .none
        }
        updateStatusItem()
    }

    @objc private func showAnnouncementDetails() {
        guard let post = announcement?.newestResetPost else { return }
        let alert = NSAlert()
        alert.alertStyle = announcementLevel == .early ? .warning : .informational
        alert.messageText = announcementLevel == .early ? "Early Codex reset" : "Codex reset announcement"
        var lines: [String] = []
        if let date = post.effectiveResetAt {
            lines.append("Announced reset: \(UsagePresentation.absoluteReset(date))")
        } else {
            lines.append("Posted: \(UsagePresentation.absoluteReset(post.publishedAt))")
        }
        if let date = snapshot?.primaryWindow?.resetDate {
            lines.append("Scheduled reset: \(UsagePresentation.absoluteReset(date))")
        }
        lines.append("Source: \(post.authorName)")
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "View post")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn, let url = URL(string: post.url) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApplication() {
        NSApplication.shared.terminate(nil)
    }
}
