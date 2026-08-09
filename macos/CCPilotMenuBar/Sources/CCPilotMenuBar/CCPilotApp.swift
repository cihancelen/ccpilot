import SwiftUI

/// Menu-bar-only app. The status item and its popover are built in AppKit by
/// `MenuBarController` (see the note there on why this isn't `MenuBarExtra`), so
/// this scene exists only to satisfy `App`'s requirement for one.
@main
struct CCPilotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

/// Hides the Dock icon (menu-bar-only "accessory" app), installs the status
/// item, and starts the daemon connection at launch so the icon reflects state
/// before the first click.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBar: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar-only by default. Set CCPILOT_SHOW_DOCK=1 to also show a Dock
        // icon — handy for confirming the app is running on notched Macs where a
        // crowded menu bar can hide the status item behind the notch.
        let showDock = ProcessInfo.processInfo.environment["CCPILOT_SHOW_DOCK"] == "1"
        NSApp.setActivationPolicy(showDock ? .regular : .accessory)

        let controller = MenuBarController(store: DaemonStore.shared)
        menuBar = controller

        // Tapping a "permission needed" banner should land you on the buttons
        // that answer it.
        NotificationManager.shared.onActivate = { [weak controller] in
            controller?.show()
        }
        NotificationManager.shared.requestAuthorization()

        DaemonStore.shared.start()
    }
}
