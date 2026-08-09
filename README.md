# ccpilot

A small Rust daemon that monitors your local **Claude Code** sessions and lets an
external UI watch session state and **answer permission prompts remotely**. The
companion menu-bar client lives in [`macos/CCPilotMenuBar`](macos/CCPilotMenuBar).

Claude Code is wired to `ccpilot` through [HTTP hooks](https://code.claude.com/docs/en/hooks):
lifecycle events are POSTed to the daemon, and — critically — the
`PermissionRequest` hook is **held open** by the daemon until a UI client decides
`allow`/`deny`, or a deadline elapses and the prompt falls back to the terminal.

- Binds strictly to `127.0.0.1` (default port `4517`).
- All state is in-memory (no database).
- Clean, stable HTTP + WebSocket contract, consumed by the SwiftUI client.

---

## Build & run

```bash
cargo build --release
./target/release/ccpilot                 # 127.0.0.1:4517, 50s decision timeout
./target/release/ccpilot --port 4600 --decision-timeout 40
```

Flags:

| Flag                  | Default | Env var                      | Meaning                                                        |
| --------------------- | ------- | ---------------------------- | -------------------------------------------------------------- |
| `--port`              | `4517`  | `CCPILOT_PORT`               | TCP port (always bound to `127.0.0.1` only)                    |
| `--decision-timeout`  | `50`    | `CCPILOT_DECISION_TIMEOUT`   | Seconds to hold a permission hook open awaiting a UI decision  |
| `--stale-after-hours` | `24`    | `CCPILOT_STALE_AFTER_HOURS`  | Drop sessions with no events for this long                     |
| `--token`             | *(none)*| `CCPILOT_TOKEN`              | Require this bearer token on every route except `GET /`        |

Every option is configurable by flag **or** environment variable (the flag wins),
which makes it easy to run under `launchd`/a service file, e.g.:

```bash
CCPILOT_DECISION_TIMEOUT=20 CCPILOT_PORT=4517 ./target/release/ccpilot
```

`--decision-timeout` is the knob for how disruptive an unanswered prompt is:
lower falls back to the terminal sooner; higher gives you more time to answer
from the menu-bar app.

Logs are pretty, human-readable `tracing` output at `info`. Override verbosity with
`RUST_LOG`, e.g. `RUST_LOG=ccpilot=debug ./target/release/ccpilot`.

Open <http://127.0.0.1:4517/> for a throwaway debug console (plain HTML/JS) that
lists sessions and lets you Allow/Deny pending prompts. **This is disposable — the
real UI ships later as SwiftUI.**

---

## Install as a background service (recommended)

One script wires up everything on a Mac — a generated token, a `launchd` agent
that keeps the daemon running across reboots, a second agent that opens the
menu-bar client at login, the Claude Code hooks, and the client's settings:

```bash
./scripts/install-daemon.sh              # token + launchd + hooks + client
./scripts/install-daemon.sh --no-hooks   # leave ~/.claude/settings.json alone
./scripts/install-daemon.sh --uninstall  # remove the launchd agent
```

It is idempotent — re-running reuses the existing token, replaces the agents, and
rewrites the hook entries rather than stacking duplicates. It backs up
`~/.claude/settings.json` before touching it.

What it creates:

| Path                                             | Contents                                    |
| ------------------------------------------------ | ------------------------------------------- |
| `~/.config/ccpilot/token`                        | the shared bearer token (mode `600`)        |
| `~/Library/LaunchAgents/dev.cihancelen.ccpilot.plist` | daemon agent, `RunAtLoad` + `KeepAlive` (mode `600` — holds the token) |
| `~/Library/LaunchAgents/dev.cihancelen.ccpilot-menubar.plist` | login item for the menu-bar client |
| `~/Library/Logs/ccpilot.log`                     | daemon stdout/stderr                        |
| `~/.claude/settings.json`                        | the six hooks, each with an `Authorization` header (mode `600`) |

The client's agent runs `open -a` on the bundle and **does not** set `KeepAlive`:
the app has a Quit button, and keeping it alive would relaunch it the moment you
quit. So it starts at login and otherwise stays out of the way — relaunch it by
hand with `launchctl kickstart gui/$(id -u)/dev.cihancelen.ccpilot-menubar`.
Both agents point into this repo, so a later `cargo build --release` or
`macos/CCPilotMenuBar/build-app.sh` is picked up without reinstalling.

The agent runs with a **20s** decision timeout rather than the binary's default
50s: until it elapses an unanswered prompt shows nothing in the terminal, and 50s
of silence is a long time to wait when you aren't looking at the menu bar. Change
`DECISION_TIMEOUT` in `scripts/install-daemon.sh` and re-run — the script derives
the `PermissionRequest` hook timeout from it (`+5s`), so the two can't drift apart.

The agent points at `target/release/ccpilot` **in this repo**, so a later
`cargo build --release` is picked up on the next restart. Manage it with:

```bash
launchctl kickstart -k gui/$(id -u)/dev.cihancelen.ccpilot   # restart the daemon
tail -f ~/Library/Logs/ccpilot.log
```

Both agents appear in System Settings › General › Login Items under "Allow in
the Background", where they can be switched off without uninstalling.

> The token is stored **once**, under the `env` key of `settings.json`, and the
> hook headers interpolate it as `${CCPILOT_TOKEN}`. Claude Code applies `env` to
> every session and to the subprocesses it spawns, so this is more dependable
> than exporting from a shell profile — the hooks get it however `claude` was
> started. Interpolation only resolves names listed in the hook's
> `allowedEnvVars`; an unlisted one becomes an empty string, which reaches the
> daemon as a silent `401`, so the script always writes the two together.
>
> Note the trade-off: `env` also hands the token to every command Claude runs and
> every MCP server it starts. Since `settings.json` is readable by the same user
> anyway, this costs little in practice — but it is a wider blast radius than
> pasting the literal into each of the six headers. The file is chmod `600`.

---

## Wire up Claude Code

The install script above does this for you. To do it by hand instead, merge the
`hooks` block from [`hooks/settings-snippet.json`](hooks/settings-snippet.json)
into `~/.claude/settings.json`.

If you already have a `hooks` section, merge key-by-key (each event is an array —
append your entry). If not, you can copy the whole block. The snippet's top-level
`//*` keys are comments and can be dropped.

The snippet registers six HTTP hooks:

| Claude Code event  | Endpoint                       | Hook timeout |
| ------------------ | ------------------------------ | ------------ |
| `SessionStart`     | `/hooks/session-start`         | 5s           |
| `SessionEnd`       | `/hooks/session-end`           | 5s           |
| `Stop`             | `/hooks/stop`                  | 5s           |
| `UserPromptSubmit` | `/hooks/user-prompt-submit`    | 5s           |
| `Notification`     | `/hooks/notification`          | 5s           |
| `PermissionRequest`| `/hooks/permission-request`    | 55s          |

> The `PermissionRequest` hook timeout (55s) is deliberately just **above** the
> daemon's `--decision-timeout` (50s) so the daemon always resolves first and the
> hook never times out underneath it. If you change `--decision-timeout`, keep the
> hook timeout a few seconds higher.

If the daemon isn't running (or is slow), Claude Code treats the hook as a
non-blocking error and continues normally — so leaving these hooks configured is
safe even when `ccpilot` is off.

### When hooks don't fire

Both likely causes fail *silently*, so check them before suspecting the daemon:

1. **The settings file didn't load.** A `settings.json` with invalid JSON is
   skipped without an error. Run `/status` in Claude Code and look at "Setting
   sources" — if your file isn't listed, it never loaded. `python3 -m json.tool
   ~/.claude/settings.json` will point at the syntax error.
2. **The token didn't interpolate.** The daemon answers `401` and the hook is
   treated as a non-blocking error, so nothing surfaces in the terminal.
   `grep unauthorized ~/Library/Logs/ccpilot.log` shows it. Usually the hook is
   missing `"allowedEnvVars": ["CCPILOT_TOKEN"]`.

Settings are re-read when the file changes, so hook edits take effect without
restarting the session. Scope also matters: a project's
`.claude/settings.local.json` beats `.claude/settings.json`, which beats
`~/.claude/settings.json` — handy for trying hooks against one repo before
promoting them to your user settings.

---

## Browser protection (always on)

The daemon binds to `127.0.0.1`, which keeps other machines out but not the
browser already running on yours. A page on any site can send a *simple*
cross-origin `POST` to `http://127.0.0.1:4517` — no preflight, no headers it
isn't allowed to set — and while it can't read the reply, `POST
/api/decisions/{id}` doesn't need one to approve a real permission prompt.

So every request is checked before the token is even considered:

- an `Origin` header, if present, must be loopback. Browsers attach it to
  cross-origin requests and to same-origin `POST`s; `curl`, the Swift client and
  Claude Code's hooks send none and pass straight through.
- a `Host` header, if present, must be loopback too — that's the DNS-rebinding
  case, where `evil.com` resolves to `127.0.0.1` so `Origin` looks legitimate.

Anything else gets `403`. This matters most when no token is set, which is the
zero-config default below.

---

## Authentication (optional)

The `Origin` check stops browsers; it does nothing about other local processes.
Any program running as you can reach `http://127.0.0.1:4517`. To stop one from
reading your sessions or answering permission prompts, set a shared token:

```bash
CCPILOT_TOKEN=$(openssl rand -hex 16) ./target/release/ccpilot
# or: ./target/release/ccpilot --token my-secret
```

`scripts/install-daemon.sh` sets this up for you and keeps the token in
`~/.config/ccpilot/token`; the scripts below read that file automatically.

When set, every route except the debug page (`GET /`) requires the token as
`Authorization: Bearer <token>`. The browser WebSocket, which can't set headers,
uses a `?token=<token>` query param instead.

- **Claude Code hooks:** define the token once at the top level of
  `~/.claude/settings.json`, then interpolate it into each hook. `allowedEnvVars`
  is not optional — without it the reference resolves to an empty string.

  ```jsonc
  {
    "env": { "CCPILOT_TOKEN": "…" },
    "hooks": { /* … */ }
  }
  ```
  ```jsonc
  {
    "type": "http",
    "url": "http://127.0.0.1:4517/hooks/permission-request",
    "timeout": 25,
    "headers": { "Authorization": "Bearer ${CCPILOT_TOKEN}" },
    "allowedEnvVars": ["CCPILOT_TOKEN"]
  }
  ```

- **Debug page:** open it with the token in the URL fragment —
  `http://127.0.0.1:4517/#my-secret` (kept in `sessionStorage`, sent as a header
  for REST and `?token=` for the WebSocket).
- **SwiftUI client:** put the token in Settings › Token (the install script does
  this for you). It goes out as `Authorization: Bearer <token>` on REST and as
  `?token=` on the WebSocket URL.

With no token configured the daemon logs a warning and accepts any local caller
(the zero-config default). Browsers are still turned away by the `Origin` check
above, but nothing stops another process on your machine.

---

## How permission decisions flow

```
Claude Code ──POST /hooks/permission-request──▶ ccpilot
                                                  │  create PendingRequest {request_id, …}
                                                  │  broadcast "permission_requested" over /ws
                                                  │  HOLD the HTTP response (tokio oneshot)
   UI (SwiftUI / debug page) ◀──────────────────┘
        │
        └─POST /api/decisions/{request_id} {"behavior":"allow"|"deny"}
                                                  │  resolve oneshot
Claude Code ◀──200 hookSpecificOutput────────────┘
```

The hook response bodies:

```jsonc
// allow / deny
{ "hookSpecificOutput": { "hookEventName": "PermissionRequest",
                          "decision": { "behavior": "allow" } } }

// fall back to the terminal ("ask")
{}
```

**On "ask" / falling back:** the Claude Code `PermissionRequest` schema only
accepts `allow` or `deny`. To let the prompt fall back to the normal terminal
question, the daemon returns an empty `{}` (no decision). This happens when:

- no UI (WebSocket) client is connected → returns `{}` **immediately** so terminal
  prompts aren't stalled while your menu-bar app is closed;
- no decision arrives before `--decision-timeout`;
- the daemon receives `SIGINT` while a request is open.

The daemon **never** leaves a hook hanging past the deadline.

---

## HTTP / WebSocket API contract

Stable surface for the SwiftUI client.

### Hook ingestion (called by Claude Code)

| Method + path                    | Behavior                                                     |
| -------------------------------- | ----------------------------------------------------------- |
| `POST /hooks/session-start`      | Register/refresh session; state → `active`. `200 {}`        |
| `POST /hooks/session-end`        | Mark ended, broadcast, remove. `200 {}`                     |
| `POST /hooks/stop`               | State → `waiting_for_input`. `200 {}`                       |
| `POST /hooks/user-prompt-submit` | State → `working`. `200 {}`                                 |
| `POST /hooks/notification`       | `permission_prompt`/`idle_prompt` → `needs_attention`. `200 {}` |
| `POST /hooks/permission-request` | Hold until decision/timeout; return decision or `{}`        |

### UI-facing API

| Method + path                       | Behavior                                                |
| ----------------------------------- | ------------------------------------------------------- |
| `GET  /api/sessions`                | `[{session_id, project, cwd, state, last_event_at, pending_request?}]` |
| `GET  /api/pending`                 | `[{request_id, session_id, project, tool_name, tool_input, message?, created_at}]` |
| `POST /api/decisions/{request_id}`  | Body `{"behavior":"allow"\|"deny"}`; `200` or `404` if unknown/resolved |
| `GET  /ws`                          | WebSocket: snapshot then incremental events             |
| `GET  /`                            | Static debug page                                       |

### WebSocket messages

On connect the client receives one `snapshot`, then a live stream. All messages
are a single tagged enum (`{"type": …}`) so the Swift side can mirror it directly:

```jsonc
{ "type": "snapshot", "sessions": [ … ], "pending": [ … ] }
{ "type": "session_updated", "session": { … } }
{ "type": "session_ended", "session_id": "…" }
{ "type": "permission_requested", "request": { … } }
{ "type": "permission_resolved", "request_id": "…", "session_id": "…",
  "resolution": "allow" | "deny" | "ask" }
```

`session.state` is one of: `active`, `working`, `waiting_for_input`,
`needs_attention`, `ended`.

---

## Test without Claude Code

With the daemon running:

```bash
./scripts/simulate.sh allow      # fake a full session + permission, then allow it
./scripts/simulate.sh deny       # …and deny
```

The script fakes the session lifecycle, opens a throwaway WebSocket connection
(so the daemon holds the permission request rather than falling straight back to
`ask`), resolves the request via `POST /api/decisions/{id}`, and prints the exact
hook body Claude Code would have received. It only ever resolves a request
belonging to its own fake session, so it can't answer a real prompt that happens
to be pending at the same time.

If the daemon runs with a token, the script picks it up from
`~/.config/ccpilot/token`, or from `CCPILOT_TOKEN` in the environment.

You can also drive it by hand — open <http://127.0.0.1:4517/> in a browser (that
tab is a UI client), then in another terminal:

```bash
curl -sX POST localhost:4517/hooks/session-start \
  -d '{"session_id":"s1","cwd":"/Users/me/proj","hook_event_name":"SessionStart"}'

curl -sX POST localhost:4517/hooks/permission-request \
  -d '{"session_id":"s1","cwd":"/Users/me/proj","tool_name":"Bash",
       "tool_input":{"command":"rm -rf build"},"message":"allow?"}'
# ^ blocks; click Allow/Deny in the browser to release it
```

---

## Test with a real Claude Code session

1. `cargo build --release && ./target/release/ccpilot`
2. Merge `hooks/settings-snippet.json` into `~/.claude/settings.json`.
3. Open <http://127.0.0.1:4517/> (this connects a UI client so prompts are held).
4. Start Claude Code in any project and give it a task that needs a permission
   (e.g. running a shell command). You'll see the session appear, flip through
   `working` → `needs_attention`, and the permission request pop up in the debug
   page. Click **Allow** or **Deny** — Claude Code proceeds accordingly.
5. If you *don't* answer within `--decision-timeout` (or close the debug page so no
   UI is connected), the prompt falls back to Claude Code's normal terminal
   question — nothing is lost.

Press `Ctrl-C` to stop the daemon; any open prompts are released as `ask`.

### Automated live check

To verify the hook wiring against a **real** headless Claude Code session
without touching your global settings:

```bash
./scripts/live-test.sh          # or: ./scripts/live-test.sh <port>
```

It spins up the daemon, creates a throwaway project with *project-local* hooks
(`.claude/settings.json`), runs a benign `claude -p` session in it, and prints
the observed lifecycle plus the resulting `waiting_for_input` session state.

> **Headless caveats (verified against `claude` 2.1.201):** in `claude -p`
> (print) mode,
> - `SessionStart` is **not** emitted — the daemon creates the session from
>   whichever hook arrives first (`UserPromptSubmit`), so nothing is lost;
> - `Notification` and `PermissionRequest` **do not fire at all** — they are tied
>   to the interactive TUI's permission dialog, so a headless run auto-resolves
>   tool permissions internally without ever calling those hooks.
>
> The daemon tolerates this: the hook payload parser is lenient (unknown fields
> such as `prompt`, `effort`, `background_tasks`, `last_assistant_message`,
> `reason` are ignored), and the `Notification`/`PermissionRequest` paths are
> covered by `scripts/simulate.sh` and unit tests against the doc-verified
> schema. To exercise them for real, drive an **interactive** session.

---

## Project layout

```
src/
  main.rs      binary entrypoint: bind, GC loop, graceful shutdown
  lib.rs       build_router(): all routes wired over shared state
  config.rs    CLI flags (clap)
  models.rs    wire types: Session, PendingRequest, ServerEvent enum, hook payload
  state.rs     in-memory state + broadcast + pending oneshot bookkeeping
  hooks.rs     /hooks/* handlers (incl. the held permission-request)
  api.rs       /api/* handlers
  ws.rs        /ws WebSocket (snapshot + event stream)
tests/api.rs   in-process integration tests (lifecycle, hold/allow/deny/timeout, 404)
static/index.html   throwaway debug UI
hooks/settings-snippet.json   ready-to-merge Claude Code hooks
scripts/install-daemon.sh     token + launchd agent + hooks + client settings
scripts/simulate.sh           end-to-end curl driver (fake session + permission)
scripts/live-test.sh          real headless `claude` session against the daemon
macos/launchd/                launchd plist templates (daemon + client login item)
macos/CCPilotMenuBar/         SwiftUI menu-bar client (Swift Package)
```

### Tests

```bash
cargo test          # 4 unit + 8 integration tests
cargo clippy        # lint-clean
```

Integration tests drive the real axum router in-process (`tower::oneshot`) and
cover the session lifecycle, the held permission-request flow
(allow / deny / timeout / no-UI fallback), decision `404`s, token authentication
(missing/wrong/header/query), and the broadcast stream the WebSocket forwards —
no network or Claude Code required.

## Notes for the SwiftUI client

The client is implemented in [`macos/CCPilotMenuBar`](macos/CCPilotMenuBar); these
are the contract rules it follows.

- Treat the WebSocket as source of truth; use `GET /api/sessions` + `GET /api/pending`
  to (re-)hydrate on connect or after a `lagged`/reconnect.
- WebSocket events are idempotent — applying a `snapshot` then a duplicate
  `session_updated` is safe. Reconnect with backoff.
- Submit decisions over REST (`POST /api/decisions/{id}`); a `404` means the request
  already resolved or timed out — just drop it from the UI.
- `last_event_at` / `created_at` are RFC 3339 timestamps (parse with `ISO8601DateFormatter`).
