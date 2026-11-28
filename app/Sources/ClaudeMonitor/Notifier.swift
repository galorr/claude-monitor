import AppKit
import ClaudeMonitorCore
import UserNotifications

/// Posts macOS notifications and reports clicks. Needs the .app bundle
/// (UNUserNotificationCenter refuses to work for an unbundled binary).
final class Notifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let sessionIdKey = "session_id"

    private let log: AppLog
    private let onOpen: @MainActor (String) -> Void
    private let onPermission: @MainActor (NotificationPermission) -> Void
    private let lock = NSLock()
    private var lastPermission: NotificationPermission?
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    init(log: AppLog, onOpen: @escaping @MainActor (String) -> Void,
         onPermission: @escaping @MainActor (NotificationPermission) -> Void) {
        self.log = log
        self.onOpen = onOpen
        self.onPermission = onPermission
        super.init()
    }

    /// Call once the app has finished launching: an authorization request made
    /// earlier (from App.init) is refused with "not allowed" and never prompts.
    func start() {
        center?.delegate = self
        requestAuthorization()
    }

    /// Shows the system prompt if it was never answered; otherwise only re-reads the settings.
    func requestAuthorization() {
        guard let center else {
            report(.unavailable)
            return
        }
        center.requestAuthorization(options: [.alert, .sound]) { [weak self, log] _, error in
            if let error { log.log("notification authorization failed: \(error)") }
            self?.refreshPermission()
        }
    }

    /// Re-reads what System Settings allows and reports a change (D-020).
    func refreshPermission() {
        checkPermission { _ in }
    }

    private func checkPermission(_ then: @escaping @Sendable (NotificationPermission) -> Void) {
        guard let center else {
            report(.unavailable)
            then(.unavailable)
            return
        }
        center.getNotificationSettings { [weak self] settings in
            let permission = NotificationPermission(settings)
            self?.report(permission)
            then(permission)
        }
    }

    private func report(_ permission: NotificationPermission) {
        lock.lock()
        let changed = lastPermission != permission
        lastPermission = permission
        lock.unlock()
        guard changed else { return }
        log.log("notifications: \(permission.logLabel)")
        let onPermission = onPermission
        Task { @MainActor in onPermission(permission) }
    }

    /// Posts only when macOS will show it. `add` reports no error for a notification
    /// the system drops, so the log would claim "notified" for banners nobody saw (D-020).
    private func deliver(_ label: String, _ makeRequest: @escaping @Sendable () -> UNNotificationRequest) {
        checkPermission { [log] permission in
            guard permission.delivers else {
                log.log("notification not shown (\(permission.logLabel)): \(label)")
                return
            }
            UNUserNotificationCenter.current().add(makeRequest()) { error in
                log.log(error.map { "notification failed (\(label)): \($0)" } ?? "notified: \(label)")
            }
        }
    }

    func post(_ session: Session) {
        deliver("\(session.id) \(session.state.rawValue)") {
            let text = NotificationPolicy.content(for: session)
            let content = UNMutableNotificationContent()
            content.title = text.title
            content.subtitle = text.subtitle
            content.body = text.body
            content.sound = .default
            content.threadIdentifier = session.id
            content.userInfo = [Self.sessionIdKey: session.id]
            // A state-coloured thumbnail: the banner shows what kind of attention it wants (D-017).
            if let attachment = NotificationIcons.attachment(for: session.state) {
                content.attachments = [attachment]
            }
            // One per session+state: a newer one replaces an older one instead of stacking.
            return UNNotificationRequest(identifier: "\(session.id).\(session.state.rawValue)",
                                         content: content, trigger: nil)
        }
    }

    /// A process alert (D-018). Clicking it opens the session that started the process.
    func post(_ alert: ProcessAlert) {
        deliver(alert.id) {
            let text = alert.content(now: Date())
            let content = UNMutableNotificationContent()
            content.title = text.title
            content.subtitle = text.subtitle
            content.body = text.body
            content.sound = .default
            if let id = alert.group.sessionId {
                content.threadIdentifier = id
                content.userInfo = [Self.sessionIdKey: id]
            }
            if let attachment = NotificationIcons.attachment(for: alert.kind) { content.attachments = [attachment] }
            return UNNotificationRequest(identifier: alert.id, content: content, trigger: nil)
        }
    }

    /// Removes delivered notifications for a session once it has been dealt with.
    func clear(sessionId: String) {
        center?.removeDeliveredNotifications(
            withIdentifiers: NotificationPolicy.notifyingStates.map { "\(sessionId).\($0.rawValue)" })
    }

    // Menu-bar apps count as "foreground": show banners anyway.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo[Self.sessionIdKey] as? String
        log.log("notification clicked: \(id ?? "no session id") action=\(response.actionIdentifier)")
        let onOpen = onOpen
        if let id { Task { @MainActor in onOpen(id) } }
        completionHandler()
    }
}

extension NotificationPermission {
    init(_ settings: UNNotificationSettings) {
        let authorization: Authorization = switch settings.authorizationStatus {
        case .notDetermined: .notDetermined
        case .denied: .denied
        default: .authorized
        }
        self.init(authorization: authorization,
                  showsBanner: settings.alertSetting == .enabled && settings.alertStyle != .none,
                  showsInCenter: settings.notificationCenterSetting == .enabled)
    }
}

/// Thumbnails for the notification banners, drawn from SF Symbols on a coloured tile.
/// UNNotificationAttachment moves its file into the notification store, so each post
/// gets a fresh copy of a cached render.
enum NotificationIcons {
    private static let directory = FileManager.default.temporaryDirectory
        .appending(path: "ClaudeMonitor-notification-icons", directoryHint: .isDirectory)

    static func attachment(for state: SessionState) -> UNNotificationAttachment? {
        guard let (symbol, color) = style(for: state) else { return nil }
        return attachment(name: state.rawValue, symbol: symbol, color: color)
    }

    /// Process alerts: purple flame for CPU, grey moon for a shell left running or running long.
    static func attachment(for kind: ProcessAlert.Kind) -> UNNotificationAttachment? {
        switch kind {
        case .hot: attachment(name: "proc-hot", symbol: "flame.fill", color: .systemPurple)
        case .leftover, .longRunning: attachment(name: "proc-idle", symbol: "moon.zzz.fill", color: .systemGray)
        }
    }

    private static func attachment(name: String, symbol: String, color: NSColor) -> UNNotificationAttachment? {
        let cached = directory.appending(path: "\(name).png")
        let fm = FileManager.default
        if !fm.fileExists(atPath: cached.path) {
            guard let png = render(symbol: symbol, color: color) else { return nil }
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            guard (try? png.write(to: cached, options: .atomic)) != nil else { return nil }
        }
        let copy = directory.appending(path: "\(name)-\(UUID().uuidString).png")
        guard (try? fm.copyItem(at: cached, to: copy)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: name, url: copy,
                                             options: [UNNotificationAttachmentOptionsThumbnailHiddenKey: false])
    }

    /// Same colours as the session rows.
    static func style(for state: SessionState) -> (symbol: String, color: NSColor)? {
        switch state {
        case .needsPermission: ("hand.raised.fill", .systemRed)
        case .waitingInput: ("questionmark.bubble.fill", .systemOrange)
        case .doneUnreviewed: ("checkmark.circle.fill", .systemBlue)
        default: nil
        }
    }

    /// 256×256 PNG: rounded tile in `color`, white symbol centred.
    static func render(symbol: String, color: NSColor, size: CGFloat = 256) -> Data? {
        let config = NSImage.SymbolConfiguration(pointSize: size * 0.5, weight: .semibold)
        guard let template = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        // Tint the template white in its own transparent image, so only the glyph is hit.
        let glyph = NSImage(size: template.size, flipped: false) { rect in
            template.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            NSColor.white.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: size * 0.22, yRadius: size * 0.22).addClip()
            color.setFill()
            rect.fill()
            let glyphRect = NSRect(x: (size - glyph.size.width) / 2, y: (size - glyph.size.height) / 2,
                                   width: glyph.size.width, height: glyph.size.height)
            glyph.draw(in: glyphRect, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}
