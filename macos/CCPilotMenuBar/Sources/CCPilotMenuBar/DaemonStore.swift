import Foundation
import Combine

/// Connects to a local ccpilot daemon over WebSocket, keeps an observable
/// snapshot of sessions + pending permission requests, and submits decisions
/// over REST. All mutation happens on the main actor so SwiftUI can bind
/// directly to the `@Published` properties.
@MainActor
final class DaemonStore: ObservableObject {
    static let shared = DaemonStore()

    @Published private(set) var sessions: [Session] = []
    @Published private(set) var pending: [PendingRequest] = []
    @Published private(set) var connected = false
    @Published private(set) var lastError: String?

    // Connection settings (persisted in UserDefaults).
    @Published var host: String
    @Published var port: Int
    @Published var token: String

    private var task: URLSessionWebSocketTask?
    private let session = URLSession(configuration: .default)
    private var running = false

    private init() {
        let d = UserDefaults.standard
        self.host = d.string(forKey: "host") ?? "127.0.0.1"
        self.port = d.object(forKey: "port") as? Int ?? 4517
        self.token = d.string(forKey: "token") ?? ""
    }

    private var baseHTTP: String { "http://\(host):\(port)" }

    // MARK: - Connection lifecycle

    /// Begin (or resume) connecting, retrying until stopped.
    func start() {
        running = true
        connect()
    }

    /// Persist settings and reconnect with them.
    func applySettings() {
        let d = UserDefaults.standard
        d.set(host, forKey: "host")
        d.set(port, forKey: "port")
        d.set(token, forKey: "token")
        reconnect()
    }

    private func reconnect() {
        running = true
        let old = task
        task = nil          // makes the old receive loop exit without retrying
        old?.cancel(with: .goingAway, reason: nil)
        connect()
    }

    private func connect() {
        guard running else { return }
        var comps = URLComponents()
        comps.scheme = "ws"
        comps.host = host
        comps.port = port
        comps.path = "/ws"
        if !token.isEmpty {
            comps.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        guard let url = comps.url else { return }

        let t = session.webSocketTask(with: url)
        task = t
        t.resume()
        lastError = nil
        // `connected` flips true only once the first frame actually arrives
        // (see `handle`), so a down daemon doesn't briefly show "connected".

        Task { await self.receiveLoop(t) }
    }

    private func receiveLoop(_ t: URLSessionWebSocketTask) async {
        while running, task === t {
            do {
                let message = try await t.receive()
                handle(message)
            } catch {
                if task === t {
                    lastError = error.localizedDescription
                }
                break
            }
        }
        // Only the *current* task schedules a reconnect; stale loops just exit.
        if task === t {
            connected = false
            scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        guard running else { return }
        task = nil
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if running, task == nil { connect() }
        }
    }

    // MARK: - Incoming events

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        connected = true
        let data: Data
        switch message {
        case .string(let s): data = Data(s.utf8)
        case .data(let d): data = d
        @unknown default: return
        }
        do {
            let event = try JSONDecoder().decode(ServerEvent.self, from: data)
            apply(event)
        } catch {
            lastError = "decode: \(error.localizedDescription)"
        }
    }

    private func apply(_ event: ServerEvent) {
        switch event {
        case .snapshot(let s, let p):
            sessions = s
            pending = p
        case .sessionUpdated(let session):
            if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[i] = session
            } else {
                sessions.append(session)
            }
        case .sessionEnded(let sessionId):
            sessions.removeAll { $0.id == sessionId }
        case .permissionRequested(let request):
            if !pending.contains(where: { $0.id == request.id }) {
                pending.append(request)
                NotificationManager.shared.notifyPermission(
                    project: request.project,
                    tool: request.toolName,
                    message: request.message)
            }
        case .permissionResolved(let requestId, _, _):
            pending.removeAll { $0.id == requestId }
        }
    }

    // MARK: - Decisions

    /// Submit an allow/deny decision. On `404` (already resolved/timed out) the
    /// request is dropped locally.
    func decide(_ request: PendingRequest, _ behavior: String) {
        let id = request.requestId
        Task { await postDecision(id, behavior) }
    }

    private func postDecision(_ requestId: String, _ behavior: String) async {
        guard let url = URL(string: "\(baseHTTP)/api/decisions/\(requestId)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["behavior": behavior])

        do {
            let (_, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode == 404 {
                pending.removeAll { $0.id == requestId }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }
}
