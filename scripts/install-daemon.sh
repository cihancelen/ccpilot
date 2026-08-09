#!/usr/bin/env bash
# Install ccpilot as launchd user agents — the daemon as a background service,
# the menu-bar client as a login item — with a shared bearer token wired into
# both the daemon and the Claude Code hooks.
#
#   ./scripts/install-daemon.sh            # token + agents + Claude Code hooks
#   ./scripts/install-daemon.sh --no-hooks # skip touching ~/.claude/settings.json
#   ./scripts/install-daemon.sh --uninstall
#
# Idempotent: re-running reuses the existing token and replaces the agents.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABEL="dev.cihancelen.ccpilot"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
TOKEN_FILE="$HOME/.config/ccpilot/token"
LOG="$HOME/Library/Logs/ccpilot.log"
BINARY="$REPO/target/release/ccpilot"
SETTINGS="$HOME/.claude/settings.json"
PORT=4517

# Menu-bar client, started at login by its own agent.
APP_LABEL="dev.cihancelen.ccpilot-menubar"
APP_PLIST="$HOME/Library/LaunchAgents/$APP_LABEL.plist"
APP="$REPO/macos/CCPilotMenuBar/CCPilotMenuBar.app"

# How long the daemon holds a permission hook waiting for a decision from the
# menu-bar app. This is the "how disruptive is an unanswered prompt" knob: until
# it elapses the terminal shows nothing, so keep it short enough to live with.
DECISION_TIMEOUT=20
# The hook must outlast the daemon so the daemon always resolves first and the
# hook never times out underneath it.
HOOK_TIMEOUT=$((DECISION_TIMEOUT + 5))

say() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

uninstall() {
    for label in "$LABEL" "$APP_LABEL"; do
        say "unloading $label"
        launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    done
    rm -f "$PLIST" "$APP_PLIST"
    say "removed both agents from ~/Library/LaunchAgents"
    say "left in place: $TOKEN_FILE, hooks in $SETTINGS, the running app"
    exit 0
}

[[ "${1:-}" == "--uninstall" ]] && uninstall

WITH_HOOKS=1
[[ "${1:-}" == "--no-hooks" ]] && WITH_HOOKS=0

# --- binary ---------------------------------------------------------------
if [[ ! -x "$BINARY" ]]; then
    say "building release binary"
    (cd "$REPO" && cargo build --release)
fi

# --- token ----------------------------------------------------------------
mkdir -p "$(dirname "$TOKEN_FILE")"
if [[ -s "$TOKEN_FILE" ]]; then
    say "reusing token from $TOKEN_FILE"
else
    openssl rand -hex 16 > "$TOKEN_FILE"
    say "generated token -> $TOKEN_FILE"
fi
chmod 600 "$TOKEN_FILE"
TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"

# --- launchd agent --------------------------------------------------------
mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
sed -e "s|__BINARY__|$BINARY|g" \
    -e "s|__TOKEN__|$TOKEN|g" \
    -e "s|__LOG__|$LOG|g" \
    -e "s|__PORT__|$PORT|g" \
    -e "s|__DECISION_TIMEOUT__|$DECISION_TIMEOUT|g" \
    "$REPO/macos/launchd/$LABEL.plist" > "$PLIST"
chmod 600 "$PLIST"          # the plist holds the token

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
launchctl enable "gui/$(id -u)/$LABEL"
say "loaded $LABEL (RunAtLoad + KeepAlive, decision timeout ${DECISION_TIMEOUT}s)"

# --- Claude Code hooks ----------------------------------------------------
if [[ "$WITH_HOOKS" == 1 ]]; then
    CCPILOT_TOKEN="$TOKEN" CCPILOT_PORT="$PORT" CCPILOT_HOOK_TIMEOUT="$HOOK_TIMEOUT" \
        python3 - "$SETTINGS" <<'PY'
import json, os, shutil, sys, datetime

path    = sys.argv[1]
token   = os.environ["CCPILOT_TOKEN"]
port    = os.environ["CCPILOT_PORT"]
hook_to = int(os.environ["CCPILOT_HOOK_TIMEOUT"])

EVENTS = [("SessionStart", "session-start", 5), ("SessionEnd", "session-end", 5),
          ("Stop", "stop", 5), ("UserPromptSubmit", "user-prompt-submit", 5),
          ("Notification", "notification", 5),
          ("PermissionRequest", "permission-request", hook_to)]

cfg = {}
if os.path.exists(path):
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    shutil.copy(path, f"{path}.bak-{stamp}")
    with open(path) as f:
        cfg = json.load(f)

# The token lives once in `env`, which Claude Code applies to every session and
# to the subprocesses it spawns, and the hook headers interpolate it from there.
# Interpolation only resolves names listed in allowedEnvVars — an unlisted one
# silently becomes an empty string, i.e. a 401 that looks like a broken daemon.
cfg.setdefault("env", {})["CCPILOT_TOKEN"] = token

hooks = cfg.setdefault("hooks", {})
for event, endpoint, timeout in EVENTS:
    arr = hooks.setdefault(event, [])
    # Replace any previous ccpilot entry so re-runs don't stack duplicates.
    arr[:] = [m for m in arr
              if not any("/hooks/" in h.get("url", "") and f":{port}" in h.get("url", "")
                         for h in m.get("hooks", []))]
    arr.append({"hooks": [{
        "type": "http",
        "url": f"http://127.0.0.1:{port}/hooks/{endpoint}",
        "timeout": timeout,
        "headers": {"Authorization": "Bearer ${CCPILOT_TOKEN}"},
        "allowedEnvVars": ["CCPILOT_TOKEN"],
    }]})

os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
os.chmod(path, 0o600)        # the settings file now holds the token
print(f"==> hooks written to {path} (backup alongside)")
PY
fi

# --- menu-bar client ------------------------------------------------------
defaults write "$APP_LABEL" token -string "$TOKEN"
defaults write "$APP_LABEL" port -int "$PORT"
say "menu-bar client configured (restart it to pick up the token)"

if [[ ! -d "$APP" ]]; then
    say "building $APP"
    (cd "$REPO/macos/CCPilotMenuBar" && ./build-app.sh >/dev/null)
fi

# Login item for the client. Points at the bundle in this repo, so a later
# ./build-app.sh is picked up at the next login without reinstalling.
sed -e "s|__APP__|$APP|g" \
    "$REPO/macos/launchd/$APP_LABEL.plist" > "$APP_PLIST"

launchctl bootout "gui/$(id -u)/$APP_LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$APP_PLIST"
launchctl enable "gui/$(id -u)/$APP_LABEL"
say "menu-bar client will open at login"

# launchctl bootstrap returns before the process has bound the port, so poll.
for _ in $(seq 1 20); do
    if curl -fsS -H "Authorization: Bearer $TOKEN" \
            "http://127.0.0.1:$PORT/api/sessions" >/dev/null 2>&1; then
        say "daemon is up and authenticating on 127.0.0.1:$PORT"
        break
    fi
    sleep 0.5
done || true

if ! curl -fsS -H "Authorization: Bearer $TOKEN" \
        "http://127.0.0.1:$PORT/api/sessions" >/dev/null 2>&1; then
    echo "!! daemon did not answer within 10s — check $LOG" >&2
    exit 1
fi
say "token: $TOKEN"
