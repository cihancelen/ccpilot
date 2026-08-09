#!/usr/bin/env bash
#
# simulate.sh — fake a Claude Code session lifecycle + permission request against
# a running ccpilot daemon, then resolve the permission via the UI API. Lets you
# test allow/deny end-to-end without running Claude Code.
#
# Usage:
#   ./scripts/simulate.sh [allow|deny]     # default: allow
#
# Env:
#   HOST   host:port of the daemon (default 127.0.0.1:4517)
#   CCPILOT_TOKEN  bearer token, if the daemon runs with --token. Defaults to
#                  the contents of ~/.config/ccpilot/token when that file exists
#                  (which is where scripts/install-daemon.sh puts it).
#
# Note: the daemon only *holds* a permission request while a UI (WebSocket)
# client is connected; with none attached it falls back to "ask" immediately
# (so terminal prompts aren't stalled when your menu-bar app is closed). This
# script therefore opens a throwaway WebSocket connection in the background so
# the hold-and-decide path can be exercised.

set -euo pipefail

HOST="${HOST:-127.0.0.1:4517}"
BASE="http://${HOST}"

TOKEN_FILE="$HOME/.config/ccpilot/token"
if [[ -z "${CCPILOT_TOKEN:-}" && -s "$TOKEN_FILE" ]]; then
  CCPILOT_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"
fi
AUTH=()
[[ -n "${CCPILOT_TOKEN:-}" ]] && AUTH=(-H "Authorization: Bearer ${CCPILOT_TOKEN}")
# macOS ships bash 3.2, where "${AUTH[@]}" on an *empty* array trips `set -u`,
# hence the ${AUTH[@]+"${AUTH[@]}"} form at every call site below.

DECISION="${1:-allow}"
SESSION_ID="sim-$$-$(date +%s)"
CWD="/Users/you/Projects/demo-app"

if [[ "$DECISION" != "allow" && "$DECISION" != "deny" ]]; then
  echo "usage: $0 [allow|deny]" >&2
  exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "python3 is required (used to hold a WebSocket connection open)." >&2
  echo "Alternatively: open ${BASE}/ in a browser, then re-run — the browser" >&2
  echo "provides the UI client and you can click Allow/Deny there." >&2
  exit 1
fi

post() { # post <path> <json>
  curl -sS -X POST "${BASE}$1" \
    -H 'Content-Type: application/json' \
    ${AUTH[@]+"${AUTH[@]}"} \
    -d "$2"
}

echo "==> daemon: ${BASE}   session: ${SESSION_ID}   decision: ${DECISION}"

# ---------------------------------------------------------------------------
# 1. Open a background WebSocket client so the daemon holds permission requests.
# ---------------------------------------------------------------------------
WS_PORT="${HOST##*:}"
WS_HOST="${HOST%%:*}"
python3 - "$WS_HOST" "$WS_PORT" "${CCPILOT_TOKEN:-}" <<'PY' &
import base64, os, socket, sys, urllib.parse
host, port, token = sys.argv[1], int(sys.argv[2]), sys.argv[3]
key = base64.b64encode(os.urandom(16)).decode()
# The daemon accepts the token as a query param on /ws (browsers can't set headers).
path = "/ws" + (f"?token={urllib.parse.quote(token)}" if token else "")
req = (
    f"GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\n"
    "Upgrade: websocket\r\nConnection: Upgrade\r\n"
    f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
)
s = socket.create_connection((host, port))
s.sendall(req.encode())
s.recv(4096)  # handshake response
try:
    while s.recv(4096):  # drain frames; keep the subscription alive
        pass
except Exception:
    pass
PY
WS_PID=$!
cleanup() { kill "$WS_PID" 2>/dev/null || true; }
trap cleanup EXIT
sleep 1  # give the WS upgrade time to register as a UI client

# ---------------------------------------------------------------------------
# 2. Session lifecycle.
# ---------------------------------------------------------------------------
echo "==> session-start"
post /hooks/session-start "$(cat <<JSON
{"session_id":"${SESSION_ID}","cwd":"${CWD}","transcript_path":"/tmp/${SESSION_ID}.jsonl","hook_event_name":"SessionStart"}
JSON
)"; echo

echo "==> user-prompt-submit (-> working)"
post /hooks/user-prompt-submit "$(cat <<JSON
{"session_id":"${SESSION_ID}","cwd":"${CWD}","hook_event_name":"UserPromptSubmit"}
JSON
)"; echo

echo "==> notification (permission_prompt -> needs_attention)"
post /hooks/notification "$(cat <<JSON
{"session_id":"${SESSION_ID}","cwd":"${CWD}","hook_event_name":"Notification","notification_type":"permission_prompt","message":"Claude needs permission to run a Bash command"}
JSON
)"; echo

# ---------------------------------------------------------------------------
# 3. Permission request. This BLOCKS until we decide (or the daemon times out),
#    so run it in the background and capture the eventual hook response.
# ---------------------------------------------------------------------------
RESP_FILE="$(mktemp)"
echo "==> permission-request (held open by daemon)"
post /hooks/permission-request "$(cat <<JSON
{"session_id":"${SESSION_ID}","cwd":"${CWD}","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"rm -rf ./build"},"message":"Do you want to allow Bash to run this command?"}
JSON
)" > "$RESP_FILE" &
PR_PID=$!

# ---------------------------------------------------------------------------
# 4. Find the pending request_id and resolve it.
# ---------------------------------------------------------------------------
# Match on OUR session_id — with real Claude Code hooks installed, /api/pending
# can also hold genuine prompts from live sessions, and answering one of those
# by accident would allow/deny a real tool call.
REQUEST_ID=""
for _ in $(seq 1 20); do
  REQUEST_ID="$(curl -sS ${AUTH[@]+"${AUTH[@]}"} "${BASE}/api/pending" \
    | SIM_SESSION="$SESSION_ID" python3 -c 'import sys, json, os
sid = os.environ["SIM_SESSION"]
mine = [r for r in json.load(sys.stdin) if r.get("session_id") == sid]
print(mine[0]["request_id"] if mine else "")')"
  [[ -n "$REQUEST_ID" ]] && break
  sleep 0.2
done

if [[ -z "$REQUEST_ID" ]]; then
  echo "!! no pending request appeared — is a UI client connected? (daemon may have fallen back to ask)" >&2
  wait "$PR_PID" || true
  echo "hook response: $(cat "$RESP_FILE")"
  rm -f "$RESP_FILE"
  exit 1
fi

echo "==> pending request_id: ${REQUEST_ID}"
echo "==> POST /api/decisions/${REQUEST_ID}  {\"behavior\":\"${DECISION}\"}"
post "/api/decisions/${REQUEST_ID}" "{\"behavior\":\"${DECISION}\"}"; echo

# ---------------------------------------------------------------------------
# 5. Show what Claude Code would have received from the hook.
# ---------------------------------------------------------------------------
wait "$PR_PID" || true
echo "==> hook response body returned to Claude Code:"
cat "$RESP_FILE"; echo
rm -f "$RESP_FILE"

# ---------------------------------------------------------------------------
# 6. Stop: Claude finished responding and is waiting for the next input.
# ---------------------------------------------------------------------------
echo "==> stop (-> waiting_for_input)"
post /hooks/stop "$(cat <<JSON
{"session_id":"${SESSION_ID}","cwd":"${CWD}","hook_event_name":"Stop","stop_hook_active":false}
JSON
)"; echo
echo "==> session state now:"
curl -sS ${AUTH[@]+"${AUTH[@]}"} "${BASE}/api/sessions" \
  | python3 -c 'import sys,json
for s in json.load(sys.stdin):
    print("     " + s["session_id"] + " -> " + s["state"])'

echo "==> session-end"
post /hooks/session-end "$(cat <<JSON
{"session_id":"${SESSION_ID}","hook_event_name":"SessionEnd"}
JSON
)"; echo

echo "==> done."
