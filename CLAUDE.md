# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Venanzio is a cloud gaming platform. The server runs the game, captures and encodes video, streams it to a browser via WebRTC, and receives player input back. The client is a thin browser page that only decodes video and sends input. All computation happens server-side.

## Technology Stack

- **Elixir ~> 1.19 + OTP** — orchestration, session lifecycle, signaling, message routing
- **Phoenix ~> 1.8** — JSON API + WebSocket/Channel layer for signaling and input
- **Ecto + PostgreSQL** — database with binary UUIDs, UTC datetime timestamps
- **Bandit** — HTTP server
- **Rust NIFs (via Rustler)** — frame capture, H.264 encoding, input injection (planned)
- **WebRTC (ex_webrtc)** — real-time encrypted video delivery to the browser (planned)
- **Xvfb + X11** — virtual display where the game renders headlessly
- **GenStage** — back-pressure pipeline between capture, encode, and send stages (planned)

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
mix test                      # run all tests
mix test path/to/test.exs     # single file
mix test path/to/test.exs:42  # single test at line

# Static analysis
mix credo --strict
mix dialyzer

# Pre-commit checks
mix precommit                 # compile warnings + format + credo + test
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

## Code Conventions

### Context Pattern
Strict separation: `lib/venanzio/` (core/business logic) vs `lib/venanzio_web/` (web layer). Controllers never touch Repo directly — all DB access goes through context modules.

### Error Handling
All context functions return `{:ok, result} | Venanzio.Errors.t()`. Error tuples use typed reasons (`:not_found`, `:unauthorized`, etc.) defined in `Venanzio.Errors`. `VenanzioWeb.FallbackController` maps these to HTTP status codes. Controllers use `action_fallback VenanzioWeb.FallbackController`.

### Authentication
Swappable token verifier via config (`config :venanzio, token_verifier:`). `VenanzioWeb.Plugs.Authenticate` reads Bearer token and verifies. Test env can swap in a mock without Mox.

### Router Structure
- `GET /health` — health check
- `POST /api/*` — public API endpoints (`:api` pipeline)
- `POST /api/*` — protected endpoints (`:api` + `:authenticated` pipelines)
- JSON API responses always wrapped: `%{data: ...}`

### Web Module
- `:controller` — JSON-only (`formats: [:json]`)
- `:channel` — Phoenix Channel

### Database
- Binary UUIDs as primary keys
- UTC datetime timestamps
- Dev DB via `docker-compose.yml` (PostgreSQL 16)
- Test DB uses Ecto SQL Sandbox for async isolation

### Static Analysis
- **Credo** in strict mode: `@spec` on all public functions, no vague module names (Manager, Helper, Utils), ABCSize max 40, max line 200, `@moduledoc` not required
- **Dialyzer** with flags: `error_handling`, `unknown`, `unmatched_returns`, `underspecs`. PLT cached in `priv/plts/`

### Testing
- **ExUnit** with **ExMachina** for factories (`test/support/factory.ex`)
- Factory auto-imported in `DataCase` and `ConnCase`
- Test cases: `DataCase` (DB), `ConnCase` (HTTP), `ChannelCase` (WebSocket)
- Tests mirror source directory structure

### OTP Supervision Tree
```
Telemetry → Repo → DNSCluster → PubSub → SessionRegistry → SessionSupervisor → Endpoint
```
- `Venanzio.SessionRegistry` (Registry) — named process lookup
- `Venanzio.SessionSupervisor` (DynamicSupervisor) — session process lifecycle

## Architecture

### Browser (Thin Client)
Renders `<video>` from RTCPeerConnection. Captures keyboard/mouse/gamepad events and sends them over a Phoenix Channel. Participates in WebRTC signaling (SDP offer, ICE candidates). Hardware-decodes H.264 on client GPU.

### Phoenix Gateway
- **SessionChannel** — handles full session lifecycle: start, stop, input relay, and WebRTC signaling
- **Signaling Handler** — processes SDP offer/answer and ICE candidate exchange between browser and ex_webrtc PeerConnection
- Routes all client communication to the correct OTP process via Registry

### GameSession (GenServer)
Owns entire session lifecycle: Xvfb process, game OS process, streaming pipeline, encoder resource. `terminate/2` kills Xvfb and cleans up. Sessions are fully isolated at both OTP level (separate processes/heaps) and X11 level (separate display numbers).

### GenStage Streaming Pipeline (per session)
1. **Ticker** (Producer) — emits `:tick` every 33ms (30fps). Skips if no downstream demand
2. **Capturer** (ProducerConsumer) — calls `capture_frame` NIF to grab RGBA frame from Xvfb
3. **Encoder** (Consumer) — calls `encode_frame` NIF, gets H.264 NAL units, pushes to WebRTCBridge

Back-pressure: if encoding exceeds 33ms, Encoder stops requesting, Capturer stops calling XGetImage, Ticker discards the tick. One frame skipped, stream continues with freshest frame.

### Rust NIFs
All run on dirty thread pools to avoid blocking BEAM schedulers:
- **capture_frame** (DirtyIO) — XGetImage from Xvfb framebuffer, BGRA→RGBA swap, returns ~3.5MB binary at 720p
- **encode_frame** (DirtyCPU) — RGBA→YUV 4:2:0 conversion, H.264 encoding via libx264/openh264, returns NAL unit binaries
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
  → XGetImage NIF → RGBA binary
  → GenStage Capturer → GenStage Encoder
  → encode_frame NIF → NAL units
  → ex_webrtc PeerConnection → RTP/DTLS/UDP
  → browser → hardware H.264 decode → <video>
```

### Input Reverse Path (every event)
```
Browser keypress/mousemove
  → Phoenix Channel → SessionChannel → Registry lookup
  → GameSession GenServer.cast
  → inject_key/inject_mouse NIF
  → XTestFakeKeyEvent → X11 event queue
  → game process → updates state → renders next frame
```

### Signaling Path (once per session)
```
Browser createOffer() → SDP offer → Phoenix Channel
  → ex_webrtc set_remote_description() → create_answer()
  → SDP answer → browser setRemoteDescription()
  → ICE candidates exchanged both directions
  → DTLS handshake → RTP streaming begins
```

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

## Design Considerations

- The hot path (capture → encode → send) runs entirely on Rust/dirty NIF threads, not BEAM schedulers
- Alternative to NIFs: each session as a standalone Rust binary managed via Port (Elixir sends input over stdin/Unix socket; Rust owns Xvfb + game + capture + encode + WebRTC entirely; Elixir becomes pure orchestrator with no NIF scheduler risk)
- ex_webrtc is newer and less battle-tested than pion (Go) or webrtc-rs (Rust)
