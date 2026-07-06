//! Shared, in-memory application state and the small helpers that keep the
//! session map, pending-request map, and WebSocket broadcast channel in sync.

use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use dashmap::DashMap;
use tokio::sync::{broadcast, oneshot};
use tracing::{debug, info};

use crate::models::{
    project_from_cwd, Behavior, PendingRequest, Resolution, ServerEvent, Session, SessionState,
};

/// Capacity of the broadcast channel that fans events out to WebSocket clients.
/// Generous enough that a briefly-slow client won't lag; if it does, the client
/// re-syncs via the REST snapshot.
const BROADCAST_CAPACITY: usize = 1024;

/// A pending permission request plus the one-shot responder used to unblock the
/// waiting hook handler when a decision arrives.
struct PendingEntry {
    request: PendingRequest,
    /// `Some` until a decision is delivered; taking it out both delivers the
    /// answer and marks the request resolved.
    responder: Option<oneshot::Sender<Behavior>>,
}

pub struct AppStateInner {
    /// session_id -> session.
    sessions: DashMap<String, Session>,
    /// request_id -> pending entry.
    pending: DashMap<String, PendingEntry>,
    /// Fan-out channel to all connected WebSocket clients.
    events: broadcast::Sender<ServerEvent>,
    pub decision_timeout: Duration,
}

/// Cheap-to-clone handle to the shared state.
pub type AppState = Arc<AppStateInner>;

pub fn new_state(decision_timeout: Duration) -> AppState {
    let (events, _) = broadcast::channel(BROADCAST_CAPACITY);
    Arc::new(AppStateInner {
        sessions: DashMap::new(),
        pending: DashMap::new(),
        events,
        decision_timeout,
    })
}

impl AppStateInner {
    /// Subscribe a new WebSocket client to the event stream.
    pub fn subscribe(&self) -> broadcast::Receiver<ServerEvent> {
        self.events.subscribe()
    }

    /// Number of currently-connected WebSocket clients.
    pub fn ui_client_count(&self) -> usize {
        self.events.receiver_count()
    }

    /// Send an event to every connected client. Errors (no receivers) are
    /// ignored — hooks still function with no UI attached.
    fn broadcast(&self, event: ServerEvent) {
        let _ = self.events.send(event);
    }

    /// Snapshot of all sessions, cloned for serialization.
    pub fn sessions_snapshot(&self) -> Vec<Session> {
        self.sessions.iter().map(|e| e.value().clone()).collect()
    }

    /// Snapshot of all unresolved permission requests.
    pub fn pending_snapshot(&self) -> Vec<PendingRequest> {
        self.pending
            .iter()
            .map(|e| e.value().request.clone())
            .collect()
    }

    /// Insert or update a session, refresh `last_event_at`, apply `state`, and
    /// broadcast a `session_updated` event. `cwd` is only applied when
    /// non-empty so later hooks (which may omit it) don't clobber it.
    pub fn upsert_session(&self, session_id: &str, cwd: Option<&str>, state: SessionState) {
        let now = Utc::now();
        let mut entry = self
            .sessions
            .entry(session_id.to_string())
            .or_insert_with(|| Session {
                session_id: session_id.to_string(),
                project: cwd.map(project_from_cwd).unwrap_or_default(),
                cwd: cwd.unwrap_or_default().to_string(),
                state,
                last_event_at: now,
                pending_request: None,
            });

        if let Some(cwd) = cwd.filter(|c| !c.is_empty()) {
            entry.cwd = cwd.to_string();
            entry.project = project_from_cwd(cwd);
        }
        entry.state = state;
        entry.last_event_at = now;

        let session = entry.clone();
        drop(entry);
        self.broadcast(ServerEvent::SessionUpdated { session });
    }

    /// Refresh a session's `last_event_at` without changing state or
    /// broadcasting. Used for low-signal events (noise notifications). No-op if
    /// the session is unknown.
    pub fn bump_last_event(&self, session_id: &str) {
        if let Some(mut s) = self.sessions.get_mut(session_id) {
            s.last_event_at = Utc::now();
        }
    }

    /// Mark a session ended, broadcast `session_ended`, and remove it.
    pub fn end_session(&self, session_id: &str) {
        // Fail any still-open request for this session first.
        self.fail_session_pending(session_id);
        if self.sessions.remove(session_id).is_some() {
            self.broadcast(ServerEvent::SessionEnded {
                session_id: session_id.to_string(),
            });
        }
    }

    /// Register a new pending permission request. Returns the receiver the hook
    /// handler awaits. If no UI client is connected, returns `None` so the hook
    /// can fall back to the terminal immediately without registering anything.
    ///
    /// `cwd` seeds a minimal session if the permission arrives before any
    /// session-start hook (defensive — interactive sessions always start first).
    pub fn register_pending(
        &self,
        request: PendingRequest,
        cwd: Option<&str>,
    ) -> Option<oneshot::Receiver<Behavior>> {
        if self.ui_client_count() == 0 {
            debug!(
                request_id = %request.request_id,
                "no UI clients connected; falling back to terminal"
            );
            return None;
        }

        let (tx, rx) = oneshot::channel();
        let request_id = request.request_id.clone();
        let session_id = request.session_id.clone();

        // Attach the pending request to its session and flip it to
        // needs-attention, creating a minimal session if none exists yet.
        let now = Utc::now();
        let mut s = self
            .sessions
            .entry(session_id.clone())
            .or_insert_with(|| Session {
                session_id: session_id.clone(),
                project: request.project.clone(),
                cwd: cwd.unwrap_or_default().to_string(),
                state: SessionState::NeedsAttention,
                last_event_at: now,
                pending_request: None,
            });
        s.pending_request = Some(request.clone());
        s.state = SessionState::NeedsAttention;
        s.last_event_at = now;
        let session = s.clone();
        drop(s);
        self.broadcast(ServerEvent::SessionUpdated { session });

        self.pending.insert(
            request_id,
            PendingEntry {
                request: request.clone(),
                responder: Some(tx),
            },
        );
        self.broadcast(ServerEvent::PermissionRequested { request });
        Some(rx)
    }

    /// Deliver a UI decision to a waiting hook. Returns `true` if the request
    /// existed and was still open, `false` otherwise (unknown / already
    /// resolved) so the caller can return 404.
    pub fn resolve_pending(&self, request_id: &str, behavior: Behavior) -> bool {
        let Some((_, mut entry)) = self.pending.remove(request_id) else {
            return false;
        };
        let session_id = entry.request.session_id.clone();
        if let Some(tx) = entry.responder.take() {
            // Err only if the hook handler already gave up; harmless.
            let _ = tx.send(behavior);
        }
        self.clear_session_pending(&session_id, SessionState::Working);
        self.broadcast(ServerEvent::PermissionResolved {
            request_id: request_id.to_string(),
            session_id,
            resolution: behavior.into(),
        });
        true
    }

    /// Remove a pending request that timed out (no decision arrived). Broadcasts
    /// a resolution of `ask`. Called by the hook handler on deadline.
    pub fn expire_pending(&self, request_id: &str) {
        if let Some((_, entry)) = self.pending.remove(request_id) {
            let session_id = entry.request.session_id.clone();
            self.clear_session_pending(&session_id, SessionState::WaitingForInput);
            self.broadcast(ServerEvent::PermissionResolved {
                request_id: request_id.to_string(),
                session_id,
                resolution: Resolution::Ask,
            });
        }
    }

    /// Fail any pending request tied to a session that is ending.
    fn fail_session_pending(&self, session_id: &str) {
        let ids: Vec<String> = self
            .pending
            .iter()
            .filter(|e| e.value().request.session_id == session_id)
            .map(|e| e.key().clone())
            .collect();
        for id in ids {
            self.expire_pending(&id);
        }
    }

    /// Detach a session's pending request and set its next state.
    fn clear_session_pending(&self, session_id: &str, next: SessionState) {
        if let Some(mut s) = self.sessions.get_mut(session_id) {
            s.pending_request = None;
            s.state = next;
            s.last_event_at = Utc::now();
            let session = s.clone();
            drop(s);
            self.broadcast(ServerEvent::SessionUpdated { session });
        }
    }

    /// Resolve every outstanding request as `ask` (used on graceful shutdown).
    /// Dropping each responder causes its hook handler to fall back to the
    /// terminal.
    pub fn resolve_all_as_ask(&self) {
        let ids: Vec<String> = self.pending.iter().map(|e| e.key().clone()).collect();
        if !ids.is_empty() {
            info!(count = ids.len(), "resolving pending requests as ask");
        }
        for id in ids {
            self.expire_pending(&id);
        }
    }

    /// Drop sessions with no events older than `max_age`. Returns how many were
    /// removed.
    pub fn gc_stale(&self, max_age: chrono::Duration) -> usize {
        let cutoff = Utc::now() - max_age;
        let stale: Vec<String> = self
            .sessions
            .iter()
            .filter(|e| e.value().last_event_at < cutoff)
            .map(|e| e.key().clone())
            .collect();
        for id in &stale {
            self.end_session(id);
        }
        stale.len()
    }
}
