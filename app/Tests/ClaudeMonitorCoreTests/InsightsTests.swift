import Foundation
import Testing
@testable import ClaudeMonitorCore

/// Source repo, unchecked turns, interruptions and the weekly recap (decisions.md D-022).
@Suite struct InsightsTests {
    // MARK: Source repo

    @Test(arguments: [
        ("/u/git/ace/.claude/worktrees/aii-51-b67ec7", "ace"),
        ("/u/git/ace/.claude/worktrees/aii-1154/huginn_v2/backend", "ace"),
        ("/u/git/airflow3/.worktrees/bugfix-IVX-1", "airflow3"),
    ])
    func worktreeFoldersByPath(path: String, repo: String) {
        #expect(SourceRepo.name(cwd: path, fallback: "x") { _ in .none } == repo)
    }

    @Test func siblingWorktreeByGitFile() {
        let fs: (String) -> SourceRepo.GitEntry = { p in
            switch p {
            case "/u/git/ace-wt-wellspring/.git": .file("/u/git/ace/.git/worktrees/ace-wt-wellspring")
            case "/u/git/ace/.git": .directory
            default: .none
            }
        }
        #expect(SourceRepo.name(cwd: "/u/git/ace-wt-wellspring/huginn_v2", fallback: nil, readGitFile: fs) == "ace")
        #expect(SourceRepo.name(cwd: "/u/git/ace/src", fallback: nil, readGitFile: fs) == "ace")
        #expect(SourceRepo.name(cwd: "/tmp/x", fallback: "x", readGitFile: fs) == "x")
    }

    @Test func realGitFileIsParsed() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let main = dir.appending(path: "main"), wt = dir.appending(path: "wt")
        try FileManager.default.createDirectory(at: main.appending(path: ".git/worktrees/wt"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wt, withIntermediateDirectories: true)
        try "gitdir: \(main.path)/.git/worktrees/wt\n".write(to: wt.appending(path: ".git"), atomically: true, encoding: .utf8)
        #expect(SourceRepo.name(cwd: wt.path, fallback: nil) == "main")
    }

    // MARK: Checks

    @Test(arguments: [
        ("bash app/scripts/test.sh", true), ("npm run lint", true), ("swift build --package-path .", true),
        ("go test ./...", true), ("cd app && pytest -q", true), ("npx tsc --noEmit", true),
        ("git status", false), ("cat test.txt", false), ("ls tests", false), ("echo build", false),
        ("gh pr create --title x", false),
    ])
    func checkCommands(command: String, isCheck: Bool) {
        #expect(Verification.isCheckCommand(command) == isCheck)
    }

    @Test func turnIsUncheckedUntilACheckFollowsTheLastEdit() {
        var s = store([
            event("UserPromptSubmit", at: 0),
            event("PostToolUse", at: 1, ["tool_name": "Edit", "tool_input": ["file_path": "/a"]]),
            event("PostToolUse", at: 2, ["tool_name": "Bash", "tool_input": ["command": "swift test"]]),
            event("PostToolUse", at: 3, ["tool_name": "Write", "tool_input": ["file_path": "/b"]]),
            event("Stop", at: 4),
        ])
        #expect(s.sessions["s1"]?.isUnchecked == true)
        s.apply(event("UserPromptSubmit", at: 5))
        s.apply(event("PostToolUse", at: 6, ["tool_name": "Edit", "tool_input": ["file_path": "/a"]]))
        s.apply(event("PostToolUse", at: 7, ["tool_name": "Skill", "tool_input": ["skill": "verify"]]))
        s.apply(event("Stop", at: 8))
        #expect(s.sessions["s1"]?.isUnchecked == false)
        // A turn with no edits is never unchecked.
        s.apply(event("UserPromptSubmit", at: 9))
        s.apply(event("Stop", at: 10))
        #expect(s.sessions["s1"]?.wasUnchecked == false)
    }

    @Test func browserCheckCounts() {
        #expect(Verification.isCheck(toolName: "mcp__claude-in-chrome__computer", command: nil, skill: nil))
        #expect(!Verification.isCheck(toolName: "Read", command: nil, skill: nil))
    }

    // MARK: Interruptions

    @Test(arguments: [
        ("cd /x && npm test -- --watch", "Bash(npm test)", "Bash(npm test:*)"),
        ("FOO=1 git push origin main", "Bash(git push)", "Bash(git push:*)"),
        ("python3 -I -c 'x'", "Bash(python3)", "Bash(python3:*)"),
    ])
    func bashPrefixes(command: String, key: String, rule: String) {
        let c = Interruptions.classify(toolName: "Bash", command: command)
        #expect(c.key == key && c.rule == rule)
    }

    @Test func summarizeSortsByWaiting() {
        let b = Interruptions.summarize([
            PermissionPrompt(sessionId: "a", at: t0, toolName: "AskUserQuestion", wait: 60),
            PermissionPrompt(sessionId: "a", at: t0, toolName: "AskUserQuestion", wait: 120),
            PermissionPrompt(sessionId: "a", at: t0, toolName: "WebFetch", wait: 10),
            PermissionPrompt(sessionId: "a", at: t0, toolName: "WebFetch"),
        ])
        #expect(b.map(\.key) == [Interruptions.questionsKey, "WebFetch"])
        #expect(b[0].count == 2 && b[0].totalWait == 180 && b[0].medianWait == 90 && b[0].rule == nil)
        #expect(b[1].count == 2 && b[1].rule == "WebFetch")
    }

    @Test func inMemoryPromptsWaitUntilTheNextEvent() async throws {
        let mem = InMemoryStore()
        let lines = [
            event("PermissionRequest", at: 10, ["tool_name": "Bash", "tool_input": ["command": "git push"], "event_id": "e1"]),
            event("PostToolUse", at: 40, ["tool_name": "Bash", "event_id": "e2"]),
        ]
        try await mem.insertEvents(lines.map { e in
            StoredEvent(eventId: e.eventId!, sessionId: e.sessionId, name: e.hookEventName, ts: e.ts,
                        json: try! JSONSerialization.data(withJSONObject: [
                            "session_id": e.sessionId, "hook_event_name": e.hookEventName, "event_id": e.eventId!,
                            "ts": Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(e.ts),
                            "tool_name": e.toolName ?? "", "tool_input": ["command": e.tool?.command ?? ""],
                        ]))
        })
        let prompts = try await mem.permissionPrompts(since: t0)
        #expect(prompts == [PermissionPrompt(sessionId: "s1", at: t0.addingTimeInterval(10), toolName: "Bash",
                                             command: "git push", wait: 30)])
    }

    // MARK: PRs

    @Test func createdPullRequestIsDecoded() {
        let e = event("PostToolUse", at: 0, ["tool_name": "Bash", "tool_input": ["command": "gh pr create"],
            "tool_response": ["gitOperation": ["pr": ["url": "https://github.com/o/r/pull/7", "action": "created"]]]])
        #expect(e.tool?.createdPullRequest == "https://github.com/o/r/pull/7")
        let edited = event("PostToolUse", at: 0, ["tool_name": "Bash",
            "tool_response": ["gitOperation": ["pr": ["url": "https://github.com/o/r/pull/7", "action": "edited"]]]])
        #expect(edited.tool?.createdPullRequest == nil)
    }

    // MARK: Recap

    static func row(_ id: String, at: Double, cwd: String? = nil, account: ClaudeAccount? = nil,
                    unchecked: Bool = false) -> SessionRow {
        SessionRow(id: id, repo: cwd.map { URL(fileURLWithPath: $0).lastPathComponent }, sourceRepo: nil, cwd: cwd,
                   branch: "main", title: "Title \(id)", source: .terminal, state: .doneUnreviewed,
                   account: account, unchecked: unchecked,
                   lastEventAt: t0.addingTimeInterval(at), updatedAt: t0.addingTimeInterval(at))
    }

    static func tr(_ id: String, _ to: SessionState, _ at: Double) -> StoredTransition {
        StoredTransition(StateChange(sessionId: id, from: nil, to: to, at: t0.addingTimeInterval(at)))
    }

    @Test func activeTimeIsClippedAndCapped() {
        let t = [Self.tr("a", .working, -100), Self.tr("a", .doneUnreviewed, 100),
                 Self.tr("b", .working, 0), Self.tr("b", .needsPermission, 50), Self.tr("b", .working, 80),
                 Self.tr("c", .working, 0)]
        let active = WeeklyRecap.activeTime(t, from: t0, to: t0.addingTimeInterval(10_000)).mapValues { $0.rounded() }
        #expect(active["a"] == 100)
        #expect(active["b"] == 7250) // 0→50, then from 80 with nothing after: capped at 2 h
        #expect(active["c"] == 7200)
    }

    @Test func recapGroupsByDayAndFillsAccountsAndRepos() {
        let main = ClaudeAccount(uuid: "u-main", email: "me@main.test")
        let resolver = RowResolver { _ in .none }
        let rows = [
            Self.row("a", at: 3600, cwd: "/u/git/ace/.claude/worktrees/x", unchecked: true),
            Self.row("b", at: 90000, cwd: "/u/git/ace", account: main),
            Self.row("idle", at: 100, cwd: "/u/git/ace"),
        ]
        resolver.learnTimeline(rows)
        let transitions = [Self.tr("a", .working, 0), Self.tr("a", .doneUnreviewed, 600),
                           Self.tr("b", .working, 89000), Self.tr("b", .doneUnreviewed, 89500)]
        let r = WeeklyRecap.build(rows: rows, transitions: transitions, prs: ["b": ["https://github.com/o/r/pull/1"]],
                                  from: t0.addingTimeInterval(-10), to: t0.addingTimeInterval(7 * 86400),
                                  now: t0.addingTimeInterval(100_000), resolver: resolver)
        #expect(r.sessionCount == 2) // "idle" had no working time and no PR
        #expect(r.days.count == 2 && r.days[0].sessions.map(\.id) == ["b"])
        #expect(r.byRepo == [Bucket(key: "ace", count: 2)])
        #expect(r.activeTime.rounded() == 1100 && r.uncheckedCount == 1 && r.pullRequests.count == 1)
        // "a" has no account of its own: the only account in use around it ("b", a day later).
        #expect(r.days.flatMap(\.sessions).allSatisfy { $0.account?.uuid == "u-main" })
        let md = RecapText.markdown(r) { $0.email ?? "" }
        #expect(md.contains("**Title a** (ace · main)") && md.contains("unchecked") && md.contains("/pull/1"))
    }

    @Test func weekStartsOnMonday() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let saturday = Date(timeIntervalSince1970: 1_797_033_600) // Sat 12 Dec 2026, 00:00 UTC
        let monday = WeeklyRecap.weekStart(saturday, calendar: cal)
        #expect(cal.component(.weekday, from: monday) == 2)
        #expect(saturday.timeIntervalSince(monday) == 5 * 86400)
        #expect(WeeklyRecap.weekStart(saturday, weeksBack: 1, calendar: cal) == monday.addingTimeInterval(-7 * 86400))
    }

    // MARK: Accounts for old sessions

    @Test func configDirAndStateFile() {
        #expect(ClaudeConfig.configDir(transcriptPath: "/h/.claude/projects/-x/s.jsonl") == "/h/.claude")
        #expect(ClaudeConfig.stateFile(configDir: "/h/.claude", home: "/h") == "/h/.claude.json")
        #expect(ClaudeConfig.stateFile(configDir: "/h/.claude-work", home: "/h") == "/h/.claude-work/.claude.json")
    }

    @Test func loginIsReadAsInferred() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: ".claude.json")
        try Data(#"{"oauthAccount":{"accountUuid":"u1","emailAddress":"a@b.test"}}"#.utf8).write(to: file)
        #expect(ClaudeConfig.account(stateFile: file.path) == ClaudeAccount(uuid: "u1", email: "a@b.test", inferred: true))
        #expect(ClaudeConfig.account(stateFile: dir.appending(path: "none").path) == nil)
    }

    @Test func setDerivedFillsOnlyMissingAccount() {
        var s = store([event("SessionStart", session: "old", at: 0),
                       event("SessionStart", session: "new", at: 0, ["account_uuid": "u-hook"])])
        let fallback = ClaudeAccount(uuid: "u-main", inferred: true)
        let changedOld = s.setDerived("old", sourceRepo: "ace", fallbackAccount: fallback)
        let changedNew = s.setDerived("new", sourceRepo: nil, fallbackAccount: fallback)
        #expect(changedOld && !changedNew)
        #expect(s.sessions["old"]?.account == fallback && s.sessions["old"]?.sourceRepo == "ace")
        #expect(s.sessions["new"]?.account?.uuid == "u-hook")
    }

    // MARK: D-023 accounts from disk and the timeline

    @Test func timelineOnlyWhenOneAccountWasInUse() {
        let orr = ClaudeAccount(uuid: "u-orr", email: "orr@x.test")
        let cla = ClaudeAccount(uuid: "u-cla", email: "cla@x.test")
        let day: Double = 86400
        let known = [Self.row("k1", at: 10 * day, account: orr), Self.row("k2", at: 20 * day, account: orr),
                     Self.row("k3", at: 30 * day, account: cla), Self.row("k4", at: 30.5 * day, account: orr)]
        let resolver = RowResolver { _ in .none }
        resolver.learnTimeline(known)
        #expect(resolver.account(Self.row("early", at: 0))?.uuid == "u-orr")      // before anything known
        #expect(resolver.account(Self.row("mid", at: 15 * day))?.uuid == "u-orr") // between two orr
        #expect(resolver.account(Self.row("mixed", at: 29 * day)) == nil)        // both in use then
        #expect(resolver.account(Self.row("early", at: 0))?.inferred == true)
        #expect(resolver.account(known[2]) == cla)                                // reported wins
        #expect(resolver.account(Self.row("late", at: 25 * day)) == nil)         // orr before, cla after
    }

    static func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    @Test func directoryReadsDesktopFoldersAndTranscripts() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let desktop = home.appending(path: "Library/Application Support/Claude/claude-code-sessions")
        try Self.write(#"{"sessionId":"local_1","cliSessionId":"desk-1","cwd":"/x"}"#,
                       desktop.appending(path: "u-orr/org/local_1.json"))
        try Self.write(#"{"oauthAccount":{"accountUuid":"u-orr","emailAddress":"orr@x.test"}}"#,
                       home.appending(path: ".claude.json.bak"))
        try Self.write(#"{"oauthAccount":{"accountUuid":"u-cla","emailAddress":"cla@x.test"}}"#,
                       home.appending(path: ".claude.json"))
        let transcript = home.appending(path: ".claude/projects/-w/term-1.jsonl")
        try Self.write(##"{"type":"user","message":{"content":"# userEmail\nThe user's email address is orr@x.test. Use this email address only to identify the user"}}"## + "\n",
                       transcript)
        let other = home.appending(path: ".claude/projects/-w/term-2.jsonl")
        try Self.write(#"{"content":"quoted: The user's email address is fake@x.test. Use it\nThe user's email address is new@x.test. Use it only to identify the user"}"# + "\n", other)
        let dir = AccountDirectory(home: home.path)
        #expect(dir.account(sessionId: "desk-1", transcriptPath: nil, cwd: nil)
                == ClaudeAccount(uuid: "u-orr", email: "orr@x.test", inferred: true))
        #expect(dir.account(sessionId: "term-1", transcriptPath: transcript.path, cwd: nil)?.uuid == "u-orr")
        #expect(dir.account(sessionId: "term-2", transcriptPath: other.path, cwd: nil)?.uuid == "email:new@x.test")
        #expect(dir.account(sessionId: "none", transcriptPath: home.appending(path: "missing").path, cwd: nil) == nil)
    }

    @Test func emailSplitAcrossChunksIsFound() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "t.jsonl")
        let pad = String(repeating: "x", count: (1 << 20) - 10)
        try Self.write(pad + "The user's email address is split@x.test. Use this email address only", url)
        #expect(AccountDirectory.scanEmail(path: url.path) == "split@x.test")
    }

    @Test func settingsListsAccountsKnownOnDisk() {
        let merged = MonitorEngine.mergeAccounts(
            [ClaudeAccount(uuid: "u-cla", email: "cla@x.test")],
            [ClaudeAccount(uuid: "u-orr", email: "orr@x.test"), ClaudeAccount(uuid: "u-cla", email: "cla@x.test")])
        #expect(merged.map(\.uuid) == ["u-cla", "u-orr"])
    }
}
