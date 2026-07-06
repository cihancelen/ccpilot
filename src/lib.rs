//! ccpilot library surface: the modules and the axum router, exposed so
//! integration tests (and `main.rs`) can build the app from shared state.

pub mod api;
pub mod config;
pub mod hooks;
pub mod models;
pub mod state;
pub mod ws;

use axum::{
    response::Html,
    routing::{get, post},
    Router,
};

use crate::state::AppState;

/// Build the full application router over the given shared state. All routes
/// (hook ingestion, UI API, WebSocket, debug page) are wired here so tests and
/// the binary share one definition.
pub fn build_router(state: AppState) -> Router {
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
}

/// Serves the throwaway static debug page.
async fn index() -> Html<&'static str> {
    Html(include_str!("../static/index.html"))
}
