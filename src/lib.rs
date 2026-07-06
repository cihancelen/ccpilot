//! ccpilot library surface: the modules and the axum router, exposed so
//! integration tests (and `main.rs`) can build the app from shared state.

pub mod api;
pub mod config;
pub mod hooks;
pub mod models;
pub mod state;
pub mod ws;

use std::sync::Arc;

use axum::{
    extract::{Request, State},
    http::{header::AUTHORIZATION, StatusCode},
    middleware::{self, Next},
    response::{Html, IntoResponse, Response},
    routing::{get, post},
    Router,
};

use crate::state::AppState;

/// Optional shared secret guarding the API. `None` disables authentication.
pub type AuthToken = Option<Arc<str>>;

/// Build the full application router over the given shared state. All routes
/// (hook ingestion, UI API, WebSocket, debug page) are wired here so tests and
/// the binary share one definition. When `auth` is `Some`, every route except
/// the debug page requires the token (see [`auth_guard`]).
pub fn build_router(state: AppState, auth: AuthToken) -> Router {
    Router::new()
        .route("/", get(index))
        // Hook ingestion (called by Claude Code).
        .route("/hooks/session-start", post(hooks::session_start))
        .route("/hooks/session-end", post(hooks::session_end))
        .route("/hooks/stop", post(hooks::stop))
        .route("/hooks/user-prompt-submit", post(hooks::user_prompt_submit))
        .route("/hooks/notification", post(hooks::notification))
        .route("/hooks/permission-request", post(hooks::permission_request))
        // UI-facing API.
        .route("/api/sessions", get(api::list_sessions))
        .route("/api/pending", get(api::list_pending))
        .route("/api/decisions/{request_id}", post(api::submit_decision))
        .route("/ws", get(ws::ws_handler))
        .with_state(state)
        .layer(middleware::from_fn_with_state(auth, auth_guard))
}

/// Middleware that enforces the shared token when one is configured.
///
/// * No token configured ⇒ pass through (local single-user default).
/// * `GET /` (the debug page) is always open so it can bootstrap the token from
///   the URL fragment and attach it to its own requests.
/// * Everything else must present the token as `Authorization: Bearer <token>`
///   or, for the browser WebSocket (which cannot set headers), a `?token=<token>`
///   query parameter.
async fn auth_guard(State(auth): State<AuthToken>, req: Request, next: Next) -> Response {
    let Some(expected) = auth.as_deref() else {
        return next.run(req).await;
    };
    if req.uri().path() == "/" {
        return next.run(req).await;
    }

    let provided = bearer_header(&req).or_else(|| query_token(&req));
    let ok = provided
        .as_deref()
        .map(|p| constant_time_eq(p.as_bytes(), expected.as_bytes()))
        .unwrap_or(false);
    if ok {
        next.run(req).await
    } else {
        (StatusCode::UNAUTHORIZED, "unauthorized: missing or invalid token\n").into_response()
    }
}

/// Length-then-XOR comparison that doesn't short-circuit on the first differing
/// byte, so a matching prefix can't be inferred from response timing.
fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Extract a bearer token from the `Authorization` header.
fn bearer_header(req: &Request) -> Option<String> {
    req.headers()
        .get(AUTHORIZATION)?
        .to_str()
        .ok()?
        .strip_prefix("Bearer ")
        .map(str::to_string)
}

/// Extract a `token=` value from the query string (used by the browser
/// WebSocket, which cannot set request headers).
fn query_token(req: &Request) -> Option<String> {
    req.uri()
        .query()?
        .split('&')
        .find_map(|kv| kv.strip_prefix("token="))
        .map(str::to_string)
}

/// Serves the throwaway static debug page.
async fn index() -> Html<&'static str> {
    Html(include_str!("../static/index.html"))
}
