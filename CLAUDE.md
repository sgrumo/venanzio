# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Venanzio is a cloud gaming platform. The server runs the game, captures and encodes video, streams it to a browser via WebRTC, and receives player input back. The client is a thin browser page that only decodes video and sends input. All computation happens server-side.

## Technology Stack

- **Elixir ~> 1.19 + OTP** — orchestration, session lifecycle, signaling, message routing
- **Phoenix ~> 1.8** — JSON API + WebSocket/Channel layer for signaling and input
- **Ecto + PostgreSQL** — database with binary UUIDs, UTC datetime timestamps
- **Bandit** — HTTP server
- **Rust NIFs (via Rustler)** — frame capture, H.264 encoding, input injection
- **WebRTC (ex_webrtc)** — real-time encrypted video delivery to the browser
- **Xvfb + X11** — virtual display where the game renders headlessly
- **`:telemetry`** — observability for session lifecycle, frame capture/encode, WebRTC state

## Build & Run

```bash
# Start PostgreSQL
make up                       # or: docker compose up -d

# Full setup (deps + DB create + migrate + seed)
make setup

# Dev server
make dev-api                  # or: mix phx.server
iex -S mix phx.server         # with IEx shell

# Tests
make test                     # or: mix test
mix test path/to/test.exs     # single file
mix test path/to/test.exs:42  # single test at line
mix test --include docker     # include tests requiring Xvfb/Docker

# Formatting
make fmt                      # or: mix format

# Static analysis
make lint                     # or: mix credo --strict
make dialyzer                 # or: mix dialyzer

# Full pre-commit pipeline (compile + format + credo + test + dialyzer)
make check
```

### Docker (Xvfb environment for game rendering)

```bash
docker build -t venanzio .
docker run -it venanzio bash

# Inside container: start virtual display + window manager
Xvfb :99 -screen 0 1280x720x24 &
export DISPLAY=:99
openbox &
```

### Docker Compose TURN Server

```bash
# Start coturn alongside postgres (optional profile, not started by default)
docker compose --profile turn up -d
```

## Code Conventions

### Context Pattern
Strict separation: `lib/venanzio/` (core/business logic) vs `lib/venanzio_web/` (web layer). Controllers never touch Repo directly — all DB access goes through context modules.

### Error Handling
All context functions return `{:ok, result} | Venanzio.Errors.t()`. Error tuples use typed reasons defined in `Venanzio.Errors`:
- `:bad_request` (400), `:unauthorized` (401), `:forbidden` (403), `:not_found` (404), `:conflict` (409), `:too_many_requests` (429), `:unprocessable_entity` (422), `:internal_server_error` (500)

`VenanzioWeb.FallbackController` maps these reasons to HTTP status codes via `@status_map`. Controllers use `action_fallback VenanzioWeb.FallbackController`.

### Authentication
Swappable token verifier via config (`config :venanzio, token_verifier:`). `VenanzioWeb.Plugs.Authenticate` reads Bearer token and verifies. Test env swaps in `Venanzio.Auth.TestTokenVerifier` without Mox.

### Router Structure
- `GET /health` — health check (via `VenanzioWeb.Health.Router`)
- `POST /api/*` — public API endpoints (`:api` pipeline)
- `POST /api/*` — protected endpoints (`:api` + `:authenticated` pipelines)
- JSON API responses always wrapped: `%{data: ...}`
- WebSocket: `wss://host/socket/websocket` — `VenanzioWeb.SessionChannel` on `"session:*"` topics

### Web Module (`lib/venanzio_web.ex`)
- `:controller` — JSON-only (`formats: [:json]`)
- `:channel` — Phoenix Channel

### Database
- Binary UUIDs as primary keys
- UTC datetime timestamps
- Dev DB via `docker-compose.yml` (PostgreSQL 16, port 5432)
- Test DB uses Ecto SQL Sandbox for async isolation

### Static Analysis
- **Credo** in strict mode: `@spec` on all public functions, no vague module names (Manager, Helper, Utils), ABCSize max 40, max line 200, `@moduledoc` not required, no `alias ... as:` (use full alias instead)
- **Dialyzer** with flags: `error_handling`, `unknown`, `unmatched_returns`, `underspecs`. PLT cached in `priv/plts/`. All return values must be matched (use `_result = ...` for intentionally ignored returns)

### Testing
- **ExUnit** with **ExMachina** for factories (`test/support/factory.ex`)
- Factory auto-imported in `DataCase` and `ConnCase`
- Test cases: `DataCase` (DB), `ConnCase` (HTTP), `ChannelCase` (WebSocket)
- Tests mirror source directory structure
- Tests tagged `@tag :docker` require Xvfb/Docker and are excluded by default; run with `mix test --include docker`

### NIF Module
- `Venanzio.NIF` is a behaviour defining callbacks: `capture_frame/3`, `new_encoder/3`, `encode_frame/2`, `inject_key/3`, `inject_mouse/4`
- Implementation is swappable via `config :venanzio, nif_module:` — defaults to `Venanzio.NIF.Stub` in dev/test
- `Venanzio.NIF.impl()` returns the configured module at runtime

## OTP Supervision Tree

```
Venanzio.Supervisor (one_for_one)
├── VenanzioWeb.Telemetry (Supervisor)
│   └── :telemetry_poller (10s interval, calls count_active_sessions)
├── Venanzio.Repo
├── DNSCluster
├── Phoenix.PubSub (name: Venanzio.PubSub)
├── Venanzio.SessionRegistry (Registry, keys: :unique)
├── Venanzio.Gaming.DisplayManager (Agent)
├── Venanzio.SessionSupervisor (DynamicSupervisor, one_for_one)
│   └── Venanzio.Gaming.GameSession (GenServer, restart: :temporary) [per session]
└── VenanzioWeb.Endpoint
```

- `Venanzio.SessionRegistry` — named process lookup by session_id; stores `user_id` as Registry value/metadata for rate limiting queries
- `Venanzio.SessionSupervisor` — DynamicSupervisor managing GameSession processes
- `Venanzio.Gaming.DisplayManager` — Agent tracking allocated X11 display numbers, starts at `:99`

## Architecture

### Browser (Thin Client)
Renders `<video>` from RTCPeerConnection. Captures keyboard/mouse/gamepad events and sends them over a Phoenix Channel. Participates in WebRTC signaling (SDP offer, ICE candidates). Hardware-decodes H.264 on client GPU.

### Phoenix Gateway (`lib/venanzio_web/channels/session_channel.ex`)
- **SessionChannel** — handles full session lifecycle: join, start, input relay, WebRTC signaling, disconnect
- Join assigns: `:session_id`, `:game`, `:bridge` (WebRTCBridge pid), `:sink_generation` (monotonic counter for disconnect race prevention)
- `"sdp_offer"` — lazy-inits the session via `ensure_session_started/1` (creates WebRTCBridge + GameSession), negotiates SDP answer
- `"ice_candidate"` — forwards ICE candidates to WebRTCBridge
- `"input"` — looks up GameSession via Registry, casts `{:inject_input, payload}`
- `terminate/2` — stops bridge, calls `GameSession.disconnect/2` to start grace period (does NOT immediately kill the session)
- On rejoin (`:conflict` from `Gaming.start_session`), updates sink via `GameSession.set_sink_pid/2` which increments `sink_generation`, cancelling any pending disconnect timeout

### Gaming Context (`lib/venanzio/gaming.ex`)
- `start_session/1` — generates session_id if absent, checks `RateLimiter.check(user_id)` before `DynamicSupervisor.start_child`; accepts `:session_id`, `:game`, `:sink_pid`, `:user_id`
- `stop_session/1` — delegates to `GameSession.stop/1`
- `get_session/1` — delegates to `GameSession.get_state/1`
- Rate limit bypass: if `user_id` is `nil`, rate limiting is skipped

### GameSession (`lib/venanzio/gaming/game_session.ex`)
GenServer owning entire session lifecycle. `restart: :temporary` — not restarted by supervisor.

**Struct fields:**
- `:session_id`, `:user_id` — identity
- `:display`, `:xvfb_port`, `:game_port`, `:game_cmd` — X11/process management
- `:status` — `:starting` | `:running` | `:stopping`
- `:encoder`, `:sink_pid` — video pipeline
- `:width`, `:height` — resolution (default 1280x720)
- `:tick_ref`, `:frame_count`, `:last_frame_hash` — frame loop state
- `:started_at`, `:last_input_at` — monotonic timestamps (milliseconds) for telemetry and idle detection
- `:connected` — boolean, set to `false` on disconnect, `true` on `set_sink_pid`
- `:sink_generation` — monotonic counter incremented on each `set_sink_pid` call; used to prevent stale disconnect timeouts from killing a reconnected session

**Client API:**
- `start_link/1` — registers via `{:via, Registry, {SessionRegistry, session_id, user_id}}`; user_id stored as Registry value for rate limiter queries
- `get_state/1`, `stop/1`, `lookup/1` — standard accessors
- `set_sink_pid/2` — returns `{:ok, new_generation}`; increments `sink_generation`, sets `connected: true`, resets `last_input_at`
- `disconnect/2` — takes `(session_id, sink_generation)`; only acts if generation matches current; sets `connected: false`, `sink_pid: nil`, schedules `{:disconnect_timeout, generation}` after grace period

**Init sequence:** `init → :start_xvfb (continue) → :start_game (continue) → :start_pipeline (continue)`
- Allocates display via `DisplayManager.allocate/0`
- Opens Xvfb port, waits 200ms for socket
- Opens game port with `DISPLAY` env, waits 500ms, fullscreens window via xdotool
- Creates encoder via `NIF.impl().new_encoder/3`, schedules first tick
- Emits `Telemetry.session_start/2`, schedules `:check_idle`

**Tick loop (every 33ms = 30fps):**
1. `NIF.impl().capture_frame/3` → emits `Telemetry.frame_capture/2`
2. Skip encode if `phash2(frame) == last_frame_hash`
3. `NIF.impl().encode_frame/2` → emits `Telemetry.frame_encode/2`
4. Sends `{:nal_units, nals, timestamp}` to `sink_pid` (WebRTCBridge)
5. On capture/encode failure: emits `Telemetry.frame_drop/2` with stage `:capture` or `:encode`

**Input handling:** All `handle_cast({:inject_input, ...})` clauses update `last_input_at` via `touch_input/1`. Supports: `keydown`, `keyup` (via xdotool), `mousemove`, `mousedown` (via NIF `inject_mouse/4`).

**Idle timeout:** `:check_idle` fires every `session_idle_timeout_ms`; compares `last_input_at` to current time; stops with `:normal` if exceeded.

**Disconnect grace:** `{:disconnect_timeout, generation}` only stops the session if `generation` matches current `sink_generation` AND `connected == false`. If a new client reconnected (incrementing generation), the timeout is a no-op.

**Terminate:** Emits `Telemetry.session_stop/4` with duration and frame_count. Kills game port, Xvfb port, releases display.

### Rate Limiter (`lib/venanzio/gaming/rate_limiter.ex`)
Stateless module — no process, no ETS.
- `check/1` — returns `:ok | {:error, :too_many_requests}`
- Per-user count: `Registry.select/2` on `SessionRegistry` matching user_id stored as Registry value
- Per-node count: `DynamicSupervisor.count_children(SessionSupervisor).active`
- Configurable via: `max_sessions_per_user` (default 1), `max_sessions_per_node` (default 50)

### Telemetry (`lib/venanzio/gaming/telemetry.ex`)
Stateless module wrapping `:telemetry.execute/3`.

| Function | Event Name | Measurements | Metadata |
|----------|-----------|-------------|----------|
| `session_start/2` | `[:venanzio, :session, :start]` | `%{system_time}` | `%{session_id, game}` |
| `session_stop/4` | `[:venanzio, :session, :stop]` | `%{duration, frame_count}` | `%{session_id, reason}` |
| `frame_capture/2` | `[:venanzio, :frame, :capture]` | `%{duration}` (microseconds) | `%{session_id}` |
| `frame_encode/2` | `[:venanzio, :frame, :encode]` | `%{duration}` (microseconds) | `%{session_id}` |
| `frame_drop/2` | `[:venanzio, :frame, :drop]` | `%{}` | `%{session_id, stage}` |
| `webrtc_state_change/3` | `[:venanzio, :webrtc, :state_change]` | `%{}` | `%{session_id, old_state, new_state}` |

**Web telemetry (`lib/venanzio_web/telemetry.ex`)** defines metrics for dashboards:
- Counters: `venanzio.session.start`, `venanzio.session.stop`, `venanzio.frame.drop`
- Summaries: `venanzio.frame.capture.duration` (us), `venanzio.frame.encode.duration` (us)
- Periodic: `count_active_sessions/0` runs every 10s, emits `[:venanzio, :sessions, :active]` with `%{count: n}`

### WebRTCBridge (`lib/venanzio/gaming/webrtc_bridge.ex`)
GenServer wrapping `ExWebRTC.PeerConnection`. One per session, started by SessionChannel.

- Init: creates PeerConnection, adds video track, generates random SSRC
- `set_remote_description/2` — sets SDP offer, creates answer, selects H264 codec
- `add_ice_candidate/2` — forwards ICE candidates
- Receives `{:nal_units, nals, timestamp}` from GameSession, packetizes via `H264Payloader`, sends RTP packets when connection state is `:connected` or `:completed`
- Emits `Telemetry.webrtc_state_change/3` on `{:connection_state_change, new_state}` messages from ex_webrtc
- Handles ICE candidate trickle: sends `{:ice_candidate, session_id, candidate_json}` to `notify_pid` (SessionChannel)
- Supports Docker IP rewriting via `config :venanzio, :ice_rewrite_ip`

### H264Payloader (`lib/venanzio/gaming/h264_payloader.ex`)
Stateless RTP packetizer. NALs <= 1100 bytes sent as Single NAL Unit packets. Larger NALs fragmented via FU-A (RFC 6184 section 5.8).

### DisplayManager (`lib/venanzio/gaming/display_manager.ex`)
Agent tracking allocated X11 display numbers. Starts at `:99`, increments. Checks for existing `/tmp/.X11-unix/X{n}` sockets to avoid conflicts with external Xvfb processes.

### Rust NIFs
All run on dirty thread pools to avoid blocking BEAM schedulers:
- **capture_frame** (DirtyIO) — XGetImage from Xvfb framebuffer, BGRA→RGBA swap, returns ~3.5MB binary at 720p
- **encode_frame** (DirtyCPU) — RGBA→YUV 4:2:0 conversion, H.264 encoding via openh264, returns NAL unit binaries
- **new_encoder** — creates encoder context as Rust ResourceArc. Elixir holds opaque handle; Rust owns memory
- **inject_key** (DirtyIO) — XTestFakeKeyEvent into virtual display
- **inject_mouse** (DirtyIO) — XTestFakeMotionEvent + XTestFakeButtonEvent

### X11 / Xvfb
- Each session gets a unique display number (:99, :100...) with separate Unix sockets, framebuffers, event queues
- Xvfb stores pixels as 32-bit BGRA (little-endian) — must swap to RGBA before encoding
- XTest extension injects synthetic input events to close the input loop
- A window manager (openbox) is required for xdotool window activation
- Game binaries may be in `/usr/games/` which is not in PATH by default

### WebRTC
- **Signaling** via Phoenix Channel (SDP + ICE candidates)
- **DTLS** encrypts all media over UDP
- **RTP** carries NAL units with sequence numbers and timestamps
- UDP preferred over TCP: dropped packet = brief glitch; TCP retransmission = increasing lag

## Data Flows

### Video Forward Path (every 33ms)
```
Game renders → Xvfb framebuffer (BGRA)
  → capture_frame NIF → RGBA binary
  → phash2 dedup check → encode_frame NIF → NAL units
  → H264Payloader (FU-A fragmentation) → ExWebRTC PeerConnection
  → RTP/DTLS/UDP → browser → hardware H.264 decode → <video>
```

### Input Reverse Path (every event)
```
Browser keypress/mousemove
  → Phoenix Channel → SessionChannel "input" handler → Registry lookup
  → GameSession GenServer.cast({:inject_input, payload})
  → xdotool (keys) or inject_mouse NIF (mouse)
  → X11 event queue → game process → updates state → renders next frame
```

### Signaling Path (once per session)
```
Browser createOffer() → SDP offer → Phoenix Channel "sdp_offer"
  → ensure_session_started (lazy: creates WebRTCBridge + GameSession)
  → ExWebRTC set_remote_description() → create_answer()
  → SDP answer → browser setRemoteDescription()
  → ICE candidates exchanged both directions via "ice_candidate" events
  → DTLS handshake → RTP streaming begins
```

### Session Lifecycle
```
Channel join → assign session_id, game, sink_generation=0
  → first "sdp_offer" → ensure_session_started:
      1. WebRTCBridge.start_link (notify_pid = channel)
      2. Gaming.start_session (rate limit check → DynamicSupervisor)
      3. GameSession.init → allocate display → Xvfb → game → encoder → tick loop
  → streaming active
  → channel terminate → GameSession.disconnect(session_id, sink_generation)
      → grace period timer starts (30s prod, 200ms test)
      → if no reconnect: session stops
      → if reconnect: new channel calls set_sink_pid → generation increments → old timer is no-op
  → idle timeout (5min prod, 500ms test): no input → session stops
  → session terminate → telemetry stop event → kill ports → release display
```

## Configuration

### Production defaults (`config/config.exs`)
```elixir
config :venanzio,
  max_sessions_per_user: 1,        # max concurrent sessions per user_id
  max_sessions_per_node: 50,       # max total sessions on this BEAM node
  session_idle_timeout_ms: 300_000, # 5 minutes with no input → session killed
  session_disconnect_grace_ms: 30_000 # 30 seconds to reconnect after disconnect
```

### Test overrides (`config/test.exs`)
```elixir
config :venanzio,
  max_sessions_per_user: 2,
  max_sessions_per_node: 10,
  session_idle_timeout_ms: 500,
  session_disconnect_grace_ms: 200
```

### Other config keys
- `config :venanzio, nif_module:` — NIF implementation module (default `Venanzio.NIF.Stub`)
- `config :venanzio, token_verifier:` — token verification module
- `config :venanzio, :ice_config` — keyword list passed to ExWebRTC PeerConnection
- `config :venanzio, :ice_rewrite_ip` — replace Docker container IPs in ICE candidates (e.g. `"127.0.0.1"`)

## Video Encoding

720p uncompressed RGB = 2.6 MB/frame, ~80 MB/s at 30fps. H.264 reduces to ~0.4 MB/s at 3 Mbps.

### Encoder Settings (low latency)
```
preset=ultrafast, tune=zerolatency, profile=baseline
bframes=0, keyint=60, min-keyint=60, rc-lookahead=0
bitrate=3000k, vbv-maxrate=3000k, vbv-bufsize=3000k
```

### Latency Budget
| Stage | Typical |
|---|---|
| Input capture + send | 1–5 ms |
| Server input processing | < 1 ms |
| Game frame render | 16–33 ms |
| XGetImage capture | 1–3 ms |
| H.264 encoding | 2–5 ms |
| RTP packetisation | < 1 ms |
| Network transit | 1–100 ms |
| WebRTC jitter buffer | 0–50 ms |
| Browser H.264 decode | 1–5 ms |

## Docker Compose Services

| Service | Image | Ports | Profile | Purpose |
|---------|-------|-------|---------|---------|
| `app` | built from `Dockerfile` | 4000, 50000-50020/udp | default | Phoenix server + game rendering |
| `postgres` | postgres:16 | 5432 | default | Database |
| `coturn` | coturn/coturn:latest | 3478/udp+tcp | `turn` | TURN relay for NAT traversal |

Coturn only starts with `docker compose --profile turn up`. Credentials: `venanzio:venanzio`, realm `venanzio.local`.

## Design Considerations

- The hot path (capture → encode → send) runs entirely on Rust/dirty NIF threads, not BEAM schedulers
- Alternative to NIFs: each session as a standalone Rust binary managed via Port (Elixir sends input over stdin/Unix socket; Rust owns Xvfb + game + capture + encode + WebRTC entirely; Elixir becomes pure orchestrator with no NIF scheduler risk)
- ex_webrtc is newer and less battle-tested than pion (Go) or webrtc-rs (Rust)
- Rate limiting is stateless (no ETS/process) — queries Registry and DynamicSupervisor directly
- Disconnect grace period uses `sink_generation` monotonic counter to prevent race conditions between disconnect timeouts and reconnections
- Idle timeout reschedules itself on each check (not a recurring timer) — interval equals the full timeout duration
- Frame deduplication via `phash2` avoids expensive encoding when the display hasn't changed
