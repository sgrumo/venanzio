# Phase 4: WebRTC Video Delivery

**Goal:** PeerConnection per session, deliver H.264 NAL units as RTP packets. Fully testable on macOS via loopback (two PeerConnections in the same BEAM, no browser needed).

---

## What was built

### WebRTCBridge (`lib/venanzio/gaming/webrtc_bridge.ex`)

A GenServer that owns one `ExWebRTC.PeerConnection` and acts as the bridge between the capture-encode loop (Phase 3) and the browser. It receives `{:nal_units, nals, timestamp}` messages from GameSession's tick loop and wraps them into RTP packets for delivery.

**Lifecycle:**
1. `init` — creates a PeerConnection, adds a video track, generates a random SSRC
2. Browser sends SDP offer via `set_remote_description/2` → bridge creates answer, returns it
3. ICE candidates exchanged via `add_ice_candidate/2` + `{:ice_candidate, ...}` notifications
4. Once connection state reaches `:connected`, NAL units are wrapped in RTP and sent
5. Before connection, NAL units are silently dropped (no buffering)

**Key design decisions:**

**Server-side answerer pattern.** The browser creates the SDP offer (it knows its codecs/capabilities), the bridge answers. This is simpler than having the server offer — the browser's `RTCPeerConnection` handles offer creation natively, and the server just needs to accept H.264.

**`notify_pid` for ICE candidates.** When the bridge generates local ICE candidates, it sends `{:ice_candidate, session_id, candidate_json}` to `notify_pid`. In Phase 5, this will be the Phoenix Channel process. For testing, it's the test process.

**RTP sequencing.** Each NAL unit gets its own RTP packet with:
- `payload_type: 96` (dynamic, standard for H.264)
- `sequence_number` — 16-bit wrapping counter, incremented per NAL
- `timestamp` — incremented by 3000 per frame (90kHz clock / 30fps = 3000 ticks)
- `ssrc` — random 32-bit value, unique per session
- `marker: true` — set on every packet (simplified; in production, only the last packet of a frame should be marked)

**NAL units dropped before connection.** No point buffering — the first keyframe after connection establishes is what matters. Old frames would be stale by the time the connection is ready anyway.

**Connection state tracking.** The bridge tracks `connection_state` from ex_webrtc messages. Only sends RTP when `:connected`. This prevents sending into the void during DTLS handshake.

### Client API

| Function | Purpose |
|----------|---------|
| `start_link(attrs)` | Start bridge with `session_id`, optional `notify_pid` |
| `set_remote_description(bridge, sdp_json)` | Accept browser's SDP offer, return `{:ok, answer_json}` |
| `add_ice_candidate(bridge, candidate_json)` | Forward browser's ICE candidate to PeerConnection |
| `get_local_description(bridge)` | Return track info and connection state |

### Message handling

| Message | Source | Action |
|---------|--------|--------|
| `{:nal_units, nals, ts}` | GameSession tick loop | Wrap in RTP, send via PeerConnection |
| `{:ex_webrtc, _, {:connection_state_change, state}}` | PeerConnection | Update `connection_state`, log |
| `{:ex_webrtc, _, {:ice_candidate, candidate}}` | PeerConnection | Forward to `notify_pid` as JSON |
| `{:ex_webrtc, _, {:ice_gathering_state_change, _}}` | PeerConnection | Log |
| `{:ex_webrtc, _, {:ice_connection_state_change, _}}` | PeerConnection | Log |
| `{:ex_webrtc, _, {:signaling_state_change, _}}` | PeerConnection | Log |
| `{:ex_webrtc, _, {:dtls_transport_state_change, _}}` | PeerConnection | Log |
| `{:ex_webrtc, _, :negotiation_needed}` | PeerConnection | Log |
| `{:ex_webrtc, _, {:rtcp, _}}` | PeerConnection | Ignore (future: handle PLI for keyframes) |

---

## What was modified

### `mix.exs`
Added `{:ex_webrtc, "~> 0.9"}`. This brings in transitive deps: `ex_rtp`, `ex_rtcp`, `ex_sdp`, `ex_ice`, `ex_dtls`, `ex_libsrtp`, etc.

---

## Tests

### WebRTC Bridge tests (`test/venanzio/gaming/webrtc_bridge_test.exs`)

All run on macOS — ex_webrtc loopback works without any external dependencies.

| Test | What it verifies |
|------|-----------------|
| starts with :new connection state | `get_local_description` returns `connection_state: :new` and a valid `track_id` |
| accepts offer and returns answer | Full SDP exchange: client creates offer → bridge returns answer → client sets answer. No errors. |
| bridge emits ICE candidates | After SDP exchange, `notify_pid` receives `{:ice_candidate, session_id, json}` messages |
| accepts NAL units without crashing | Sending NALs before connection is established → dropped silently, process stays alive |
| client receives RTP after connection | **Full loopback**: SDP exchange → ICE exchange → wait for connection → send NALs → client receives `{:ex_webrtc, _, {:rtp, _, _, %ExRTP.Packet{}}}` |

**The loopback test** is the most important — it validates the complete data path without a browser:
1. Create two PeerConnections (one inside the bridge, one as "client")
2. Exchange SDP offer/answer
3. Exchange ICE candidates bidirectionally (bridge → test process → client PC, and vice versa)
4. Wait for `:connected` state on client side
5. Send a fake NAL unit to the bridge
6. Assert the client PeerConnection receives the corresponding RTP packet

**ICE exchange helper.** The `exchange_ice_candidates` and `wait_for_connection` helpers recursively process messages from both the client PeerConnection and the bridge's `notify_pid`, forwarding ICE candidates between them until the connection is established or timeout.

---

## Test results

```
$ mix test
22 tests, 0 failures (17 excluded)
```

5 new WebRTC bridge tests (all run on macOS). 17 docker-only tests excluded.

---

## Integration with GameSession (Phase 3 → Phase 4)

The bridge receives NAL units via the same `{:nal_units, nals, timestamp}` message that GameSession's tick loop sends. To wire them together:

```elixir
# Start bridge
{:ok, bridge} = WebRTCBridge.start_link(%{session_id: id, notify_pid: channel_pid})

# Start session with bridge as sink
{:ok, _session} = Gaming.start_session(%{session_id: id, sink_pid: bridge, game: "neverball"})
```

This wiring will be done by the Phoenix Channel in Phase 5.

---

## Files created

| File | Purpose |
|------|---------|
| `lib/venanzio/gaming/webrtc_bridge.ex` | WebRTC PeerConnection owner, RTP sender |
| `test/venanzio/gaming/webrtc_bridge_test.exs` | Loopback tests (SDP, ICE, RTP delivery) |

## Files modified

| File | Change |
|------|--------|
| `mix.exs` | Added `ex_webrtc` dep |
