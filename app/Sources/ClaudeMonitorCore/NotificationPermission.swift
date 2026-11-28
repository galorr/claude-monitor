import Foundation

/// Whether macOS will actually show the app's notifications (decisions.md D-020).
/// The system accepts a post without an error even when it then drops it, so
/// the app has to ask for the settings itself.
public enum NotificationPermission: Equatable, Sendable {
    /// What the system says about the authorization prompt.
    public enum Authorization: Sendable {
        case notDetermined, denied, authorized
    }

    /// Not checked yet (app launch).
    case unknown
    case allowed
    /// Allowed, but with no banner and not kept in Notification Center: nothing to see.
    case hidden
    /// Turned off for the app in System Settings.
    case denied
    /// The system prompt was never answered.
    case notDetermined
    /// Not running from the .app bundle; the notification centre refuses to work.
    case unavailable

    public init(authorization: Authorization, showsBanner: Bool, showsInCenter: Bool) {
        switch authorization {
        case .notDetermined: self = .notDetermined
        case .denied: self = .denied
        case .authorized: self = showsBanner || showsInCenter ? .allowed : .hidden
        }
    }

    /// False when a post would be dropped. `unknown` posts: better a try than a lost banner.
    public var delivers: Bool { self == .allowed || self == .unknown }

    /// Short form for the log.
    public var logLabel: String {
        switch self {
        case .unknown: "not checked yet"
        case .allowed: "allowed"
        case .hidden: "allowed, but banners and Notification Center are off"
        case .denied: "turned off in System Settings"
        case .notDetermined: "permission not answered"
        case .unavailable: "unavailable outside the .app bundle"
        }
    }

    /// The line shown in the panel, or nil when there is nothing to fix:
    /// notifications work, or the user turned them off in the app itself.
    public func warning(enabled: Bool) -> String? {
        guard enabled else { return nil }
        switch self {
        case .unknown, .allowed: return nil
        case .denied: return "Notifications are turned off for Claude Monitor in System Settings."
        case .hidden: return "Notifications are allowed, but banners and Notification Center are both off."
        case .notDetermined: return "macOS has not been told to allow Claude Monitor's notifications."
        case .unavailable: return "Notifications need the app bundle: run ClaudeMonitor.app."
        }
    }

    /// The label of the button next to the warning, or nil when no click can fix it.
    public var fixLabel: String? {
        switch self {
        case .denied, .hidden: "Open Settings"
        case .notDetermined: "Allow…"
        case .unknown, .allowed, .unavailable: nil
        }
    }

    /// The Notifications pane of System Settings, opened on the app's own entry.
    public static func settingsURL(bundleId: String?) -> URL {
        var components = URLComponents()
        components.scheme = "x-apple.systempreferences"
        components.path = "com.apple.Notifications-Settings.extension"
        if let bundleId { components.queryItems = [URLQueryItem(name: "id", value: bundleId)] }
        return components.url!
    }
}
