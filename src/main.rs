//! ccpilot — a local daemon that monitors Claude Code sessions and lets an
//! external UI answer permission prompts.
//!
//! Binds strictly to 127.0.0.1. All state is in-memory. See README.md.

mod api;
mod config;
mod hooks;
mod models;
mod state;
mod ws;

use std::net::{Ipv4Addr, SocketAddr};
use std::time::Duration;

use axum::{
    response::Html,
    routing::{get, post},
    Router,
};
use clap::Parser;
use tracing::{info, warn};
use tracing_subscriber::EnvFilter;

use crate::config::Config;
use crate::state::{new_state, AppState};

/// How often the stale-session garbage collector runs.
const GC_INTERVAL: Duration = Duration::from_secs(60 * 60);

#[tokio::main]
async fn main() {
    let cfg = Config::parse();
    init_tracing();

    let state = new_state(cfg.decision_timeout());

    // Background GC for stale sessions.
    tokio::spawn(gc_loop(state.clone(), cfg.clone()));

    let app = Router::new()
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
        .with_state(state.clone());

    let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, cfg.port));
    let listener = match tokio::net::TcpListener::bind(addr).await {
        Ok(l) => l,
        Err(e) => {
            warn!(%addr, error = %e, "failed to bind (is another ccpilot running?)");
            std::process::exit(1);
        }
    };

    info!(
        %addr,
        decision_timeout_secs = cfg.decision_timeout,
        stale_after_hours = cfg.stale_after_hours,
        "ccpilot listening"
    );
    info!("debug UI: http://{addr}/   ·   websocket: ws://{addr}/ws");

    let server =
        axum::serve(listener, app).with_graceful_shutdown(shutdown_signal(state.clone()));
    if let Err(e) = server.await {
        warn!(error = %e, "server error");
    }
    info!("ccpilot stopped");
}

fn init_tracing() {
    let filter = EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| EnvFilter::new("info,ccpilot=info,tower_http=warn"));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .pretty()
        .init();
}

/// Serves the throwaway static debug page.
async fn index() -> Html<&'static str> {
    Html(include_str!("../static/index.html"))
}

/// Periodically drops sessions with no events for `--stale-after-hours`.
async fn gc_loop(state: AppState, cfg: Config) {
    let mut ticker = tokio::time::interval(GC_INTERVAL);
    // First tick fires immediately; skip it so we don't GC a just-started daemon.
    ticker.tick().await;
    loop {
        ticker.tick().await;
        let removed = state.gc_stale(cfg.stale_after());
        if removed > 0 {
            info!(removed, "garbage-collected stale sessions");
        }
    }
}

/// Waits for SIGINT, then resolves every pending request as `ask` so no hook is
/// left hanging as the process exits.
async fn shutdown_signal(state: AppState) {
    match tokio::signal::ctrl_c().await {
        Ok(()) => info!("SIGINT received; shutting down gracefully"),
        Err(e) => warn!(error = %e, "failed to listen for SIGINT"),
    }
    state.resolve_all_as_ask();
}
