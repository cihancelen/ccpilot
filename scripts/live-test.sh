#!/usr/bin/env bash
#
# live-test.sh — verify ccpilot against a REAL Claude Code session, end-to-end,
# without touching your global ~/.claude/settings.json.
#
# It creates a throwaway project directory with *project-local* hooks
# (.claude/settings.json) pointing at a freshly-started daemon, runs a benign
# headless `claude -p` session in it, then shows the lifecycle the daemon
# observed and the resulting session state — proving the UserPromptSubmit /
# Stop (waiting_for_input) wiring works with a live agent.
#
# The SessionEnd hook is intentionally omitted here so the session *persists*
# in `waiting_for_input` for a deterministic final snapshot (SessionEnd removal
# is covered by scripts/simulate.sh). Everything is scoped to a temp dir.
#
# Usage:
#   ./scripts/live-test.sh [port]        # default port 4517
#
# Requirements: `claude` CLI logged in, `python3`, and a built binary
# (`cargo build --release`, or it builds one for you).

set -euo pipefail

PORT="${1:-4517}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/target/release/ccpilot"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ccpilot-live.XXXXXX")"
LOG="$WORK/daemon.log"

command -v claude  >/dev/null || { echo "claude CLI not found on PATH" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 required" >&2; exit 1; }

if [[ ! -x "$BIN" ]]; then
  echo "==> release binary missing; building…"
  ( cd "$ROOT" && cargo build --release )
fi

# Project-local hooks — scoped to $WORK only, global settings untouched.
mkdir -p "$WORK/.claude"
cat > "$WORK/.claude/settings.json" <<JSON
{
  "hooks": {
    "SessionStart":     [{"hooks":[{"type":"http","url":"http://127.0.0.1:${PORT}/hooks/session-start","timeout":5}]}],
    "UserPromptSubmit": [{"hooks":[{"type":"http","url":"http://127.0.0.1:${PORT}/hooks/user-prompt-submit","timeout":5}]}],
    "Stop":             [{"hooks":[{"type":"http","url":"http://127.0.0.1:${PORT}/hooks/stop","timeout":5}]}],
    "Notification":     [{"hooks":[{"type":"http","url":"http://127.0.0.1:${PORT}/hooks/notification","timeout":5}]}]
  }
}
JSON

"$BIN" --port "$PORT" > "$LOG" 2>&1 &
DAEMON=$!
cleanup() {
  kill "$DAEMON" 2>/dev/null || true
  wait "$DAEMON" 2>/dev/null || true   # reap quietly (no "Terminated" noise)
  rm -rf "$WORK"
}
trap cleanup EXIT
sleep 1

echo "==> daemon pid $DAEMON on 127.0.0.1:${PORT}"
echo "==> project: $WORK"
echo "==> running a real headless claude session…"
echo

( cd "$WORK" && timeout 120 claude -p "Reply with exactly one word: pong. Do not use any tools." \
    --output-format text < /dev/null ) 2>&1 | sed 's/^/[claude] /' || echo "[claude exited non-zero / timed out]"

sleep 0.5

echo
echo "==> lifecycle observed by the daemon:"
sed 's/\x1b\[[0-9;]*m//g' "$LOG" \
  | grep -aE "session-start|user-prompt-submit|stop -> waiting_for_input|notification" \
  | sed -E 's/^.*ccpilot::hooks: /     /' || echo "     (none — did hooks fire?)"

echo
echo "==> live session state (expect state=waiting_for_input):"
curl -sS "http://127.0.0.1:${PORT}/api/sessions" | python3 -m json.tool | sed 's/^/     /'

echo
echo "==> note: SessionStart is not emitted in headless -p mode; the daemon"
echo "    creates the session from whichever hook arrives first (resilient by design)."
echo "==> done."
