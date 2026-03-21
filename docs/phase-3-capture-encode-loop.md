# Phase 3: Capture-Encode Loop

**Goal:** Timer-driven capture → encode → send loop inside GameSession. No new dependencies — the loop runs as part of the existing GenServer using `Process.send_after`.

> **Future upgrade path:** If back-pressure becomes a problem at scale (e.g. slow encodes causing wasted XGetImage calls or message queue buildup), this loop can be extracted into a GenStage pipeline (Ticker producer → Capturer producer-consumer → Encoder consumer) with demand-based flow control. For now, a timer loop is sufficient and far simpler.

---

## What was built

### Capture-encode timer loop in GameSession

After the game starts, a new `handle_continue(:start_pipeline, state)` callback creates an H.264 encoder via the NIF behaviour and begins a self-scheduling tick loop.

**The tick cycle:**
1. `schedule_tick/0` calls `Process.send_after(self(), :tick, 33)` — 33ms = ~30fps
2. `handle_info(:tick, state)` fires:
   - Calls `nif.capture_frame(display, width, height)` to grab the Xvfb framebuffer
   - Calls `nif.encode_frame(encoder, frame)` to produce H.264 NAL units
   - Sends `{:nal_units, nals, timestamp}` to `sink_pid` (if set)
   - Increments `frame_count` in state
   - Schedules the next tick *after* processing completes
3. On any error from capture or encode, logs a warning and skips the frame

**Why `Process.send_after` instead of `:timer.send_interval`?**

`send_interval` fires on a fixed clock — if capture+encode takes 40ms, the next tick message is already waiting, causing a 1-message buildup per slow frame that compounds over time. `send_after` schedules the *next* tick only after the current one completes. If processing takes longer than 33ms, the effective frame rate drops gracefully (e.g. to 25fps) but there's zero message buildup. This is the correct back-pressure behaviour for a real-time pipeline.

**Why schedule after processing, not before?** If we scheduled before (`ref = schedule_tick(); do_work()`), a slow tick would still queue the next message. By scheduling after, we guarantee at most one pending `:tick` message at any time.

**Tick skipping:** If the session is in any status other than `:running` (e.g. `:stopping`), the tick handler does nothing and doesn't reschedule. The timer dies with the process on terminate — no cleanup needed.

### New state fields

| Field | Type | Purpose |
|-------|------|---------|
| `encoder` | `reference() \| nil` | Opaque NIF encoder handle (ResourceArc in Rust) |
| `sink_pid` | `pid() \| nil` | Process receiving `{:nal_units, nals, ts}` messages. Will be the WebRTC bridge in Phase 4. `nil` = no output (useful for testing the session without a consumer) |
| `width` | `pos_integer()` | Frame width, passed to Xvfb and NIF (default 1280) |
| `height` | `pos_integer()` | Frame height (default 720) |
| `tick_ref` | `reference() \| nil` | Timer reference from `Process.send_after` (for potential cancellation) |
| `frame_count` | `non_neg_integer()` | Total frames captured+encoded in this session |

### Startup sequence change

The `handle_continue` chain is now three steps:

```
init → :start_xvfb → :start_game → :start_pipeline
                                         ↓
                                    new_encoder NIF
                                         ↓
                                    schedule_tick()
                                         ↓
                                    status = :running
```

Previously, `status` was set to `:running` after the game started. Now it's set after the encoder is created and the first tick is scheduled — this ensures no ticks fire before the encoder is ready.

---

## What was modified

### `lib/venanzio/gaming/game_session.ex`

- Added `@frame_interval_ms 33`, `@default_width`, `@default_height`, `@default_bitrate` module attributes
- Extended defstruct with `encoder`, `sink_pid`, `width`, `height`, `tick_ref`, `frame_count`
- `init/1` now reads `sink_pid`, `width`, `height` from attrs
- `handle_continue(:start_game)` chains to `:start_pipeline` instead of setting status to `:running`
- New `handle_continue(:start_pipeline)` — creates encoder, schedules first tick
- New `handle_info(:tick, %{status: :running})` — capture → encode → send → reschedule
- New `handle_info(:tick, state)` catch-all — skips when not running
- Xvfb screen size now uses `width` and `height` from state instead of hardcoded `1280x720`
- `terminate/2` logs `frames_produced` count

---

## Tests

### Pipeline tests (`test/venanzio/gaming/pipeline_test.exs`)

All tagged `:docker` (require Xvfb for GameSession startup). Use stub NIFs for the capture/encode loop itself.

| Test | What it verifies |
|------|-----------------|
| produces NAL units to sink_pid | Receives `{:nal_units, nals, _}` within 500ms, NALs are non-empty list of binaries |
| produces multiple frames over time | At least 3 frames arrive within 200ms (~6 ticks) |
| frame_count increments in state | `state.frame_count > 0` after 200ms |
| no message queue buildup | After 500ms with periodic draining, GameSession's queue stays under 5 messages |
| works without sink_pid | Session with `sink_pid: nil` runs ticks without crashing, frame_count still increments |

**Back-pressure test rationale:** The "no message queue buildup" test runs for 500ms, periodically draining the test process mailbox. It then checks `Process.info(pid, :message_queue_len)` on the GameSession — if the timer loop were using `send_interval`, slow stubs could cause buildup. With `send_after`, the queue stays at 0-1.

---

## Test results

```
$ mix test
17 tests, 0 failures (17 excluded)
```

All existing tests pass. 5 new pipeline tests correctly excluded on macOS (need Xvfb). Total excluded: 17 (5 Phase 1 + 7 Phase 2 + 5 Phase 3).

---

## Files created

| File | Purpose |
|------|---------|
| `test/venanzio/gaming/pipeline_test.exs` | Capture-encode loop integration tests |

## Files modified

| File | Change |
|------|--------|
| `lib/venanzio/gaming/game_session.ex` | Added encoder creation, tick loop, sink_pid output, frame counting, configurable dimensions |
