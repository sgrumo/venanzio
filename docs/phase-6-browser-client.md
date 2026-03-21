# Phase 6: Browser Client

**Goal:** Minimal HTML/JS page that completes the loop — video display + input capture. Manual testing only (no automated browser tests).

---

## What was built

### 1. `priv/static/index.html`

Single-page client with:
- **Token input** — pre-filled with `test-token` for dev/test
- **Game selector** — dropdown for `xterm` (default) or `neverball`
- **Start / Stop buttons** — manage the full session lifecycle
- **`<video>` element** — 1280x720, autoplay, playsinline, muted (Chrome requires muted for autoplay)
- **Status line** — shows connection state (Connecting → Joined → Connected / Error)
- **Stats line** — resolution, fps, packets received, packets lost, total bytes (updated every 1s via `getStats()`)

Dark theme, minimal CSS, no build step, no framework.

### 2. `priv/static/js/app.js`

The entire client in a single IIFE (~250 lines). No dependencies beyond the Phoenix JS client.

**Session lifecycle:**

```
Start button clicked
  → new Socket("/socket", {params: {token}})
  → socket.connect()
  → socket.channel("session:{uuid}", {game})
  → channel.join()
  → createPeerConnection()
  → pc.addTransceiver("video", {direction: "recvonly"})
  → pc.createOffer() → setLocalDescription()
  → channel.push("sdp_offer", {sdp: offer})
  → receive answer → pc.setRemoteDescription(answer)
  → exchange ICE candidates bidirectionally
  → pc.ontrack → video.srcObject = stream
  → video plays
```

**Rejoin guard:** Phoenix channels auto-rejoin on transport reconnect. The client detects if a PeerConnection already exists and skips signaling on rejoin, preventing duplicate PeerConnections.

**WebRTC setup:**
- Creates `RTCPeerConnection` with Google STUN server
- Adds a `recvonly` video transceiver (browser only receives, doesn't send)
- `ontrack` assigns the received MediaStream to the `<video>` element
- `onicecandidate` sends local candidates to server via `"ice_candidate"` channel event
- Listens for server ICE candidates pushed via `"ice_candidate"` channel event

**Input capture:**
- **Keyboard**: `keydown`/`keyup` on `document` — sends `{type, keycode, key}` via `"input"` event
- **Mouse move**: `mousemove` on video container — coordinates scaled from DOM pixels to 1280x720 game coordinates
- **Mouse click**: `mousedown` on video container — scaled coordinates + button mapping (`0→1, 1→2, 2→3` for X11 left/middle/right)
- **Right-click** disabled via `contextmenu` preventDefault

### 3. `priv/static/js/phoenix.js`

Copied from `deps/phoenix/priv/static/phoenix.min.js`. The minified Phoenix Channel JS client (~15KB).

### 4. H264 RTP Payloader (`lib/venanzio/gaming/h264_payloader.ex`)

H.264 NAL units must be properly packetized for RTP (RFC 6184). Chrome's WebRTC stack expects either Single NAL Unit packets (for NALs ≤ MTU) or FU-A fragmentation (for NALs > MTU).

- **Small NALs (≤ 1100 bytes)**: sent as-is (Single NAL Unit mode)
- **Large NALs (> 1100 bytes)**: split into FU-A fragments with proper FU indicator/header bytes preserving NRI and NAL type from the original header

Without this, the 2730-byte IDR keyframes would be sent as oversized single packets that get dropped.

### 5. Dev Token Verifier (`lib/venanzio/auth/dev_token_verifier.ex`)

Accepts `"test-token"` → `{:ok, %{"sub" => "dev-user"}}`. Configured in `config/dev.exs` so Docker dev mode works with the pre-filled token in the HTML page.

---

## What was modified

### `lib/venanzio_web.ex`
Added `js` and `index.html` to `static_paths`.

### `lib/venanzio/gaming/webrtc_bridge.ex`
Multiple fixes during integration:
- **ICE config from application env** — `ice_port_range` and `ice_rewrite_ip` configurable per environment
- **ICE candidate IP rewrite** — for Docker on macOS, replaces container internal IPs (172.x.x.x) with `127.0.0.1` in host candidates so the browser connects through Docker's UDP port forwarding
- **H264 codec selection** — after SDP exchange, calls `PeerConnection.set_sender_codec` to select H264 (Chrome's default preference is VP8)
- **Annex B NAL splitting** — OpenH264 outputs NAL units with Annex B start codes (`00 00 00 01`); these are stripped before RTP packetization
- **List-to-binary conversion** — Rust NIF returns `Vec<u8>` as Elixir lists; converted to binaries before creating RTP packets
- **FU-A packetization** — large NAL units split via `H264Payloader` before sending
- **State propagation fix** — `if` block result properly captured to update seq_num/timestamp across frames

### `lib/venanzio_web/channels/session_channel.ex`
- **Lazy bridge init** — bridge and session created on first `sdp_offer`, not on `join`. Prevents the Phoenix auto-rejoin from creating duplicate bridges
- **sink_pid update on rejoin** — when session already exists (`:conflict`), updates the GameSession's sink to point to the new bridge
- **Selective cleanup** — `terminate` only stops the game session on real disconnects, not on rejoins

### `lib/venanzio/gaming/game_session.ex`
- **Window maximization** — after game starts, uses `xprop` to remove window decorations and `xdotool` to resize the window to fill the Xvfb display. Searches by `--class` to find the correct window (not the openbox frame)
- **Openbox per session** — each session starts its own openbox window manager on its display
- **`set_sink_pid/2`** — new client API to update the NAL output destination (for bridge reconnection)

### `lib/venanzio/gaming/display_manager.ex`
- **System display check** — `next_available` now checks `/tmp/.X11-unix/X{n}` to skip displays already in use by orphaned Xvfb processes

### `config/dev.exs`
- `token_verifier: Venanzio.Auth.DevTokenVerifier`
- `nif_module: Venanzio.NIF.Rustler` (real NIFs in dev/Docker)
- `ice_config: [ice_port_range: 50000..50020]`
- `ice_rewrite_ip: "127.0.0.1"`

### `docker-compose.yml`
- Added UDP port range `50000-50020` for WebRTC
- Removed Xvfb/openbox from startup command (each session manages its own)

### `Dockerfile`
- Added `libssl-dev`, `libsrtp2-dev` for ex_webrtc/ex_dtls compilation
- Simplified CMD to just `mix phx.server`
- Added `.dockerignore` to prevent host `_build`/`deps` from overwriting container-compiled native code (ARM vs x86 ELF mismatch)

### Rust NIF fixes (native/venanzio_nif/)
- Fixed `rustler::atoms!` macro usage (rustler 0.36 API)
- Fixed `x11::xtest` module path (was `x11::xtst`)
- Fixed OpenH264 API (`EncoderConfig::new()`, `Encoder::with_api_config`, `YUVSlices`, `layer.nal_unit()`)
- Fixed `*const c_char` for ARM64 portability
- Added `enable_skip_frame(false)` to prevent near-empty P-frames

---

## Issues discovered and fixed during manual testing

| Issue | Root cause | Fix |
|-------|-----------|-----|
| `ex_dtls` NIF load failure | Host x86 `_build`/`deps` copied into ARM Docker | Added `.dockerignore` |
| Rust NIF compilation errors | API mismatches with rustler 0.36, x11 2.x, openh264 0.6 | Rewrote Rust code to match actual APIs |
| ICE connection failed | Docker container IP not reachable from macOS host | ICE candidate IP rewrite + UDP port range exposure |
| Browser mDNS candidates unresolvable | Chrome uses `.local` addresses | Server uses STUN for its own candidates; Docker UDP forwarding for connectivity |
| Connection drops after 2-3s | Auto-rejoin created duplicate bridge; old bridge killed, new one had no signaling | Lazy bridge init on `sdp_offer`, not `join` |
| PeerConnection crash on send_rtp | Rust NIF returned list of integers, not binary | `list_to_binary` conversion |
| 0 fps, `?x?` resolution | VP8 codec selected instead of H264 | `set_sender_codec` to force H264 after SDP exchange |
| Packets received but no video | Annex B start codes in RTP payload; oversized packets | Strip start codes + FU-A fragmentation |
| 9-byte P-frames (empty) | OpenH264 `enable_skip_frame: true` default | Set `enable_skip_frame(false)` |
| Wrong window maximized | `xdotool` found openbox frame instead of xterm | Search by `--class xterm` |

---

## Files created

| File | Purpose |
|------|---------|
| `priv/static/index.html` | Client page with video, controls, status |
| `priv/static/js/app.js` | Phoenix Channel + WebRTC + input capture |
| `priv/static/js/phoenix.js` | Phoenix JS client (copied from deps) |
| `lib/venanzio/gaming/h264_payloader.ex` | H.264 RTP packetization (Single NAL + FU-A) |
| `lib/venanzio/auth/dev_token_verifier.ex` | Dev token verifier (accepts "test-token") |
| `.dockerignore` | Prevents host _build/deps from entering Docker |

## Files modified

| File | Change |
|------|--------|
| `lib/venanzio_web.ex` | Added `js` and `index.html` to `static_paths` |
| `lib/venanzio/gaming/webrtc_bridge.ex` | ICE config, IP rewrite, H264 codec selection, Annex B splitting, FU-A payloading, state fix |
| `lib/venanzio_web/channels/session_channel.ex` | Lazy bridge init, sink_pid update, selective cleanup |
| `lib/venanzio/gaming/game_session.ex` | Window maximize (xprop + xdotool), openbox per session, set_sink_pid API |
| `lib/venanzio/gaming/display_manager.ex` | System display socket check |
| `config/dev.exs` | Dev token verifier, real NIFs, ICE config, IP rewrite |
| `docker-compose.yml` | UDP ports, removed Xvfb from startup |
| `Dockerfile` | libssl-dev, libsrtp2-dev, simplified CMD |
| `native/venanzio_nif/Cargo.toml` | Fixed x11 feature name |
| `native/venanzio_nif/src/*.rs` | Fixed all API mismatches for rustler/x11/openh264 |
| `.env.template` | Added COMPILE_NIF docs |
