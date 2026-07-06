import Foundation
import UserNotifications

/// Posts a macOS notification banner when a new permission prompt arrives.
///
/// `UNUserNotificationCenter` requires the process to have a bundle identifier;
/// running the bare `swift run` executable has none and would trap. Every entry
/// point therefore guards on `Bundle.main.bundleIdentifier` and simply no-ops
/// when unbundled — build the `.app` (see `build-app.sh`) to get banners.
@MainActor
final class NotificationManager {
    static let shared = NotificationManager()

    private var available: Bool { Bundle.main.bundleIdentifier != nil }

    /// Ask for permission to show banners. Safe to call when unbundled (no-op).
    func requestAuthorization() {
        guard available else { return }
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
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
