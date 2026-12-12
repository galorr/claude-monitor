import AppKit
import ClaudeMonitorCore
import ClaudeMonitorMongo
import SwiftUI

@main
struct ClaudeMonitorApp: App {
    // App is created once; a plain constant avoids the @State/@StateObject macros,
    // whose plugins ship with Xcode but not with the Command Line Tools (D-009).
    private let model = AppModel()

    init() {
        // Menu-bar only, also when run unbundled via `swift run` (the .app sets LSUIElement).
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            SessionListView(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Bridges the engine (background queue) and the Mongo sync (actor) to SwiftUI (main actor).
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var attentionCount = 0
    /// Background work and recent artifacts, for their list sections (D-017).
    @Published private(set) var tasks: [BackgroundJob] = []
    @Published private(set) var artifacts: [ArtifactRecord] = []
    /// Accounts seen in the sessions, and ended sessions still stored (D-021).
    @Published private(set) var accounts: [ClaudeAccount] = []
    @Published private(set) var endedCount = 0
    /// Busy or leftover processes started by sessions, and CPU per session (D-018).
    @Published private(set) var processTabs: [ProcessTab] = []
    @Published private(set) var cpuBySession: [String: Double] = [:]
    @Published private(set) var settings: MonitorSettings
    /// Session to scroll to and highlight (set when a notification is clicked).
    @Published var highlightedSessionId: String?
    /// View layout only: measured height of the session rows (no @State without Xcode, D-009).
    @Published var listHeight: CGFloat = 0
    /// Measured height of the Settings panel, for its scroll view.
    @Published var settingsHeight: CGFloat = 0
    @Published var showSettings = false
    @Published private(set) var mongoStatus = SyncEngine.Status.notConfigured
    /// The URI field in Settings; saved to the Keychain only on "Save".
    @Published var mongoURIDraft: String
    @Published private(set) var mongoTestResult: String?
    @Published private(set) var mongoTesting = false
    @Published private(set) var hookStatus = HookInstaller.Status.missing
    @Published private(set) var hookMessage: String?
    /// What macOS allows; a denied permission drops every banner without an error (D-020).
    @Published private(set) var notificationPermission = NotificationPermission.unknown
    /// Shown above the list when a click could not jump exactly (cleared after a few seconds).
    @Published private(set) var jumpMessage: String?
    @Published private(set) var collapsedEpics: Set<String>
    /// "background" / "artifacts" sections folded by the user.
    @Published private(set) var collapsedSections: Set<String>
    @Published private(set) var recordingHotkey = false
    @Published private(set) var hotkeyMessage: String?

    let paths: AppPaths
    let sync: SyncEngine
    private let engine: MonitorEngine
    private let processMonitor = ProcessMonitor()
    private let log: AppLog
    private var notifier: Notifier?
    private var launchObserver: NSObjectProtocol?
    private var windowObserver: NSObjectProtocol?
    private var mongoURI: String?
    /// Keeps configure calls in order.
    private var configureTask: Task<Void, Never>?
    private let windows = WindowPresenter()
    private let hookInstaller = HookInstaller(paths: .standard(
        bundledScript: Bundle.main.url(forResource: "claude-monitor-hook", withExtension: "sh")))
    private static let settingsKey = "settings"
    private static let collapsedKey = "collapsedEpics"
    private static let collapsedSectionsKey = "collapsedSections"
    private lazy var jumper = Jumper(log: log)
    private var hotkeys: HotkeyManager?
    private var recorder: Any?
    private var jumpMessageTask: Task<Void, Never>?
    private static let mongoAccount = "mongo-uri"

    init() {
        paths = AppPaths.standard()
        log = AppLog(url: paths.logFile)
        let accounts = AccountDirectory()
        engine = MonitorEngine(paths: paths, log: log, accountDirectory: accounts)
        settings = Self.loadSettings()
        mongoURI = Keychain.read(account: Self.mongoAccount)
        mongoURIDraft = mongoURI ?? ""
        collapsedEpics = Set(UserDefaults.standard.stringArray(forKey: Self.collapsedKey) ?? [])
        collapsedSections = Set(UserDefaults.standard.stringArray(forKey: Self.collapsedSectionsKey) ?? [])

        let box = WeakBox<AppModel>()
        var syncOptions = SyncEngine.Options()
        syncOptions.accountDirectory = accounts
        sync = SyncEngine(paths: paths, log: log, options: syncOptions) { status in
            Task { @MainActor in box.value?.mongoStatus = status }
        }
        box.value = self

        let notifier = Notifier(log: log) { [weak self] id in
            self?.reveal(sessionId: id)
        } onPermission: { [weak self] permission in
            self?.notificationPermission = permission
        }
        self.notifier = notifier
        launchObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main
        ) { _ in notifier.start() }
        // The permission changes in System Settings, behind the app's back: look again
        // whenever the panel or a window opens.
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { _ in notifier.refreshPermission() }

        hotkeys = HotkeyManager { [weak self] in self?.toggleSessionWindow() }
        applyHotkey()
        refreshHookStatus()
        applyMongoConfig()
        processMonitor.start(settings: settings) { [weak self] update in
            Task { @MainActor in self?.apply(update) }
        }
        engine.start(settings: settings) { [weak self, sync] update in
            // Straight to the sync: Mongo upserts don't wait for the UI.
            Task { await sync.enqueue(update.changed) }
            Task { @MainActor in self?.apply(update) }
        }
    }

    var hasDoneSessions: Bool { sessions.contains { $0.state == .doneUnreviewed } }
    var listItems: [ListItem] { ListItem.items(sessions) }

    // MARK: - Jump, epics, hotkey

    /// Click on a session: bring its terminal tab (or app) to the front.
    func open(_ session: Session) {
        let message = jumper.jump(to: session)
        log.log("jump: \(session.id) → \(JumpPlan.plan(for: session))" + (message.map { " (\($0))" } ?? ""))
        jumpMessageTask?.cancel()
        jumpMessage = message
        guard message != nil else { return }
        jumpMessageTask = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { jumpMessage = nil }
        }
    }

    func isCollapsed(_ epic: String) -> Bool { collapsedEpics.contains(epic) }

    var runningTaskCount: Int { tasks.filter(\.isRunning).count }

    func isSectionCollapsed(_ section: String) -> Bool { collapsedSections.contains(section) }

    func toggleSection(_ section: String) {
        if collapsedSections.remove(section) == nil { collapsedSections.insert(section) }
        UserDefaults.standard.set(Array(collapsedSections).sorted(), forKey: Self.collapsedSectionsKey)
    }

    /// Click on a background task: jump to the session that runs it.
    func open(_ task: BackgroundJob) {
        guard let session = sessions.first(where: { $0.id == task.sessionId }) else { return }
        open(session)
    }

    /// Click on a process row: jump to the session that started it.
    func open(_ group: ProcessGroup) {
        guard let id = group.sessionId, let session = sessions.first(where: { $0.id == id }) else { return }
        open(session)
    }

    /// Click on a tab header: jump to that terminal tab (its newest session).
    func open(_ tab: ProcessTab) {
        guard let id = tab.sessionId, let session = sessions.first(where: { $0.id == id }) else { return }
        open(session)
    }

    /// Current CPU of everything in the session's tab; nil when its claude is not running.
    func cpuBadge(for session: Session) -> Double? { cpuBySession[session.id] }

    func open(_ artifact: ArtifactRecord) {
        guard let url = URL(string: artifact.url) else { return }
        NSWorkspace.shared.open(url)
    }

    func toggleEpic(_ epic: String) {
        if collapsedEpics.remove(epic) == nil { collapsedEpics.insert(epic) }
        UserDefaults.standard.set(Array(collapsedEpics).sorted(), forKey: Self.collapsedKey)
    }

    func startRecordingHotkey() {
        guard !recordingHotkey else { return }
        recordingHotkey = true
        hotkeyMessage = "Press the new shortcut (Esc cancels)."
        hotkeys?.unregister()  // so pressing the current shortcut records it instead of firing
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.recordHotkey(event) }
            return nil
        }
    }

    private func recordHotkey(_ event: NSEvent) {
        if event.keyCode == 53 {  // Esc
            hotkeyMessage = nil
        } else {
            let hotkey = HotkeyManager.hotkey(from: event)
            guard hotkey.isValid else {
                hotkeyMessage = "Use at least one of ⌘, ⌃ or ⌥. Press again (Esc cancels)."
                return
            }
            hotkeyMessage = nil
            updateSettings { $0.hotkey = hotkey; $0.hotkeyEnabled = true }
        }
        if let recorder { NSEvent.removeMonitor(recorder) }
        recorder = nil
        recordingHotkey = false
        applyHotkey()
    }

    private func applyHotkey() {
        let wanted = settings.hotkeyEnabled ? settings.hotkey : nil
        if hotkeys?.register(wanted) == false {
            hotkeyMessage = "\(settings.hotkey.display) is already used by another app. Pick another."
        }
    }

    /// Hotkey: show the session window, or hide it if it is already in front.
    private func toggleSessionWindow() {
        if windows.closeIfFrontmost("sessions") { return }
        windows.show("sessions", title: "Claude Monitor", topRight: true, floating: true) {
            SessionListView(model: self)
        }
    }
    var isMongoConfigured: Bool { mongoURI != nil }

    func markReviewed(_ session: Session) {
        engine.markReviewed(session.id)
        notifier?.clear(sessionId: session.id)
    }

    func markAllDoneReviewed() {
        for s in sessions where s.state == .doneUnreviewed { notifier?.clear(sessionId: s.id) }
        engine.markAllDoneReviewed()
    }

    /// "Clear closed sessions" (D-021): closed and presumed-dead sessions leave the list.
    func clearEndedSessions() {
        for s in sessions where s.state.isEnded { notifier?.clear(sessionId: s.id) }
        engine.clearEnded()
    }

    func setAccountLabel(_ uuid: String, _ label: String) {
        updateSettings { $0.accountLabels[uuid] = label.isEmpty ? nil : label }
    }

    /// The row's account badge: only once more than one account has been seen (D-021).
    func accountBadge(for session: Session) -> (label: String, colorIndex: Int)? {
        guard accounts.count > 1, let a = session.account else { return nil }
        return (a.label(settings), a.colorIndex(AccountBadge.palette.count))
    }

    func updateSettings(_ change: (inout MonitorSettings) -> Void) {
        var next = settings
        change(&next)
        guard next != settings else { return }
        let retentionChanged = next.retentionDays != settings.retentionDays
        settings = next
        if let data = try? JSONEncoder().encode(next) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
        engine.updateSettings(next)
        processMonitor.updateSettings(next)
        if retentionChanged { applyMongoConfig() }
        if !recordingHotkey { applyHotkey() }
    }

    // MARK: - Notification permission

    var notificationWarning: String? {
        notificationPermission.warning(enabled: settings.notificationsEnabled)
    }

    var notificationFixLabel: String? { notificationPermission.fixLabel }

    /// The warning's button: the system prompt if it was never answered, else System Settings.
    func fixNotifications() {
        if notificationPermission == .notDetermined {
            notifier?.requestAuthorization()
        } else {
            NSWorkspace.shared.open(NotificationPermission.settingsURL(bundleId: Bundle.main.bundleIdentifier))
        }
    }

    // MARK: - Hooks

    func refreshHookStatus() {
        hookStatus = hookInstaller.status()
    }

    func installHooks() {
        runHookAction("Installed") { try $0.install() }
    }

    func uninstallHooks() {
        runHookAction("Removed") { try $0.uninstall() }
    }

    private func runHookAction(_ verb: String, _ action: (HookInstaller) throws -> HookInstaller.Outcome) {
        do {
            switch try action(hookInstaller) {
            case .unchanged:
                hookMessage = "Nothing to change."
            case .written(let backup):
                hookMessage = "\(verb). " + (backup.map { "Backup: \($0.path)" } ?? "")
                    + "\nRunning Claude sessions keep their old hooks until restarted."
            }
            log.log("hooks: \(verb.lowercased()) (\(hookInstaller.status().label))")
        } catch {
            hookMessage = "Failed: \(error)"
            log.log("hooks: \(verb.lowercased()) failed: \(error)")
        }
        refreshHookStatus()
    }

    // MARK: - Mongo

    func testMongo() {
        let uri = mongoURIDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        mongoTesting = true
        mongoTestResult = nil
        Task {
            var result: String
            do {
                let store = try await MongoStore.connect(uri: uri)
                let version = try await store.serverVersion()
                result = "OK: MongoDB \(version), database \(store.databaseName)"
                await store.close()
            } catch {
                result = "Failed: \(error)"
            }
            if !MongoURI.isLoopback(uri) { result += "\nWarning: not a 127.0.0.1 address." }
            mongoTestResult = result
            mongoTesting = false
        }
    }

    func saveMongoURI() {
        let uri = mongoURIDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try Keychain.write(uri.isEmpty ? nil : uri, account: Self.mongoAccount)
        } catch {
            mongoTestResult = "Could not save to the Keychain: \(error)"
            return
        }
        mongoURI = uri.isEmpty ? nil : uri
        mongoURIDraft = uri
        mongoTestResult = uri.isEmpty ? "Removed. Mongo sync is off." : "Saved."
        applyMongoConfig()
    }

    func showHistory(_ session: Session) {
        let model = HistoryModel(session: session, sync: sync)
        windows.show("history-\(session.id)", title: "History: \(session.displayName)") {
            HistoryView(model: model)
        }
    }

    func showStats() {
        let model = StatsModel(sync: sync)
        windows.show("stats", title: "Claude Monitor Stats") { StatsView(model: model) }
    }

    /// "What shipped" this week (D-022).
    func showRecap() {
        let settings = settings
        let model = RecapModel(sync: sync)
        windows.show("recap", title: "What shipped") {
            RecapView(model: model, accountLabel: { $0.label(settings) })
        }
    }

    private func applyMongoConfig() {
        let uri = mongoURI
        let days = settings.retentionDays
        var connect: SyncEngine.Connect?
        if let uri {
            connect = { try await MongoStore.connect(uri: uri) }
        }
        let previous = configureTask
        configureTask = Task { [sync] in
            await previous?.value
            await sync.configure(connect: connect, target: uri.map(MongoURI.targetId), retentionDays: days)
        }
    }

    // MARK: -

    private func apply(_ update: MonitorEngine.Update) {
        sessions = update.sessions
        attentionCount = update.attentionCount
        tasks = update.tasks
        artifacts = update.artifacts
        if update.accounts != accounts { accounts = update.accounts }
        endedCount = update.endedCount
        processMonitor.updateSessions(update.sessions)
        for s in update.notify { notifier?.post(s) }
        // A session that left a notifying state no longer needs its banner.
        for s in sessions where !s.state.needsAttention { notifier?.clear(sessionId: s.id) }
    }

    private func apply(_ update: ProcessMonitor.Update) {
        if update.tabs != processTabs { processTabs = update.tabs }
        if update.cpuBySession != cpuBySession { cpuBySession = update.cpuBySession }
        for alert in update.alerts { notifier?.post(alert) }
    }

    /// Notification click: open the session window with that session highlighted.
    private func reveal(sessionId: String) {
        highlightedSessionId = sessionId
        if let epic = sessions.first(where: { $0.id == sessionId })?.epicKey, isCollapsed(epic) { toggleEpic(epic) }
        windows.show("sessions", title: "Claude Monitor", topRight: true, floating: true) {
            SessionListView(model: self)
        }
    }

    private static func loadSettings() -> MonitorSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let s = try? JSONDecoder().decode(MonitorSettings.self, from: data) else { return MonitorSettings() }
        return s
    }
}

/// Lets a closure created during init reach the model once init has finished.
final class WeakBox<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
}

/// Regular windows: the session list opened by a notification click (SwiftUI cannot open
/// a MenuBarExtra window from code, decisions.md D-012), History and Stats.
@MainActor
final class WindowPresenter {
    private var windows: [String: NSWindow] = [:]

    /// Closes the window if it is visible and in front. Returns whether it did.
    func closeIfFrontmost(_ key: String) -> Bool {
        guard let w = windows[key], w.isVisible, w.isKeyWindow, NSApp.isActive else { return false }
        w.close()
        return true
    }

    func show<Content: View>(_ key: String, title: String, topRight: Bool = false, floating: Bool = false,
                             content: () -> Content) {
        let window = windows[key] ?? {
            let w = NSWindow(contentViewController: NSHostingController(rootView: content()))
            w.title = title
            w.styleMask = [.titled, .closable, .resizable]
            w.isReleasedWhenClosed = false
            if floating { w.level = .floating }
            w.center()
            windows[key] = w
            return w
        }()
        if topRight, let screen = NSScreen.main?.visibleFrame {
            // Under the menu bar, where the menu would have opened.
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 16, y: screen.maxY - size.height - 8))
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

/// One session's event timeline from Mongo, a page at a time.
@MainActor
final class HistoryModel: ObservableObject {
    let session: Session
    @Published private(set) var items: [HistoryItem] = []
    @Published private(set) var hasMore = false
    @Published private(set) var error: String?
    @Published private(set) var loading = false
    private var next: HistoryCursor?
    private let sync: SyncEngine
    static let pageSize = 50

    init(session: Session, sync: SyncEngine) {
        self.session = session
        self.sync = sync
        loadMore()
    }

    func loadMore() {
        guard !loading else { return }
        loading = true
        let cursor = next
        Task {
            do {
                let page = try await sync.history(sessionId: session.id, after: cursor, limit: Self.pageSize)
                items += page.items
                next = page.next
                hasMore = page.next != nil
                error = nil
            } catch {
                self.error = Self.describe(error)
            }
            loading = false
        }
    }

    static func describe(_ error: Error) -> String {
        if case SyncEngine.SyncError.notConnected = error { return "Mongo is not connected." }
        return "\(error)"
    }
}

@MainActor
final class RecapModel: ObservableObject {
    /// 0 = this week, 1 = last week, …
    @Published var weeksBack = 0 {
        didSet { load() }
    }
    @Published private(set) var recap: WeeklyRecap?
    @Published private(set) var error: String?
    @Published private(set) var loading = false
    private let sync: SyncEngine

    init(sync: SyncEngine) {
        self.sync = sync
        load()
    }

    func load() {
        loading = true
        let weeksBack = weeksBack
        Task {
            do {
                recap = try await sync.recap(weeksBack: weeksBack)
                error = nil
            } catch {
                self.error = HistoryModel.describe(error)
            }
            loading = false
        }
    }

    func open(_ url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    /// Markdown of the week, for pasting into a note or a standup.
    func copyMarkdown(accountLabel: (ClaudeAccount) -> String) {
        guard let recap else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(RecapText.markdown(recap, accountLabel: accountLabel), forType: .string)
    }
}

@MainActor
final class StatsModel: ObservableObject {
    @Published var range = StatsRange.week {
        didSet { load() }
    }
    @Published private(set) var stats: SessionStats?
    @Published private(set) var error: String?
    @Published private(set) var loading = false
    private let sync: SyncEngine

    init(sync: SyncEngine) {
        self.sync = sync
        load()
    }

    func load() {
        loading = true
        let range = range
        Task {
            do {
                stats = try await sync.stats(range)
                error = nil
            } catch {
                self.error = HistoryModel.describe(error)
            }
            loading = false
        }
    }

    /// Puts a permission rule on the clipboard, for `permissions.allow` in settings.json.
    func copy(_ rule: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\"\(rule)\"", forType: .string)
        copiedRule = rule
    }
    @Published private(set) var copiedRule: String?
}
