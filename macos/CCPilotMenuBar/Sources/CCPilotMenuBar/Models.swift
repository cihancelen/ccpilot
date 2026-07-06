import Foundation

// Wire types mirroring the ccpilot daemon's Rust models. Field names use
// explicit CodingKeys (rather than a global snake_case strategy) so that the
// free-form `tool_input` object keeps its original keys when displayed.

/// A monitored Claude Code session (matches `GET /api/sessions` items and the
/// `session` field of a `session_updated` event).
struct Session: Decodable, Identifiable {
    let sessionId: String
    let project: String
    let cwd: String
    let state: String
    let lastEventAt: String
    let pendingRequest: PendingRequest?

    var id: String { sessionId }

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case project, cwd, state
        case lastEventAt = "last_event_at"
        case pendingRequest = "pending_request"
    }
}

/// A permission prompt awaiting a decision.
struct PendingRequest: Decodable, Identifiable {
    let requestId: String
    let sessionId: String
    let project: String
    let toolName: String
    let toolInput: JSONValue
    let message: String?
    let createdAt: String

    var id: String { requestId }

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case sessionId = "session_id"
        case project
        case toolName = "tool_name"
        case toolInput = "tool_input"
        case message
        case createdAt = "created_at"
    }
}

/// Incremental events pushed over the WebSocket. Mirrors the Rust
/// `#[serde(tag = "type")]` enum; decoded by switching on the `type` string.
enum ServerEvent: Decodable {
    case snapshot(sessions: [Session], pending: [PendingRequest])
    case sessionUpdated(Session)
    case sessionEnded(sessionId: String)
    case permissionRequested(PendingRequest)
    case permissionResolved(requestId: String, sessionId: String, resolution: String)

    enum CodingKeys: String, CodingKey {
        case type, sessions, pending, session, request, resolution
        case sessionId = "session_id"
        case requestId = "request_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "snapshot":
            self = .snapshot(
                sessions: try c.decode([Session].self, forKey: .sessions),
                pending: try c.decode([PendingRequest].self, forKey: .pending)
            )
        case "session_updated":
            self = .sessionUpdated(try c.decode(Session.self, forKey: .session))
        case "session_ended":
            self = .sessionEnded(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "permission_requested":
            self = .permissionRequested(try c.decode(PendingRequest.self, forKey: .request))
        case "permission_resolved":
            self = .permissionResolved(
                requestId: try c.decode(String.self, forKey: .requestId),
                sessionId: try c.decode(String.self, forKey: .sessionId),
                resolution: try c.decode(String.self, forKey: .resolution)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "unknown event type: \(type)")
        }
    }
}

/// Minimal recursive JSON value so `tool_input` (arbitrary shape) can be decoded
/// and pretty-printed for display.
enum JSONValue: Decodable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(
                in: c, debugDescription: "unrecognized JSON value")
        }
    }

    /// Convert back to Foundation objects for `JSONSerialization`.
    private var foundationObject: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? Int(n) : n
        case .bool(let b): return b
        case .object(let o): return o.mapValues { $0.foundationObject }
        case .array(let a): return a.map { $0.foundationObject }
        case .null: return NSNull()
        }
    }

    /// Human-readable, indented rendering (falls back to a plain description for
    /// non-container top levels).
    var pretty: String {
        let obj = foundationObject
        if JSONSerialization.isValidJSONObject(obj),
           let data = try? JSONSerialization.data(
               withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            // JSONSerialization escapes forward slashes ("\/"); undo for display.
            return s.replacingOccurrences(of: "\\/", with: "/")
        }
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? String(Int(n)) : String(n)
        case .bool(let b): return String(b)
        case .null: return "null"
        default: return String(describing: obj)
        }
    }
}
