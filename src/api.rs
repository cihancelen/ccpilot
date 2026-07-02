//! UI-facing REST API: session/pending listing and decision submission. These
//! are the endpoints the SwiftUI client (and `curl`) call.

use axum::{
    extract::{Path, State},
    http::StatusCode,
    response::IntoResponse,
    Json,
};
use serde_json::json;
use tracing::info;

use crate::models::DecisionBody;
use crate::state::AppState;

/// `GET /api/sessions` — all known sessions, newest activity included.
pub async fn list_sessions(State(state): State<AppState>) -> impl IntoResponse {
    Json(state.sessions_snapshot())
}

/// `GET /api/pending` — all unresolved permission requests.
pub async fn list_pending(State(state): State<AppState>) -> impl IntoResponse {
    Json(state.pending_snapshot())
}

/// `POST /api/decisions/{request_id}` — resolve a pending request.
/// Returns `404` if the request is unknown or already resolved.
pub async fn submit_decision(
    State(state): State<AppState>,
    Path(request_id): Path<String>,
    Json(body): Json<DecisionBody>,
) -> impl IntoResponse {
    info!(
        request_id = %request_id,
        behavior = %body.behavior.as_str(),
        "decision submitted"
    );
    if state.resolve_pending(&request_id, body.behavior) {
        (
            StatusCode::OK,
            Json(json!({ "ok": true, "request_id": request_id })),
        )
    } else {
        (
            StatusCode::NOT_FOUND,
            Json(json!({ "ok": false, "error": "unknown or already-resolved request" })),
        )
    }
}
