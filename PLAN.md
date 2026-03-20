# Cloud Gaming Platform — Complete Reference & PoC Guide

---

## 1. System Overview

A cloud gaming platform where the server runs the game, captures and encodes video, streams it to a browser via WebRTC, and receives player input back. The client is a thin browser page — it only decodes video and sends input. All computation happens server-side.

**Core technology choices:**
- **Elixir + OTP** — orchestration, session lifecycle, signaling, message routing
- **Phoenix** — WebSocket/Channel layer for signaling and input
- **Rust NIFs (via Rustler)** — frame capture, H.264 encoding, input injection
- **WebRTC (ex_webrtc)** — real-time encrypted video delivery to the browser
- **Xvfb + X11** — virtual display where the game renders headlessly
- **GenStage** — back-pressure pipeline between capture, encode, and send stages

---

## 2. Architecture Layers

### 2.1 Browser — Thin Client
- Renders a `<video>` element fed by an `RTCPeerConnection`
- Captures keyboard, mouse, and gamepad events
- Sends input events to the server over a Phoenix Channel (WebSocket)
- Participates in WebRTC signaling: creates SDP offer, exchanges ICE candidates
- Hardware-decodes H.264 on the client GPU — does not render the game, only decodes a video stream

### 2.2 Phoenix Gateway
- **SessionChannel**: Phoenix Channel that handles the full lifecycle of a session — start, stop, input relay, and WebRTC signaling messages
- **Signaling Handler**: processes SDP offer/answer and ICE candidate exchange between the browser and `ex_webrtc` PeerConnection
- Entry point for all client communication; routes everything to the correct OTP process via Registry

### 2.3 OTP Supervision Tree
- **SessionSupervisor** (`DynamicSupervisor`): spawns and supervises one `GameSession` child per active player
- **GameSession** (`GenServer`): owns the entire lifecycle of one session — the Xvfb process, the game OS process, the streaming pipeline, and the encoder resource. If anything crashes, `terminate/2` kills Xvfb and cleans up the display number
- **SessionRegistry** (`Registry`): maps `session_id` strings to `GameSession` PIDs, enabling O(1) message routing without global state
- Sessions are fully isolated from each other at both the OTP level (separate processes, separate heaps) and the X11 level (separate display numbers)

### 2.4 GenStage Streaming Pipeline
Three-stage pipeline owned by each `GameSession`, supervised internally:

- **Ticker (Producer)**: emits one `:tick` event every 33ms (30fps). Does not emit if downstream has no demand — this is the back-pressure entry point
- **Capturer (ProducerConsumer)**: on each tick, calls the `capture_frame` NIF to grab a raw RGBA frame from Xvfb. Forwards the binary downstream
- **Encoder (Consumer)**: receives RGBA frames, calls `encode_frame` NIF, receives H.264 NAL units, pushes them to `WebRTCBridge`. Signals demand upstream when ready for the next frame

**Back-pressure behaviour**: if encoding takes longer than 33ms (complex scene, CPU spike), the Encoder stops requesting frames. The Capturer stops calling XGetImage. The Ticker discards the missed tick. One frame is skipped. The stream continues with the freshest possible frame — never accumulating a backlog of stale frames.

### 2.5 Rust NIFs
All performance-critical operations. Run on dirty thread pools so they never block BEAM schedulers.

- **`capture_frame` (DirtyIO)**: opens the X11 display connection, calls `XGetImage` to copy the Xvfb framebuffer into process memory, swaps channels from BGRA (X11 native) to RGBA (encoder expected), returns a binary. ~3.5 MB per call at 720p
- **`encode_frame` (DirtyCPU)**: takes the RGBA binary and an opaque encoder resource (created once per session), performs YUV 4:2:0 conversion, runs libx264/openh264 H.264 encoding, returns NAL unit binaries. Typically a few KB per frame
- **`new_encoder`**: creates an encoder context (reference frames, parameter sets, bitrate config) as a Rust `ResourceArc`. Elixir holds an opaque handle; Rust owns the memory
- **`inject_key` (DirtyIO)**: calls `XTestFakeKeyEvent` to inject a synthetic keypress into the virtual X display
- **`inject_mouse` (DirtyIO)**: calls `XTestFakeMotionEvent` + `XTestFakeButtonEvent` to move the cursor and simulate clicks inside the virtual display

### 2.6 X11 and Xvfb
- **X11**: Linux display server protocol. Client-server model where the X server owns hardware (GPU, monitor, keyboard) and applications are clients. Applications send draw commands to the server; the server writes to a framebuffer
- **Xvfb**: an X server implementation with no hardware. The framebuffer lives in RAM (MIT-SHM shared memory). Any application launched with `DISPLAY=:99` connects to it and renders normally, unaware it is headless
- **Display isolation**: each session gets a unique display number (`:99`, `:100`…). Separate Unix sockets (`/tmp/.X11-unix/X99`), separate framebuffers, separate event queues. No cross-session communication is possible at the X11 level
- **XTest extension**: allows injecting synthetic input events (keyboard, mouse) into an X display from another process. Used to close the input loop
- **Pixel format**: Xvfb stores pixels as 32-bit BGRA (little-endian). Must be swapped to RGBA before encoding

### 2.7 WebRTC Stack
- **Signaling**: not part of WebRTC itself. You provide it — via Phoenix Channel. Carries SDP and ICE candidates
- **SDP (Session Description Protocol)**: plain-text negotiation document. The browser offers capabilities (codecs, resolutions); the server answers with what it will send
- **ICE (Interactive Connectivity Establishment)**: finds a working network path by gathering and testing candidates (local IP, public IP via STUN, relayed via TURN). STUN is needed for NAT traversal; TURN is needed when direct UDP fails
- **DTLS**: TLS-over-UDP handshake that encrypts all media. Mandatory in WebRTC
- **RTP (Real-time Transport Protocol)**: carries video over UDP. `ex_webrtc` wraps NAL units in RTP packets with sequence numbers and timestamps. The browser reassembles them
- **Why UDP over TCP**: dropped packets cause a brief visual glitch. TCP retransmission causes increasing lag. In real-time streaming, glitch is always preferable to delay

---

## 3. Data Flows

### 3.1 Video Forward Path (every 33ms)
```
Game renders → Xvfb framebuffer (BGRA, shared memory)
  → XGetImage NIF (DirtyIO) → RGBA binary
  → GenStage Capturer → GenStage Encoder
  → encode_frame NIF (DirtyCPU) → NAL units
  → ex_webrtc PeerConnection → RTP packets
  → DTLS/UDP → browser WebRTC stack
  → hardware H.264 decode → <video> element
```

### 3.2 Input Reverse Path (every event)
```
Browser keypress / mousemove
  → Phoenix Channel (WebSocket)
  → SessionChannel → Registry lookup
  → GameSession GenServer.cast
  → inject_key / inject_mouse NIF (DirtyIO)
  → XTestFakeKeyEvent / XTestFakeMotionEvent
  → X11 event queue on display :99
  → game process receives event
  → game updates state → renders next frame
```

### 3.3 Signaling Path (once per session)
```
Browser creates RTCPeerConnection
  → createOffer() → SDP offer
  → Phoenix Channel → SessionChannel → SignalingHandler
  → ex_webrtc PeerConnection.set_remote_description()
  → PeerConnection.create_answer() → SDP answer
  → Phoenix Channel → browser setRemoteDescription()
  → ICE candidates exchanged in both directions via same channel
  → DTLS handshake → WebRTC connected → RTP streaming begins
```

---

## 4. Video Encoding Reference

### 4.1 Why Compression is Necessary
- 1280×720 uncompressed RGB = 2.6 MB per frame
- At 30fps = ~80 MB/s, ~288 GB/hour
- H.264 reduces this to ~0.4 MB/s at acceptable quality (3 Mbps bitrate)

### 4.2 Key Concepts
- **YUV 4:2:0**: colour space used by H.264. Stores brightness (Y) at full resolution, colour (U, V) at quarter resolution. Exploits the eye's lower sensitivity to colour detail. Already halves data before encoding
- **DCT (Discrete Cosine Transform)**: transforms 8×8 pixel blocks from spatial domain to frequency domain. High-frequency components (fine detail) are discarded by quantisation — the lossy step
- **Quantisation Parameter (QP)**: controls how aggressively detail is discarded. Higher QP = smaller file, lower quality. Lower QP = larger file, higher quality
- **I-frame (keyframe)**: complete self-contained image. Large. Required at stream start and periodically
- **P-frame**: encodes only the difference from the previous frame using motion vectors. 10–30× smaller than I-frames
- **B-frame**: encodes difference relative to both a past and future frame. Smallest, but introduces latency. **Must be disabled for game streaming**
- **GOP (Group of Pictures)**: sequence of frames between two keyframes. For streaming: `I P P P P P ... I`, no B-frames

### 4.3 Encoder Settings for Low Latency
```
preset        = ultrafast      # least CPU, fastest encode
tune          = zerolatency    # disables lookahead, B-frames, buffers
profile       = baseline       # no B-frames, universal decode support
bframes       = 0              # explicitly no B-frames
keyint        = 60             # keyframe every 2s at 30fps
min-keyint    = 60
bitrate       = 3000           # 3 Mbps, good for 720p30
vbv-maxrate   = 3000
vbv-bufsize   = 3000           # reduce to 1000 for lower latency, more artifacts
rc-lookahead  = 0              # no future-frame lookahead
```

### 4.4 Latency Budget per Stage
| Stage | Typical latency |
|-------|----------------|
| Input capture + send | 1–5 ms |
| Server input processing | < 1 ms |
| Game frame render | 16–33 ms |
| XGetImage capture | 1–3 ms |
| H.264 encoding (tuned) | 2–5 ms |
| RTP packetisation | < 1 ms |
| Network transit | 1–100 ms |
| WebRTC jitter buffer | 0–50 ms |
| Browser H.264 decode | 1–5 ms |

---

## 5. Elixir's Role — Honest Assessment

**Where OTP genuinely helps:**
- Session lifecycle management: crash → terminate callback → automatic Xvfb + game cleanup
- Process isolation: a crashing session cannot affect others
- Registry-based routing: O(1) input dispatch to the correct session without shared mutable state
- Phoenix Channels: best-in-class WebSocket signaling layer
- GenStage: correct back-pressure behaviour with no manual implementation

**Where it adds complexity without much payoff:**
- The hot path (capture → encode → send) runs entirely on Rust/dirty NIF threads, not BEAM schedulers — the BEAM's concurrency model doesn't apply to the most critical code
- The three-stage GenStage pipeline could be a single Rust thread loop with lower overhead
- `ex_webrtc` is newer and less battle-tested than `pion` (Go) or `webrtc-rs` (Rust)

**Recommended alternative for the Rust boundary:**
Rather than NIFs, each session could be a standalone Rust binary managed via `Port`. Elixir sends input events over stdin/Unix socket; the Rust binary owns Xvfb + game + capture + encode + WebRTC entirely. Elixir remains a pure orchestrator with no NIF scheduler risk.

---

---

# Appendix — Building a PoC on macOS

> macOS does not have X11, Xvfb, or XTest natively. All Linux-specific components must run inside a Linux environment. The recommended approach for macOS development is **Docker** (Linux container) for the server side, with your macOS browser as the thin client.

---

## A.1 macOS Prerequisites

```bash
# Install Homebrew if not present
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

# Docker Desktop — provides a Linux VM
# Download from: https://www.docker.com/products/docker-desktop/
# Or via Homebrew:
brew install --cask docker

# Elixir + Erlang (for local Phoenix development outside Docker)
brew install elixir

# Rust (for NIF development and compilation)
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
source "$HOME/.cargo/env"

# FFmpeg — for CLI testing of capture and encoding
brew install ffmpeg

# Optional: useful inspection tools
brew install imagemagick   # for inspecting raw frame dumps
```

---

## A.2 Linux Docker Environment Setup

Create a `Dockerfile` for your server environment:

```dockerfile
FROM elixir:1.16-slim

RUN apt-get update && apt-get install -y \
    # X11 and Xvfb
    xvfb \
    x11-utils \
    x11-apps \
    xdotool \
    # Build tools for Rust NIFs
    curl \
    build-essential \
    pkg-config \
    # X11 dev headers for Rust NIF compilation
    libx11-dev \
    libxtst-dev \
    libxext-dev \
    # FFmpeg for CLI testing
    ffmpeg \
    # A simple test game (optional)
    neverball \
    && rm -rf /var/lib/apt/lists/*

# Install Rust inside the container
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
ENV PATH="/root/.cargo/bin:${PATH}"

WORKDIR /app
```

```bash
# Build the image
docker build -t cloud-gaming-dev .

# Run an interactive shell, forwarding port 4000
docker run -it --rm -p 4000:4000 --name cgdev cloud-gaming-dev bash
```

---

## A.3 Step 1 — Validate Xvfb Manually

Everything in this step runs **inside the Docker container**.

```bash
# Start Xvfb on display :99
Xvfb :99 -screen 0 1280x720x24 -ac &

# Verify the display is running
xdpyinfo -display :99 | head -20
# Should print: name of display, version, screen dimensions

# Confirm the Unix socket exists
ls /tmp/.X11-unix/
# Should show: X99

# Launch a simple X11 app on the virtual display to verify rendering
DISPLAY=:99 xclock &

# Take a screenshot of the virtual display using FFmpeg
ffmpeg -f x11grab -display_num 99 -video_size 1280x720 -i :99 \
  -frames:v 1 /tmp/screenshot.png

# Copy the screenshot out to macOS to inspect it
# (run this on macOS, not in the container)
docker cp cgdev:/tmp/screenshot.png ~/Desktop/xvfb_test.png
open ~/Desktop/xvfb_test.png
# You should see the xclock rendered on a black background
```

---

## A.4 Step 2 — Validate Input Injection with xdotool

```bash
# Inside the container, with Xvfb and xclock still running
# xdotool is the CLI equivalent of your XTest NIF

# Move the mouse to position 640,360 on display :99
DISPLAY=:99 xdotool mousemove 640 360

# Simulate a left click
DISPLAY=:99 xdotool click 1

# Type a string (sends individual key events)
DISPLAY=:99 xdotool type "hello"

# Press and release the Escape key
DISPLAY=:99 xdotool key Escape

# Take another screenshot to confirm mouse moved (xclock won't show this,
# but it validates the XTest path works)
ffmpeg -f x11grab -display_num 99 -video_size 1280x720 -i :99 \
  -frames:v 1 /tmp/after_input.png
```

---

## A.5 Step 3 — Validate Capture and Encoding with FFmpeg

This validates the full capture → encode pipeline before writing any Elixir or Rust.

```bash
# Capture 5 seconds of video from the virtual display and encode to H.264
# This is exactly what your Rust NIF pipeline will do, but via CLI
ffmpeg \
  -f x11grab \
  -display_num 99 \
  -video_size 1280x720 \
  -framerate 30 \
  -i :99 \
  -c:v libx264 \
  -preset ultrafast \
  -tune zerolatency \
  -profile:v baseline \
  -b:v 3000k \
  -bufsize 3000k \
  -maxrate 3000k \
  -x264-params "bframes=0:keyint=60:min-keyint=60:rc-lookahead=0" \
  -t 5 \
  /tmp/capture_test.mp4

# Copy to macOS and inspect
docker cp cgdev:/tmp/capture_test.mp4 ~/Desktop/capture_test.mp4
open ~/Desktop/capture_test.mp4

# Inspect encoding properties (verify baseline, no B-frames, correct bitrate)
ffprobe /tmp/capture_test.mp4
```

---

## A.6 Step 4 — Launch a Real Game and Capture It

```bash
# Inside the container
# Launch neverball (or any installed X11 game) on the virtual display
DISPLAY=:99 neverball &
sleep 2  # give it time to render its first frame

# Capture 10 seconds while the game is running
ffmpeg \
  -f x11grab \
  -display_num 99 \
  -video_size 1280x720 \
  -framerate 30 \
  -i :99 \
  -c:v libx264 \
  -preset ultrafast \
  -tune zerolatency \
  -t 10 \
  /tmp/game_capture.mp4

docker cp cgdev:/tmp/game_capture.mp4 ~/Desktop/game_capture.mp4
open ~/Desktop/game_capture.mp4
# You should see the game rendering inside a video file
```

---

## A.7 Step 5 — Create the Elixir + Phoenix Project

```bash
# Inside the container (or on macOS if you have Elixir installed locally)
mix phx.new cloud_gaming --no-ecto --no-assets
cd cloud_gaming

# Add dependencies to mix.exs
# {:ex_webrtc, "~> 0.5"}
# {:gen_stage, "~> 1.2"}
# {:rustler, "~> 0.32"}

mix deps.get

# Generate the Rustler NIF boilerplate
mix rustler.new
# Crate name: video_pipeline
# Module name: Elixir.CloudGaming.NIF.VideoPipeline
```

---

## A.8 Step 6 — Write and Test the Capture NIF in Isolation

Before integrating with the full pipeline, test the NIF as a standalone Rust binary first:

```bash
# Create a standalone Rust test binary (not a NIF yet)
cargo new xvfb_capture_test
cd xvfb_capture_test
```

`Cargo.toml`:
```toml
[dependencies]
x11 = { version = "2.21", features = ["xlib"] }
image = "0.25"  # for saving PNG to verify output
```

`src/main.rs`:
```rust
use x11::xlib::*;
use std::ffi::CString;

fn main() {
    let display_str = CString::new(":99").unwrap();
    let display = unsafe { XOpenDisplay(display_str.as_ptr()) };
    assert!(!display.is_null(), "Cannot open :99 — is Xvfb running?");

    let screen = unsafe { XDefaultScreen(display) };
    let root   = unsafe { XRootWindow(display, screen) };

    let img = unsafe { XGetImage(display, root, 0, 0, 1280, 720, AllPlanes, ZPixmap) };
    assert!(!img.is_null(), "XGetImage failed");

    let data = unsafe {
        std::slice::from_raw_parts((*img).data as *const u8, 1280 * 720 * 4)
    };

    // Convert BGRA → RGBA and save as PNG
    let mut rgba = Vec::with_capacity(1280 * 720 * 4);
    for px in data.chunks_exact(4) {
        rgba.push(px[2]); rgba.push(px[1]); rgba.push(px[0]); rgba.push(255);
    }

    image::save_buffer("/tmp/captured.png",
        &rgba, 1280, 720, image::ColorType::Rgba8).unwrap();

    println!("Saved /tmp/captured.png");
    unsafe { XDestroyImage(img); XCloseDisplay(display); }
}
```

```bash
cargo run
docker cp cgdev:/tmp/captured.png ~/Desktop/captured_from_rust.png
open ~/Desktop/captured_from_rust.png
# Should match the FFmpeg screenshot from Step 3
```

---

## A.9 Step 7 — Integrate Capture NIF into Elixir

```bash
# Copy the capture logic into native/video_pipeline/src/lib.rs
# Run the Elixir test to confirm the NIF loads and returns a binary
iex -S mix

iex> {:ok, rgba} = CloudGaming.NIF.VideoPipeline.capture_frame(99, 1280, 720)
iex> byte_size(rgba)  # should be 3_686_400 (1280 * 720 * 4)
```

---

## A.10 Step 8 — End-to-End WebRTC Test

```bash
# Start the Phoenix server
mix phx.server

# Open the browser on macOS at http://localhost:4000
# (Phoenix runs in Docker with port 4000 forwarded)

# Open Chrome DevTools → chrome://webrtc-internals in a new tab
# This shows codec negotiation, bitrate, packet loss in real time

# In the game client page:
# 1. Click "Start Session" — this should launch Xvfb + game in the container
# 2. The <video> element should start showing the game
# 3. Keyboard/mouse events should affect the game

# Verify in webrtc-internals:
# - Codec: H264
# - frameWidth: 1280, frameHeight: 720
# - framesReceived increasing at ~30/s
# - packetsLost should be 0 on localhost
```

---

## A.11 Debugging Reference

| Symptom | Likely cause | Check |
|---------|-------------|-------|
| Black video frame | Xvfb not running or game not launched yet | `xdpyinfo -display :99` |
| `XOpenDisplay` returns null | Wrong display number or Xvfb not started | `ls /tmp/.X11-unix/` |
| WebRTC connected but no video | NAL units not reaching PeerConnection | Log output of `encode_frame` |
| Input has no effect in game | XTest not enabled in Xvfb build | `xdpyinfo -display :99 | grep XTest` |
| NIF crashes the VM | Long-running NIF on normal scheduler | Ensure `DirtyIo`/`DirtyCpu` annotation |
| High latency despite tuning | B-frames still enabled or lookahead active | `ffprobe` the stream, check `bframes` field |
| Port 4000 unreachable | Docker port mapping missing | `docker run -p 4000:4000` |

---

*Document version 1.0 — complete reference for a cloud gaming PoC in Elixir + Rust, with macOS development setup.*
