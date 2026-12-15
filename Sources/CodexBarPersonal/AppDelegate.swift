import AppKit
import PersonalCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let menu = NSMenu()
    private var statusItem: NSStatusItem?
    private let grid = ProviderGridView()
    private let gridItem = NSMenuItem()
    /// `--demo` shows fictional quotas for screenshots, with its own preferences and no network or agy.
    private let demo = CommandLine.arguments.contains("--demo")
    private lazy var defaults = self.demo ? UserDefaults(suiteName: "dev.yuri.CodexBarPersonal.demo") ?? .standard
        : .standard
    private lazy var settings = PersonalSettings.load(from: self.defaults)
    private var menuOpen = false
    private var reopeningForTab = false
    private var focusedModel: NewModel?

    private var proxy: ProxyClient?
    private var snapshot: QuotaSnapshot?
    private var proxyError: String?
    private var refreshTask: Task<Void, Never>?
    /// Antigravity comes from Proxyhub, which holds every account's readings; the local agy is the fallback.
    private var antigravityProxy: AntigravityProxyClient?
    private var antigravity: AntigravityClient?
    private var antigravityPool: AntigravityPool?
    private var antigravityTask: Task<Void, Never>?
    private var antigravityError: String?
    private var timer: Timer?
    private var lastAttempt: Date?
    /// Models Proxyhub's model watch announced. The menu bar item blinks until the menu opens after a new one.
    private static let newModelsInterval: TimeInterval = 30
    private static let newModelsStateKey = "modelAnnouncements"
    private static let legacyModelMarkKey = "newModelsSeenThrough"
    private var newModelsClient: NewModelsClient?
    private var newModels: [NewModel] = []
    private var newModelsTask: Task<Void, Never>?
    private var newModelsTimer: Timer?
    private var modelNotificationsTask: Task<Void, Never>?
    private lazy var modelAnnouncements = self.defaults.data(forKey: Self.newModelsStateKey)
        .flatMap { try? JSONDecoder().decode(ModelAnnouncements.self, from: $0) }
    private var blinkTimer: Timer?

    private var dashboard: DashboardController?
    private var settingsWindow: SettingsController?
    private var benchmarkTimer: Timer?
    private var dashboardExerciseTimer: Timer?
    private var exerciseWindow: DashboardController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        self.menu.delegate = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        item.button?.imagePosition = .imageLeading
        item.menu = self.menu
        self.statusItem = item
        self.gridItem.view = self.grid
        self.grid.onSelect = { [weak self] tab in self?.select(tab) }
        if self.demo {
            self.snapshot = Demo.snapshot()
            self.antigravityPool = Demo.antigravityPool()
        } else {
            AppNotifications.shared.start(
                openResets: { [weak self] in self?.openProxyhubAccounts() },
                openModels: { [weak self] in self?.showMenu(focused: $0) })
            self.antigravityProxy = proxyBaseURL().flatMap { try? AntigravityProxyClient(base: $0) }
            self.newModelsClient = proxyBaseURL().flatMap { try? NewModelsClient(base: $0) }
            self.antigravity = AntigravityClient.locate().map { AntigravityClient(executable: $0) }
            do {
                self.proxy = try client()
            } catch {
                self.proxyError = error.localizedDescription
            }
        }
        self.startModelPolling()
        self.refresh(force: true)
        self.scheduleTimer()
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(self.woke),
            name: NSWorkspace.didWakeNotification,
            object: nil)
        self.updateStatusItem()
        self.rebuildMenu()
        if CommandLine.arguments.contains("--dashboard") { self.openDashboard() }
        if CommandLine.arguments.contains("--settings") { self.openSettings() }
        // Exercises actual menu allocation/release without making additional quota API calls.
        if CommandLine.arguments.contains("--exercise-ui") {
            self.benchmarkTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.rebuildMenu() }
            }
        }
        if CommandLine.arguments.contains("--exercise-dashboard") {
            self.dashboardExerciseTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if let exerciseWindow = self.exerciseWindow {
                        exerciseWindow.close()
                        self.exerciseWindow = nil
                    } else {
                        self.exerciseWindow = DashboardController()
                    }
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        self.refreshTask?.cancel()
        self.antigravityTask?.cancel()
        self.newModelsTask?.cancel()
        self.modelNotificationsTask?.cancel()
        self.newModelsTimer?.invalidate()
        self.timer?.invalidate()
        self.blinkTimer?.invalidate()
        self.benchmarkTimer?.invalidate()
        self.dashboardExerciseTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        self.menuOpen = true
        self.rebuildMenu()
        if !self.reopeningForTab { self.markNewModelsSeen() }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        self.menuOpen = false
        self.focusedModel = nil
    }

    // MARK: Refresh

    @objc private func woke() {
        self.refresh(force: false)
        self.refreshNewModels()
        self.newModelsTimer?.fireDate = Date().addingTimeInterval(Self.newModelsInterval)
    }

    @objc private func refreshNow() { self.refresh(force: false) }

    private func scheduleTimer() {
        self.timer?.invalidate()
        let interval = TimeInterval(self.settings.refreshMinutes * 60)
        self.timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(force: false) }
        }
        self.timer?.tolerance = 30
    }

    /// Hidden providers are not queried. Manual attempts are spaced by 15 seconds unless forced by a
    /// settings change that made a provider visible.
    private func refresh(force: Bool) {
        guard !self.demo,
              force || self.lastAttempt.map({ Date().timeIntervalSince($0) >= 15 }) ?? true else { return }
        self.lastAttempt = Date()
        let visible = self.settings.visible
        if visible.contains(.antigravity) { self.refreshAntigravity() }
        let providers = Set(visible.compactMap(\.proxy))
        guard !providers.isEmpty, self.refreshTask == nil, let proxy = self.proxy else { return }
        self.refreshTask = Task { [weak self] in
            defer { self?.refreshTask = nil }
            do {
                let snapshot = try await proxy.fetch(providers: providers)
                guard !Task.isCancelled, let self else { return }
                self.snapshot = snapshot
                self.proxyError = nil
                self.dashboard?.reload()
                AppNotifications.shared.syncResets(snapshot)
            } catch {
                self?.proxyError = L10n.tr("Could not update quotas.")
            }
            self?.dataChanged()
        }
    }

    private func startModelPolling() {
        guard self.newModelsClient != nil else { return }
        let timer = Timer(timeInterval: Self.newModelsInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshNewModels() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.newModelsTimer = timer
        self.refreshNewModels()
    }

    /// Runs separately from the Claude/Codex read so a slow Proxyhub or agy never delays those quotas.
    /// Proxyhub answers with every account; only when it cannot does the local agy report its own login.
    private func refreshAntigravity() {
        guard self.antigravityTask == nil, self.antigravityProxy != nil || self.antigravity != nil else { return }
        let proxy = self.antigravityProxy, local = self.antigravity
        self.antigravityTask = Task { [weak self] in
            defer { self?.antigravityTask = nil }
            do {
                let pool: AntigravityPool
                if let proxy, let read = try? await proxy.fetch() {
                    pool = read
                } else if let local {
                    // try? also swallows cancellation, so check before starting agy on the way out.
                    try Task.checkCancellation()
                    let quota = try await local.fetch()
                    pool = AntigravityPool(accounts: [quota], next: quota.account, source: .agy)
                } else {
                    throw PersonalError.invalidResponse
                }
                guard !Task.isCancelled, let self else { return }
                self.antigravityPool = pool
                self.antigravityError = nil
            } catch is CancellationError {
                return
            } catch {
                self?.antigravityError = local == nil ? L10n.tr("Could not update quotas.")
                    : (error as? PersonalError)?.localizedDescription ?? PersonalError.antigravityFailed
                    .localizedDescription
            }
            self?.dataChanged()
        }
    }

    /// A failed read keeps the last list, so a Proxyhub restart neither stops nor restarts the blinking.
    private func refreshNewModels() {
        guard self.newModelsTask == nil, let client = self.newModelsClient else { return }
        self.newModelsTask = Task { [weak self] in
            defer { self?.newModelsTask = nil }
            let models = try? await client.fetch()
            guard !Task.isCancelled, let self else { return }
            if let models { self.applyModelFeed(models) }
            self.sendPendingModelNotifications()
        }
    }

    private func applyModelFeed(_ models: [NewModel]) {
        if self.modelAnnouncements == nil {
            let previousMark = self.defaults.object(forKey: Self.legacyModelMarkKey) as? Date
            self.modelAnnouncements = ModelAnnouncements(baseline: models, previousSeenThrough: previousMark)
            if previousMark == nil { self.updateLegacyModelMark(after: models) }
            self.saveModelAnnouncements()
            AppNotifications.shared.prepareModelAlerts()
        } else if let added = self.modelAnnouncements?.observe(models), !added.isEmpty {
            self.saveModelAnnouncements()
        }
        guard self.newModels != models else { return }
        self.newModels = models
        // The existing menu can show new rows while their notifications are still pending.
        if self.menuOpen { self.rebuildMenu() }
        self.updateStatusItem()
    }

    private func sendPendingModelNotifications() {
        if self.modelAnnouncements?.discardExpiredNotices(now: Date()) == true { self.saveModelAnnouncements() }
        guard self.modelNotificationsTask == nil, let pending = self.modelAnnouncements?.pendingModels,
              !pending.isEmpty else { return }
        self.modelNotificationsTask = Task { [weak self] in
            defer { self?.modelNotificationsTask = nil }
            await AppNotifications.shared.announceModels(
                pending,
                isPending: { self?.modelAnnouncements?.isPending($0, now: Date()) == true },
                didQueue: { model in
                    self?.modelAnnouncements?.finishNotification(model)
                    self?.saveModelAnnouncements()
                })
        }
    }

    private func saveModelAnnouncements() {
        guard let modelAnnouncements, let data = try? JSONEncoder().encode(modelAnnouncements) else { return }
        self.defaults.set(data, forKey: Self.newModelsStateKey)
    }

    private var unseenModels: [NewModel] { self.modelAnnouncements?.unread ?? [] }

    private func updateLegacyModelMark(after models: [NewModel]) {
        let previous = self.defaults.object(forKey: Self.legacyModelMarkKey) as? Date
        self.defaults.set(NewModels.seenThrough(models, previous: previous), forKey: Self.legacyModelMarkKey)
    }

    private func markNewModelsSeen() {
        let displayed = self.modelsInMenu
        let read = self.unseenModels
        if !read.isEmpty {
            self.modelAnnouncements?.markRead(now: Date())
            self.updateLegacyModelMark(after: self.newModels + read)
            self.saveModelAnnouncements()
            self.updateStatusItem()
        }
        AppNotifications.shared.removeDeliveredModelNotices(displayed) { [weak self] delivered in
            for model in delivered { self?.modelAnnouncements?.finishNotification(model) }
            self?.saveModelAnnouncements()
        }
    }

    private func showMenu(focused: NewModel? = nil, reopeningForTab: Bool = false) {
        if self.menuOpen { self.menu.cancelTrackingWithoutAnimation() }
        DispatchQueue.main.async { [weak self] in
            guard let self, let button = self.statusItem?.button else { return }
            if self.menuOpen {
                guard let focused else { return }
                self.focusedModel = focused
                self.rebuildMenu()
                self.markNewModelsSeen()
                return
            }
            self.focusedModel = focused
            self.reopeningForTab = reopeningForTab
            button.performClick(nil)
            self.reopeningForTab = false
        }
    }

    /// Fades the menu bar item in and out while a new model is unseen.
    private func updateBlink(_ blinking: Bool) {
        guard blinking != (self.blinkTimer != nil) else { return }
        self.blinkTimer?.invalidate()
        self.blinkTimer = nil
        self.statusItem?.button?.alphaValue = 1
        guard blinking else { return }
        let timer = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let button = self?.statusItem?.button else { return }
                button.alphaValue = button.alphaValue < 1 ? 1 : 0.25
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.blinkTimer = timer
    }

    private func dataChanged() {
        self.updateStatusItem()
        if self.menuOpen { self.rebuildMenu() }
        self.settingsWindow?.reloadSubtitles()
    }

    // MARK: Status item

    private func usage(_ provider: MenuProvider, _ window: BarWindow) -> Double? {
        Usage.percent(provider, window: window, snapshot: self.snapshot, antigravity: self.antigravityPool)
    }

    /// Proxyhub's reading of an idle Antigravity account comes from the host's 15-minute timer and is
    /// then up to one menu refresh old, so the pool counts as stale only after a missed run on its oldest account. A Claude or Codex
    /// account kept on an older Proxyhub reading, because its own read was rate limited, marks its provider
    /// stale too.
    private func isStale(_ provider: MenuProvider) -> Bool {
        let proxied = provider.proxy == nil && self.antigravityPool?.source == .proxyhub
        let limit = proxied ? TimeInterval(1800 + self.settings.refreshMinutes * 60)
            : max(600, TimeInterval(self.settings.refreshMinutes * 120))
        let updated = provider.proxy == nil ? self.antigravityPool?.updatedAt : self.snapshot?.updatedAt
        let failed = provider.proxy == nil ? self.antigravityError != nil : self.proxyError != nil
        // Kept means the reading was already past `staleAfter` when the snapshot used it.
        let oldReading = provider.proxy.flatMap { proxy in
            self.snapshot.map { snapshot in
                snapshot.accounts.contains {
                    $0.provider == proxy && $0.error == nil
                        && $0.readAt.map { snapshot.updatedAt.timeIntervalSince($0) > QuotaParser.staleAfter } == true
                }
            }
        } ?? false
        return failed || oldReading || updated.map { Date().timeIntervalSince($0) > limit } ?? true
    }

    private func updateStatusItem() {
        guard let button = self.statusItem?.button else { return }
        let settings = self.settings
        let provider = settings.headline { self.usage($0, settings.rankingWindow) }?.provider
        let fiveHours = provider.flatMap { self.usage($0, .fiveHours) }
        let week = provider.flatMap { self.usage($0, .week) }
        let content = MenuBarContent(fiveHours: fiveHours, week: week, percent: settings.barPercent)
        let stale = provider.map(self.isStale) ?? !settings.visible.isEmpty
        // Something must remain visible: with every part turned off, the provider icon stays.
        let showIcon = settings.showIcon || (!settings.showBars && content.text == nil)
        let icon = showIcon ? provider.flatMap { Icons.provider($0, size: 15) } ?? Icons.overview(size: 15) : nil
        button.image = statusImage(icon: icon, bars: settings.showBars ? content : nil, stale: stale)
        let text = [content.text, stale ? "!" : nil].compactMap(\.self).joined(separator: " ")
        button.title = button.image == nil || text.isEmpty ? text : " \(text)"
        let windows = [
            fiveHours.map { L10n.tr("5h %@", percentText($0)) },
            week.map { L10n.tr("week %@", percentText($0)) },
        ]
            .compactMap(\.self).joined(separator: " · ")
        button.toolTip = provider
            .map { "\($0.title) · \(windows.isEmpty ? L10n.tr("no data") : L10n.tr("%@ used", windows))" }
            ?? "CodexBar Personal"
        button.toolTip? += stale ? " · \(L10n.tr("update pending"))" : ""
        let unseen = self.unseenModels
        button.toolTip? += unseen.first.map { " · " + L10n.tr("New model: %@ · %@", $0.title, $0.providerTitle) } ?? ""
        button.setAccessibilityLabel(button.toolTip)
        self.updateBlink(!unseen.isEmpty)
    }

    // MARK: Menu

    private var modelsInMenu: [NewModel] {
        self.modelAnnouncements?.menuModels(self.newModels, now: Date(), focused: self.focusedModel)
            ?? self.focusedModel.map { [$0] } ?? []
    }

    private func rebuildMenu() {
        self.menu.removeAllItems()
        if !self.settings.visible.isEmpty {
            self.updateGrid()
            self.menu.addItem(self.gridItem)
        }
        // Announced in the last day, or not yet seen: the menu that stops the blinking still shows why.
        for model in self.modelsInMenu {
            self.heading(L10n.tr("New model: %@ · %@", model.title, model.providerTitle))
        }
        self.addContent()
    }

    private func updateGrid() {
        let tabs = [ProviderGridView.Tab(provider: nil, percent: nil)]
            + self.settings.visible.map { .init(provider: $0, percent: self.usage($0, .week)) }
        self.grid.update(tabs: tabs, selected: self.settings.tab)
        self.gridItem.view = self.grid
    }

    /// Changes the tab by reopening the menu at once. NSMenu measures its text column when it opens,
    /// so items swapped in while it stays open would be truncated to the previous tab's width.
    private func select(_ tab: MenuProvider?) {
        self.settings.lastTab = tab
        self.settings.save(to: self.defaults)
        self.updateStatusItem()
        self.showMenu(reopeningForTab: true)
    }

    private func addContent() {
        if self.settings.visible.isEmpty {
            self.heading(L10n.tr("No visible provider. Turn one on in Settings."))
        } else {
            self.menu.addItem(.separator())
            switch self.settings.tab {
            case nil: self.addOverview()
            case .claude?: self.addProxy(.claude)
            case .codex?: self.addProxy(.codex)
            case .antigravity?: self.addAntigravity()
            }
        }
        self.menu.addItem(.separator())
        self.action(L10n.tr("Refresh quotas"), #selector(self.refreshNow), key: "r")
        if self.settings.visible.contains(where: { $0.proxy != nil }) {
            self.action(L10n.tr("Proxy history…"), #selector(self.openDashboard), key: "d")
            self.action(L10n.tr("Open Proxyhub"), #selector(self.openProxyhub), key: "t")
        }
        self.action(L10n.tr("Settings…"), #selector(self.openSettings), key: ",")
        self.menu.addItem(.separator())
        self.action(L10n.tr("Quit"), #selector(self.quit), key: "q")
    }

    private func addOverview() {
        for provider in self.settings.visible {
            let row = SummaryRow(
                provider: provider,
                percent: self.usage(provider, .week),
                detail: self.overviewDetail(provider))
            row.onPress = { [weak self] in self?.select(provider) }
            let item = NSMenuItem()
            item.view = row
            self.menu.addItem(item)
        }
    }

    private func overviewDetail(_ provider: MenuProvider) -> String {
        if self.isStale(provider), provider.proxy == nil ? self.antigravityError != nil : self.proxyError != nil {
            return L10n.tr("last update failed")
        }
        if let proxy = provider.proxy {
            return self.snapshot?.pools.first { $0.provider == proxy && $0.key == "7d" }
                .map { Display.reset($0.resetsAt) } ?? L10n.tr("no data")
        }
        return self.antigravityPool?.pool(.week).map { Display.reset($0.resetsAt) } ?? L10n.tr("no data")
    }

    private func addProxy(_ provider: Provider) {
        if let proxyError { self.heading(proxyError) }
        if self.proxy == nil,
           !self.demo { self.heading(L10n.tr("Start the app through the launcher to reach the proxy.")) }
        guard let snapshot else { return }
        for key in ["7d", "fable", "5h"] {
            guard let pool = snapshot.pools.first(where: { $0.provider == provider && $0.key == key }) else {
                continue
            }
            self.poolMeter(key, pool.pool)
        }
        let accounts = snapshot.accounts.filter { $0.provider == provider }
        let allResets = accounts.flatMap { $0.resetCredits ?? [] }
            .sorted { ($0 ?? .distantFuture) < ($1 ?? .distantFuture) }
        if let next = allResets.first {
            self.action(
                L10n.tr("%@ · next %@", Display.resetCount(allResets.count), Display.expiry(next)),
                #selector(self.openProxyhubAccounts),
                key: "")
        }
        self.menu.addItem(.separator())
        for account in accounts {
            let resets = account.resetCredits ?? []
            let item = NSMenuItem(
                title: "\(account.tier?.rawValue ?? "?") · \(account.label)"
                    + (resets.isEmpty ? "" : " · \(Display.resetCount(resets.count))"),
                action: nil,
                keyEquivalent: "")
            let submenu = NSMenu()
            if let error = account.error { submenu.addItem(withTitle: error, action: nil, keyEquivalent: "") }
            for window in account.windows {
                submenu.addItem(
                    withTitle: L10n.tr(
                        "%@: %ld%% used · %@",
                        window.label,
                        Int(window.usedPercent.rounded()),
                        Display.reset(window.resetsAt)),
                    action: nil,
                    keyEquivalent: "")
            }
            if account.blocked { submenu.addItem(withTitle: L10n.tr("Limit reached"), action: nil, keyEquivalent: "") }
            if let readAt = account.readAt {
                let today = Calendar.current.isDateInToday(readAt)
                submenu.addItem(
                    withTitle: L10n.tr("Read at %@", readAt.formatted(date: today ? .omitted : .abbreviated, time: .shortened)),
                    action: nil,
                    keyEquivalent: "")
            }
            if account.tier?.capacity == nil {
                submenu.addItem(withTitle: L10n.tr("Outside the weighted pool"), action: nil, keyEquivalent: "")
            }
            if !resets.isEmpty {
                submenu.addItem(.separator())
                for expiry in resets {
                    submenu.addItem(
                        withTitle: L10n.tr("Reset · %@", Display.expiry(expiry)),
                        action: nil,
                        keyEquivalent: "")
                }
                let use = NSMenuItem(
                    title: L10n.tr("Use a reset in Proxyhub…"),
                    action: #selector(self.openProxyhubAccounts),
                    keyEquivalent: "")
                use.target = self
                submenu.addItem(use)
            }
            item.submenu = submenu
            self.menu.addItem(item)
        }
        self.heading(L10n.tr("Updated at %@", snapshot.updatedAt.formatted(date: .omitted, time: .shortened)))
    }

    /// One pool meter, the same for every provider: used and total capacity in plan multiples.
    private func poolMeter(_ key: String, _ pool: WeightedPool) {
        let used = String(format: "%.2f", locale: Locale.current, pool.usedCapacity)
        let accounts = pool.included == 1 ? L10n.tr("1 account") : L10n.tr("%ld accounts", pool.included)
        let excluded = pool.excluded > 0 ? " · " + L10n.tr("%ld outside the pool", pool.excluded) : ""
        let capacity = Int(pool.capacity)
        self.meter(
            title: key == "7d" ? L10n.tr("Weekly · %@x of %ldx", used, capacity)
                : key == "fable" ? L10n.tr("Fable · %@x of %ldx", used, capacity)
                : L10n.tr("5 hours · %@x of %ldx", used, capacity),
            percent: pool.usedPercent,
            detail: "\(Display.reset(pool.resetsAt)) · \(accounts)\(excluded)")
    }

    private func antigravityReset(_ window: QuotaWindow) -> String {
        window.resetsAt.map { $0 <= Date() } == true ? L10n.tr("reset since this reading") : Display.reset(window.resetsAt)
    }

    /// One block per account, the one the next agy session uses first, each with when it was last read.
    private func addAntigravity() {
        if self.antigravity == nil, self.antigravityProxy == nil,
           !self.demo { self.heading(PersonalError.antigravityUnavailable.localizedDescription) }
        if let antigravityError { self.heading(antigravityError) }
        guard let pool = self.antigravityPool else {
            if self.antigravityTask != nil { self.heading(L10n.tr("Checking Antigravity…")) }
            return
        }
        // The local agy report has one login and no plan, so only Proxyhub's accounts form a weighted pool.
        if pool.source == .proxyhub {
            let meters = [BarWindow.week, .fiveHours].compactMap { window in pool.pool(window).map { (window, $0) } }
            for (window, weighted) in meters { self.poolMeter(window.rawValue, weighted) }
            if !meters.isEmpty { self.menu.addItem(.separator()) }
        }
        let next = pool.headline?.account
        let accounts = pool.accounts.sorted { ($0.account == next ? 0 : 1, $0.account ?? "") < ($1.account == next ? 0 : 1, $1.account ?? "") }
        for (index, quota) in accounts.enumerated() {
            if index > 0 { self.menu.addItem(.separator()) }
            if let account = quota.account {
                let label = pool.source == .proxyhub ? "\(quota.tier?.rawValue ?? "?") · \(account)" : account
                self.heading(pool.source == .proxyhub && account == pool.next
                    ? L10n.tr("%@ · next session", label) : label)
            }
            self.addAntigravityGroups(quota)
            let today = Calendar.current.isDateInToday(quota.updatedAt)
            self.heading(L10n.tr("Read at %@", quota.updatedAt.formatted(date: today ? .omitted : .abbreviated, time: .shortened)))
        }
    }

    private func addAntigravityGroups(_ quota: AntigravityQuota) {
        for group in quota.groups {
            for window in group.windows.sorted(by: { ($0.minutes ?? 0) > ($1.minutes ?? 0) }) {
                let name = window.minutes == 10080 ? L10n.tr("weekly") : window.minutes == 300 ? L10n
                    .tr("5 hours") : window.label
                self.meter(
                    title: "\(group.name) · \(name)",
                    percent: AntigravityQuota.used(window),
                    detail: self.antigravityReset(window))
            }
        }
    }

    private func meter(title: String, percent: Double, detail: String) {
        let item = NSMenuItem()
        item.view = MeterRow(title: title, percent: percent, detail: detail)
        self.menu.addItem(item)
    }

    private func heading(_ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        self.menu.addItem(item)
    }

    private func action(_ title: String, _ selector: Selector, key: String) {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        self.menu.addItem(item)
    }

    // MARK: Windows

    @objc private func openDashboard() {
        if self.dashboard == nil {
            self.dashboard = DashboardController()
            self.dashboard?.onClose = { [weak self] in self?.dashboard = nil }
        }
        self.dashboard?.showWindow(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// Opens the proxy's own dashboard in the default browser; `--demo` stays offline.
    @objc private func openProxyhub() {
        guard !self.demo, let url = proxyBaseURL() else { return }
        NSWorkspace.shared.open(url)
    }

    /// Resets are redeemed in Proxyhub, which guards against spending one twice; this app only reads them.
    @objc private func openProxyhubAccounts() {
        guard !self.demo, let url = proxyAccountsURL() else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openSettings() {
        if self.settingsWindow == nil {
            let controller = SettingsController(settings: self.settings) { [weak self] provider in
                self?.subtitle(provider) ?? ("", true)
            }
            controller.onChange = { [weak self] settings in self?.apply(settings) }
            controller.onClose = { [weak self] in self?.settingsWindow = nil }
            self.settingsWindow = controller
        }
        self.settingsWindow?.showWindow(nil)
        // Accessory apps are not activated by the menu click; bring the window forward explicitly.
        self.settingsWindow?.window?.orderFrontRegardless()
        NSApplication.shared.activate()
    }

    private func subtitle(_ provider: MenuProvider) -> (text: String, available: Bool) {
        guard let proxy = provider.proxy else {
            if self.antigravityPool?.source == .proxyhub {
                return (L10n.tr("Proxyhub · %ld accounts", self.antigravityPool?.accounts.count ?? 0), true)
            }
            return self.antigravity == nil && self.antigravityProxy == nil && !self.demo
                ? (PersonalError.antigravityUnavailable.localizedDescription, false)
                : (L10n.tr("agy CLI · account signed in to agy"), true)
        }
        let count = self.snapshot?.accounts.filter { $0.provider == proxy }.count ?? 0
        return (count > 0 ? L10n.tr("Proxyhub · %ld accounts", count) : "Proxyhub", true)
    }

    private func apply(_ changed: PersonalSettings) {
        var changed = changed
        // The tab is chosen in the menu; the settings window's copy may be older.
        changed.lastTab = self.settings.lastTab
        let previous = self.settings
        self.settings = changed
        changed.save(to: self.defaults)
        if previous.refreshMinutes != changed.refreshMinutes { self.scheduleTimer() }
        if !Set(changed.visible).subtracting(previous.visible).isEmpty { self.refresh(force: true) }
        self.updateStatusItem()
        if self.menuOpen { self.rebuildMenu() }
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
}
