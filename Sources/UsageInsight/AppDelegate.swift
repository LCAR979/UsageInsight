import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let refreshInterval: TimeInterval = 30
    private static let fulfilledResetKey = "fulfilledEarlyResetDeadline"
    private static let fulfilledPostKey = "fulfilledEarlyResetPost"
    private static let monitorEnabledKey = "resetMonitorEnabled"
    private static let monitorAccountsKey = "resetMonitorAccounts"
    private static let announcementCacheKey = "resetAnnouncementCache.v2"

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let client = CodexAppServerClient()
    private let defaults = UserDefaults.standard

    private var snapshot: UsageSnapshot?
    private let cacheMonitor = CacheMonitor()
    private var cacheHitRate: CacheHitRate?
    private let selectionMonitor = SelectionMonitor()
    private var selectedChat: SelectedChat?
    private var sessionContext: SessionContext? { selectedChat?.context }
    private var selectionTask: Task<Void, Never>?
    private var latestError: Error?
    private var isRefreshing = false
    private var refreshTimer: Timer?

    private var announcement: ResetAnnouncement?
    private var resetTimer: Timer?
    private var refreshAfterReset = false
    private static let envelope: NSImage? = {
        guard let image = NSImage(systemSymbolName: "envelope.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium).applying(.init(paletteColors: [.systemBlue])))
            else { return nil }
        // AppKit renders symbol state images as monochrome templates.
        return NSImage(size: NSSize(width: 13, height: 13), flipped: false) { rect in
            let scale = min(rect.width / image.size.width, rect.height / image.size.height)
            let width = image.size.width * scale
            let height = image.size.height * scale
            image.draw(in: NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
            return true
        }
    }()
    private var monitorTimer: Timer?
    private var isCheckingAnnouncements = false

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
        resetTimer?.invalidate()
        monitorTimer?.invalidate()
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }

        button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        button.title = "…"
        button.toolTip = "Loading ChatGPT usage…"
        button.target = self
        button.action = #selector(showContextMenu(_:))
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
    }

    @objc private func refreshUsage() {
        guard !isRefreshing else { return }
        isRefreshing = true
        if snapshot == nil {
            statusItem.button?.title = "…"
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                acceptUsage(try await client.fetchUsage())
            } catch {
                latestError = error
            }
            cacheHitRate = await cacheMonitor.today()
            isRefreshing = false
            updateStatusItem()
            if refreshAfterReset {
                refreshAfterReset = false
                refreshUsage()
            }
        }
    }

    private func acceptUsage(_ fresh: UsageSnapshot) {
        if fresh.observedReset(since: snapshot), let post = pendingResetPost {
            if let deadline = post.effectiveResetAt {
                defaults.set(deadline, forKey: Self.fulfilledResetKey)
            } else {
                defaults.set(post.url, forKey: Self.fulfilledPostKey)
            }
        }
        snapshot = fresh
        latestError = nil
    }

    private func scheduleResetBoundary(_ date: Date?, now: Date) {
        let boundary = date.map { $0.timeIntervalSince(now) > UsagePresentation.clockHorizon
            ? $0.addingTimeInterval(-UsagePresentation.clockHorizon) : $0 }
        guard resetTimer?.fireDate != boundary else { return }
        resetTimer?.invalidate()
        resetTimer = nil
        guard let boundary, let date else { return }
        let timer = Timer(fireAt: boundary, interval: 0, target: self,
                          selector: #selector(resetBoundaryReached(_:)), userInfo: date, repeats: false)
        resetTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func resetBoundaryReached(_ timer: Timer) {
        guard timer === resetTimer, let date = timer.userInfo as? Date else { return }
        resetTimer = nil
        updateStatusItem()
        if date <= Date() {
            if isRefreshing { refreshAfterReset = true } else { refreshUsage() }
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }

        let now = Date()
        let post = earlyResetPost
        let earlyReset = post.map(EarlyResetTiming.init(post:))
        scheduleResetBoundary(earlyReset?.boundary, now: now)
        guard let snapshot else {
            button.title = latestError == nil ? "…" : "!"
            button.toolTip = latestError?.localizedDescription ?? "ChatGPT usage is unavailable."
            return
        }

        let windows = snapshot.allWindows
        guard !windows.isEmpty else {
            button.title = "!"
            button.toolTip = latestError?.localizedDescription ?? "ChatGPT usage is unavailable."
            return
        }

        button.attributedTitle = UsagePresentation.menuBarTitle(
            windows: windows, context: sessionContext, stale: latestError != nil, earlyReset: earlyReset, now: now
        )

        var details = windows.map { window in
            let label = UsagePresentation.windowLabel(minutes: window.windowDurationMins)
            let left = UsagePresentation.remainingPercentage(for: window.usedPercent)
            let reset = UsagePresentation.resetDetails(
                for: window, in: snapshot, announcement: post, now: now
            ).map { $0.1 }
            return (["\(label)   \(left) left"] + reset).joined(separator: "   ")
        }
        if let percent = cacheHitRate?.percent {
            details.append("Cache today   \(UsagePresentation.cacheRatePercentage(percent))")
        }
        details.append("Context   " + (sessionContext?.percent.map { UsagePresentation.contextPercentage($0) } ?? "—"))
        var account = [snapshot.bucket.planType?.capitalized, "Updated \(timeOnly(snapshot.fetchedAt))"].compactMap { $0 }
        if let count = snapshot.availableResetCredits, count > 0 { account.append("Reset credits: \(count)") }
        details.append(account.joined(separator: " · "))
        if let latestError { details.append(latestError.localizedDescription) }
        button.toolTip = details.joined(separator: "\n")
    }

    @objc private func showContextMenu(_ button: NSStatusBarButton) {
        let menu = buildContextMenu()
        guard let frame = statusFrame(button, size: menu.size) else { return }
        // NSMenu positions its content. The macOS 26 material extends 5 pt above it.
        let inset: CGFloat
        if #available(macOS 26, *) { inset = 5 } else { inset = 0 }
        let x = NSApp.userInterfaceLayoutDirection == .rightToLeft ? frame.maxX : frame.minX
        menu.popUp(positioning: nil, at: NSPoint(x: x, y: frame.maxY - inset), in: nil)
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let now = Date()
        let post = earlyResetPost
        if let snapshot {
            for window in snapshot.allWindows {
                let label = window.windowDurationMins == 10_080
                    ? "Weekly" : UsagePresentation.windowLabel(minutes: window.windowDurationMins)
                let left = UsagePresentation.remainingPercentage(for: window.usedPercent)
                let remaining = UsagePresentation.remainingPercent(for: window.usedPercent)
                menu.addItem(summaryItem(
                    label, "\(left) left", color: UsagePresentation.quotaColor(remaining, stale: latestError != nil),
                    details: UsagePresentation.resetDetails(
                        for: window, in: snapshot, announcement: post, now: now
                    )
                ))
            }
        } else {
            menu.addItem(summaryItem("Usage", latestError == nil ? "…" : "Unavailable", color: .secondaryLabelColor))
        }

        menu.addItem(.separator())
        let percent = sessionContext?.percent
        var tokens: [(String, String)] = []
        if let context = sessionContext, context.contextWindow > 0 {
            tokens.append(("Tokens", UsagePresentation.contextDetail(promptTokens: context.promptTokens, contextWindow: context.contextWindow)))
        }
        menu.addItem(summaryItem(
            "Context", percent.map(UsagePresentation.contextPercentage) ?? "—",
            color: percent.map(UsagePresentation.contextColor) ?? .secondaryLabelColor, details: tokens
        ))
        let cache = cacheHitRate?.percent.map(UsagePresentation.cacheRatePercentage) ?? "—"
        menu.addItem(summaryItem("Cache hit today", cache))
        if let agents = selectedChat?.agents, let title = UsagePresentation.agentMenuTitle(agents) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let list = NSMenu()
            for agent in agents {
                let name = UsagePresentation.agentMenuName(agent.name, font: list.font)
                let row = actionItem("\(name) · \(agent.state.rawValue)", action: #selector(openAgent(_:)))
                row.representedObject = agent.id
                let activity = agent.updated.map { "Last activity: \(UsagePresentation.detailedReset($0))" }
                row.toolTip = [agent.name, activity].compactMap { $0 }.joined(separator: "\n")
                list.addItem(row)
            }
            item.submenu = list
            menu.addItem(item)
        }
        menu.addItem(.separator())
        if let post {
            let notice = actionItem("Early reset…", action: #selector(showAnnouncementDetails))
            notice.offStateImage = Self.envelope
            notice.representedObject = post
            menu.addItem(notice)
            menu.addItem(.separator())
        }
        let monitor = actionItem("Monitor resets", action: #selector(toggleMonitorEnabled))
        // Keep AppKit from collapsing the state column when the only toggle is off.
        monitor.offStateImage = NSImage(size: NSSize(width: 13, height: 13))
        monitor.state = monitorEnabled ? .on : .off
        if monitorEnabled, let announcement {
            let status = announcement.sourceErrors.isEmpty ? "All sources healthy" : announcement.sourceErrors.joined(separator: "\n")
            monitor.toolTip = "Updated \(timeOnly(announcement.fetchedAt))\n\(status)"
        }
        menu.addItem(monitor)
        menu.addItem(.separator())
        menu.addItem(actionItem("About", action: #selector(showAbout)))
        menu.addItem(actionItem("Quit", action: #selector(quitApplication)))
        return menu
    }

    @objc private func openAgent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, UUID(uuidString: id) != nil,
              let url = URL(string: "codex://threads/\(id)") else { return }
        NSWorkspace.shared.open(url)
    }

    private func summaryItem(
        _ label: String, _ value: String, color: NSColor = .labelColor, details: [(String, String)] = []
    ) -> NSMenuItem {
        let rows = [(label, value)] + details
        let item = informationalItem("")
        item.setAccessibilityLabel(rows.map { "\($0) \($1)" }.joined(separator: ", "))
        let grid = NSGridView(views: rows.enumerated().map { index, row in
            let key = NSTextField(labelWithString: row.0)
            let reading = NSTextField(labelWithString: row.1)
            let size = index == 0 ? NSFont.systemFontSize : NSFont.smallSystemFontSize
            key.font = .systemFont(ofSize: size)
            reading.font = .monospacedDigitSystemFont(ofSize: size, weight: index == 0 ? .medium : .regular)
            if index == 0 {
                reading.textColor = NSColor(name: nil) { appearance in
                    if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                        return color.blended(withFraction: 0.16, of: .white) ?? color
                    }
                    return color.blended(withFraction: 0.44, of: .black) ?? color
                }
            } else {
                key.textColor = .secondaryLabelColor
                reading.textColor = .secondaryLabelColor
            }
            reading.alignment = .right
            return [key, reading]
        })
        grid.columnSpacing = 12
        grid.rowSpacing = 2
        grid.rowAlignment = .firstBaseline
        // Match the native menu title inset, including the checkmark column.
        grid.column(at: 0).leadingPadding = 24
        grid.column(at: 1).trailingPadding = 16
        grid.column(at: 1).xPlacement = .trailing
        grid.row(at: 0).topPadding = 4
        grid.row(at: rows.count - 1).bottomPadding = 4
        let size = grid.fittingSize
        grid.setFrameSize(NSSize(width: max(198, ceil(size.width)), height: ceil(size.height)))
        item.view = grid
        return item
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
        formatter.timeZone = UsageTime.calendar.timeZone
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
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
            cacheAnnouncement()
            updateStatusItem()
            isCheckingAnnouncements = false
        }
    }

    private var earlyResetPost: AnnouncementPost? {
        guard latestError == nil, let post = pendingResetPost,
              defaults.string(forKey: Self.fulfilledPostKey) != post.url else { return nil }
        if let deadline = post.effectiveResetAt,
           defaults.object(forKey: Self.fulfilledResetKey) as? Date == deadline { return nil }
        return post
    }

    private var pendingResetPost: AnnouncementPost? {
        guard monitorEnabled, let announcement,
              let window = snapshot?.announcementWindow,
              ResetAnnouncementMonitor.assessLevel(
                posts: announcement.posts, theoreticalResetAt: window.resetDate,
                windowDurationMins: window.windowDurationMins
              ) == .early else { return nil }
        return announcement.newestResetPost
    }

    private func loadCachedAnnouncement() {
        guard let data = defaults.data(forKey: Self.announcementCacheKey),
              let cached = try? JSONDecoder().decode(ResetAnnouncement.self, from: data) else {
            return
        }
        announcement = cached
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
        }
        updateStatusItem()
    }

    @objc private func showAnnouncementDetails(_ sender: NSMenuItem) {
        guard let post = sender.representedObject as? AnnouncementPost else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.icon = NSImage(systemSymbolName: "envelope.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.systemBlue]))
        alert.messageText = "Early Codex reset"
        var lines: [String] = []
        if let date = post.effectiveResetAt {
            lines.append("Announced reset: \(UsagePresentation.absoluteReset(date))")
            lines.append("Time left: \(UsagePresentation.countdown(to: date))")
            if let scheduled = snapshot?.announcementWindow?.resetDate {
                lines.append("Scheduled reset: \(UsagePresentation.absoluteReset(scheduled))")
            }
        } else {
            if let day = post.resetDay, day.end > Date() {
                let details = UsagePresentation.dayDetails(day, now: Date())
                lines.append(contentsOf: details.map { "\($0.0): \($0.1)" })
            } else {
                lines.append(post.text)
            }
        }
        lines.append("Author: \(post.displayAuthor)")
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "View post")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn, let url = URL(string: post.url) {
            NSWorkspace.shared.open(url)
        }
    }

    private lazy var aboutWindow = AboutWindow()

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        aboutWindow.makeKeyAndOrderFront(nil)
    }

    @objc private func quitApplication() {
        NSApplication.shared.terminate(nil)
    }
}
