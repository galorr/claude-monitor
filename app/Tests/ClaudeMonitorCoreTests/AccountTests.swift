import Foundation
import Testing
@testable import ClaudeMonitorCore

/// Claude account per session, and clearing ended sessions (decisions.md D-021).
@Suite struct AccountTests {
    static let work = ["account_uuid": "u-work", "account_org": "o-work", "account_email": "me@work.test"]
    static let home = ["account_uuid": "u-home", "account_email": "me@home.test"]

    @Test func decodesAccount() {
        let e = event("SessionStart", at: 0, Self.work)
        #expect(e.account == ClaudeAccount(uuid: "u-work", orgUuid: "o-work", email: "me@work.test"))
        #expect(event("Stop", at: 0, ["account_email": "x@y.test"]).account == nil) // no uuid, no account
    }

    @Test func eventsWithoutAccountKeepIt() {
        let s = store([event("SessionStart", at: 0, Self.work), event("Stop", at: 5)])
        #expect(s.sessions["s1"]?.account?.uuid == "u-work")
    }

    @Test func newerLoginWinsLateEventDoesNot() {
        var s = store([event("SessionStart", at: 0, Self.work), event("UserPromptSubmit", at: 10, Self.home)])
        #expect(s.sessions["s1"]?.account?.uuid == "u-home")
        s.apply(event("Stop", at: 5, Self.work)) // late
        #expect(s.sessions["s1"]?.account?.uuid == "u-home")
    }

    @Test func accountsAreDistinctAndSorted() {
        let s = store([
            event("SessionStart", session: "a", at: 0, Self.work),
            event("SessionStart", session: "b", at: 1, Self.home),
            event("SessionStart", session: "c", at: 2, Self.work),
            event("SessionStart", session: "d", at: 3),
        ])
        #expect(s.accounts.map(\.uuid) == ["u-home", "u-work"])
    }

    @Test func labelFallsBackToEmailThenUuid() {
        var settings = MonitorSettings()
        let a = ClaudeAccount(uuid: "12345678-abcd", email: "me@work.test")
        #expect(a.label(settings) == "me@work.test")
        #expect(ClaudeAccount(uuid: "12345678-abcd").label(settings) == "12345678")
        settings.accountLabels["12345678-abcd"] = "Work"
        #expect(a.label(settings) == "Work")
        settings.accountLabels["12345678-abcd"] = "  "
        #expect(a.label(settings) == "me@work.test")
    }

    @Test func colorIndexIsStableAndInRange() {
        let a = ClaudeAccount(uuid: "42f67d66-0000")
        #expect(a.colorIndex(6) == a.colorIndex(6))
        #expect((0..<6).contains(a.colorIndex(6)))
        #expect(a.colorIndex(0) == 0)
    }

    @Test func settingsWithoutLabelsDecode() throws {
        let old = try JSONSerialization.data(withJSONObject: ["staleAfterMinutes": 7])
        let s = try JSONDecoder().decode(MonitorSettings.self, from: old)
        #expect(s.accountLabels.isEmpty && s.staleAfterMinutes == 7)
    }

    @Test func removeEndedDropsClosedAndDeadOnly() {
        var s = store([
            event("SessionStart", session: "open", at: 0),
            event("SessionStart", session: "closed", at: 0),
            event("SessionEnd", session: "closed", at: 1),
            event("SessionStart", session: "dead", at: 0, ["claude_pid": 999_999]),
        ])
        _ = s.sweep(now: t0.addingTimeInterval(2), settings: MonitorSettings()) { _ in false }
        #expect(s.endedCount == 2)
        let removed = s.removeEnded()
        #expect(removed == ["closed", "dead"])
        #expect(Set(s.sessions.keys) == ["open"])
        #expect(s.endedCount == 0)
        // A new event brings a cleared session back.
        s.apply(event("UserPromptSubmit", session: "closed", at: 3))
        #expect(s.sessions["closed"]?.state == .working)
    }

    @Test func statsByAccount() async throws {
        let mem = InMemoryStore()
        var s = Session(id: "a", at: t0)
        s.account = ClaudeAccount(uuid: "u-work", email: "me@work.test")
        _ = try await mem.upsertSession(s)
        _ = try await mem.upsertSession(Session(id: "b", at: t0))
        let stats = try await mem.stats(since: t0.addingTimeInterval(-1))
        #expect(stats.byAccount.map(\.key).sorted() == [StatsMath.noAccount, "me@work.test"])
    }
}
