//! Integration tests for the ccpilot HTTP API, driving the real axum router
//! in-process via `tower::ServiceExt::oneshot`. Covers the session lifecycle,
//! the held permission-request flow (allow / deny / timeout / no-UI fallback),
//! decision 404s, and the broadcast stream the WebSocket forwards.

use std::sync::Arc;
use std::time::Duration;

use axum::{
    body::Body,
    http::{Request, StatusCode},
    Router,
};
use ccpilot::build_router;
use ccpilot::models::ServerEvent;
use ccpilot::state::{new_state, AppState};
use serde_json::{json, Value};
use tower::ServiceExt;

/// Send a request through a fresh clone of the router, optionally with a bearer
/// token, and return the status and parsed JSON body (`Value::Null` if empty).
async fn send_with(
    app: &Router,
    method: &str,
    uri: &str,
    body: Option<Value>,
    token: Option<&str>,
) -> (StatusCode, Value) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(t) = token {
        builder = builder.header("authorization", format!("Bearer {t}"));
    }
    let req = match body {
        Some(b) => builder
            .header("content-type", "application/json")
            .body(Body::from(b.to_string()))
            .unwrap(),
        None => builder.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
    let val = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap_or(Value::Null)
    };
    (status, val)
}

async fn send(app: &Router, method: &str, uri: &str, body: Option<Value>) -> (StatusCode, Value) {
    send_with(app, method, uri, body, None).await
}

async fn post(app: &Router, uri: &str, body: Value) -> (StatusCode, Value) {
    send(app, "POST", uri, Some(body)).await
}

async fn get(app: &Router, uri: &str) -> Value {
    send(app, "GET", uri, None).await.1
}

/// Poll `GET /api/pending` until a request appears, returning its `request_id`.
async fn wait_for_pending_id(app: &Router) -> String {
    for _ in 0..100 {
        let pending = get(app, "/api/pending").await;
        if let Some(first) = pending.as_array().and_then(|a| a.first()) {
            return first["request_id"].as_str().unwrap().to_string();
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("no pending request appeared");
}

fn state(timeout: Duration) -> AppState {
    new_state(timeout)
}

#[tokio::test]
async fn session_lifecycle_transitions() {
    let app = build_router(state(Duration::from_secs(50)), None);

    // session-start -> active, project derived from cwd.
    let (code, _) = post(&app, "/hooks/session-start", json!({"session_id":"s1","cwd":"/a/b/proj"})).await;
    assert_eq!(code, StatusCode::OK);

    let sessions = get(&app, "/api/sessions").await;
    assert_eq!(sessions.as_array().unwrap().len(), 1);
    assert_eq!(sessions[0]["session_id"], "s1");
    assert_eq!(sessions[0]["project"], "proj");
    assert_eq!(sessions[0]["state"], "active");

    // user-prompt-submit -> working.
    post(&app, "/hooks/user-prompt-submit", json!({"session_id":"s1"})).await;
    assert_eq!(get(&app, "/api/sessions").await[0]["state"], "working");

    // stop -> waiting_for_input.
    post(&app, "/hooks/stop", json!({"session_id":"s1"})).await;
    assert_eq!(get(&app, "/api/sessions").await[0]["state"], "waiting_for_input");

    // session-end -> removed.
    post(&app, "/hooks/session-end", json!({"session_id":"s1"})).await;
    assert_eq!(get(&app, "/api/sessions").await.as_array().unwrap().len(), 0);
}

#[tokio::test]
async fn decision_for_unknown_request_is_404() {
    let app = build_router(state(Duration::from_secs(50)), None);
    let (code, body) = post(&app, "/api/decisions/does-not-exist", json!({"behavior":"allow"})).await;
    assert_eq!(code, StatusCode::NOT_FOUND);
    assert_eq!(body["ok"], false);
}

#[tokio::test]
async fn permission_request_held_then_allowed() {
    let st = state(Duration::from_secs(5));
    let _ui = st.subscribe(); // keep ui_client_count > 0 so the request is held
    let app = build_router(st, None);

    // Fire the permission request; it blocks until we decide.
    let held = app.clone();
    let handle = tokio::spawn(async move {
        post(
            &held,
            "/hooks/permission-request",
            json!({"session_id":"s1","cwd":"/a/proj","tool_name":"Bash",
                   "tool_input":{"command":"ls"},"message":"allow?"}),
        )
        .await
    });

    let id = wait_for_pending_id(&app).await;

    // The session should be flagged needs_attention while it waits.
    let sessions = get(&app, "/api/sessions").await;
    assert_eq!(sessions[0]["state"], "needs_attention");
    assert_eq!(sessions[0]["pending_request"]["request_id"], id);

    let (code, _) = post(&app, &format!("/api/decisions/{id}"), json!({"behavior":"allow"})).await;
    assert_eq!(code, StatusCode::OK);

    let (hook_code, hook_body) = handle.await.unwrap();
    assert_eq!(hook_code, StatusCode::OK);
    assert_eq!(hook_body["hookSpecificOutput"]["hookEventName"], "PermissionRequest");
    assert_eq!(hook_body["hookSpecificOutput"]["decision"]["behavior"], "allow");

    // Resolved: pending is empty and the session cleared its pending_request.
    assert_eq!(get(&app, "/api/pending").await.as_array().unwrap().len(), 0);
    assert!(get(&app, "/api/sessions").await[0].get("pending_request").is_none());
}

#[tokio::test]
async fn permission_request_held_then_denied() {
    let st = state(Duration::from_secs(5));
    let _ui = st.subscribe();
    let app = build_router(st, None);

    let held = app.clone();
    let handle = tokio::spawn(async move {
        post(
            &held,
            "/hooks/permission-request",
            json!({"session_id":"s1","cwd":"/a/proj","tool_name":"Bash","tool_input":{"command":"rm -rf /"}}),
        )
        .await
    });

    let id = wait_for_pending_id(&app).await;
    post(&app, &format!("/api/decisions/{id}"), json!({"behavior":"deny"})).await;

    let (_, hook_body) = handle.await.unwrap();
    assert_eq!(hook_body["hookSpecificOutput"]["decision"]["behavior"], "deny");
}

#[tokio::test]
async fn permission_request_times_out_to_ask() {
    let st = state(Duration::from_millis(150));
    let _ui = st.subscribe();
    let app = build_router(st, None);

    // No decision arrives; the hook must fall back to an empty "ask" body.
    let (code, body) = post(
        &app,
        "/hooks/permission-request",
        json!({"session_id":"s1","cwd":"/a/proj","tool_name":"Bash","tool_input":{"command":"ls"}}),
    )
    .await;

    assert_eq!(code, StatusCode::OK);
    assert_eq!(body, json!({})); // empty => Claude Code prompts in the terminal
    assert_eq!(get(&app, "/api/pending").await.as_array().unwrap().len(), 0);
}

#[tokio::test]
async fn permission_request_without_ui_falls_back_immediately() {
    // No subscriber => ui_client_count == 0.
    let app = build_router(state(Duration::from_secs(50)), None);

    let (code, body) = post(
        &app,
        "/hooks/permission-request",
        json!({"session_id":"s1","cwd":"/a/proj","tool_name":"Bash","tool_input":{"command":"ls"}}),
    )
    .await;

    assert_eq!(code, StatusCode::OK);
    assert_eq!(body, json!({}));
    // Nothing was registered as pending.
    assert_eq!(get(&app, "/api/pending").await.as_array().unwrap().len(), 0);
}

#[tokio::test]
async fn hooks_broadcast_events_to_subscribers() {
    let st = state(Duration::from_secs(50));
    let mut rx = st.subscribe(); // stands in for a WebSocket client
    let app = build_router(st, None);

    post(&app, "/hooks/session-start", json!({"session_id":"s1","cwd":"/x/proj"})).await;

    match rx.recv().await.unwrap() {
        ServerEvent::SessionUpdated { session } => {
            assert_eq!(session.session_id, "s1");
            assert_eq!(session.project, "proj");
        }
        other => panic!("expected SessionUpdated, got {other:?}"),
    }
}

#[tokio::test]
async fn auth_token_enforced_when_configured() {
    let token: ccpilot::AuthToken = Some(Arc::from("s3cret"));
    let app = build_router(state(Duration::from_secs(50)), token);

    // Missing token -> 401.
    let (code, _) = post(&app, "/hooks/session-start", json!({"session_id":"s1","cwd":"/a/proj"})).await;
    assert_eq!(code, StatusCode::UNAUTHORIZED);

    // Wrong token -> 401.
    let (code, _) = send_with(&app, "GET", "/api/sessions", None, Some("nope")).await;
    assert_eq!(code, StatusCode::UNAUTHORIZED);

    // The debug page stays open so it can bootstrap the token from the URL.
    let (code, _) = send(&app, "GET", "/", None).await;
    assert_eq!(code, StatusCode::OK);

    // Correct bearer header -> allowed.
    let (code, _) = send_with(
        &app,
        "POST",
        "/hooks/session-start",
        Some(json!({"session_id":"s1","cwd":"/a/proj"})),
        Some("s3cret"),
    )
    .await;
    assert_eq!(code, StatusCode::OK);

    // Correct query-param token (browser WebSocket path) -> allowed.
    let (code, _) = send(&app, "GET", "/api/sessions?token=s3cret", None).await;
    assert_eq!(code, StatusCode::OK);
}

/// A cross-origin browser request must be refused even with no token set —
/// the tokenless default is exactly where this guard matters, because a
/// "simple" POST needs no preflight and could answer a real prompt.
#[tokio::test]
async fn cross_origin_browser_requests_are_forbidden() {
    let app = build_router(state(Duration::from_millis(200)), None);

    let hostile = |origin: &'static str| async move {
        let app = build_router(state(Duration::from_millis(200)), None);
        let req = Request::builder()
            .method("POST")
            .uri("/hooks/session-start")
            .header("origin", origin)
            .header("content-type", "application/json")
            .body(Body::from(json!({"session_id":"s1"}).to_string()))
            .unwrap();
        app.oneshot(req).await.unwrap().status()
    };

    assert_eq!(hostile("https://evil.example").await, StatusCode::FORBIDDEN);
    assert_eq!(hostile("null").await, StatusCode::FORBIDDEN);
    // Loopback *name* but attacker-controlled port is still us; the port is
    // irrelevant because same-machine is the trust boundary here.
    assert_eq!(hostile("http://127.0.0.1:9999").await, StatusCode::OK);

    // DNS rebinding: Origin looks fine, Host betrays it.
    let req = Request::builder()
        .method("POST")
        .uri("/hooks/session-start")
        .header("host", "evil.example")
        .header("content-type", "application/json")
        .body(Body::from(json!({"session_id":"s1"}).to_string()))
        .unwrap();
    assert_eq!(
        app.clone().oneshot(req).await.unwrap().status(),
        StatusCode::FORBIDDEN
    );
}

/// The guard must not break the clients that actually exist: Claude Code hooks
/// and the Swift app send no Origin, and the debug page sends a loopback one.
#[tokio::test]
async fn local_clients_pass_the_origin_guard() {
    let app = build_router(state(Duration::from_millis(200)), None);

    // No Origin, no Host (curl / native client).
    let (code, _) = post(&app, "/hooks/session-start", json!({"session_id":"s1","cwd":"/a/p"})).await;
    assert_eq!(code, StatusCode::OK);

    for authority in ["127.0.0.1:4517", "localhost:4517", "[::1]:4517"] {
        let req = Request::builder()
            .method("GET")
            .uri("/api/sessions")
            .header("origin", format!("http://{authority}"))
            .header("host", authority)
            .body(Body::empty())
            .unwrap();
        assert_eq!(
            app.clone().oneshot(req).await.unwrap().status(),
            StatusCode::OK,
            "{authority} should be accepted"
        );
    }
}
