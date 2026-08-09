import Foundation
import UserNotifications

/// Posts a macOS notification banner when a new permission prompt arrives, and
/// reports back when the user taps one.
///
/// `UNUserNotificationCenter` requires the process to have a bundle identifier;
/// running the bare `swift run` executable has none and would trap. Every entry
/// point therefore guards on `Bundle.main.bundleIdentifier` and simply no-ops
/// when unbundled — build the `.app` (see `build-app.sh`) to get banners.
@MainActor
final class NotificationManager: NSObject {
    static let shared = NotificationManager()

    /// Called when the user taps a banner. Set by `AppDelegate` to open the
    /// popover, so the prompt that pulled you in is right there to answer.
    var onActivate: (() -> Void)?

    private var available: Bool { Bundle.main.bundleIdentifier != nil }

    /// Ask for permission to show banners. Safe to call when unbundled (no-op).
    func requestAuthorization() {
        guard available else { return }
        let center = UNUserNotificationCenter.current()
        // Must be set for taps to be delivered at all.
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Show a banner for a pending permission request.
    func notifyPermission(project: String, tool: String, message: String?) {
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = "Permission needed — \(project)"
        content.body = message.map { "\(tool): \($0)" } ?? tool
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

extension NotificationManager: UNUserNotificationCenterDelegate {
    /// The user tapped the banner (or an action on it).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            self.onActivate?()
            completionHandler()
        }
    }

    /// Show the banner even when we're the frontmost app. Opening the popover
    /// activates us, so without this a prompt arriving while it's open would be
    /// swallowed silently.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
