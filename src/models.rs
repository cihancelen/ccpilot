//! Data model: sessions, pending permission requests, hook payloads, and the
//! WebSocket event envelope. Everything the SwiftUI client will consume is
//! defined here so the wire contract lives in one place.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Lifecycle state of a Claude Code session as tracked by the daemon.
///
/// Serialized as snake_case strings so the Swift side can model it as a plain
/// enum: `active`, `working`, `waiting_for_input`, `needs_attention`, `ended`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionState {
    /// Session just started (SessionStart hook) or is otherwise alive/idle.
    Active,
    /// User submitted a prompt; Claude is actively working (UserPromptSubmit).
    Working,
    /// Claude stopped and is waiting for the next user input (Stop).
    WaitingForInput,
    /// A permission prompt or idle notification needs a human (Notification /
    /// PermissionRequest).
    NeedsAttention,
    /// Session ended (SessionEnd). Broadcast once, then the session is dropped.
    Ended,
}

/// A monitored Claude Code session. This is exactly the shape returned by
/// `GET /api/sessions` and embedded in WebSocket `session_updated` events.
#[derive(Debug, Clone, Serialize)]
pub struct Session {
    pub session_id: String,
    /// Human-friendly project name, derived from the last path segment of `cwd`.
    pub project: String,
    pub cwd: String,
    pub state: SessionState,
    /// Timestamp of the most recent hook event for this session (RFC 3339).
    pub last_event_at: DateTime<Utc>,
    /// The currently-open permission request for this session, if any.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending_request: Option<PendingRequest>,
}

/// A permission decision awaiting a human answer. Returned by `GET /api/pending`
/// and pushed in `permission_requested` WebSocket events.
#[derive(Debug, Clone, Serialize)]
pub struct PendingRequest {
    pub request_id: String,
    pub session_id: String,
    pub project: String,
    pub tool_name: String,
    /// Raw `tool_input` object exactly as Claude Code sent it.
    pub tool_input: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    pub created_at: DateTime<Utc>,
}

/// The behavior an external UI can request for a pending permission prompt.
///
/// Only `allow` and `deny` are valid decisions in the Claude Code
/// `PermissionRequest` schema. "Ask" (fall back to the terminal) is expressed
/// by returning an empty `{}` hook response rather than a decision, so it is
/// *not* part of this enum — see [`crate::hooks`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Behavior {
    Allow,
    Deny,
}

impl Behavior {
    pub fn as_str(self) -> &'static str {
        match self {
            Behavior::Allow => "allow",
            Behavior::Deny => "deny",
        }
    }
}

/// How a pending request was ultimately resolved. Broadcast to UI clients so
/// they can clear the prompt from their view.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Resolution {
    Allow,
    Deny,
    /// No decision arrived before the deadline (or no UI was connected / the
    /// daemon shut down) — the hook fell back to the terminal prompt.
    Ask,
}

impl From<Behavior> for Resolution {
    fn from(b: Behavior) -> Self {
        match b {
            Behavior::Allow => Resolution::Allow,
            Behavior::Deny => Resolution::Deny,
        }
    }
}

/// Body accepted by `POST /api/decisions/{request_id}`.
#[derive(Debug, Deserialize)]
pub struct DecisionBody {
    pub behavior: Behavior,
}

/// Loosely-typed view of an inbound Claude Code hook payload. Every field is
/// optional because the daemon shares one struct across all hook events and
/// tolerates schema drift — unknown fields are simply ignored.
#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub struct HookPayload {
    pub session_id: Option<String>,
    pub cwd: Option<String>,
    pub transcript_path: Option<String>,
    pub hook_event_name: Option<String>,
    pub permission_mode: Option<String>,

    // Notification-specific.
    pub notification_type: Option<String>,
    pub message: Option<String>,

    // PermissionRequest / tool-related.
    pub tool_name: Option<String>,
    pub tool_input: Option<Value>,
}

/// Incremental events pushed over the WebSocket. The `#[serde(tag = "type")]`
/// attribute produces a discriminated union the Swift client can mirror
/// one-to-one, e.g. `{"type":"snapshot", ...}`.
#[derive(Debug, Clone, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServerEvent {
    /// Full state sent once, immediately on WebSocket connect.
    Snapshot {
        sessions: Vec<Session>,
        pending: Vec<PendingRequest>,
    },
    /// A session was created or changed.
    SessionUpdated { session: Session },
    /// A session ended and was removed.
    SessionEnded { session_id: String },
    /// A new permission prompt is awaiting a decision.
    PermissionRequested { request: PendingRequest },
    /// A permission prompt was resolved (by UI, timeout, or shutdown).
    PermissionResolved {
        request_id: String,
        session_id: String,
        resolution: Resolution,
    },
}

/// Derive a friendly project name from a working directory: the final path
/// segment, or a sensible fallback when the path is empty or the filesystem
/// root.
pub fn project_from_cwd(cwd: &str) -> String {
    std::path::Path::new(cwd)
        .file_name()
        .and_then(|s| s.to_str())
        .map(|s| s.to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "unknown".to_string())
}

/// Whether a `Notification` event means the session needs a human — i.e. a
/// permission dialog or an idle "waiting for your input" prompt.
///
/// The authoritative signal is `notification_type` (Claude Code sends
/// `permission_prompt`, `idle_prompt`, `auth_success`, `elicitation_*`, …). When
/// it is present we trust it exactly. When it is absent (older builds, or a
/// payload variant that omits it) we fall back to a conservative scan of the
/// human `message` text so we still surface genuine attention prompts.
pub fn notification_needs_attention(
    notification_type: Option<&str>,
    message: Option<&str>,
) -> bool {
    match notification_type {
        Some("permission_prompt") | Some("idle_prompt") => return true,
        // A typed-but-uninteresting notification (auth_success, elicitation_*,
        // etc.) is authoritative: do not second-guess it via the message.
        Some(_) => return false,
        None => {}
    }

    let m = message.unwrap_or("").to_ascii_lowercase();
    m.contains("permission")
        || m.contains("waiting for your input")
        || m.contains("needs your input")
        || m.contains("idle")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn project_name_from_cwd() {
        assert_eq!(project_from_cwd("/Users/me/Projects/demo"), "demo");
        assert_eq!(project_from_cwd("/Users/me/Projects/demo/"), "demo");
        assert_eq!(project_from_cwd("/"), "unknown");
        assert_eq!(project_from_cwd(""), "unknown");
        assert_eq!(project_from_cwd("solo"), "solo");
    }

    #[test]
    fn typed_notification_is_authoritative() {
        // Attention types.
        assert!(notification_needs_attention(Some("permission_prompt"), None));
        assert!(notification_needs_attention(Some("idle_prompt"), None));
        // Non-attention types are trusted even if the message mentions permission.
        assert!(!notification_needs_attention(Some("auth_success"), Some("permission granted")));
        assert!(!notification_needs_attention(Some("elicitation_dialog"), None));
        assert!(!notification_needs_attention(Some("something_new"), None));
    }

    #[test]
    fn untyped_notification_infers_from_message() {
        assert!(notification_needs_attention(None, Some("Claude needs your permission to run Bash")));
        assert!(notification_needs_attention(None, Some("Claude is waiting for your input")));
        assert!(notification_needs_attention(None, Some("Session has been idle")));
        assert!(!notification_needs_attention(None, Some("Build finished successfully")));
        assert!(!notification_needs_attention(None, None));
    }

    #[test]
    fn server_event_serializes_with_type_tag() {
        let ev = ServerEvent::PermissionResolved {
            request_id: "r1".into(),
            session_id: "s1".into(),
            resolution: Resolution::Ask,
        };
        let v: Value = serde_json::to_value(&ev).unwrap();
        assert_eq!(v["type"], "permission_resolved");
        assert_eq!(v["resolution"], "ask");
    }
}
