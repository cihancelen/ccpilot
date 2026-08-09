import AppKit
import Combine
import SwiftUI

/// Owns the status-item button and the popover it presents.
///
/// This is deliberately AppKit rather than SwiftUI's `MenuBarExtra`. The popover
/// has to open on its own when the user taps a notification banner, and
/// `MenuBarExtra` exposes no way to do that — the only route is reaching for its
/// private status item through KVC. Holding the `NSStatusItem` directly costs
/// about fifty lines and makes `show()` a normal method call.
///
/// The content is still the same SwiftUI view, hosted in the popover.
@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()

    private static let width: CGFloat = 380

    init(store: DaemonStore) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        popover.behavior = .transient        // dismisses when you click elsewhere
        popover.animates = false
        popover.contentViewController = NSHostingController(
            rootView: MenuContentView()
                .environmentObject(store)
                .frame(width: Self.width))

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.setAccessibilityTitle("ccpilot")
        }

        // Badge the icon whenever something is waiting on a decision.
        store.$pending
            .map { !$0.isEmpty }
            .removeDuplicates()
            .sink { [weak self] waiting in self?.updateIcon(waiting: waiting) }
            .store(in: &cancellables)

        updateIcon(waiting: !store.pending.isEmpty)
    }

    private func updateIcon(waiting: Bool) {
        let symbol = waiting ? "exclamationmark.shield.fill" : "shield"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "ccpilot")
        image?.isTemplate = true             // let macOS tint it for light/dark
        statusItem.button?.image = image
    }

    @objc private func togglePopover() {
        if popover.isShown { popover.performClose(nil) } else { show() }
    }

    /// Open the popover, activating the app first.
    ///
    /// Without the `activate` call an accessory app's popover appears behind the
    /// frontmost window and never takes key focus, so the Allow/Deny buttons
    /// would need two clicks — one to focus, one to press.
    func show() {
        guard let button = statusItem.button else { return }
        guard !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }
}
