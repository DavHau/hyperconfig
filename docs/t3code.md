# T3 Code on amy (with oh-my-pi)

T3 Code (https://t3.codes, github:pingdotgg/t3code, MIT, by ping.gg) is a
GUI control plane for coding agents: a Node server that drives harness
CLIs installed on the host (Claude Code, Codex, OpenCode, Cursor, Grok,
Pi, Antigravity, Kiro, and any ACP agent) under one thread UI, served as
a web app and wrapped in an Electron desktop shell. Package:
`pkgs/t3code` (llm-agents' packaging of 0.1.13, vendored, plus two
patches); module: `modules/nixos/t3code.nix` (amy).

## Using it

- Launcher: "T3 Code (Beta)" (`t3code-desktop`). The app starts its own
  server on loopback as Dave (state in `~/.t3/userdata`).
- Provider "oh-my-pi" is there from the first start: a local ACP command
  `afk --mode acp` (afk's profile, models and TeamClaude as in the
  terminal). Pick it in the model picker of a new thread; models are the
  ones omp lists. Bare omp instead: Settings -> Providers -> Add provider ->
  Show more -> Local ACP command, `omp`, arguments `--mode`, `acp`.
  To hide "oh-my-pi", turn it off rather than removing it: a removed
  instance is added again at the next start.
- CLI: `t3 serve` (headless), `t3 thread start . "<prompt>" --provider omp
  --model <provider/model> --wait`, `t3 pair` (pairing link for another
  device).
- `/etc/t3code/policy.json`: no usage telemetry, no self-update (Nix owns
  updates). Remote access stays off until Dave turns it on in the app.

## How omp is supported

T3 talks to "local ACP commands" over the Agent Client Protocol, and omp
ships a complete ACP agent (`omp --mode acp`: sessions, model and mode
pickers, streamed text, tool calls, permission requests, plan mode). No
omp patch and no new T3 provider adapter were needed; T3 0.1.13 even has
omp-specific handling (omp's ask-dialog questions as T3 question cards,
`provider-acp-registry/src/server/ompAcp.ts`), keyed on a command named
`omp`. Our patches:

- `omp-acp-afk.patch`: that omp handling also for the command `afk`.
- `omp-packaged-instance.patch`: `T3CODE_OMP_COMMAND` (set session-wide by
  the module) makes the server add the "oh-my-pi" instance once, if
  absent; never rewritten, so Settings edits stay. Unit tests in the
  patch run in the package's checkPhase (13/13 in the file).

Alternative considered: T3's `pi` provider (pi's JSONL RPC). omp's
`--mode rpc` is pi-derived but not wire-identical (`get_commands` vs
`get_available_commands`, no `agent_settled`, `clear_queue`), so it would
need a fork of a ~5000-line adapter; ACP is the maintained path.

Tested (throwaway HOME, mock OpenAI-compatible model, no credentials):
`t3 serve` + `t3 thread start --provider omp` with `afk --mode acp` and
bare `omp --mode acp`: turns complete, the tool call lands as a
`command_execution` (omp bash) or `file_change` (afk write) item and the
file exists; the seeded instance works; the Electron app under Xvfb
starts its backend and seeds the instance.

## T3 Code vs herdr

| | T3 Code | herdr |
|---|---|---|
| model | GUI (web + Electron + iOS/Android apps); threads with structured items (messages, tool calls, diffs, approvals), checkpoints | TUI terminal multiplexer: panes running the agents' own TUIs, agent state (working/blocked/idle) |
| harnesses | via protocols: Codex app-server, Claude Agent SDK, OpenCode server, Pi RPC, any ACP agent (omp/afk here) | anything that runs in a terminal; agent integrations for state (omp via `herdr-omp-agent-state.ts`) |
| what you see of omp | T3's rendering of ACP events; omp's own TUI features (extensions' widgets, jobs-hub overlay, slash UI) are not there | omp's full TUI, exactly as in a terminal |
| remote / multi-machine | one server per machine; clients pair to several servers (LAN, Tailscale, SSH-managed, T3 Connect); "linked environments" (beta) let agents delegate across machines | one client, several saved ssh machines; the herdr server runs on each machine; over the mesh today |
| session persistence | server-side SQLite (`statev2.sqlite`): threads, turns, items; agent processes restart on resume (ACP `loadSession`) | panes live in the herdr server; survive client detach; layout restored after restart |
| mobile | official apps + web UI, through T3 Connect (relay.t3.codes, Clerk sign-in) or direct LAN/Tailscale pairing | a terminal on the phone (ssh); no app |
| open source | MIT (server, web, desktop, mobile); T3 Connect relay and accounts are their hosted service | Apache-2.0, one Rust binary |
| fit for Dave's mesh | needs a port per server reachable over the mesh (or the relay); pairing tokens, no pocket-id | already in place: ssh over yggdrasil, spaces as saved machines |

## Multiplayer: two clients on one thread

Yes. The server owns thread state (event store + projections in SQLite)
and every client subscribes over its WebSocket
(`orchestration.subscribeThread`: a snapshot, then the live event stream
from a PubSub, deduplicated by sequence: `apps/server/src/ws.ts`,
`orchestration-v2/EventSink.ts`). Any number of paired clients can watch
and send; a message sent while a turn runs is queued (or steered) as the
next turn, nothing is interrupted. Verified: two headless browsers paired
to one server, a message typed into A's composer appeared, and the reply
streamed into both within 0.5 s; two CLI clients sending to the same
thread at once both got their own completed turns, in order. Clients
pair to the machine that runs the agents: a second T3 install doesn't
mirror the thread itself, it connects to amy's server as a client (its
own local server stays separate). There's no presence or locking: both
clients can type at once.

## Mobile without T3 Connect (proposal, not built)

The server serves the full web UI (`/`, responsive, PWA manifest) and
pairing (`/pair#token=...`, then a session cookie) on its own port.
T3 Connect is only one route to it; the docs list direct LAN/Tailscale
pairing, and the official mobile app pairs to direct URLs too (its
plain-HTTP limits: no live video, some features need HTTPS). A fleet-style
route:

1. Run the server as a user service on amy (`t3 serve --port N --host
   127.0.0.1`, or the desktop app's server) so it doesn't depend on a
   window being open.
2. TLS: nginx on amy (or on som as a proxy to amy over yggdrasil) with an
   ACME cert for e.g. `t3.davhau.fyi`, `proxy_pass` to loopback with
   `X-Forwarded-Proto https` and WebSocket upgrade. T3 trusts
   `X-Forwarded-For` only from a loopback peer and sets the cookie
   `Secure` behind such a proxy (`auth/utils.ts`, `auth/http.ts`).
3. Auth: keep T3's own pairing (one-time token -> session; `t3 pair`
   prints a QR code), and add pocket-id in front with nginx `auth_request`
   like the other fleet web apps. The phone reaches it over ZeroTier ->
   yggdrasil.
4. Policy: `limits.connect = false` in `/etc/t3code/policy.json` turns
   T3 Connect off while direct routes keep working.

Open questions before building: which machine hosts it (a server on som
would run the agents on som, not amy; amy sleeps), and whether the
official mobile app (an APK on the releases) or the browser is the client.
