//! HTTP endpoints called by Claude Code hooks.
//!
//! Every handler returns `200` no matter what — Claude Code treats a non-2xx or
//! timed-out HTTP hook as a *non-blocking error* and continues anyway, so a
//! non-200 here would silently drop the event. Decisions are conveyed purely in
//! the 200 response body.

use axum::{body::Bytes, extract::State, response::IntoResponse, Json};
use chrono::Utc;
use serde_json::{json, Value};
use tracing::{debug, info, warn};
use uuid::Uuid;

use crate::models::{
    notification_needs_attention, project_from_cwd, Behavior, HookPayload, PendingRequest,
    SessionState,
};
use crate::state::AppState;

/// Parse a hook body leniently: we accept any JSON object regardless of
/// `Content-Type`, and tolerate unknown/missing fields. On hard parse failure
/// we log and return an empty payload so the caller can still answer 200.
fn parse(body: &Bytes) -> HookPayload {
    // Full raw payload at debug level — invaluable for confirming the exact
    // fields Claude Code sends (run with RUST_LOG=ccpilot=debug).
    if tracing::enabled!(tracing::Level::DEBUG) {
        debug!(body = %String::from_utf8_lossy(body), "raw hook body");
    }
    match serde_json::from_slice::<HookPayload>(body) {
        Ok(p) => p,
        Err(e) => {
            warn!(error = %e, "failed to parse hook payload; treating as empty");
            HookPayload::default()
        }
    }
}

fn ack() -> impl IntoResponse {
    Json(json!({}))
}

/// `POST /hooks/session-start` — register or refresh a session.
pub async fn session_start(State(state): State<AppState>, body: Bytes) -> impl IntoResponse {
    let p = parse(&body);
    let Some(sid) = p.session_id.as_deref() else {
        warn!("session-start with no session_id");
        return ack();
    };
    info!(session_id = %sid, cwd = ?p.cwd, "session-start");
    state.upsert_session(sid, p.cwd.as_deref(), SessionState::Active);
    ack()
}

/// `POST /hooks/session-end` — mark ended, broadcast, and drop.
pub async fn session_end(State(state): State<AppState>, body: Bytes) -> impl IntoResponse {
    let p = parse(&body);
    let Some(sid) = p.session_id.as_deref() else {
        warn!("session-end with no session_id");
        return ack();
    };
    info!(session_id = %sid, "session-end");
    state.end_session(sid);
    ack()
}

/// `POST /hooks/stop` — Claude stopped; waiting for the next user input.
pub async fn stop(State(state): State<AppState>, body: Bytes) -> impl IntoResponse {
    let p = parse(&body);
    let Some(sid) = p.session_id.as_deref() else {
        warn!("stop with no session_id");
        return ack();
    };
    info!(session_id = %sid, "stop -> waiting_for_input");
    state.upsert_session(sid, p.cwd.as_deref(), SessionState::WaitingForInput);
    ack()
}

/// `POST /hooks/user-prompt-submit` — user sent a prompt; Claude is working.
pub async fn user_prompt_submit(
    State(state): State<AppState>,
    body: Bytes,
) -> impl IntoResponse {
    let p = parse(&body);
    let Some(sid) = p.session_id.as_deref() else {
        warn!("user-prompt-submit with no session_id");
        return ack();
    };
    info!(session_id = %sid, "user-prompt-submit -> working");
    state.upsert_session(sid, p.cwd.as_deref(), SessionState::Working);
    ack()
}

/// `POST /hooks/notification` — inspect `notification_type`; a permission or
/// idle prompt flips the session to `needs_attention`.
pub async fn notification(State(state): State<AppState>, body: Bytes) -> impl IntoResponse {
    let p = parse(&body);
    let Some(sid) = p.session_id.as_deref() else {
        warn!("notification with no session_id");
        return ack();
    };
    let kind = p.notification_type.as_deref().unwrap_or("");
    info!(session_id = %sid, notification_type = %kind, message = ?p.message, "notification");

    if notification_needs_attention(p.notification_type.as_deref(), p.message.as_deref()) {
        // Permission dialog or idle "waiting for input" prompt.
        state.upsert_session(sid, p.cwd.as_deref(), SessionState::NeedsAttention);
    } else {
        // Uninteresting notifications (auth_success, elicitation_*, build info)
        // are logged only; refresh last_event_at without broadcasting noise.
        state.bump_last_event(sid);
    }
    ack()
}

/// `POST /hooks/permission-request` — the critical endpoint. Holds the HTTP
/// response open until the UI decides or the deadline elapses.
///
/// Response bodies:
/// * allow/deny → `{"hookSpecificOutput":{"hookEventName":"PermissionRequest",
///   "decision":{"behavior":"allow"|"deny"}}}`
/// * fall back to terminal ("ask") → `{}` (empty; no decision field).
pub async fn permission_request(
    State(state): State<AppState>,
    body: Bytes,
) -> impl IntoResponse {
    let p = parse(&body);
    let session_id = p.session_id.clone().unwrap_or_default();
    let cwd = p.cwd.clone().unwrap_or_default();
    let project = project_from_cwd(&cwd);
    let tool_name = p.tool_name.clone().unwrap_or_else(|| "unknown".to_string());
    let request_id = Uuid::new_v4().to_string();

    let request = PendingRequest {
        request_id: request_id.clone(),
        session_id: session_id.clone(),
        project,
        tool_name: tool_name.clone(),
        tool_input: p.tool_input.clone().unwrap_or(Value::Null),
        message: p.message.clone(),
        created_at: Utc::now(),
    };

    info!(
        request_id = %request_id,
        session_id = %session_id,
        tool_name = %tool_name,
        "permission-request"
    );

    // No UI connected → don't hold the hook; fall back immediately.
    let Some(rx) = state.register_pending(request, p.cwd.as_deref()) else {
        info!(request_id = %request_id, "ask (no UI connected)");
        return Json(ask_body());
    };

    let timeout = state.decision_timeout;
    match tokio::time::timeout(timeout, rx).await {
        Ok(Ok(behavior)) => {
            info!(request_id = %request_id, decision = %behavior.as_str(), "resolved by UI");
            Json(decision_body(behavior))
        }
        Ok(Err(_)) => {
            // Responder dropped without sending (e.g. graceful shutdown).
            info!(request_id = %request_id, "ask (responder dropped)");
            Json(ask_body())
        }
        Err(_elapsed) => {
            info!(request_id = %request_id, "ask (decision timeout)");
            state.expire_pending(&request_id);
            Json(ask_body())
        }
    }
}

/// Body that grants/denies. Matches the Claude Code `PermissionRequest` schema.
fn decision_body(behavior: Behavior) -> Value {
    json!({
        "hookSpecificOutput": {
            "hookEventName": "PermissionRequest",
            "decision": { "behavior": behavior.as_str() }
        }
    })
}

/// Empty body → Claude Code applies no decision and prompts in the terminal.
fn ask_body() -> Value {
    json!({})
}
