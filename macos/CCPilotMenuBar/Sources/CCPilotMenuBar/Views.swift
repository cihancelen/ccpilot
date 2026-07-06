import SwiftUI

/// Root content shown in the menu-bar popover.
struct MenuContentView: View {
    @EnvironmentObject var store: DaemonStore
    @State private var showSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !store.pending.isEmpty {
                        sectionTitle("Pending permission\(store.pending.count == 1 ? "" : "s")")
                        ForEach(store.pending) { req in
                            PendingCard(request: req)
                        }
                    }

                    sectionTitle("Sessions")
                    if store.sessions.isEmpty {
                        Text("No active sessions")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    } else {
                        ForEach(store.sessions) { s in
                            SessionRow(session: s)
                        }
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: 460)

            if showSettings {
                Divider()
                SettingsView()
            }

            Divider()
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(store.connected ? Color.green : Color.red)
                .frame(width: 8, height: 8)
            Text("ccpilot").font(.headline)
            Spacer()
            Text(store.connected ? "connected" : "reconnecting…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var footer: some View {
        HStack {
            Button {
                withAnimation { showSettings.toggle() }
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            Spacer()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
        .buttonStyle(.plain)
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

/// A single pending permission request with Allow / Deny actions.
struct PendingCard: View {
    @EnvironmentObject var store: DaemonStore
    let request: PendingRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(request.project).font(.subheadline.weight(.semibold))
                Text(request.toolName)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.orange.opacity(0.2))
                    .foregroundStyle(.orange)
                    .clipShape(Capsule())
                Spacer()
                Text(shortTime(request.createdAt))
                    .font(.caption2).foregroundStyle(.secondary)
            }

            if let msg = request.message, !msg.isEmpty {
                Text(msg).font(.callout)
            }

            ScrollView(.vertical) {
                Text(request.toolInput.pretty)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 110)
            .padding(8)
            .background(Color.primary.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 6))

            HStack {
                Button {
                    store.decide(request, "allow")
                } label: {
                    Label("Allow", systemImage: "checkmark").frame(maxWidth: .infinity)
                }
                .tint(.green)

                Button {
                    store.decide(request, "deny")
                } label: {
                    Label("Deny", systemImage: "xmark").frame(maxWidth: .infinity)
                }
                .tint(.red)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(10)
        .background(Color.orange.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.4), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// One row per monitored session.
struct SessionRow: View {
    let session: Session

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.project).font(.subheadline.weight(.medium))
                Text(session.cwd)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Text(stateLabel(session.state))
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(stateColor(session.state).opacity(0.18))
                .foregroundStyle(stateColor(session.state))
                .clipShape(Capsule())
        }
        .padding(.vertical, 2)
    }
}

/// Connection settings (host / port / token), applied on demand.
struct SettingsView: View {
    @EnvironmentObject var store: DaemonStore
    @State private var portText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Host").frame(width: 46, alignment: .leading).font(.caption)
                TextField("127.0.0.1", text: $store.host).textFieldStyle(.roundedBorder)
            }
            HStack {
                Text("Port").frame(width: 46, alignment: .leading).font(.caption)
                TextField("4517", text: $portText).textFieldStyle(.roundedBorder)
                    .onAppear { portText = String(store.port) }
            }
            HStack {
                Text("Token").frame(width: 46, alignment: .leading).font(.caption)
                SecureField("(optional)", text: $store.token).textFieldStyle(.roundedBorder)
            }
            Button("Apply & reconnect") {
                if let p = Int(portText) { store.port = p }
                store.applySettings()
            }
            .font(.callout)
            if let err = store.lastError {
                Text(err).font(.caption2).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - Helpers

func stateColor(_ state: String) -> Color {
    switch state {
    case "needs_attention": return .red
    case "waiting_for_input": return .orange
    case "working": return .blue
    case "active": return .green
    case "ended": return .gray
    default: return .secondary
    }
}

func stateLabel(_ state: String) -> String {
    state.replacingOccurrences(of: "_", with: " ")
}

private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private let timeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
}()

func shortTime(_ iso: String) -> String {
    guard let date = isoFormatter.date(from: iso) else { return "" }
    return timeFormatter.string(from: date)
}
