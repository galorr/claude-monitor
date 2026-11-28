import Foundation
import Testing
@testable import ClaudeMonitorCore

/// Notification permission and its warning (decisions.md D-020).
@Suite struct NotificationPermissionTests {
    @Test func authorizationDecidesFirst() {
        #expect(NotificationPermission(authorization: .denied, showsBanner: true, showsInCenter: true) == .denied)
        #expect(NotificationPermission(authorization: .notDetermined, showsBanner: true, showsInCenter: true)
            == .notDetermined)
    }

    @Test(arguments: [(true, true), (true, false), (false, true)])
    func authorizedWithSomewhereToShowIsAllowed(banner: Bool, center: Bool) {
        #expect(NotificationPermission(authorization: .authorized, showsBanner: banner, showsInCenter: center)
            == .allowed)
    }

    @Test func authorizedWithNowhereToShowIsHidden() {
        #expect(NotificationPermission(authorization: .authorized, showsBanner: false, showsInCenter: false)
            == .hidden)
    }

    @Test func onlyAllowedAndUnknownDeliver() {
        #expect(NotificationPermission.allowed.delivers)
        #expect(NotificationPermission.unknown.delivers)
        for blocked in [NotificationPermission.denied, .hidden, .notDetermined, .unavailable] {
            #expect(!blocked.delivers)
        }
    }

    @Test func warnsOnlyWhenBlocked() {
        #expect(NotificationPermission.allowed.warning(enabled: true) == nil)
        #expect(NotificationPermission.unknown.warning(enabled: true) == nil)
        for blocked in [NotificationPermission.denied, .hidden, .notDetermined, .unavailable] {
            #expect(blocked.warning(enabled: true) != nil)
        }
    }

    @Test func noWarningWhenTurnedOffInTheApp() {
        for permission in [NotificationPermission.denied, .hidden, .notDetermined, .unavailable] {
            #expect(permission.warning(enabled: false) == nil)
        }
    }

    @Test func fixButtonOnlyWhereAClickHelps() {
        #expect(NotificationPermission.denied.fixLabel == "Open Settings")
        #expect(NotificationPermission.hidden.fixLabel == "Open Settings")
        #expect(NotificationPermission.notDetermined.fixLabel == "Allow…")
        #expect(NotificationPermission.unavailable.fixLabel == nil)
        #expect(NotificationPermission.allowed.fixLabel == nil)
    }

    @Test func settingsURLPointsAtTheApp() {
        #expect(NotificationPermission.settingsURL(bundleId: "local.claude-monitor").absoluteString
            == "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=local.claude-monitor")
        #expect(NotificationPermission.settingsURL(bundleId: nil).absoluteString
            == "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    }
}
