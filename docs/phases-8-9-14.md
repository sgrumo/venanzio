---

# Venanzio Implementation Plans: Phases 8, 9, and 14

---

## Phase 8: Network Resilience

### Context

**What exists:**
- `Venanzio.Gaming.WebRTCBridge` (GenServer) wraps `ExWebRTC.PeerConnection`, sends RTP packets via `send_nals/2`, and currently has a catch-all handler for RTCP at line 252 of `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/webrtc_bridge.ex` that does nothing: `def handle_info({:ex_webrtc, _pc, {:rtcp, _packets}}, state) do {:noreply, state} end`
- ex_webrtc delivers RTCP as `{:rtcp, [{track_id | nil, ExRTCP.Packet.packet()}]}` messages. The `ExRTCP.Packet.packet()` type includes `ExRTCP.Packet.PayloadFeedback.PLI`, `ExRTCP.Packet.TransportFeedback.NACK`, and `ExRTCP.Packet.ReceiverReport`.
- ex_webrtc already has `:outbound_rtx` enabled by default in its `@default_features`, meaning it handles NACK retransmission internally via `RTPSender.NACKResponder` (a 200-packet ring buffer). The peer connection itself responds to NACKs.
- The `ExRTCP.Packet.ReceptionReport` struct has fields: `fraction_lost`, `total_lost`, `last_sequence_number`, `jitter`, `last_sr`, `delay`.
- The Rust NIF `encode.rs` uses the `openh264` crate (v0.6). The `Encoder` struct does not expose a method to force an IDR frame or change bitrate at runtime through the safe Rust API in `openh264 0.6`. To support these features, the NIF needs to use the raw OpenH264 C API via `unsafe` calls or switch to a crate that supports it.
- `Venanzio.NIF` behaviour defines: `new_encoder/3`, `encode_frame/2`, `capture_frame/3`, `inject_key/3`, `inject_mouse/4`.
- `Venanzio.Gaming.Telemetry` has six events. No RTCP-related events exist.
- `VenanzioWeb.Telemetry` defines metrics for the dashboard console reporter.
- `VenanzioWeb.SessionChannel` handles `handle_info({:ice_candidate, ...})` from the bridge but nothing else from the bridge.
- The browser client (`priv/static/js/app.js`) polls `peerConnection.getStats()` every 1s for display but does not receive server-side network stats.
- `GameSession` struct has no field for current bitrate. The encoder is created once with `@default_bitrate` (3,000,000) and never reconfigured.

**What's missing:**
- PLI handling: forwarding PLI from RTCP to GameSession to force a keyframe
- Adaptive bitrate: monitoring receiver reports, computing loss/RTT, adjusting encoder bitrate
- NIF support for `force_keyframe/1` and `set_bitrate/2`
- Telemetry events for RTCP metrics
- Network stats pushed to browser client
- Config keys for ABR parameters

### Files to Create

#### 1. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/network_monitor.ex`

New module: `Venanzio.Gaming.NetworkMonitor`. A stateless utility module (no process) that computes adaptive bitrate decisions from RTCP receiver report data.

```
@spec compute_target_bitrate(metrics :: map(), config :: map()) :: non_neg_integer()
```

- `metrics` map: `%{fraction_lost: 0..255, jitter: non_neg_integer(), rtt_ms: non_neg_integer(), current_bitrate: non_neg_integer()}`
- `config` map: `%{min_bitrate: non_neg_integer(), max_bitrate: non_neg_integer(), loss_threshold_increase: float(), loss_threshold_decrease: float(), increase_factor: float(), decrease_factor: float()}`
- Algorithm:
  - `loss_pct = fraction_lost / 256.0 * 100.0`
  - If `loss_pct > loss_threshold_decrease` (default 5.0): multiply current bitrate by `decrease_factor` (default 0.7), clamp to `min_bitrate`
  - If `loss_pct < loss_threshold_increase` (default 1.0) AND `rtt_ms < 150`: multiply current bitrate by `increase_factor` (default 1.05), clamp to `max_bitrate`
  - Otherwise: keep current bitrate

```
@spec compute_rtt_ms(last_sr :: non_neg_integer(), delay :: non_neg_integer()) :: non_neg_integer()
```
- RTT from NTP timestamps in Receiver Report: `rtt = now_ntp - last_sr - delay` (all in 1/65536 second units). Convert to milliseconds.
- If `last_sr == 0`, return 0 (no SR received yet).

### Files to Modify

#### 2. `/Users/samuelemedici/Projects/venanzio/native/venanzio_nif/src/encode.rs`

Add two new NIF functions:

**`force_keyframe(resource: ResourceArc<EncoderResource>) -> NifResult<rustler::Atom>`**
- Acquires the encoder mutex lock.
- Uses the raw OpenH264 API via `openh264-sys2` (the `openh264` crate re-exports it) to call `(*encoder_raw).ForceIntraFrame(true)`. The `openh264` crate's `Encoder` struct has a method `raw_api()` that returns a pointer to the underlying `ISVCEncoder`.
- Alternative approach if `raw_api()` is not available in v0.6: store a boolean `force_idr: AtomicBool` on the `EncoderResource`. Check it at the start of `encode_frame`; if true, set the frame type to IDR using `SEncParamExt` before encoding. This is simpler and avoids unsafe.
- Recommended approach: Add an `AtomicBool` field `force_idr` to `EncoderResource`. In `encode_frame`, before calling `encoder.encode()`, check `self.force_idr.swap(false, Ordering::Relaxed)`. If true, use the OpenH264 option API to request IDR for the next frame.
- Returns `:ok`.

**`set_encoder_bitrate(resource: ResourceArc<EncoderResource>, bitrate: u32) -> NifResult<rustler::Atom>`**
- Acquires the encoder mutex lock.
- Uses OpenH264's `SetOption` API with `ENCODER_OPTION_BITRATE` to change the target bitrate at runtime.
- If the safe API does not support this, use `SBitrateInfo` struct and `(*encoder_raw).SetOption(ENCODER_OPTION_BITRATE, &bitrate_info)`.
- Returns `:ok`.

**Changes to `EncoderResource` struct:**
```rust
pub struct EncoderResource {
    encoder: Mutex<Encoder>,
    width: u32,
    height: u32,
    force_idr: AtomicBool,  // NEW
}
```

**Changes to `new_encoder`:**
- Initialize `force_idr: AtomicBool::new(false)`.

**Changes to `encode_frame`:**
- Before encoding, check `resource.force_idr.swap(false, Ordering::Relaxed)`. If `true`, configure the encoder to produce an IDR frame for this call.

**Changes to `Cargo.toml`:**
- Add `openh264-sys2` dependency if needed for raw API access.
- Add `use std::sync::atomic::{AtomicBool, Ordering};` import.

#### 3. `/Users/samuelemedici/Projects/venanzio/native/venanzio_nif/src/lib.rs`

No changes needed -- Rustler auto-discovers `#[rustler::nif]` functions.

#### 4. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/nif.ex`

Add two new callbacks to the `Venanzio.NIF` behaviour:

```elixir
@callback force_keyframe(encoder()) :: :ok | {:error, term()}

@callback set_encoder_bitrate(encoder(), bitrate :: pos_integer()) :: :ok | {:error, term()}
```

#### 5. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/nif/stub.ex`

Add stub implementations:

```elixir
@impl true
@spec force_keyframe(reference()) :: :ok
def force_keyframe(encoder) do
  Logger.debug("NIF.Stub.force_keyframe encoder=#{inspect(encoder)}")
  :ok
end

@impl true
@spec set_encoder_bitrate(reference(), pos_integer()) :: :ok
def set_encoder_bitrate(encoder, bitrate) do
  Logger.debug("NIF.Stub.set_encoder_bitrate encoder=#{inspect(encoder)} bitrate=#{bitrate}")
  :ok
end
```

#### 6. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/webrtc_bridge.ex`

**Struct changes** -- add new fields:
```elixir
defstruct [
  # ... existing fields ...
  :game_session_pid,      # pid of the GameSession (for force_keyframe request)
  :current_bitrate,       # current target bitrate in bps
  :last_rr_time,          # monotonic ms of last receiver report processing
  :abr_timer_ref          # reference to the periodic ABR check timer
]
```

Update `@type t` to include:
```elixir
game_session_pid: pid() | nil,
current_bitrate: non_neg_integer(),
last_rr_time: integer() | nil,
abr_timer_ref: reference() | nil
```

**Init changes:**
- Accept `:game_session_pid` from attrs (set by SessionChannel after GameSession is started).
- Initialize `current_bitrate` to `Application.get_env(:venanzio, :default_bitrate, 3_000_000)`.
- Schedule the first ABR timer: `Process.send_after(self(), :abr_check, abr_interval_ms)`.

**New client API function:**
```elixir
@spec set_game_session_pid(pid(), pid()) :: :ok
def set_game_session_pid(bridge, game_session_pid) do
  GenServer.cast(bridge, {:set_game_session_pid, game_session_pid})
end
```

**Replace the catch-all RTCP handler** (line 252) with pattern-matched handlers:

```elixir
def handle_info({:ex_webrtc, _pc, {:rtcp, packets}}, state) do
  state = Enum.reduce(packets, state, &process_rtcp_packet/2)
  {:noreply, state}
end
```

**New private function `process_rtcp_packet/2`:**

Match on packet types:

a) **PLI** -- `{_track_id, %ExRTCP.Packet.PayloadFeedback.PLI{}}`:
  - Emit telemetry: `Telemetry.rtcp_pli(state.session_id)`
  - Send `GenServer.cast(state.game_session_pid, :force_keyframe)` if `game_session_pid` is not nil
  - Log at debug level

b) **NACK** -- `{_track_id, %ExRTCP.Packet.TransportFeedback.NACK{} = nack}`:
  - ex_webrtc already handles retransmission internally via `:outbound_rtx`. We only need telemetry.
  - Count lost sequence numbers: `length(ExRTCP.Packet.TransportFeedback.NACK.to_sequence_numbers(nack))`
  - Emit telemetry: `Telemetry.rtcp_nack(state.session_id, nacked_count)`

c) **ReceiverReport** -- `{_track_id, %ExRTCP.Packet.ReceiverReport{reports: reports}}`:
  - For each `%ExRTCP.Packet.ReceptionReport{}` in `reports`:
    - Extract `fraction_lost`, `jitter`, `last_sr`, `delay`
    - Compute RTT: `NetworkMonitor.compute_rtt_ms(last_sr, delay)`
    - Store latest metrics in state (add field `:last_rr_metrics` to struct)
    - Emit telemetry: `Telemetry.rtcp_receiver_report(state.session_id, %{fraction_lost: ..., jitter: ..., rtt_ms: ..., total_lost: ...})`

d) **Catch-all** -- `{_track_id, _other}`:
  - Ignore.

**New `handle_info(:abr_check, state)` handler:**
- Reads `state.last_rr_metrics`. If nil, reschedule and return.
- Call `NetworkMonitor.compute_target_bitrate(metrics, abr_config)` where `abr_config` is built from Application config.
- If target differs from `state.current_bitrate`:
  - Send `GenServer.cast(state.game_session_pid, {:set_bitrate, new_bitrate})` if pid is not nil
  - Emit `Telemetry.bitrate_change(state.session_id, state.current_bitrate, new_bitrate)`
  - Update `state.current_bitrate`
- Push network stats to channel: `send(state.notify_pid, {:network_stats, state.session_id, stats_map})`
- Reschedule: `Process.send_after(self(), :abr_check, abr_interval_ms)`

**New `handle_cast({:set_game_session_pid, pid}, state)` handler:**
- `{:noreply, %{state | game_session_pid: pid}}`

#### 7. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/game_session.ex`

**Struct changes** -- add:
```elixir
:current_bitrate  # current encoder bitrate (for telemetry/state inspection)
```

**Init changes:**
- Set `current_bitrate: @default_bitrate` in the struct initialization.

**New `handle_cast(:force_keyframe, state)` handler:**
```elixir
def handle_cast(:force_keyframe, state) do
  Logger.debug("GameSession session=#{state.session_id} force_keyframe requested")
  if state.encoder do
    NIF.impl().force_keyframe(state.encoder)
  end
  {:noreply, state}
end
```

**New `handle_cast({:set_bitrate, bitrate}, state)` handler:**
```elixir
def handle_cast({:set_bitrate, bitrate}, state) do
  Logger.info("GameSession session=#{state.session_id} bitrate change #{state.current_bitrate} -> #{bitrate}")
  if state.encoder do
    NIF.impl().set_encoder_bitrate(state.encoder, bitrate)
  end
  {:noreply, %{state | current_bitrate: bitrate}}
end
```

#### 8. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/telemetry.ex`

Add new telemetry functions:

```elixir
@spec rtcp_pli(String.t()) :: :ok
def rtcp_pli(session_id) do
  :telemetry.execute([:venanzio, :rtcp, :pli], %{}, %{session_id: session_id})
end

@spec rtcp_nack(String.t(), non_neg_integer()) :: :ok
def rtcp_nack(session_id, nacked_count) do
  :telemetry.execute([:venanzio, :rtcp, :nack], %{nacked_count: nacked_count}, %{session_id: session_id})
end

@spec rtcp_receiver_report(String.t(), map()) :: :ok
def rtcp_receiver_report(session_id, metrics) do
  :telemetry.execute([:venanzio, :rtcp, :receiver_report], metrics, %{session_id: session_id})
end

@spec bitrate_change(String.t(), non_neg_integer(), non_neg_integer()) :: :ok
def bitrate_change(session_id, old_bitrate, new_bitrate) do
  :telemetry.execute(
    [:venanzio, :rtcp, :bitrate_change],
    %{old_bitrate: old_bitrate, new_bitrate: new_bitrate},
    %{session_id: session_id}
  )
end
```

#### 9. `/Users/samuelemedici/Projects/venanzio/lib/venanzio_web/telemetry.ex`

Add RTCP metrics to `metrics/0`:

```elixir
counter("venanzio.rtcp.pli.count",
  event_name: [:venanzio, :rtcp, :pli],
  measurement: fn _m -> 1 end,
  description: "Number of PLI requests received"
),
sum("venanzio.rtcp.nack.nacked_count",
  description: "Total NACKed packet count"
),
summary("venanzio.rtcp.receiver_report.fraction_lost",
  description: "Fraction lost from receiver reports (0-255)"
),
summary("venanzio.rtcp.receiver_report.rtt_ms",
  description: "Round-trip time in milliseconds from receiver reports"
),
counter("venanzio.rtcp.bitrate_change.count",
  event_name: [:venanzio, :rtcp, :bitrate_change],
  measurement: fn _m -> 1 end,
  description: "Number of adaptive bitrate changes"
)
```

#### 10. `/Users/samuelemedici/Projects/venanzio/lib/venanzio_web/channels/session_channel.ex`

**Add handler for network stats pushed from WebRTCBridge:**

```elixir
def handle_info({:network_stats, _session_id, stats}, socket) do
  push(socket, "network_stats", stats)
  {:noreply, socket}
end
```

**Update `ensure_session_started/1`** to call `WebRTCBridge.set_game_session_pid/2` after the GameSession is started (or after set_sink_pid on conflict). The bridge needs to know the GameSession pid to forward PLI/bitrate commands.

In the `{:ok, _pid}` branch of `Gaming.start_session`:
```elixir
case GameSession.lookup(session_id) do
  {:ok, game_pid} -> WebRTCBridge.set_game_session_pid(bridge, game_pid)
  _ -> :ok
end
```

In the `{:error, :conflict}` branch, after `set_sink_pid`:
```elixir
case GameSession.lookup(session_id) do
  {:ok, game_pid} -> WebRTCBridge.set_game_session_pid(bridge, game_pid)
  _ -> :ok
end
```

#### 11. `/Users/samuelemedici/Projects/venanzio/priv/static/js/app.js`

**Add listener for `network_stats` channel push:**

Inside the `start()` function, after `channel.on("ice_candidate", ...)`:

```javascript
channel.on("network_stats", (stats) => {
  log("network_stats", stats);
  const el = document.getElementById("network-stats");
  if (el) {
    el.textContent =
      `Loss: ${(stats.fraction_lost / 256 * 100).toFixed(1)}% | ` +
      `RTT: ${stats.rtt_ms}ms | ` +
      `Jitter: ${stats.jitter} | ` +
      `Bitrate: ${(stats.current_bitrate / 1000).toFixed(0)} kbps`;
  }
});
```

#### 12. `/Users/samuelemedici/Projects/venanzio/priv/static/index.html`

Add a `<div id="network-stats"></div>` below the existing `#stats` div, styled similarly with monospace font.

#### 13. `/Users/samuelemedici/Projects/venanzio/config/config.exs`

Add new config keys:

```elixir
config :venanzio,
  # ... existing keys ...
  default_bitrate: 3_000_000,
  min_bitrate: 500_000,
  max_bitrate: 5_000_000,
  abr_interval_ms: 2_000,
  abr_loss_threshold_increase: 1.0,
  abr_loss_threshold_decrease: 5.0,
  abr_increase_factor: 1.05,
  abr_decrease_factor: 0.7
```

#### 14. `/Users/samuelemedici/Projects/venanzio/config/test.exs`

Add test overrides:

```elixir
config :venanzio,
  # ... existing keys ...
  abr_interval_ms: 100,
  min_bitrate: 100_000,
  max_bitrate: 5_000_000
```

### Tests to Write

#### `/Users/samuelemedici/Projects/venanzio/test/venanzio/gaming/network_monitor_test.exs`

- `test "decreases bitrate when loss exceeds threshold"` -- pass `fraction_lost: 20` (7.8% loss), assert result < current bitrate
- `test "increases bitrate when loss is below threshold and RTT is low"` -- pass `fraction_lost: 1`, `rtt_ms: 50`, assert result > current bitrate
- `test "holds bitrate steady in moderate conditions"` -- pass `fraction_lost: 5`, assert result == current bitrate
- `test "clamps to min_bitrate"` -- pass very high loss, very low current bitrate
- `test "clamps to max_bitrate"` -- pass zero loss, bitrate near max
- `test "compute_rtt_ms returns 0 when last_sr is 0"`
- `test "compute_rtt_ms computes correct RTT from NTP fractions"`

#### `/Users/samuelemedici/Projects/venanzio/test/venanzio/gaming/webrtc_bridge_test.exs`

Add to existing test file:

- `describe "RTCP PLI handling"`:
  - `test "forwards PLI to game session as force_keyframe cast"` -- start bridge with a mock game_session_pid (self()), inject a PLI RTCP message, assert_receive `:force_keyframe` cast
  - `test "emits rtcp_pli telemetry event"` -- attach telemetry handler, verify event fires

- `describe "RTCP ReceiverReport handling"`:
  - `test "computes and stores RR metrics"` -- inject ReceiverReport, then trigger abr_check, verify bitrate change message sent

- `describe "adaptive bitrate"`:
  - `test "decreases bitrate on high loss"` -- set last_rr_metrics with high fraction_lost, trigger :abr_check, assert `{:set_bitrate, lower}` cast received
  - `test "pushes network_stats to notify_pid"` -- trigger :abr_check, assert_receive `{:network_stats, _, _}`

#### `/Users/samuelemedici/Projects/venanzio/test/venanzio/gaming/game_session_test.exs`

Add (does not require `@describetag :docker` since using stub NIF):

- `test "force_keyframe cast does not crash"` -- start GameSession with stub NIF, cast `:force_keyframe`, verify process still alive
- `test "set_bitrate cast updates current_bitrate"` -- cast `{:set_bitrate, 1_500_000}`, call `get_state`, assert `current_bitrate == 1_500_000`

### Verification Steps

1. `mix compile --warnings-as-errors` -- verify all new modules compile cleanly
2. `mix credo --strict` -- verify `@spec` on all public functions, no style violations
3. `mix test test/venanzio/gaming/network_monitor_test.exs` -- unit test the ABR algorithm
4. `mix test test/venanzio/gaming/webrtc_bridge_test.exs` -- verify RTCP handling
5. `mix test test/venanzio/gaming/game_session_test.exs` -- verify force_keyframe/set_bitrate
6. `mix dialyzer` -- verify type specs
7. Manual integration test in Docker: start a session with `neverball`, open browser DevTools Network tab, verify `network_stats` pushes appear on the channel. Simulate loss by throttling with `tc` inside the container. Observe bitrate decreasing in logs.

### Implementation Order

1. Rust NIF changes (`encode.rs` + `Cargo.toml`) -- `force_keyframe`, `set_encoder_bitrate`
2. `Venanzio.NIF` behaviour + `Venanzio.NIF.Stub` -- add callbacks and stubs
3. `Venanzio.Gaming.NetworkMonitor` -- pure function module, easy to test
4. `Venanzio.Gaming.Telemetry` -- add new event functions
5. `VenanzioWeb.Telemetry` -- add metric definitions
6. `Venanzio.Gaming.GameSession` -- add `:force_keyframe` and `:set_bitrate` casts, `current_bitrate` field
7. `Venanzio.Gaming.WebRTCBridge` -- RTCP handlers, ABR timer, new struct fields
8. `VenanzioWeb.SessionChannel` -- network_stats handler, `set_game_session_pid` wiring
9. Config files
10. Browser client changes
11. Tests

---

## Phase 9: Audio Streaming

### Context

**What exists:**
- Video-only streaming pipeline: GameSession captures frames, encodes H.264, sends NAL units to WebRTCBridge, which packetizes and sends via RTP.
- WebRTCBridge creates one video track via `MediaStreamTrack.new(:video)` and adds it to the PeerConnection.
- The browser client's `RTCPeerConnection.ontrack` handler assigns video to `<video>` element. It already handles `event.streams[0]` which would contain both audio and video tracks if present.
- Xvfb provides display but no audio. Games need a PulseAudio sink.
- The Dockerfile installs no audio packages (no PulseAudio, no ALSA).
- The Rust NIF (`native/venanzio_nif/`) has `capture.rs`, `encode.rs`, `input.rs`. No audio modules exist.
- The `openh264` crate is for video only. Opus encoding requires a separate library.
- `ex_webrtc` supports audio tracks -- the `PeerConnection.Configuration` has `@default_audio_codecs` which includes Opus by default.
- The GameSession init sequence is: `:start_xvfb -> :start_game -> :start_pipeline`. Audio would need to be added alongside.
- `DisplayManager` manages display numbers. Audio sinks would need similar per-session isolation.

**What's missing:**
- PulseAudio installation and per-session configuration
- Audio capture mechanism (PulseAudio `module-pipe-sink` or `parec`)
- Opus encoding (Rust NIF or Elixir library)
- Audio track in WebRTCBridge
- Audio RTP packetization and sending
- Audio capture loop (alongside video tick loop)
- Docker setup for PulseAudio

### Design Decisions

**Audio capture approach:** Use PulseAudio's `module-pipe-sink` to write raw PCM to a named pipe per session. An Elixir Port reads from the pipe. This avoids complex PulseAudio client libraries in Rust and keeps the architecture consistent with how Xvfb output is consumed.

**Alternative considered:** A Rust NIF using `libpulse` bindings. This is more complex, requires another C library dependency, and ties audio capture to the NIF. The pipe approach is simpler and debuggable.

**Opus encoding approach:** Use the `opus` Rust crate via a new NIF function. Opus encoding is CPU-intensive enough to warrant running on a dirty scheduler, and the Rust ecosystem has mature Opus bindings. This is consistent with H.264 encoding via Rust NIF.

**Audio track approach:** Add a second `MediaStreamTrack.new(:audio)` to the PeerConnection in WebRTCBridge. ex_webrtc natively supports Opus (48kHz, payload type 111 by default).

### Files to Create

#### 1. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/audio_capture.ex`

New module: `Venanzio.Gaming.AudioCapture` -- a GenServer that captures audio from a PulseAudio pipe sink and forwards PCM frames.

**Struct:**
```elixir
defstruct [
  :session_id,
  :sink_pid,        # pid to receive {:audio_pcm, pcm_data, timestamp}
  :pulse_port,      # Port running PulseAudio daemon
  :parec_port,      # Port running parec (PulseAudio recording client)
  :pipe_path,       # path to named pipe for audio data
  :display,         # X11 display number (used for unique naming)
  :sample_rate,     # 48000
  :channels,        # 2 (stereo)
  :frame_size,      # 960 samples = 20ms at 48kHz
  :buffer           # accumulated PCM bytes
]
```

**Client API:**
```elixir
@spec start_link(map()) :: GenServer.on_start()
def start_link(attrs)
# attrs: %{session_id, display, sink_pid}

@spec stop(pid()) :: :ok
def stop(pid)
```

**Init sequence (`init/1`):**
1. Create pipe path: `/tmp/venanzio_audio_#{display}`
2. Create named pipe: `System.cmd("mkfifo", [pipe_path])`
3. Start PulseAudio in the `handle_continue(:start_pulse, state)`:
   - `pulseaudio --daemonize=no --exit-idle-time=-1 --load="module-pipe-sink file=#{pipe_path} sink_name=venanzio_#{display} format=s16le rate=48000 channels=2"`
   - Set `PULSE_SERVER` env var for this session
4. Start `parec` (PulseAudio recording client) in `handle_continue(:start_parec, state)`:
   - Alternative approach: open the named pipe directly as a Port: `Port.open({:spawn_executable, "/usr/bin/cat"}, [:binary, args: [pipe_path]])`
   - The pipe sink writes raw PCM to the file. `cat` reads it and sends to the Elixir port.
5. Set `PULSE_SINK=venanzio_#{display}` in the game's environment.

**Audio frame handling (`handle_info({port, {:data, data}}, state)`):**
- Append `data` to `state.buffer`
- Frame size in bytes = `frame_size * channels * 2` (16-bit samples) = 960 * 2 * 2 = 3840 bytes per 20ms
- While buffer has >= 3840 bytes, extract a frame, send `{:audio_pcm, frame, timestamp}` to `sink_pid`
- This gives 50 audio frames per second (20ms each)

**Terminate:** Kill PulseAudio port, remove pipe file.

#### 2. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/opus_payloader.ex`

New module: `Venanzio.Gaming.OpusPayloader` -- stateless Opus RTP packetizer.

Opus packets are typically small enough to fit in a single RTP packet. No fragmentation needed (unlike H.264 FU-A).

```elixir
@spec packetize(binary()) :: [binary()]
def packetize(opus_frame) do
  [opus_frame]  # Single packet per frame; Opus self-delimiting
end
```

This is trivial but exists for symmetry with `H264Payloader` and future extensibility.

### Files to Modify

#### 3. `/Users/samuelemedici/Projects/venanzio/native/venanzio_nif/Cargo.toml`

Add Opus dependency:
```toml
[dependencies]
rustler = "0.36"
x11 = { version = "2", features = ["xlib", "xtest"] }
openh264 = "0.6"
opus = "0.3"  # Rust bindings for libopus
```

#### 4. `/Users/samuelemedici/Projects/venanzio/native/venanzio_nif/src/lib.rs`

Add new module:
```rust
mod audio;
```

#### 5. Create `/Users/samuelemedici/Projects/venanzio/native/venanzio_nif/src/audio.rs`

New Rust source file with Opus encoding NIF functions:

**`OpusEncoderResource` struct:**
```rust
pub struct OpusEncoderResource {
    encoder: Mutex<opus::Encoder>,
}
```

**`new_opus_encoder(sample_rate: u32, channels: u32) -> NifResult<(Atom, ResourceArc<OpusEncoderResource>)>`**
- Creates Opus encoder with `opus::Encoder::new(sample_rate, channels as opus::Channels, opus::Application::LowDelay)`
- `Application::LowDelay` is critical for gaming (vs `Audio` or `Voip`)
- Set bitrate to 128kbps: `encoder.set_bitrate(opus::Bitrate::Bits(128000))`

**`encode_audio(resource: ResourceArc<OpusEncoderResource>, pcm: Vec<i16>, frame_size: usize) -> NifResult<(Atom, Vec<u8>)>`**
- `#[rustler::nif(schedule = "DirtyCpu")]`
- Lock encoder mutex
- Call `encoder.encode(&pcm, frame_size)` -> returns `Vec<u8>` (Opus compressed frame)
- Return `(ok(), opus_bytes)`

#### 6. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/nif.ex`

Add new callbacks:

```elixir
@type opus_encoder :: reference()

@callback new_opus_encoder(sample_rate :: pos_integer(), channels :: pos_integer()) ::
            {:ok, opus_encoder()} | {:error, term()}

@callback encode_audio(opus_encoder(), pcm_data :: binary()) ::
            {:ok, binary()} | {:error, term()}
```

#### 7. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/nif/stub.ex`

Add stubs:

```elixir
@impl true
@spec new_opus_encoder(pos_integer(), pos_integer()) :: {:ok, reference()}
def new_opus_encoder(sample_rate, channels) do
  Logger.debug("NIF.Stub.new_opus_encoder rate=#{sample_rate} channels=#{channels}")
  {:ok, make_ref()}
end

@impl true
@spec encode_audio(reference(), binary()) :: {:ok, binary()}
def encode_audio(encoder, pcm_data) do
  Logger.debug("NIF.Stub.encode_audio encoder=#{inspect(encoder)} input=#{byte_size(pcm_data)} bytes")
  {:ok, <<0xFC, 0xFF, 0xFE>>}  # Fake Opus silence frame
end
```

#### 8. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/webrtc_bridge.ex`

**Struct changes** -- add:
```elixir
:audio_track,        # MediaStreamTrack for audio
:audio_sender_id,    # sender ID for audio track
:audio_seq_num,      # RTP sequence number for audio
:audio_timestamp,    # RTP timestamp for audio
:audio_ssrc          # SSRC for audio track
```

**Init changes:**
- After adding video track, add audio track:
  ```elixir
  audio_track = MediaStreamTrack.new(:audio)
  {:ok, audio_sender} = PeerConnection.add_track(pc, audio_track)
  ```
- Initialize `audio_seq_num: 0`, `audio_timestamp: 0`, `audio_ssrc: :rand.uniform(0xFFFFFFFF)`
- After SDP exchange, select Opus codec for audio sender (similar to `select_h264_codec` but for Opus).

**New handler for audio data:**
```elixir
def handle_info({:opus_frame, opus_data, _timestamp}, state) do
  if state.connection_state in [:connected, :completed] do
    state = send_audio(opus_data, state)
    {:noreply, state}
  else
    {:noreply, state}
  end
end
```

**New private function `send_audio/2`:**
```elixir
defp send_audio(opus_data, state) do
  @audio_clock_rate 48_000
  @audio_frame_duration_samples 960  # 20ms at 48kHz

  packet = ExRTP.Packet.new(opus_data,
    payload_type: 111,  # standard Opus PT
    sequence_number: state.audio_seq_num,
    timestamp: state.audio_timestamp,
    ssrc: state.audio_ssrc,
    marker: false
  )

  PeerConnection.send_rtp(state.pc, state.audio_track.id, packet)

  %{state |
    audio_seq_num: rem(state.audio_seq_num + 1, 0x10000),
    audio_timestamp: state.audio_timestamp + @audio_frame_duration_samples
  }
end
```

**Update `set_remote_description` handler:**
- After SDP answer creation, select Opus codec: `select_opus_codec(state.pc, state.audio_sender_id, state.session_id)`

**New private function `select_opus_codec/3`:**
```elixir
defp select_opus_codec(pc, sender_id, session_id) do
  transceivers = PeerConnection.get_transceivers(pc)
  opus = transceivers
    |> Enum.flat_map(& &1.codecs)
    |> Enum.find(fn codec -> String.contains?(codec.mime_type, "opus") end)

  case opus do
    nil -> Logger.warning("WebRTCBridge session=#{session_id} no Opus codec available")
    codec ->
      Logger.info("WebRTCBridge session=#{session_id} selected audio codec: #{codec.mime_type}")
      PeerConnection.set_sender_codec(pc, sender_id, codec)
  end
end
```

#### 9. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/game_session.ex`

**Struct changes** -- add:
```elixir
:audio_capture_pid,  # pid of AudioCapture GenServer
:opus_encoder        # Opus encoder resource reference
```

**Init changes to `handle_continue(:start_pipeline, state)`:**
- After creating the video encoder, create the Opus encoder:
  ```elixir
  {:ok, opus_encoder} = nif.new_opus_encoder(48_000, 2)
  ```
- Start AudioCapture:
  ```elixir
  {:ok, audio_capture} = AudioCapture.start_link(%{
    session_id: state.session_id,
    display: state.display,
    sink_pid: self()
  })
  ```
- Store `opus_encoder` and `audio_capture_pid` in state.

**New handler for PCM audio from AudioCapture:**
```elixir
def handle_info({:audio_pcm, pcm_data, _timestamp}, %{status: :running} = state) do
  nif = NIF.impl()
  case nif.encode_audio(state.opus_encoder, pcm_data) do
    {:ok, opus_frame} ->
      if state.sink_pid do
        send(state.sink_pid, {:opus_frame, opus_frame, System.monotonic_time(:millisecond)})
      end
    {:error, reason} ->
      Logger.warning("GameSession session=#{state.session_id} audio encode failed: #{inspect(reason)}")
  end
  {:noreply, state}
end
```

**Update `handle_continue(:start_game, state)`:**
- Set `PULSE_SINK=venanzio_#{state.display}` in the game port environment alongside `DISPLAY`.

**Update `terminate/2`:**
- Stop AudioCapture if alive: `if state.audio_capture_pid && Process.alive?(state.audio_capture_pid), do: AudioCapture.stop(state.audio_capture_pid)`

#### 10. `/Users/samuelemedici/Projects/venanzio/Dockerfile`

Add PulseAudio and Opus dependencies:
```dockerfile
RUN apt-get update && apt-get install -y \
    # ... existing packages ...
    # Audio
    pulseaudio \
    libopus-dev \
    libpulse-dev \
    && rm -rf /var/lib/apt/lists/*
```

#### 11. `/Users/samuelemedici/Projects/venanzio/priv/static/index.html`

Change the `<video>` element to remove `muted`:
```html
<video id="video" autoplay playsinline></video>
```

Actually, `autoplay` requires `muted` in most browsers. Better approach: keep `muted` but add an "Unmute" button:
```html
<button id="unmute-btn" style="display:none;">Unmute</button>
```

#### 12. `/Users/samuelemedici/Projects/venanzio/priv/static/js/app.js`

**Update `createPeerConnection()`:**
- Add audio transceiver: `pc.addTransceiver("audio", { direction: "recvonly" });`
- In `ontrack`, handle audio track:
  ```javascript
  if (event.track.kind === "audio") {
    log("audio track received");
    // Audio is automatically played through the same MediaStream
  }
  ```
  Actually, the existing `event.streams[0]` handling already bundles both tracks. But we need to ensure the MediaStream on the video element has both. Add explicit handling:
  ```javascript
  pc.ontrack = (event) => {
    log("ontrack", event.track.kind);
    if (!video.srcObject) {
      video.srcObject = new MediaStream();
    }
    video.srcObject.addTrack(event.track);
  };
  ```

**Add unmute button handler:**
```javascript
const unmuteBtn = document.getElementById("unmute-btn");
unmuteBtn.addEventListener("click", () => {
  video.muted = false;
  unmuteBtn.style.display = "none";
});
```
Show the unmute button when connection is established.

#### 13. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/telemetry.ex`

Add:
```elixir
@spec audio_encode(String.t(), non_neg_integer()) :: :ok
def audio_encode(session_id, duration) do
  :telemetry.execute([:venanzio, :audio, :encode], %{duration: duration}, %{session_id: session_id})
end
```

### Tests to Write

#### `/Users/samuelemedici/Projects/venanzio/test/venanzio/gaming/audio_capture_test.exs`

- `test "start_link and stop without crash"` (requires Docker/PulseAudio -- `@tag :docker`)
- `test "delivers PCM frames to sink_pid"` (`@tag :docker`) -- start AudioCapture, assert_receive `{:audio_pcm, _, _}` within 1 second

#### `/Users/samuelemedici/Projects/venanzio/test/venanzio/gaming/opus_payloader_test.exs`

- `test "packetize returns single-element list"` -- trivial but verifies the API

#### Updates to existing test files:

**`webrtc_bridge_test.exs`:**
- `test "adds audio track to PeerConnection"` -- verify `get_local_description` returns info about audio track
- `test "accepts opus_frame messages without crash"` -- send `{:opus_frame, <<...>>, timestamp}`, verify alive

**`game_session_test.exs`:**
- No new tests needed beyond the Docker-tagged integration tests (audio requires PulseAudio)

### Verification Steps

1. `mix compile --warnings-as-errors`
2. Build Docker image: `docker build -t venanzio .` -- verify PulseAudio and libopus install
3. `mix test` -- non-Docker tests pass
4. Inside Docker: `mix test --include docker` -- verify audio capture + encode pipeline
5. Manual test: start session with `neverball`, open browser, verify audio plays (after clicking unmute)
6. Check browser DevTools: verify audio track appears in `RTCPeerConnection.getReceivers()`

### Implementation Order

1. Dockerfile updates (PulseAudio + libopus)
2. Rust NIF: `audio.rs` + `Cargo.toml` + `lib.rs`
3. `Venanzio.NIF` behaviour + stubs
4. `Venanzio.Gaming.AudioCapture` module
5. `Venanzio.Gaming.OpusPayloader` module
6. `Venanzio.Gaming.WebRTCBridge` -- add audio track + opus sending
7. `Venanzio.Gaming.GameSession` -- audio capture integration
8. Telemetry additions
9. Browser client updates
10. Tests

---

## Phase 14: CI/CD & Deployment

### Context

**What exists:**
- `Makefile` with targets: `up`, `down`, `setup`, `dev-api`, `dev-docker`, `stop-api`, `test`, `fmt`, `lint`, `dialyzer`, `check`
- `mix.exs` has a `precommit` alias: `compile --warnings-as-errors`, `deps.unlock --unused`, `format --check-formatted`, `credo --strict`, `test`
- `Dockerfile` is a single-stage development image based on `elixir:1.19-slim` that compiles everything including Rust NIFs
- `docker-compose.yml` has `app`, `postgres`, `coturn` services -- development oriented
- `config/runtime.exs` already handles `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_SERVER`, `PHX_HOST`, `PORT`, `LOG_LEVEL` env vars
- `config/prod.exs` configures `force_ssl` with exclusions for localhost
- `/health` endpoint exists (via `VenanzioWeb.Health.Router`)
- No `.github/` directory -- no CI pipeline exists
- No `mix release` configuration -- the app runs via `mix phx.server`
- `dialyzer` PLT is cached in `priv/plts/`
- The app requires Xvfb, openbox, xdotool, PulseAudio (after Phase 9), Rust toolchain, X11 dev headers, libx264-dev, libssl-dev, libsrtp2-dev, libopus-dev

**What's missing:**
- GitHub Actions CI workflow
- Multi-stage production Dockerfile
- `mix release` configuration
- Production docker-compose profile
- Deploy Makefile targets
- Runtime config for production release

### Files to Create

#### 1. `/Users/samuelemedici/Projects/venanzio/.github/workflows/ci.yml`

```yaml
name: CI

on:
  push:
    branches: [main]
  pull_request:
    branches: [main]

env:
  MIX_ENV: test
  ELIXIR_VERSION: "1.19"
  OTP_VERSION: "27"
  RUST_VERSION: "stable"

jobs:
  compile:
    name: Compile
    runs-on: ubuntu-latest
    services:
      postgres:
        image: postgres:16
        env:
          POSTGRES_USER: postgres
          POSTGRES_PASSWORD: postgres
          POSTGRES_DB: venanzio_test
        ports:
          - 5432:5432
        options: >-
          --health-cmd pg_isready
          --health-interval 10s
          --health-timeout 5s
          --health-retries 5
    steps:
      - uses: actions/checkout@v4

      - name: Install system dependencies
        run: |
          sudo apt-get update
          sudo apt-get install -y \
            xvfb x11-utils x11-apps xdotool xterm openbox \
            libx11-dev libxtst-dev libxext-dev \
            libx264-dev libssl-dev libsrtp2-dev libopus-dev \
            build-essential pkg-config

      - name: Set up Elixir
        uses: erlef/setup-beam@v1
        with:
          elixir-version: ${{ env.ELIXIR_VERSION }}
          otp-version: ${{ env.OTP_VERSION }}

      - name: Set up Rust
        uses: dtolnay/rust-toolchain@stable

      - name: Cache Elixir deps
        uses: actions/cache@v4
        with:
          path: |
            deps
            _build
          key: mix-${{ runner.os }}-${{ hashFiles('mix.lock') }}-${{ env.ELIXIR_VERSION }}
          restore-keys: mix-${{ runner.os }}-

      - name: Cache Rust deps
        uses: actions/cache@v4
        with:
          path: |
            native/venanzio_nif/target
            ~/.cargo/registry
          key: cargo-${{ runner.os }}-${{ hashFiles('native/venanzio_nif/Cargo.lock') }}
          restore-keys: cargo-${{ runner.os }}-

      - name: Install dependencies
        run: mix deps.get

      - name: Compile with warnings as errors
        env:
          COMPILE_NIF: "true"
        run: mix compile --warnings-as-errors

      - name: Check formatting
        run: mix format --check-formatted

      - name: Credo strict
        run: mix credo --strict

      - name: Run tests
        env:
          DATABASE_URL: ecto://postgres:postgres@localhost/venanzio_test
        run: mix test

      - name: Cache Dialyzer PLT
        uses: actions/cache@v4
        with:
          path: priv/plts
          key: dialyzer-${{ runner.os }}-${{ env.ELIXIR_VERSION }}-${{ env.OTP_VERSION }}-${{ hashFiles('mix.lock') }}
          restore-keys: dialyzer-${{ runner.os }}-${{ env.ELIXIR_VERSION }}-${{ env.OTP_VERSION }}-

      - name: Dialyzer
        run: mix dialyzer

  docker:
    name: Docker Build
    runs-on: ubuntu-latest
    needs: compile
    steps:
      - uses: actions/checkout@v4

      - name: Set up Docker Buildx
        uses: docker/setup-buildx-action@v3

      - name: Build production image
        uses: docker/build-push-action@v6
        with:
          context: .
          file: Dockerfile.prod
          push: false
          tags: venanzio:${{ github.sha }}
          cache-from: type=gha
          cache-to: type=gha,mode=max
```

#### 2. `/Users/samuelemedici/Projects/venanzio/Dockerfile.prod`

Multi-stage production Dockerfile:

```dockerfile
# ============================================================
# Stage 1: Build (Elixir compile + Rust NIF compile + release)
# ============================================================
FROM elixir:1.19-slim AS build

RUN apt-get update && apt-get install -y \
    curl build-essential pkg-config git \
    libx11-dev libxtst-dev libxext-dev \
    libx264-dev libssl-dev libsrtp2-dev libopus-dev \
    && rm -rf /var/lib/apt/lists/*

# Install Rust
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
ENV PATH="/root/.cargo/bin:${PATH}"

# Install hex + rebar
RUN mix local.hex --force && mix local.rebar --force

WORKDIR /app

ENV MIX_ENV=prod
ENV COMPILE_NIF=true

# Cache deps
COPY mix.exs mix.lock ./
COPY config/config.exs config/prod.exs config/runtime.exs config/
RUN mix deps.get --only prod && mix deps.compile

# Cache Rust deps
COPY native/ native/
RUN cd native/venanzio_nif && cargo build --release

# Compile application
COPY lib/ lib/
COPY priv/ priv/
RUN mix compile

# Build release
RUN mix release

# ============================================================
# Stage 2: Runtime (minimal image with Xvfb + audio + game deps)
# ============================================================
FROM debian:bookworm-slim AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends \
    # Runtime libraries for BEAM + NIFs
    libstdc++6 libssl3 libncurses6 locales \
    # X11 and Xvfb
    xvfb x11-utils xdotool openbox \
    # Audio
    pulseaudio libopus0 \
    # SRTP for ex_webrtc
    libsrtp2-1 \
    # X11 runtime libs (for NIF)
    libx11-6 libxtst6 libxext6 \
    # Games
    neverball xterm \
    && rm -rf /var/lib/apt/lists/* \
    && localedef -i en_US -c -f UTF-8 -A /usr/share/locale/locale.alias en_US.UTF-8

ENV LANG=en_US.UTF-8
ENV PATH="/usr/games:/app/bin:${PATH}"

# Configure neverball
RUN mkdir -p /root/.neverball && \
    printf "fullscreen  1\nwidth       1280\nheight      720\n" > /root/.neverball/neverballrc

WORKDIR /app

# Copy the release from the build stage
COPY --from=build /app/_build/prod/rel/venanzio ./

# Copy static assets
COPY --from=build /app/priv/static /app/lib/venanzio-*/priv/static

EXPOSE 4000
EXPOSE 50000-50020/udp

# Health check
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
    CMD curl -f http://localhost:4000/health || exit 1

# Entrypoint script handles Xvfb startup if needed
COPY rel/entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

ENTRYPOINT ["/app/entrypoint.sh"]
CMD ["start"]
```

#### 3. `/Users/samuelemedici/Projects/venanzio/rel/entrypoint.sh`

```bash
#!/bin/bash
set -e

# Start PulseAudio in daemon mode (for audio capture)
if command -v pulseaudio &> /dev/null; then
    pulseaudio --daemonize --exit-idle-time=-1 --system=false 2>/dev/null || true
fi

# Execute the release command
exec /app/bin/venanzio "$@"
```

#### 4. `/Users/samuelemedici/Projects/venanzio/rel/env.sh.eex`

Release environment hook (evaluated by `mix release`):

```bash
#!/bin/sh

# Set defaults for required env vars
export DATABASE_URL="${DATABASE_URL:?DATABASE_URL is required}"
export SECRET_KEY_BASE="${SECRET_KEY_BASE:?SECRET_KEY_BASE is required}"
export PHX_HOST="${PHX_HOST:-localhost}"
export PORT="${PORT:-4000}"
export PHX_SERVER="${PHX_SERVER:-true}"
export POOL_SIZE="${POOL_SIZE:-10}"
```

#### 5. `/Users/samuelemedici/Projects/venanzio/docker-compose.prod.yml`

Production docker-compose override:

```yaml
services:
  app:
    image: venanzio:latest
    build:
      context: .
      dockerfile: Dockerfile.prod
    ports:
      - "4000:4000"
      - "50000-50020:50000-50020/udp"
    environment:
      DATABASE_URL: "ecto://venanzio:${POSTGRES_PASSWORD}@postgres/venanzio_prod"
      SECRET_KEY_BASE: "${SECRET_KEY_BASE}"
      PHX_HOST: "${PHX_HOST:-localhost}"
      PORT: "4000"
      PHX_SERVER: "true"
      POOL_SIZE: "20"
      LOG_LEVEL: "info"
    depends_on:
      postgres:
        condition: service_healthy
    deploy:
      resources:
        limits:
          cpus: "4"
          memory: 4G
        reservations:
          cpus: "2"
          memory: 2G
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:4000/health"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 60s

  postgres:
    image: postgres:16
    environment:
      POSTGRES_USER: venanzio
      POSTGRES_PASSWORD: "${POSTGRES_PASSWORD}"
      POSTGRES_DB: venanzio_prod
    ports:
      - "127.0.0.1:5432:5432"
    volumes:
      - pgdata_prod:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U venanzio"]
      interval: 10s
      timeout: 5s
      retries: 10
    deploy:
      resources:
        limits:
          cpus: "1"
          memory: 1G
    restart: unless-stopped

  coturn:
    image: coturn/coturn:latest
    ports:
      - "3478:3478/udp"
      - "3478:3478/tcp"
    command: >
      turnserver
      --listening-port=3478
      --realm=${PHX_HOST:-venanzio.local}
      --user=venanzio:${TURN_PASSWORD:-venanzio}
      --lt-cred-mech
      --fingerprint
      --no-tls
      --no-dtls
      --log-file=stdout
    restart: unless-stopped

volumes:
  pgdata_prod:
```

#### 6. `/Users/samuelemedici/Projects/venanzio/.github/workflows/deploy.yml`

Optional deployment workflow (triggered manually or on tag):

```yaml
name: Deploy

on:
  workflow_dispatch:
    inputs:
      environment:
        description: "Deployment environment"
        required: true
        default: "staging"
        type: choice
        options:
          - staging
          - production

jobs:
  deploy:
    name: Deploy to ${{ inputs.environment }}
    runs-on: ubuntu-latest
    environment: ${{ inputs.environment }}
    steps:
      - uses: actions/checkout@v4

      - name: Set up Docker Buildx
        uses: docker/setup-buildx-action@v3

      - name: Login to Container Registry
        uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Build and push
        uses: docker/build-push-action@v6
        with:
          context: .
          file: Dockerfile.prod
          push: true
          tags: |
            ghcr.io/${{ github.repository }}:${{ github.sha }}
            ghcr.io/${{ github.repository }}:latest
          cache-from: type=gha
          cache-to: type=gha,mode=max

      - name: Deploy via SSH
        if: inputs.environment == 'production'
        uses: appleboy/ssh-action@v1
        with:
          host: ${{ secrets.DEPLOY_HOST }}
          username: ${{ secrets.DEPLOY_USER }}
          key: ${{ secrets.DEPLOY_SSH_KEY }}
          script: |
            cd /opt/venanzio
            docker compose -f docker-compose.prod.yml pull app
            docker compose -f docker-compose.prod.yml up -d --remove-orphans
            docker compose -f docker-compose.prod.yml exec app /app/bin/venanzio eval "Venanzio.Release.migrate()"
```

#### 7. `/Users/samuelemedici/Projects/venanzio/lib/venanzio/release.ex`

Release tasks module (for running migrations without Mix):

```elixir
defmodule Venanzio.Release do
  @app :venanzio

  @spec migrate() :: :ok
  def migrate do
    load_app()
    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
    :ok
  end

  @spec rollback(module(), integer()) :: :ok
  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
    :ok
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.load(@app)
  end
end
```

### Files to Modify

#### 8. `/Users/samuelemedici/Projects/venanzio/mix.exs`

Add release configuration to the `project/0` function:

```elixir
def project do
  [
    # ... existing keys ...
    releases: [
      venanzio: [
        include_executables_for: [:unix],
        applications: [runtime_tools: :permanent],
        steps: [:assemble, :tar]
      ]
    ]
  ]
end
```

Note: The `rel/env.sh.eex` file is automatically picked up by `mix release` from the `rel/` directory.

#### 9. `/Users/samuelemedici/Projects/venanzio/config/runtime.exs`

The file already handles prod config well. Add one enhancement -- configure ICE for production:

```elixir
if config_env() == :prod do
  # ... existing prod config ...

  # TURN server configuration (optional)
  if turn_url = System.get_env("TURN_URL") do
    turn_user = System.get_env("TURN_USER", "venanzio")
    turn_pass = System.get_env("TURN_PASSWORD", "venanzio")

    config :venanzio, :ice_config, [
      ice_servers: [
        %{urls: "stun:stun.l.google.com:19302"},
        %{urls: turn_url, username: turn_user, credential: turn_pass}
      ]
    ]
  end

  # NIF module for production (use the real Rustler NIF)
  config :venanzio, nif_module: Venanzio.NIF.Rustler
end
```

#### 10. `/Users/samuelemedici/Projects/venanzio/Makefile`

Add deployment and production targets:

```makefile
# --- Production ---

.PHONY: build-prod deploy

build-prod:
	docker build -f Dockerfile.prod -t venanzio:latest .

deploy-prod: build-prod
	docker compose -f docker-compose.prod.yml up -d

deploy-prod-migrate:
	docker compose -f docker-compose.prod.yml exec app /app/bin/venanzio eval "Venanzio.Release.migrate()"

logs-prod:
	docker compose -f docker-compose.prod.yml logs -f app

# --- Release (local) ---

release:
	MIX_ENV=prod COMPILE_NIF=true mix release

# --- CI (local simulation) ---

ci: check dialyzer
```

#### 11. `/Users/samuelemedici/Projects/venanzio/.dockerignore`

Create to speed up Docker builds:

```
_build/
deps/
.elixir_ls/
.git/
.github/
node_modules/
priv/plts/
native/venanzio_nif/target/
*.md
.credo.exs
.formatter.exs
.gitignore
test/
```

#### 12. `/Users/samuelemedici/Projects/venanzio/CLAUDE.md`

Update the Build & Run section to document:
- `make build-prod` -- build production Docker image
- `make deploy-prod` -- deploy with docker-compose
- `make release` -- build a local release
- CI pipeline runs on push to main and PRs

### Verification Steps

1. **CI Workflow locally:** Run `make check` (which mirrors the CI steps: compile, format, credo, test, dialyzer)
2. **Production Dockerfile build:** `docker build -f Dockerfile.prod -t venanzio:test .` -- verify multi-stage build completes
3. **Release build:** `MIX_ENV=prod COMPILE_NIF=true mix release` -- verify release assembles successfully
4. **Release boot test:** `_build/prod/rel/venanzio/bin/venanzio eval "IO.puts(:ok)"` -- verify BEAM starts
5. **Production compose:** `docker compose -f docker-compose.prod.yml up -d` -- verify all services start and health checks pass
6. **Health check:** `curl http://localhost:4000/health` -- verify 200 response
7. **Migration via release:** `docker compose -f docker-compose.prod.yml exec app /app/bin/venanzio eval "Venanzio.Release.migrate()"` -- verify migrations run
8. **GitHub Actions:** Push to a branch, verify the CI workflow passes all jobs
9. **Image size:** `docker images venanzio` -- verify the production image is smaller than the dev image (the dev image is ~2-3GB; the prod image should be ~500MB-1GB)

### Implementation Order

1. `lib/venanzio/release.ex` -- release tasks module
2. `mix.exs` -- add release configuration
3. `Dockerfile.prod` -- multi-stage production Dockerfile
4. `rel/entrypoint.sh` and `rel/env.sh.eex` -- release hooks
5. `.dockerignore` -- optimize builds
6. `docker-compose.prod.yml` -- production compose
7. `config/runtime.exs` -- TURN/ICE config for prod, NIF module for prod
8. `Makefile` -- new targets
9. `.github/workflows/ci.yml` -- CI pipeline
10. `.github/workflows/deploy.yml` -- deployment workflow
11. Test everything: local release, Docker build, docker-compose, CI

---

### Critical Files for Implementation

- `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/webrtc_bridge.ex` - Core of Phase 8: needs RTCP handling, ABR logic, audio track (Phase 9)
- `/Users/samuelemedici/Projects/venanzio/native/venanzio_nif/src/encode.rs` - Rust NIF: needs force_keyframe, set_bitrate, and Opus encoding
- `/Users/samuelemedici/Projects/venanzio/lib/venanzio/gaming/game_session.ex` - Session lifecycle: needs force_keyframe/set_bitrate casts (Phase 8), audio integration (Phase 9)
- `/Users/samuelemedici/Projects/venanzio/lib/venanzio/nif.ex` - NIF behaviour: needs new callbacks for all phases
- `/Users/samuelemedici/Projects/venanzio/Dockerfile` - Current single-stage Dockerfile, reference for creating Dockerfile.prod (Phase 14)
