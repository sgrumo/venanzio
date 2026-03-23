# Venanzio

Cloud gaming platform. The server runs the game, captures and encodes video, streams it to a browser via WebRTC, and receives player input back. The client is a thin browser page that only decodes video and sends input. All computation happens server-side.

## How It Works

```
Browser                          Server (Docker)
  |                                |
  |-- WebSocket (Phoenix) -------->|  signaling (SDP, ICE)
  |<- SDP answer + ICE ------------|
  |                                |
  |== WebRTC (UDP) ===============>|
  |   H.264 video <────────────────|  Xvfb → capture NIF → encode NIF → RTP
  |   Opus audio  <────────────────|  PulseAudio → pipe → Opus NIF → RTP
  |   keyboard/mouse ──────────────|> Channel → GameSession → xdotool/NIF → X11
  |                                |
```

A game runs headlessly inside an Xvfb virtual display. A Rust NIF captures the framebuffer via XGetImage, converts BGRA→YUV, and encodes it to H.264 via OpenH264. The encoded NAL units are packetized into RTP and sent over a WebRTC PeerConnection (ex_webrtc). Audio is captured from PulseAudio, encoded to Opus via a Rust NIF, and streamed on a second WebRTC track. The browser receives both tracks, hardware-decodes H.264, and renders to a `<video>` element. Input events (keyboard, mouse) flow back over a Phoenix Channel and are injected into the X11 event queue.

## Tech Stack

| Layer | Technology |
|-------|-----------|
| Orchestration | Elixir 1.19 + OTP |
| Web | Phoenix 1.8 (Bandit) |
| Database | PostgreSQL 16 via Ecto |
| Video capture | Rust NIF (XGetImage from Xvfb) |
| Video encoding | Rust NIF (OpenH264, H.264 Baseline) |
| Audio capture | PulseAudio module-pipe-sink |
| Audio encoding | Rust NIF (Opus via audiopus) |
| Streaming | ex_webrtc (WebRTC, RTP, DTLS) |
| Input injection | xdotool (keyboard), Rust NIF (mouse via XTest) |
| Display | Xvfb + openbox window manager |
| Observability | :telemetry + Phoenix LiveDashboard |

## Prerequisites

- **Docker** and **Docker Compose** (for running the full stack with Xvfb, PulseAudio, games)
- **Elixir ~> 1.19** and **Erlang/OTP ~> 27** (for local dev/test without Docker)
- **PostgreSQL 16** (started via Docker Compose)
- A modern browser with WebRTC and H.264 hardware decoding support

## Quick Start

```bash
# 1. Clone and setup
git clone <repo-url> && cd venanzio
make setup                    # starts postgres, fetches deps, creates DB

# 2. Build and run the full stack (video + audio + input)
docker compose build app
make dev-docker               # starts app + postgres in Docker

# 3. Open the client
open http://localhost:4000     # select a game, click Start
```

## Makefile Commands

| Command | Description |
|---------|------------|
| `make setup` | Start postgres, install deps, create and migrate DB |
| `make dev-api` | Start Phoenix locally in background (stub NIFs, no video) |
| `make dev-docker` | Build and run full stack in Docker (real video + audio) |
| `make stop-api` | Kill local Phoenix process |
| `make down` | Stop all Docker containers |
| `make test` | Run tests (excludes Docker-dependent tests) |
| `make fmt` | Format code |
| `make lint` | Run Credo strict |
| `make dialyzer` | Run Dialyzer |
| `make check` | Full CI pipeline: compile + format + credo + test + dialyzer |

## Local Dev vs Docker

| | `make dev-api` (local) | `make dev-docker` (Docker) |
|---|---|---|
| Video | Black screen (stub NIF) | Real game video |
| Audio | Silent (stub NIF) | Game audio via PulseAudio + Opus |
| Input | Logged but no effect | Injected into X11 display |
| Use for | Tests, static analysis, dashboard, signaling | Full end-to-end testing |
| Dashboard | http://localhost:4000/dev/dashboard | http://localhost:4000/dev/dashboard |

## Architecture

### Session Lifecycle

```
Browser clicks Start
  → Phoenix Channel join("session:<uuid>")
  → first SDP offer triggers lazy session init:
      1. WebRTCBridge created (PeerConnection + video track + audio track)
      2. Rate limiter check (per-user + per-node limits)
      3. GameSession started under DynamicSupervisor
      4. GameSession init: allocate display → Xvfb → game → encoder → audio capture → tick loop
  → WebRTC negotiation (SDP answer + ICE candidates)
  → DTLS handshake → RTP streaming begins
  → video frames at 30fps, audio frames at 50fps (20ms Opus)
  → browser disconnect → grace period (30s) for reconnection
  → idle timeout (5min no input) → session killed
  → session terminate → cleanup Xvfb, game, audio, release display
```

### Key Modules

| Module | Role |
|--------|------|
| `Venanzio.Gaming.GameSession` | GenServer owning session lifecycle: Xvfb, game process, video/audio pipeline, encoder, input |
| `Venanzio.Gaming.WebRTCBridge` | GenServer wrapping ExWebRTC PeerConnection: video + audio RTP, RTCP handling, adaptive bitrate |
| `Venanzio.Gaming.AudioCapture` | GenServer reading raw PCM from PulseAudio pipe sink, buffering into 20ms frames |
| `Venanzio.Gaming.NetworkMonitor` | Stateless ABR algorithm: adjusts bitrate based on RTCP receiver reports (loss, RTT) |
| `Venanzio.Gaming.RateLimiter` | Stateless rate limiter using Registry metadata for per-user counts |
| `Venanzio.Gaming.Telemetry` | Wraps :telemetry.execute for all gaming events |
| `Venanzio.Gaming.H264Payloader` | RTP packetizer with FU-A fragmentation for large NALs |
| `Venanzio.Gaming.DisplayManager` | Agent tracking allocated X11 display numbers |
| `VenanzioWeb.SessionChannel` | Phoenix Channel handling signaling, input relay, network stats |

### Rust NIFs

All NIFs run on dirty schedulers to avoid blocking the BEAM:

| Function | Scheduler | Description |
|----------|-----------|-------------|
| `capture_frame/3` | DirtyIO | XGetImage from Xvfb, BGRA→RGBA swap |
| `new_encoder/3` | Normal | Create OpenH264 encoder context |
| `encode_frame/2` | DirtyCPU | RGBA→YUV conversion + H.264 encoding |
| `force_keyframe/1` | Normal | Request IDR frame from encoder |
| `set_encoder_bitrate/2` | Normal | Change encoder target bitrate at runtime |
| `new_opus_encoder/2` | Normal | Create Opus encoder (48kHz, LowDelay) |
| `encode_audio/2` | DirtyCPU | PCM s16le → Opus encoding |
| `inject_key/3` | DirtyIO | XTestFakeKeyEvent |
| `inject_mouse/4` | DirtyIO | XTestFakeMotionEvent + ButtonEvent |

NIF implementation is swappable: `Venanzio.NIF.Rustler` (real, in Docker) vs `Venanzio.NIF.Stub` (fake, for local dev/test).

### Data Flows

#### Video Forward Path (every 33ms / 30fps)

```
Game renders frame
  │
  ▼
Xvfb framebuffer (BGRA, 1280x720, ~3.5MB)
  │
  ▼  capture_frame NIF [DirtyIO, ~1-3ms]
  │  XOpenDisplay → XGetImage → BGRA→RGBA swap → XCloseDisplay
  │
  ▼
RGBA binary (3,686,400 bytes)
  │
  ▼  phash2 dedup check (skip encode if frame unchanged)
  │
  ▼  encode_frame NIF [DirtyCpu, ~2-5ms]
  │  RGBA→YUV I420 conversion → OpenH264 encode → NAL units
  │
  ▼
H.264 NAL units (5-50 KB per frame)
  │
  ▼  H264Payloader (FU-A fragmentation for NALs > 1100 bytes)
  │
  ▼
RTP packets (payload type 96)
  │
  ▼  ExWebRTC PeerConnection → DTLS/SRTP → UDP
  │
  ▼
Browser → hardware H.264 decode → <video> element
```

#### Audio Forward Path (every 20ms / 50fps)

```
Game audio output
  │
  ▼  SDL_AUDIODRIVER=pulse
  │
PulseAudio daemon
  │
  ▼  module-pipe-sink (writes raw s16le PCM to named pipe)
  │  /tmp/venanzio_audio_{display}
  │
  ▼  AudioCapture GenServer (reads pipe via Port)
  │  Buffers into 3840-byte frames (960 samples × 2 channels × 2 bytes)
  │
  ▼  encode_audio NIF [DirtyCpu]
  │  PCM s16le → Opus encoding (128 kbps, LowDelay mode)
  │
  ▼
Opus packet (50-300 bytes)
  │
  ▼  WebRTCBridge (RTP, payload type 111, 48kHz clock)
  │
  ▼  ExWebRTC PeerConnection → DTLS/SRTP → UDP
  │
  ▼
Browser → Opus decode → speakers (after user clicks Unmute)
```

#### Input Reverse Path (every browser event)

```
Browser keypress / mousemove / mousedown
  │
  ▼  Phoenix Channel push("input", payload)
  │  payload: %{type, key} or %{type, x, y, button}
  │
  ▼  SessionChannel handle_in("input", ...)
  │  Registry.lookup(session_id) → GameSession pid
  │
  ▼  GenServer.cast(pid, {:inject_input, payload})
  │
  ├─ Keyboard: xdotool keydown/keyup (via System.cmd)
  │  Maps JS key names → X11 keysym names (Enter→Return, ArrowUp→Up, etc.)
  │
  └─ Mouse: inject_mouse NIF [DirtyIO]
     XTestFakeMotionEvent (absolute coords) + XTestFakeButtonEvent
  │
  ▼
X11 event queue → game process reads events → updates state → renders next frame
```

#### Signaling Path (once per session)

```
Browser                    Channel                   WebRTCBridge
  │                          │                          │
  │ join("session:uuid")     │                          │
  │─────────────────────────>│                          │
  │                          │                          │
  │ push("sdp_offer", offer) │                          │
  │─────────────────────────>│ ensure_session_started() │
  │                          │──── WebRTCBridge.start_link()
  │                          │──── Gaming.start_session()
  │                          │──── wire_bridge_to_session()
  │                          │                          │
  │                          │ set_remote_description() │
  │                          │─────────────────────────>│
  │                          │                          │ PeerConnection.set_remote_description()
  │                          │                          │ PeerConnection.create_answer()
  │                          │                          │ select H264 + Opus codecs
  │                          │       {:ok, answer_json} │
  │                          │<─────────────────────────│
  │     reply {:ok, %{sdp}}  │                          │
  │<─────────────────────────│                          │
  │                          │                          │
  │ setRemoteDescription()   │                          │
  │                          │                          │
  │ push("ice_candidate")    │ add_ice_candidate()      │
  │─────────────────────────>│─────────────────────────>│
  │                          │                          │
  │                          │ {:ice_candidate, ...}    │
  │  push("ice_candidate")   │<─────────────────────────│
  │<─────────────────────────│                          │
  │                          │                          │
  │ ═══════ DTLS handshake ══════════════════════════════
  │ ═══════ RTP streaming begins ════════════════════════
```

#### Adaptive Bitrate Control Loop (every 2s)

```
Browser WebRTC stack
  │
  ▼  RTCP Receiver Report (fraction_lost, jitter, last_sr, delay)
  │
  ▼  WebRTCBridge.process_rtcp_packet()
  │  Extract metrics, compute RTT from NTP timestamps
  │  Store in state.last_rr_metrics
  │
  ▼  :abr_check timer fires (every 2s)
  │
  ▼  NetworkMonitor.compute_target_bitrate(metrics, config)
  │  loss > 5%  → bitrate × 0.7 (decrease)
  │  loss < 1%  → bitrate × 1.05 (increase, if RTT < 150ms)
  │  otherwise  → hold steady
  │  Clamp to [500kbps, 5Mbps]
  │
  ├─ If changed: cast {:set_bitrate, new} → GameSession → NIF
  │
  └─ Push {:network_stats, ...} → SessionChannel → browser
     Browser displays: Loss% | RTT ms | Jitter | Bitrate kbps
```

### Network Resilience

- **RTCP PLI** — Picture Loss Indication forwarded to GameSession → forces keyframe
- **RTCP NACK** — Retransmission handled by ex_webrtc internally; telemetry tracks NACK counts
- **Adaptive Bitrate** — Monitors RTCP Receiver Reports every 2s; decreases bitrate on >5% loss, increases on <1% loss with <150ms RTT
- **Network Stats** — Loss, RTT, jitter, current bitrate pushed to browser via Channel

### Observability

Phoenix LiveDashboard at `/dev/dashboard` shows:

- Frame capture/encode duration (microseconds)
- Audio encode duration
- Session start/stop counts
- Frame drop counts (capture vs encode failures)
- RTCP metrics: PLI count, NACK count, fraction lost, RTT
- Adaptive bitrate change count
- Active session count (polled every 10s)
- Phoenix, Ecto, and VM metrics

### OTP Supervision Tree

```
Venanzio.Supervisor (one_for_one)
├── VenanzioWeb.Telemetry ── :telemetry_poller (10s, counts active sessions)
├── Venanzio.Repo (Ecto)
├── DNSCluster
├── Phoenix.PubSub
├── Venanzio.SessionRegistry (Registry, keys: :unique, stores user_id as value)
├── Venanzio.Gaming.DisplayManager (Agent, tracks allocated X11 display numbers)
├── Venanzio.SessionSupervisor (DynamicSupervisor)
│   └── [per session] GameSession (GenServer, restart: :temporary)
│       └── AudioCapture (GenServer, started by GameSession)
└── VenanzioWeb.Endpoint (Bandit HTTP + WebSocket)
```

### Latency Budget (end-to-end)

| Stage | Typical | Notes |
|-------|---------|-------|
| Browser input capture + send | 1-5 ms | WebSocket message |
| Server input processing | < 1 ms | Channel → GameSession cast |
| Game frame render | 16-33 ms | Game-dependent (30-60 fps) |
| XGetImage capture | 1-3 ms | DirtyIO NIF |
| H.264 encoding | 2-5 ms | DirtyCpu NIF (OpenH264) |
| RTP packetization | < 1 ms | H264Payloader + ex_webrtc |
| Network transit | 1-100 ms | Depends on distance |
| WebRTC jitter buffer | 0-50 ms | Browser-controlled |
| Browser H.264 decode | 1-5 ms | Hardware-accelerated |
| **Total** | **~25-200 ms** | **LAN: ~25-50ms, Internet: ~80-200ms** |

## Configuration

Key config values in `config/config.exs`:

```elixir
config :venanzio,
  max_sessions_per_user: 1,           # concurrent sessions per user
  max_sessions_per_node: 50,          # total sessions on this node
  session_idle_timeout_ms: 300_000,   # 5 min idle → kill
  session_disconnect_grace_ms: 30_000, # 30s reconnection window
  default_bitrate: 3_000_000,         # initial encoder bitrate (bps)
  min_bitrate: 500_000,               # ABR floor
  max_bitrate: 5_000_000,             # ABR ceiling
  abr_interval_ms: 2_000              # ABR check interval
```

Test overrides use shorter timeouts (500ms idle, 200ms grace, 100ms ABR interval).

## Docker Compose Services

| Service | Ports | Profile | Purpose |
|---------|-------|---------|---------|
| `app` | 4000, 50000-50020/udp | default | Phoenix + Xvfb + PulseAudio + games |
| `postgres` | 5432 | default | Database |
| `coturn` | 3478/udp+tcp | `turn` | TURN relay for NAT traversal |

Start TURN server: `docker compose --profile turn up -d`

## Project Structure

```
lib/
├── venanzio/
│   ├── gaming/
│   │   ├── game_session.ex      # session GenServer (Xvfb, game, pipeline)
│   │   ├── webrtc_bridge.ex     # WebRTC PeerConnection wrapper
│   │   ├── audio_capture.ex     # PulseAudio PCM capture
│   │   ├── network_monitor.ex   # adaptive bitrate algorithm
│   │   ├── rate_limiter.ex      # per-user/node rate limiting
│   │   ├── telemetry.ex         # telemetry event wrappers
│   │   ├── h264_payloader.ex    # RTP packetizer (FU-A)
│   │   └── display_manager.ex   # X11 display allocation
│   ├── gaming.ex                # context module (start/stop/get session)
│   ├── errors.ex                # typed error reasons
│   └── nif/
│       ├── nif.ex               # NIF behaviour definition
│       ├── rustler.ex           # real NIF (compiled in Docker)
│       └── stub.ex              # fake NIF (local dev/test)
├── venanzio_web/
│   ├── channels/
│   │   └── session_channel.ex   # signaling, input, network stats
│   ├── controllers/
│   │   └── fallback_controller.ex
│   ├── telemetry.ex             # dashboard metrics
│   └── router.ex                # API + LiveDashboard routes
native/
└── venanzio_nif/
    └── src/
        ├── lib.rs               # Rustler init
        ├── capture.rs           # XGetImage frame capture
        ├── encode.rs            # H.264 encoding (OpenH264)
        ├── audio.rs             # Opus encoding (audiopus)
        └── input.rs             # X11 input injection (XTest)
priv/
└── static/
    ├── index.html               # browser client
    └── js/app.js                # WebRTC + input + stats
```

## License

Private. All rights reserved.
