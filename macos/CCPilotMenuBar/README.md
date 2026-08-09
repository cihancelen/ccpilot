# CCPilotMenuBar

A macOS menu-bar client for the [ccpilot](../../README.md) daemon. It shows your
live Claude Code sessions and lets you answer permission prompts from the menu
bar instead of switching to the terminal.

This is the real client the daemon was designed for (the daemon's `static/`
debug page was only a stand-in). It's a dependency-free SwiftUI Swift Package —
the WebSocket uses `URLSessionWebSocketTask`, no third-party libraries.

## Requirements

- macOS 13+ (uses `MenuBarExtra`)
- Swift 5.10+ toolchain / Xcode 15+

## Run

Start the daemon first (from the repo root):

```bash
cargo run --release            # ccpilot on 127.0.0.1:4517
```

Then run the client:

```bash
cd macos/CCPilotMenuBar
swift run                      # launches the menu-bar app
# or open Package.swift in Xcode and Run
```

## Package as an app

`swift run` is fine for development but has no bundle identifier, so macOS
notifications are disabled. To get a real menu-bar app (and banners), build a
bundle:

```bash
./build-app.sh                 # -> CCPilotMenuBar.app (LSUIElement, ad-hoc signed)
open CCPilotMenuBar.app        # or drag it into /Applications
```

The bundle sets `LSUIElement` (menu-bar only, no Dock icon), a bundle identifier
(`dev.cihancelen.ccpilot-menubar`), and is ad-hoc code-signed for local use. When
run this way, settings live under that bundle id in `UserDefaults`.

## Notifications

When run as the `.app` bundle, the client asks for notification permission on
first launch and posts a banner whenever a new permission prompt arrives
("Permission needed — &lt;project&gt;: &lt;tool&gt;"). **Clicking the banner opens the
popover**, so the prompt that pulled you in is right there to answer. Banners
also appear while the popover is already open, rather than being swallowed
because the app happens to be frontmost. Under `swift run` (no bundle id)
notifications are silently skipped, so nothing crashes during development.

A shield icon appears in the menu bar. Click it to open the popover:

- **Pending permissions** — each shows the project, tool, message, and the raw
  `tool_input`, with **Allow** / **Deny** buttons (posted to
  `POST /api/decisions/{id}`).
- **Sessions** — every monitored session with a colored state badge
  (`active`, `working`, `waiting_for_input`, `needs_attention`, `ended`).
- The icon turns into a filled/badged shield whenever a prompt is waiting.
- **Settings** (gear) — host, port, and optional bearer token; **Apply &
  reconnect** persists them (`UserDefaults`) and reconnects.

The app connects over WebSocket (`/ws`), applies the initial `snapshot`, then
live `session_*` / `permission_*` events, and auto-reconnects with a short
backoff if the daemon restarts.

## Authentication

If the daemon runs with `--token`/`CCPILOT_TOKEN`, put the same value in the
Settings **Token** field. It's sent as `Authorization: Bearer <token>` for REST
and as `?token=<token>` on the WebSocket URL.

The repo's [`scripts/install-daemon.sh`](../../scripts/install-daemon.sh) fills
this in for you (it writes `token` and `port` into the app's `UserDefaults`);
restart the app afterwards so it reconnects with them.

## Layout

```
Sources/CCPilotMenuBar/
  CCPilotApp.swift      @main App; AppDelegate sets accessory policy + wiring
  MenuBarController.swift  NSStatusItem + NSPopover hosting the SwiftUI content
  DaemonStore.swift     WebSocket client + REST decisions; @MainActor ObservableObject
  Models.swift          Codable mirrors of the daemon wire types + ServerEvent enum
  Views.swift           MenuContentView, PendingCard, SessionRow, SettingsView
  Notifications.swift   UserNotifications banners + tap handling (bundle-guarded)
build-app.sh          package the executable into CCPilotMenuBar.app
make-icon.swift       regenerate AppIcon.icns (indigo shield + checkmark)
AppIcon.icns          app icon bundled by build-app.sh
```

To regenerate the icon after editing `make-icon.swift`:

```bash
swift make-icon.swift && iconutil -c icns AppIcon.iconset -o AppIcon.icns
```

## Notes

- Runs as an "accessory" app (no Dock icon), menu-bar only.
- [`scripts/install-daemon.sh`](../../scripts/install-daemon.sh) installs a
  `launchd` agent that opens the app at login. It deliberately omits `KeepAlive`,
  so **Quit** actually quits; bring it back with
  `launchctl kickstart gui/$(id -u)/dev.cihancelen.ccpilot-menubar`.
- The models are a 1:1 mirror of the Rust `ServerEvent` enum and decode the
  daemon's real output (verified against live JSON, including nested
  `tool_input`).
- The status item is plain AppKit (`NSStatusItem` + `NSPopover`) rather than
  SwiftUI's `MenuBarExtra`. `MenuBarExtra` has no public way to open its popover,
  and opening it on a banner tap would mean reaching for its private status item
  through KVC. The content is still the same SwiftUI view, hosted in the popover.
- Not yet included (candidates for later): multi-daemon / remote-host support,
  and Developer ID signing + notarization for distribution (the bundle is ad-hoc
  signed for local use only).
