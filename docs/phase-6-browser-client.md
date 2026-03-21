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

The entire client in a single IIFE (~200 lines). No dependencies beyond the Phoenix JS client.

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

**WebRTC setup:**
- Creates `RTCPeerConnection` with Google STUN server (`stun:stun.l.google.com:19302`)
- Adds a `recvonly` video transceiver (browser only receives, doesn't send)
- `ontrack` assigns the received MediaStream to the `<video>` element
- `onicecandidate` sends local candidates to server via `"ice_candidate"` channel event
- Listens for server ICE candidates pushed via `"ice_candidate"` channel event

**Input capture:**
- **Keyboard**: `keydown`/`keyup` on `document` — sends `{type, keycode, key}` via `"input"` event. `preventDefault()` stops browser shortcuts from interfering.
- **Mouse move**: `mousemove` on video container — coordinates scaled from DOM pixels to 1280x720 game coordinates
- **Mouse click**: `mousedown` on video container — scaled coordinates + button mapping (`0→1, 1→2, 2→3` for X11 left/middle/right)
- **Right-click** disabled via `contextmenu` preventDefault on the video container

**Coordinate scaling:**
```js
const scaleX = 1280 / rect.width;
const scaleY = 720 / rect.height;
const gameX = Math.round((e.clientX - rect.left) * scaleX);
const gameY = Math.round((e.clientY - rect.top) * scaleY);
```
This maps the actual rendered video size (which may be smaller due to `max-width: 100%`) back to the 1280x720 Xvfb coordinate space.

**Stats polling:** Every 1s, reads `RTCStatsReport` for `inbound-rtp` video, displays resolution, fps, packet counts, and total bytes received.

### 3. `priv/static/js/phoenix.js`

Copied from `deps/phoenix/priv/static/phoenix.min.js`. The minified Phoenix Channel JS client (~15KB). Exposes the global `Phoenix` object with `Socket`, `Channel`, etc.

---

## What was modified

### `lib/venanzio_web.ex`
Updated `static_paths` to include `js`, `index.html`:
```elixir
def static_paths, do: ~w(assets fonts images js favicon.ico robots.txt index.html)
```
This tells `Plug.Static` to serve our new files from `priv/static/`.

---

## Manual testing procedure

### Prerequisites
- Docker container running with Xvfb + game installed
- `docker compose up` or `make dev-api` inside Docker

### Steps

1. Open `http://localhost:4000/index.html` in Chrome
2. Token field should show `test-token` (matches `TestTokenVerifier` in dev)
3. Select a game (xterm for quick test, neverball for visual)
4. Click **Start**
5. Status should progress: Connecting → Joined → Connected
6. Video should appear within 2-3 seconds
7. Press keys → xterm/game responds
8. Move mouse over video → cursor moves in game
9. Click → game registers click
10. Check stats line: should show `1280x720 | ~30 fps | 0 lost`
11. Open `chrome://webrtc-internals` → verify H264 codec, resolution, frame rate
12. Click **Stop** → video disappears, status shows Disconnected
13. Close tab → verify server-side cleanup (no orphaned Xvfb processes)

### Troubleshooting

| Symptom | Likely cause |
|---------|-------------|
| "Socket error" | Wrong token, server not running, or CORS issue |
| "Join failed" | Xvfb not available (not in Docker) |
| Video black/missing | ICE connectivity failed (check chrome://webrtc-internals) |
| No input response | Game not focused in Xvfb (may need openbox running) |
| Low fps | Encoding too slow (check server logs with `LOG_LEVEL=debug`) |

---

## Files created

| File | Purpose |
|------|---------|
| `priv/static/index.html` | Client page with video, controls, status |
| `priv/static/js/app.js` | Phoenix Channel + WebRTC + input capture |
| `priv/static/js/phoenix.js` | Phoenix JS client (copied from deps) |

## Files modified

| File | Change |
|------|--------|
| `lib/venanzio_web.ex` | Added `js` and `index.html` to `static_paths` |
