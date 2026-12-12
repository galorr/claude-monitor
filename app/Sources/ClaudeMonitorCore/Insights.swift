import Foundation

// D-022: where a session really belongs (worktrees → their repo), whether a finished
// turn was checked, what interrupts the user, and the weekly "what shipped" recap.

// MARK: - Source repo

/// The repository a folder belongs to, with worktrees folded into their main checkout.
public enum SourceRepo {
    /// Folders under which tools put worktrees inside the main checkout.
    static let worktreeMarkers = ["/.claude/worktrees/", "/.worktrees/"]

    /// Main repository folder for `path` (a cwd or git root), or nil when it can't tell.
    /// 1. `<repo>/.claude/worktrees/<name>/…` and `<repo>/.worktrees/<name>/…`: by path alone,
    ///    so it works after the worktree is deleted.
    /// 2. Walking up to the first `.git`: a folder is a main checkout; a file
    ///    (`gitdir: <main>/.git/worktrees/<name>`) is a linked worktree of `<main>`.
    public static func root(of path: String,
                            readGitFile: (String) -> GitEntry = SourceRepo.gitEntry) -> String? {
        for marker in worktreeMarkers {
            if let r = path.range(of: marker) { return String(path[..<r.lowerBound]) }
        }
        var dir = path
        for _ in 0..<40 {
            guard !dir.isEmpty, dir != "/" else { return nil }
            switch readGitFile(dir + "/.git") {
            case .directory: return dir
            case .file(let gitdir):
                let abs = gitdir.hasPrefix("/") ? gitdir : dir + "/" + gitdir
                if let r = abs.range(of: "/.git/worktrees/") { return String(abs[..<r.lowerBound]) }
                return dir // submodule or unusual layout: the folder is its own repo
            case .none:
                dir = (dir as NSString).deletingLastPathComponent
            }
        }
        return nil
    }

    /// Folder name of the main repo, else `fallback` (the session's repo).
    public static func name(cwd: String?, fallback: String?,
                            readGitFile: (String) -> GitEntry = SourceRepo.gitEntry) -> String? {
        guard let cwd, let root = root(of: cwd, readGitFile: readGitFile) else { return fallback }
        return URL(fileURLWithPath: root).lastPathComponent
    }

    public enum GitEntry: Equatable, Sendable {
        case none
        case directory
        /// The `gitdir:` of a `.git` file.
        case file(String)
    }

    public static func gitEntry(_ path: String) -> GitEntry {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return .none }
        if isDir.boolValue { return .directory }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir: ") }) else { return .none }
        return .file(String(line.dropFirst("gitdir: ".count)).trimmingCharacters(in: .whitespaces))
    }
}

// MARK: - Account of a config dir

/// Who is logged in to a Claude Code config dir, for sessions recorded before the hook
/// carried the account (D-022). An inference: right unless the login changed since.
public enum ClaudeConfig {
    /// `~/.claude/projects/<x>/<id>.jsonl` → `~/.claude`.
    public static func configDir(transcriptPath: String?) -> String? {
        guard let p = transcriptPath, let r = p.range(of: "/projects/") else { return nil }
        return String(p[..<r.lowerBound])
    }

    /// The default dir keeps its state in `~/.claude.json`; a custom one inside itself.
    public static func stateFile(configDir: String, home: String = NSHomeDirectory()) -> String {
        configDir == home + "/.claude" ? home + "/.claude.json" : configDir + "/.claude.json"
    }

    public static func account(stateFile: String) -> ClaudeAccount? {
        guard let data = FileManager.default.contents(atPath: stateFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["oauthAccount"] as? [String: Any],
              let uuid = oauth["accountUuid"] as? String, !uuid.isEmpty else { return nil }
        return ClaudeAccount(uuid: uuid, orgUuid: oauth["organizationUuid"] as? String,
                             email: oauth["emailAddress"] as? String, inferred: true)
    }
}

// MARK: - Checked turns

/// "Unchecked" = files were edited this turn and no check ran after the last edit (D-022).
public enum Verification {
    static let editTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    static let checkSkills: Set<String> = ["verify", "code-review", "simplify", "security-review", "run"]
    /// Words that mark a command as a check (test runner, build, linter, type checker).
    static let checkWords: Set<String> = [
        "test", "tests", "pytest", "jest", "vitest", "mocha", "rspec", "phpunit", "tox", "nox",
        "build", "lint", "eslint", "ruff", "flake8", "pylint", "mypy", "pyright", "tsc", "typecheck",
        "shellcheck", "swiftlint", "clippy", "check", "verify", "golangci-lint", "pre-commit",
        "xcodebuild", "playwright", "cypress",
    ]

    public static func isEdit(toolName: String?) -> Bool { toolName.map(editTools.contains) ?? false }

    public static func isCheck(toolName: String?, command: String?, skill: String?) -> Bool {
        guard let tool = toolName else { return false }
        switch tool {
        case "Bash": return command.map(isCheckCommand) ?? false
        case "Skill": return skill.map { checkSkills.contains($0.split(separator: ":").last.map(String.init) ?? $0) } ?? false
        default:
            // Behaviour checks: driving a browser to look at the result.
            return tool.hasPrefix("mcp__claude-in-chrome__") || tool.contains("Claude_Browser")
                || tool.contains("Claude_Preview") || tool.contains("playwright")
        }
    }

    /// `bash app/scripts/test.sh`, `npm run lint`, `swift build`, `go test ./...` → true;
    /// `git status`, `cat test.txt` → false (only the command words count, not file names).
    public static func isCheckCommand(_ command: String) -> Bool {
        for part in command.components(separatedBy: CharacterSet(charactersIn: "&|;\n")) {
            let words = part.split(whereSeparator: \.isWhitespace).map(String.init)
                .filter { !$0.contains("=") || $0.hasPrefix("-") }
            guard let first = words.first else { continue }
            let tool = (first as NSString).lastPathComponent
            if ["cat", "less", "head", "tail", "grep", "rg", "echo", "ls", "git", "sed", "find", "open"].contains(tool) { continue }
            // A script whose name says what it does: test.sh, run-tests.py, lint.sh, build-app.sh.
            for w in words.prefix(3) {
                let base = ((w as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
                let parts = base.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == ":" }).map(String.init)
                if checkWords.contains(base) || parts.contains(where: checkWords.contains) { return true }
            }
        }
        return false
    }
}

// MARK: - Interruptions

/// One permission prompt read back from the store, with how long it waited for the user.
public struct PermissionPrompt: Equatable, Sendable {
    public var sessionId: String
    public var at: Date
    public var toolName: String
    public var command: String?
    /// Until the session's next event; nil when nothing followed yet.
    public var wait: TimeInterval?

    public init(sessionId: String, at: Date, toolName: String, command: String? = nil, wait: TimeInterval? = nil) {
        self.sessionId = sessionId
        self.at = at
        self.toolName = toolName
        self.command = command
        self.wait = wait
    }
}

public struct InterruptionBucket: Equatable, Sendable, Identifiable {
    /// "Bash(npm test)", "WebFetch", "Questions from Claude".
    public var key: String
    /// A permission rule that stops the prompt (for settings.json `permissions.allow`); nil
    /// when no rule applies (questions).
    public var rule: String?
    public var count: Int
    public var totalWait: TimeInterval
    public var medianWait: TimeInterval?
    public var id: String { key }

    public init(key: String, rule: String?, count: Int, totalWait: TimeInterval, medianWait: TimeInterval?) {
        self.key = key
        self.rule = rule
        self.count = count
        self.totalWait = totalWait
        self.medianWait = medianWait
    }
}

public enum Interruptions {
    public static let questionsKey = "Questions from Claude (AskUserQuestion)"
    /// Commands whose second word says what they do (`git push`, `npm test`).
    static let twoWordCommands: Set<String> = [
        "git", "npm", "npx", "pnpm", "yarn", "bun", "gh", "docker", "kubectl", "helm", "swift",
        "cargo", "go", "uv", "pip", "pip3", "make", "brew", "terraform", "gcloud", "aws", "az",
    ]

    /// What the prompt was about and the rule that would allow it.
    public static func classify(toolName: String, command: String?) -> (key: String, rule: String?) {
        switch toolName {
        case "AskUserQuestion":
            return (questionsKey, nil)
        case "Bash":
            guard let prefix = command.flatMap(commandPrefix) else { return ("Bash", nil) }
            return ("Bash(\(prefix))", "Bash(\(prefix):*)")
        default:
            return (toolName, toolName)
        }
    }

    /// First real command of a shell line: skips `cd … &&`, `VAR=x`, `sudo`/`env`/`time`.
    static func commandPrefix(_ command: String) -> String? {
        let firstLine = command.split(separator: "\n").first.map(String.init) ?? command
        for part in firstLine.components(separatedBy: "&&").flatMap({ $0.components(separatedBy: ";") }) {
            var words = part.split(whereSeparator: \.isWhitespace).map(String.init)
            while let w = words.first, w.contains("=") || ["sudo", "env", "time", "command", "exec"].contains(w) {
                words.removeFirst()
            }
            guard let first = words.first, first != "cd" else { continue }
            if twoWordCommands.contains((first as NSString).lastPathComponent), words.count > 1, !words[1].hasPrefix("-") {
                return "\(first) \(words[1])"
            }
            return first
        }
        return nil
    }

    /// Most total waiting first.
    public static func summarize(_ prompts: [PermissionPrompt]) -> [InterruptionBucket] {
        var groups: [String: (rule: String?, waits: [Double], count: Int)] = [:]
        for p in prompts {
            let (key, rule) = classify(toolName: p.toolName, command: p.command)
            var g = groups[key] ?? (rule, [], 0)
            g.count += 1
            if let w = p.wait { g.waits.append(w) }
            groups[key] = g
        }
        return groups.map { key, g in
            InterruptionBucket(key: key, rule: g.rule, count: g.count,
                               totalWait: g.waits.reduce(0, +), medianWait: StatsMath.median(g.waits))
        }
        .sorted { ($0.totalWait, $0.count, $1.key) > ($1.totalWait, $1.count, $0.key) }
    }
}

// MARK: - Session rows for stats and the recap

/// The fields of a stored session that stats and the recap read (Mongo or memory).
public struct SessionRow: Equatable, Sendable {
    public var id: String
    public var repo: String?
    public var sourceRepo: String?
    public var cwd: String?
    public var branch: String?
    public var title: String?
    public var source: SessionSource
    public var state: SessionState
    public var account: ClaudeAccount?
    public var unchecked: Bool
    public var lastEventAt: Date
    public var updatedAt: Date

    public init(_ s: Session) {
        id = s.id
        repo = s.repo
        sourceRepo = s.sourceRepo
        cwd = s.cwd
        branch = s.branch
        title = s.title
        source = s.source
        state = s.state
        account = s.account
        unchecked = s.wasUnchecked
        lastEventAt = s.lastEventAt
        updatedAt = s.updatedAt
    }

    public init(id: String, repo: String?, sourceRepo: String?, cwd: String?, branch: String?, title: String?,
                source: SessionSource, state: SessionState, account: ClaudeAccount?, unchecked: Bool,
                lastEventAt: Date, updatedAt: Date) {
        self.id = id
        self.repo = repo
        self.sourceRepo = sourceRepo
        self.cwd = cwd
        self.branch = branch
        self.title = title
        self.source = source
        self.state = state
        self.account = account
        self.unchecked = unchecked
        self.lastEventAt = lastEventAt
        self.updatedAt = updatedAt
    }
}

/// Fills what older rows lack: the main repo (from the cwd) and the account (D-023).
/// Account, most exact first: what the hook reported; what the desktop app's files or the
/// transcript say (`AccountDirectory`); else the timeline: the one account every known
/// session around that time used (±3 days, or the nearest known sessions on both sides).
/// When two accounts were in use then, it stays unknown rather than guess.
public final class RowResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var repoCache: [String: String?] = [:]
    private let readGitFile: @Sendable (String) -> SourceRepo.GitEntry
    private let directory: AccountDirectory?
    /// Sessions with a known account, by last event (built by `learnTimeline`).
    private var known: [(at: Date, account: ClaudeAccount)] = []
    static let window: TimeInterval = 3 * 86400

    public init(directory: AccountDirectory? = nil,
                readGitFile: @escaping @Sendable (String) -> SourceRepo.GitEntry = SourceRepo.gitEntry) {
        self.directory = directory
        self.readGitFile = readGitFile
    }

    public func repo(_ row: SessionRow) -> String {
        if let r = row.sourceRepo { return r }
        guard let cwd = row.cwd else { return row.repo ?? StatsMath.noRepo }
        lock.lock(); defer { lock.unlock() }
        if let cached = repoCache[cwd] { return cached ?? row.repo ?? StatsMath.noRepo }
        let name = SourceRepo.name(cwd: cwd, fallback: nil, readGitFile: readGitFile)
        repoCache[cwd] = name
        return name ?? row.repo ?? StatsMath.noRepo
    }

    /// Reported or found on disk; nil when only the timeline could tell.
    public func exactAccount(_ row: SessionRow) -> ClaudeAccount? {
        if let a = row.account, a.inferred != true { return a }
        return directory?.account(sessionId: row.id, transcriptPath: nil, cwd: row.cwd)
    }

    /// Feeds the timeline: call with as many rows as possible (all stored sessions).
    public func learnTimeline(_ rows: [SessionRow]) {
        let pairs = rows.compactMap { r in exactAccount(r).map { (at: r.lastEventAt, account: $0) } }
            .sorted { $0.at < $1.at }
        lock.lock(); defer { lock.unlock() }
        known = pairs
    }

    public func account(_ row: SessionRow) -> ClaudeAccount? {
        if let a = exactAccount(row) { return a }
        lock.lock(); defer { lock.unlock() }
        return timelineAccount(at: row.lastEventAt)
    }

    private func timelineAccount(at t: Date) -> ClaudeAccount? {
        guard !known.isEmpty else { return nil }
        var candidates: [ClaudeAccount] = known.filter { abs($0.at.timeIntervalSince(t)) <= Self.window }.map(\.account)
        if candidates.isEmpty {
            if let before = known.last(where: { $0.at <= t }) { candidates.append(before.account) }
            if let after = known.first(where: { $0.at > t }) { candidates.append(after.account) }
        }
        let uuids = Set(candidates.map(\.uuid))
        guard uuids.count == 1, var a = candidates.first else { return nil }
        a.inferred = true
        return a
    }

    public func resolve(_ rows: [SessionRow]) -> [SessionRow] {
        rows.map { r in
            var r = r
            r.sourceRepo = repo(r)
            r.account = account(r)
            return r
        }
    }
}

// MARK: - Weekly recap

public struct RecapSession: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var repo: String
    public var branch: String?
    public var account: ClaudeAccount?
    public var state: SessionState
    public var lastEventAt: Date
    /// Time spent in `working` inside the range.
    public var activeTime: TimeInterval
    public var pullRequests: [String]
    public var unchecked: Bool
}

public struct RecapDay: Equatable, Sendable, Identifiable {
    public var day: Date
    public var sessions: [RecapSession]
    public var id: Date { day }
}

public struct WeeklyRecap: Equatable, Sendable {
    public var from: Date
    public var to: Date
    public var days: [RecapDay]
    public var sessionCount: Int
    public var activeTime: TimeInterval
    public var pullRequests: [String]
    public var uncheckedCount: Int
    /// Sessions per main repo, most first.
    public var byRepo: [Bucket]

    /// Monday 00:00 of the week holding `date`, `weeksBack` weeks earlier.
    public static func weekStart(_ date: Date, weeksBack: Int = 0, calendar: Calendar = .current) -> Date {
        var cal = calendar
        cal.firstWeekday = 2
        let start = cal.dateInterval(of: .weekOfYear, for: date)?.start ?? cal.startOfDay(for: date)
        return cal.date(byAdding: .weekOfYear, value: -weeksBack, to: start) ?? start
    }

    /// Sessions active in [from, to), one row each on the day of their last event.
    /// A session with no working time and no PR in the range is left out (just opened).
    public static func build(rows: [SessionRow], transitions: [StoredTransition], prs: [String: [String]],
                             from: Date, to: Date, now: Date, resolver: RowResolver,
                             calendar: Calendar = .current) -> WeeklyRecap {
        let active = activeTime(transitions, from: from, to: min(to, now))
        var sessions: [RecapSession] = []
        for row in rows where row.lastEventAt >= from && row.lastEventAt < to {
            let time = active[row.id] ?? 0
            let links = prs[row.id] ?? []
            guard time > 0 || !links.isEmpty else { continue }
            let repo = resolver.repo(row)
            sessions.append(RecapSession(id: row.id, title: row.title ?? repo, repo: repo, branch: row.branch,
                                         account: resolver.account(row), state: row.state,
                                         lastEventAt: row.lastEventAt, activeTime: time,
                                         pullRequests: links, unchecked: row.unchecked))
        }
        let byDay = Dictionary(grouping: sessions) { calendar.startOfDay(for: $0.lastEventAt) }
        let days = byDay.keys.sorted(by: >).map { day in
            RecapDay(day: day, sessions: byDay[day]!.sorted { $0.lastEventAt > $1.lastEventAt })
        }
        let allPRs = sessions.flatMap(\.pullRequests)
        return WeeklyRecap(from: from, to: to, days: days, sessionCount: sessions.count,
                           activeTime: sessions.reduce(0) { $0 + $1.activeTime },
                           pullRequests: Array(NSOrderedSet(array: allPRs)) as? [String] ?? allPRs,
                           uncheckedCount: sessions.filter(\.unchecked).count,
                           byRepo: StatsMath.buckets(Dictionary(grouping: sessions, by: \.repo).mapValues(\.count)))
    }

    /// Seconds in `working` per session, clipped to [from, to]. A working stretch with no
    /// later transition runs until `to`, capped at 2 h (a session that died while working).
    public static func activeTime(_ transitions: [StoredTransition], from: Date, to: Date) -> [String: TimeInterval] {
        var result: [String: TimeInterval] = [:]
        for (id, list) in Dictionary(grouping: transitions, by: \.sessionId) {
            let ordered = list.sorted { $0.at != $1.at ? $0.at < $1.at : $0.id < $1.id }
            for (i, t) in ordered.enumerated() where t.to == .working {
                let end = i + 1 < ordered.count ? ordered[i + 1].at : min(to, t.at.addingTimeInterval(7200))
                let d = min(end, to).timeIntervalSince(max(t.at, from))
                if d > 0 { result[id, default: 0] += d }
            }
        }
        return result
    }
}

/// Plain-text form of a recap (the window's "Copy as Markdown").
public enum RecapText {
    public static func markdown(_ r: WeeklyRecap, accountLabel: (ClaudeAccount) -> String,
                                calendar: Calendar = .current) -> String {
        let day = DateFormatter()
        day.calendar = calendar
        day.dateFormat = "EEE d MMM"
        var lines = ["# What shipped: \(day.string(from: r.from)) – \(day.string(from: r.to.addingTimeInterval(-1)))", ""]
        lines.append("\(r.sessionCount) sessions · \(StatsMath.format(r.activeTime)) working · "
                     + "\(r.pullRequests.count) PRs opened · \(r.uncheckedCount) unchecked")
        for d in r.days {
            lines += ["", "## \(day.string(from: d.day))"]
            for s in d.sessions {
                var line = "- **\(s.title)** (\(s.repo)\(s.branch.map { " · \($0)" } ?? ""))"
                line += " · \(StatsMath.format(s.activeTime))"
                if let a = s.account { line += " · \(accountLabel(a))" }
                if s.unchecked { line += " · unchecked" }
                lines.append(line)
                for pr in s.pullRequests { lines.append("  - \(pr)") }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - Which account ran a session (D-023)

/// Finds the account of a session the hook did not report, from what Claude Code leaves on
/// disk, most exact first:
/// 1. the desktop app files every session under `claude-code-sessions/<account uuid>/…`,
///    each `local_*.json` naming the CLI session (`cliSessionId`);
/// 2. the transcript carries the login in its context: "The user's email address is <email>";
/// 3. else nil (the caller falls back to the config dir's current login).
/// Emails and uuids are paired from `~/.claude.json*` (current and backups) and from the
/// accounts the hook reported. An email with no known uuid gets `email:<email>` as its id.
public final class AccountDirectory: @unchecked Sendable {
    private let lock = NSLock()
    private let home: String
    private let desktopSessionsDir: String
    private let now: @Sendable () -> Date
    private var uuidByEmail: [String: String] = [:]
    private var emailByUuid: [String: String] = [:]
    private var desktopUuidBySession: [String: String] = [:]
    private var loadedAt: Date?
    private var emailBySession: [String: String] = [:]
    /// Transcripts without the line yet: retried after a minute (a new session writes it later).
    private var missedAt: [String: Date] = [:]

    static let marker = Data("The user's email address is ".utf8)
    static let maxScan = 8 << 20

    public init(home: String = NSHomeDirectory(),
                desktopSessionsDir: String? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.home = home
        self.desktopSessionsDir = desktopSessionsDir
            ?? home + "/Library/Application Support/Claude/claude-code-sessions"
        self.now = now
    }

    /// An account the hook reported: exact, and pairs its email with its uuid.
    public func learn(_ account: ClaudeAccount) {
        guard account.inferred != true else { return }
        lock.lock(); defer { lock.unlock() }
        pair(uuid: account.uuid, email: account.email)
    }

    /// nil when nothing on disk says.
    /// Every account with a known email: current login, backups, hook reports (D-023).
    public func knownAccounts() -> [ClaudeAccount] {
        lock.lock(); defer { lock.unlock() }
        reloadIfStale()
        return emailByUuid.map { ClaudeAccount(uuid: $0.key, email: $0.value) }
            .sorted { ($0.email ?? "", $0.uuid) < ($1.email ?? "", $1.uuid) }
    }

    public func account(sessionId: String, transcriptPath: String?, cwd: String?) -> ClaudeAccount? {
        lock.lock(); defer { lock.unlock() }
        reloadIfStale()
        if let uuid = desktopUuidBySession[sessionId] {
            return ClaudeAccount(uuid: uuid, email: emailByUuid[uuid], inferred: true)
        }
        guard let email = transcriptEmail(sessionId: sessionId, path: transcriptPath
                ?? cwd.map { TranscriptTitle.defaultPath(sessionId: sessionId, cwd: $0, home: home) }) else { return nil }
        let uuid = uuidByEmail[email] ?? "email:" + email
        return ClaudeAccount(uuid: uuid, email: email, inferred: true)
    }

    // MARK: Locked

    private func pair(uuid: String, email: String?) {
        guard let email, !email.isEmpty, !uuid.hasPrefix("email:") else { return }
        uuidByEmail[email] = uuid
        emailByUuid[uuid] = email
    }

    private func reloadIfStale() {
        let at = now()
        if let loadedAt, at.timeIntervalSince(loadedAt) < 300 { return }
        loadedAt = at
        let fm = FileManager.default
        // Logins, oldest file first so the current one wins.
        let stateFiles = ((try? fm.contentsOfDirectory(atPath: home)) ?? [])
            .filter { $0.hasPrefix(".claude.json") }
            .map { home + "/" + $0 }
            .sorted { (Self.mtime($0) ?? .distantPast) < (Self.mtime($1) ?? .distantPast) }
        for file in stateFiles {
            if let a = ClaudeConfig.account(stateFile: file) { pair(uuid: a.uuid, email: a.email) }
        }
        // Desktop sessions, by account folder.
        guard let accounts = try? fm.contentsOfDirectory(atPath: desktopSessionsDir) else { return }
        for uuid in accounts where !uuid.hasPrefix(".") {
            let root = desktopSessionsDir + "/" + uuid
            guard let walker = fm.enumerator(atPath: root) else { continue }
            for case let rel as String in walker where rel.hasSuffix(".json") && (rel as NSString).lastPathComponent.hasPrefix("local_") {
                if let sid = Self.cliSessionId(root + "/" + rel) { desktopUuidBySession[sid] = uuid }
            }
        }
    }

    private func transcriptEmail(sessionId: String, path: String?) -> String? {
        if let email = emailBySession[sessionId] { return email }
        if let missed = missedAt[sessionId], now().timeIntervalSince(missed) < 60 { return nil }
        guard let path, let email = Self.scanEmail(path: path) else {
            missedAt[sessionId] = now()
            return nil
        }
        emailBySession[sessionId] = email
        missedAt[sessionId] = nil
        return email
    }

    /// What Claude Code writes right after the email; quoted or pasted text rarely has it.
    static let followers = [". Use this email address", ". Use it only to identify"].map { Data($0.utf8) }

    /// First "The user's email address is <email>. Use …" (Claude Code's own context line)
    /// in the file's first 8 MB.
    static func scanEmail(path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var buffer = Data()
        var read = 0
        while read < maxScan, let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            read += chunk.count
            buffer.append(chunk)
            var from = buffer.startIndex
            while let r = buffer.range(of: marker, in: from..<buffer.endIndex) {
                from = r.upperBound
                let tail = Data(buffer[r.upperBound...].prefix(200))
                let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._%+-@".utf8)
                var email = String(decoding: tail.prefix { allowed.contains($0) }, as: UTF8.self)
                while email.hasSuffix(".") { email.removeLast() }
                let rest = tail.dropFirst(email.utf8.count)
                if email.contains("@"), followers.contains(where: { rest.starts(with: $0) }) { return email }
            }
            // Keep a marker split across chunks findable.
            if buffer.count > marker.count + 256 { buffer = Data(buffer.suffix(marker.count + 256)) }
        }
        return nil
    }

    /// `{"sessionId":"local_…","cliSessionId":"<id>",…` near the start of the file.
    static func cliSessionId(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1024) else { return nil }
        let text = String(decoding: head, as: UTF8.self)
        guard let r = text.range(of: "\"cliSessionId\":\"") else { return nil }
        let id = text[r.upperBound...].prefix { $0 != "\"" }
        return id.isEmpty || id.count == text[r.upperBound...].count ? nil : String(id)
    }

    static func mtime(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }
}
