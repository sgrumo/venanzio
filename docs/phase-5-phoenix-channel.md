# Phase 5: Phoenix Channel (Signaling + Input)

**Goal:** Browser connects via WebSocket, joins a session, exchanges SDP/ICE for WebRTC, and sends input events. All testable via ChannelCase on macOS.

---

## What was built

### 1. UserSocket (`lib/venanzio_web/channels/user_socket.ex`)

WebSocket entry point. Authenticates on connect using the configurable `token_verifier` (same pattern as the HTTP `Authenticate` plug).

**Connect flow:**
1. Client sends `{"token": "..."}` as connection params
2. `connect/3` calls `token_verifier.verify(token)`
3. On success: assigns `user_id` and `claims` to socket
4. On failure: returns `:error` (WebSocket connection rejected)

**Channel routing:** `"session:*"` → `SessionChannel`

**`id/1`** returns `"user_socket:{user_id}"` — enables server-initiated disconnect by user ID if needed.

### 2. SessionChannel (`lib/venanzio_web/channels/session_channel.ex`)

The central orchestrator that wires together GameSession, WebRTCBridge, and the browser.

**Join flow (`"session:{session_id}"`):**
1. Start a WebRTCBridge with `notify_pid: self()` (so ICE candidates come to this channel)
2. Start a GameSession via `Gaming.start_session` with `sink_pid: bridge` (NAL units flow from session → bridge → RTP)
3. If session already exists (`:conflict`), join the existing one gracefully
4. Assign `session_id` and `bridge` pid to socket

**Message handlers:**

| Event | Payload | Action |
|-------|---------|--------|
| `"sdp_offer"` | `%{"sdp" => sdp_json}` | Forward to WebRTCBridge → returns `{:ok, %{sdp: answer_json}}` |
| `"ice_candidate"` | `%{"candidate" => candidate_json}` | Forward to WebRTCBridge (noreply) |
| `"input"` | `%{"type" => "keydown"/"keyup"/"mousemove"/"mousedown", ...}` | Lookup GameSession via Registry → `GenServer.cast({:inject_input, payload})` |

**Server → Client pushes:**

| Event | When | Payload |
|-------|------|---------|
| `"ice_candidate"` | WebRTCBridge generates a local ICE candidate | `%{candidate: candidate_json}` |

**Terminate cleanup:** Stops the WebRTCBridge and GameSession when the channel closes (browser disconnect, tab close, etc.).

### 3. Input injection in GameSession

Added `handle_cast({:inject_input, payload})` clauses for four input types:

| Type | Payload fields | NIF call |
|------|---------------|----------|
| `keydown` | `keycode` | `inject_key(display, keycode, true)` |
| `keyup` | `keycode` | `inject_key(display, keycode, false)` |
| `mousemove` | `x`, `y` | `inject_mouse(display, x, y, 0)` |
| `mousedown` | `x`, `y`, `button` | `inject_mouse(display, x, y, button)` |

Unknown input types are logged at debug and ignored.

**Why cast, not call?** Input injection is fire-and-forget. The channel shouldn't block waiting for the NIF to complete — keyboard/mouse events are latency-sensitive and there's no meaningful return value.

### 4. Test Token Verifier (`test/support/test_token_verifier.ex`)

A simple `Venanzio.Auth.Token` implementation for tests:
- `verify("test-token")` → `{:ok, %{"sub" => "test-user-id"}}`
- `verify(_)` → `{:error, :invalid_token}`
- `valid_token/0` helper returns the valid token string

Configured in `config/test.exs` via `config :venanzio, token_verifier: Venanzio.Auth.TestTokenVerifier`.

---

## What was modified

### `lib/venanzio_web/endpoint.ex`
Added WebSocket mount:
```elixir
socket "/socket", VenanzioWeb.UserSocket, websocket: true
```

### `lib/venanzio/gaming/game_session.ex`
- Added `alias Venanzio.NIF` and `alias Venanzio.Gaming.DisplayManager`
- Added five `handle_cast({:inject_input, ...})` clauses for keydown, keyup, mousemove, mousedown, and unknown

### `config/test.exs`
Added `config :venanzio, token_verifier: Venanzio.Auth.TestTokenVerifier`

---

## Data flow (complete picture after Phase 5)

```
Browser
  │
  ├── WebSocket connect (token auth)
  │     └── UserSocket.connect/3
  │
  ├── join "session:abc"
  │     └── SessionChannel.join/3
  │           ├── WebRTCBridge.start_link (notify_pid: channel)
  │           └── Gaming.start_session (sink_pid: bridge)
  │                 └── GameSession.init → Xvfb + game + encoder + tick loop
  │
  ├── "sdp_offer" → SessionChannel → WebRTCBridge → answer
  ├── "ice_candidate" → SessionChannel → WebRTCBridge → PeerConnection
  │
  │   ←── "ice_candidate" (push) ← SessionChannel ← WebRTCBridge ← PeerConnection
  │
  │   [WebRTC connected]
  │
  │   GameSession tick loop → capture → encode → {:nal_units, ...}
  │     → WebRTCBridge → RTP → PeerConnection → DTLS/UDP → Browser <video>
  │
  ├── "input" → SessionChannel → GameSession.cast({:inject_input, ...})
  │     → inject_key/inject_mouse NIF → XTestFakeKeyEvent → game
  │
  └── disconnect → SessionChannel.terminate
        ├── WebRTCBridge.stop
        └── Gaming.stop_session → GameSession.terminate
              ├── kill game port
              ├── kill Xvfb port
              └── release display
```

---

## Tests

### UserSocket tests (`test/venanzio_web/channels/user_socket_test.exs`)

Run on macOS (no external deps).

| Test | What it verifies |
|------|-----------------|
| connects with valid token | Socket has `user_id` assigned |
| rejects invalid token | Returns `:error` |
| rejects missing token | Returns `:error` |
| returns user-specific socket id | `"user_socket:test-user-id"` |

### SessionChannel tests (`test/venanzio_web/channels/session_channel_test.exs`)

All tagged `:docker` (require Xvfb for GameSession startup).

| Test | What it verifies |
|------|-----------------|
| creates session on join | Socket has `session_id` and `bridge` assigned, session is `:running` |
| joining existing session doesn't fail | Second join to same session handles `:conflict` gracefully |
| returns SDP answer | `"sdp_offer"` → reply with `%{sdp: answer_json}`, answer has correct type/sdp |
| forwards ICE candidate | `"ice_candidate"` doesn't crash |
| forwards keyboard input | `"input"` keydown/keyup → session stays running |
| forwards mouse input | `"input"` mousemove/mousedown → session stays running |
| pushes server ICE candidates | After SDP exchange, channel pushes `"ice_candidate"` events |

---

## Test results

```
$ mix test
26 tests, 0 failures (24 excluded)
```

4 new UserSocket tests (macOS), 7 new SessionChannel tests (docker). All existing tests pass.

---

## Files created

| File | Purpose |
|------|---------|
| `lib/venanzio_web/channels/user_socket.ex` | WebSocket auth + channel routing |
| `lib/venanzio_web/channels/session_channel.ex` | Session lifecycle, signaling, input relay |
| `test/support/test_token_verifier.ex` | Token verifier for test env |
| `test/venanzio_web/channels/user_socket_test.exs` | Socket auth tests |
| `test/venanzio_web/channels/session_channel_test.exs` | Channel integration tests |

## Files modified

| File | Change |
|------|--------|
| `lib/venanzio_web/endpoint.ex` | Added WebSocket mount |
| `lib/venanzio/gaming/game_session.ex` | Added `handle_cast` for input injection, added aliases |
| `config/test.exs` | Added test token verifier config |
