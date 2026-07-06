import SwiftUI

/// Menu-bar-only SwiftUI app. The icon reflects whether any permission prompt is
/// waiting; clicking it opens the popover with sessions and pending requests.
@main
struct CCPilotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = DaemonStore.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environmentObject(store)
                .frame(width: 380)
        } label: {
            // `shield` normally; a filled/badged shield when attention is needed.
            Image(systemName: store.pending.isEmpty
                  ? "shield"
                  : "exclamationmark.shield.fill")
        }
        .menuBarExtraStyle(.window)
    }
}

/// Hides the Dock icon (menu-bar-only "accessory" app) and starts the daemon
/// connection at launch so the menu-bar icon reflects state before first click.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar-only by default. Set CCPILOT_SHOW_DOCK=1 to also show a Dock
        // icon — handy for confirming the app is running on notched Macs where a
        // crowded menu bar can hide the status item behind the notch.
        let showDock = ProcessInfo.processInfo.environment["CCPILOT_SHOW_DOCK"] == "1"
        NSApp.setActivationPolicy(showDock ? .regular : .accessory)
        NotificationManager.shared.requestAuthorization()
        DaemonStore.shared.start()
    }
}
