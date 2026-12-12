import Foundation

public enum SessionSource: String, Codable, Sendable {
    case terminal, desktop, unknown

    /// decisions.md D-007: desktop if the process ancestry contains Claude.app (or the
    /// desktop-bundled claude binary), terminal if there is a tty, else unknown.
    public static func detect(_ e: HookEvent) -> SessionSource {
        if let chain = e.procChain, chain.contains(where: { $0.contains("/Applications/Claude.app/") }) {
            return .desktop
        }
        if let path = e.claudePath, path.contains("/Application Support/Claude/claude-code/") {
            return .desktop
        }
        if let envNames = e.envNames, envNames.contains("CLAUDE_CODE_DESKTOP_APP_VERSION") {
            return .desktop
        }
        if e.tty != nil { return .terminal }
        return .unknown
    }
}

public enum SessionState: String, Codable, Sendable, CaseIterable {
    case idle
    case working
    case needsPermission = "needs_permission"
    case waitingInput = "waiting_input"
    case doneUnreviewed = "done_unreviewed"
    case stale
    case reviewed
    case presumedDead = "presumed_dead"
    case closed

    /// Lower = more urgent. Spec order: needs_permission > waiting_input >
    /// done_unreviewed > stale > working > idle > reviewed (then dead/closed).
    public var urgencyRank: Int {
        switch self {
        case .needsPermission: 0
        case .waitingInput: 1
        case .doneUnreviewed: 2
        case .stale: 3
        case .working: 4
        case .idle: 5
        case .reviewed: 6
        case .presumedDead: 7
        case .closed: 8
        }
    }

    /// States that count towards the menu-bar badge.
    public var needsAttention: Bool {
        self == .needsPermission || self == .waitingInput || self == .doneUnreviewed
    }

    public var canMarkReviewed: Bool { self == .doneUnreviewed || self == .waitingInput }

    /// A live claude process is expected: the sweeper checks its pid.
    /// (done/reviewed sessions are left to the time-based rule: the result still matters.)
    public var isActive: Bool {
        self == .idle || self == .working || self == .needsPermission || self == .waitingInput || self == .stale
    }

    public var isEnded: Bool { self == .closed || self == .presumedDead }

    public var displayName: String {
        switch self {
        case .idle: "Idle"
        case .working: "Working"
        case .needsPermission: "Needs permission"
        case .waitingInput: "Waiting for input"
        case .doneUnreviewed: "Done"
        case .stale: "Stale"
        case .reviewed: "Reviewed"
        case .presumedDead: "Presumed dead"
        case .closed: "Closed"
        }
    }
}

/// `epic/<KEY>/T<n>` is a fixed contract with the epic-planner plugin (spec).
public struct EpicRef: Equatable, Sendable {
    public var epicKey: String
    public var taskId: String

    public static func parse(branch: String?) -> EpicRef? {
        guard let branch else { return nil }
        let parts = branch.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "epic", !parts[1].isEmpty else { return nil }
        let task = parts[2]
        guard task.count > 1, task.first == "T", task.dropFirst().allSatisfy(\.isNumber) else { return nil }
        return EpicRef(epicKey: String(parts[1]), taskId: String(task))
    }
}

/// Which Claude account a session runs under (D-021). `uuid` is the identity;
/// the email only names it until the user gives it a label.
public struct ClaudeAccount: Codable, Equatable, Hashable, Sendable {
    public var uuid: String
    public var orgUuid: String?
    public var email: String?
    /// true when not reported by the hook but taken from the config dir's login (D-022).
    public var inferred: Bool?

    public init(uuid: String, orgUuid: String? = nil, email: String? = nil, inferred: Bool = false) {
        self.uuid = uuid
        self.orgUuid = orgUuid
        self.email = email
        self.inferred = inferred ? true : nil
    }

    /// The user's label, else the email, else the start of the uuid.
    public func label(_ settings: MonitorSettings) -> String {
        if let l = settings.accountLabels[uuid]?.trimmingCharacters(in: .whitespaces), !l.isEmpty { return l }
        return email ?? String(uuid.prefix(8))
    }

    /// Stable index into a palette of `count` colours (not `hashValue`: it changes per launch).
    public func colorIndex(_ count: Int) -> Int {
        guard count > 0 else { return 0 }
        return uuid.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fff_ffff } % count
    }
}

public struct Session: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var cwd: String?
    public var repo: String?
    public var branch: String?
    public var epicKey: String?
    public var taskId: String?
    public var source: SessionSource
    public var tty: String?
    public var claudePid: Int?
    /// The outermost .app in the process chain (Terminal, iTerm2, VS Code, Claude), for jumping.
    public var hostApp: String?
    /// The session's transcript, where Claude Code keeps its title (D-019).
    public var transcriptPath: String?
    /// `/rename` name, else Claude Code's auto title (D-019).
    public var title: String?
    /// Claude account (D-021); nil for sessions seen before hook v2.
    public var account: ClaudeAccount?
    /// Main repository folder name: a worktree counts as its repo (D-022).
    public var sourceRepo: String?
    /// This turn (since the last prompt): last file edit and last check (D-022).
    public var editedAt: Date?
    public var checkedAt: Date?
    public var state: SessionState
    public var lastEventAt: Date
    public var lastMessage: String?
    public var acknowledgedAt: Date?
    public var updatedAt: Date

    public init(id: String, at: Date) {
        self.id = id
        source = .unknown
        state = .idle
        lastEventAt = at
        updatedAt = at
    }

    /// Short name for the row: git root folder, else cwd folder, else the id.
    public var displayRepo: String { repo ?? String(id.prefix(8)) }

    /// Main label: what the session is about, else where it runs (D-019).
    public var displayName: String { title ?? displayRepo }

    /// The turn edited files and no test / build / lint / check ran after the last edit (D-022).
    public var wasUnchecked: Bool {
        guard let edited = editedAt else { return false }
        return (checkedAt ?? .distantPast) < edited
    }

    /// Shown on Done rows.
    public var isUnchecked: Bool { state == .doneUnreviewed && wasUnchecked }
}

public struct StateChange: Equatable, Sendable {
    public var sessionId: String
    /// nil when the event created the session.
    public var from: SessionState?
    public var to: SessionState
    public var at: Date

    public init(sessionId: String, from: SessionState?, to: SessionState, at: Date) {
        self.sessionId = sessionId
        self.from = from
        self.to = to
        self.at = at
    }
}

/// User-tunable thresholds (spec Phase 2). Stored by the app in UserDefaults.
public struct MonitorSettings: Codable, Equatable, Sendable {
    public var staleAfterMinutes = 10
    public var deadAfterHours = 6
    public var hideEndedAfterHours = 24
    public var notificationsEnabled = true
    public var hotkeyEnabled = true
    /// Opens the session window from anywhere (spec Phase 5).
    public var hotkey = Hotkey.default
    /// Mongo TTL on events and transitions (spec Phase 3: 30 days, configurable).
    public var retentionDays = 30
    /// Process CPU alerts (D-018): a group over `cpuAlertPercent` for `cpuAlertMinutes`,
    /// a shell left running, a shell older than `longShellHours`.
    public var processAlertsEnabled = true
    public var cpuAlertPercent = 150
    public var cpuAlertMinutes = 2
    public var longShellHours = 3
    /// Names the user gave to accounts, by account uuid (D-021).
    public var accountLabels: [String: String] = [:]

    public init() {}

    // Settings saved before a field existed decode with that field's default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MonitorSettings()
        staleAfterMinutes = try c.decodeIfPresent(Int.self, forKey: .staleAfterMinutes) ?? d.staleAfterMinutes
        deadAfterHours = try c.decodeIfPresent(Int.self, forKey: .deadAfterHours) ?? d.deadAfterHours
        hideEndedAfterHours = try c.decodeIfPresent(Int.self, forKey: .hideEndedAfterHours) ?? d.hideEndedAfterHours
        notificationsEnabled = try c.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? d.notificationsEnabled
        retentionDays = try c.decodeIfPresent(Int.self, forKey: .retentionDays) ?? d.retentionDays
        hotkeyEnabled = try c.decodeIfPresent(Bool.self, forKey: .hotkeyEnabled) ?? d.hotkeyEnabled
        hotkey = try c.decodeIfPresent(Hotkey.self, forKey: .hotkey) ?? d.hotkey
        processAlertsEnabled = try c.decodeIfPresent(Bool.self, forKey: .processAlertsEnabled) ?? d.processAlertsEnabled
        cpuAlertPercent = try c.decodeIfPresent(Int.self, forKey: .cpuAlertPercent) ?? d.cpuAlertPercent
        cpuAlertMinutes = try c.decodeIfPresent(Int.self, forKey: .cpuAlertMinutes) ?? d.cpuAlertMinutes
        longShellHours = try c.decodeIfPresent(Int.self, forKey: .longShellHours) ?? d.longShellHours
        accountLabels = try c.decodeIfPresent([String: String].self, forKey: .accountLabels) ?? d.accountLabels
    }

    public var staleAfter: TimeInterval { TimeInterval(staleAfterMinutes * 60) }
    public var deadAfter: TimeInterval { TimeInterval(deadAfterHours * 3600) }
    public var hideEndedAfter: TimeInterval { TimeInterval(hideEndedAfterHours * 3600) }
}

/// Which state changes produce a macOS notification, and its text.
public enum NotificationPolicy {
    public static let notifyingStates: Set<SessionState> = [.needsPermission, .waitingInput, .doneUnreviewed]

    /// Changes older than this (replay at launch, backlog after the app was off) stay silent.
    public static let maxAge: TimeInterval = 5 * 60

    /// One notification per transition INTO a notifying state, only for fresh events.
    public static func shouldNotify(_ change: StateChange, now: Date) -> Bool {
        notifyingStates.contains(change.to)
            && change.from != change.to
            && now.timeIntervalSince(change.at) <= maxAge
    }

    public static func content(for session: Session) -> (title: String, subtitle: String, body: String) {
        var title = "\(session.displayName): \(session.state.displayName)"
        if session.isUnchecked { title += ", unchecked" }
        if let task = session.taskId { title += " (\(task))" }
        // Where the terminal is: the working folder's name, then the branch.
        var subtitle = session.cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        if let branch = session.branch {
            subtitle += subtitle.isEmpty ? branch : "  ·  \(branch)"
        }
        let body = session.lastMessage ?? ""
        return (title, subtitle, body)
    }
}
