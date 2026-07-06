//! WebSocket endpoint. On connect the client receives a full `snapshot`, then a
//! live stream of incremental `ServerEvent`s. This channel is push-only;
//! decisions are submitted over REST (`POST /api/decisions/{id}`), so any
//! inbound frames are ignored except close.

use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    response::IntoResponse,
};
use futures_util::{SinkExt, StreamExt};
use tokio::sync::broadcast::error::RecvError;
use tracing::{debug, warn};

use crate::models::ServerEvent;
use crate::state::AppState;

pub async fn ws_handler(
    State(state): State<AppState>,
    ws: WebSocketUpgrade,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_socket(socket, state))
}

async fn handle_socket(socket: WebSocket, state: AppState) {
    // Subscribe *before* snapshotting so no event slips through the gap between
    // reading current state and joining the stream. A duplicate delivery is
    // harmless (the client applies events idempotently); a missed one is not.
    let mut rx = state.subscribe();
    debug!(clients = state.ui_client_count(), "ws client connected");

    let snapshot = ServerEvent::Snapshot {
        sessions: state.sessions_snapshot(),
        pending: state.pending_snapshot(),
    };

    let (mut sender, mut receiver) = socket.split();

    if send_event(&mut sender, &snapshot).await.is_err() {
        return;
    }

    loop {
        tokio::select! {
            event = rx.recv() => match event {
                Ok(ev) => {
                    if send_event(&mut sender, &ev).await.is_err() {
                        break;
                    }
                }
                Err(RecvError::Lagged(n)) => {
                    // Client fell behind and dropped events. Push a fresh
                    // snapshot so it re-syncs instead of silently diverging.
                    warn!(skipped = n, "ws client lagged; resyncing with snapshot");
                    let snapshot = ServerEvent::Snapshot {
                        sessions: state.sessions_snapshot(),
                        pending: state.pending_snapshot(),
                    };
                    if send_event(&mut sender, &snapshot).await.is_err() {
                        break;
                    }
                }
                Err(RecvError::Closed) => break,
            },
            incoming = receiver.next() => match incoming {
                Some(Ok(Message::Close(_))) | None => break,
                Some(Ok(_)) => { /* ignore text/binary/ping; push-only channel */ }
                Some(Err(_)) => break,
            },
        }
    }

    debug!("ws client disconnected");
}

async fn send_event(
    sender: &mut futures_util::stream::SplitSink<WebSocket, Message>,
    event: &ServerEvent,
) -> Result<(), ()> {
    let text = match serde_json::to_string(event) {
        Ok(t) => t,
        Err(e) => {
            warn!(error = %e, "failed to serialize ws event");
            return Ok(());
        }
    };
    sender.send(Message::Text(text.into())).await.map_err(|_| ())
}
