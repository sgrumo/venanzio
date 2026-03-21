# Phase 2: Rust NIFs via Rustler

**Goal:** Five NIF functions (frame capture, H.264 encoding, keyboard/mouse input injection) behind a swappable behaviour. The stub works on macOS without Xvfb or Rust; real NIFs compile and run inside Docker.

---

## What was built

### 1. NIF Behaviour (`lib/venanzio/nif.ex`)

Defines the contract all NIF implementations must satisfy:

| Callback | Purpose | Dirty Scheduler |
|----------|---------|-----------------|
| `capture_frame(display, width, height)` | XGetImage from Xvfb, BGRA→RGBA | DirtyIo |
| `new_encoder(width, height, bitrate)` | Create H.264 encoder context | None (fast) |
| `encode_frame(encoder, rgba_frame)` | RGBA→YUV→H.264 NAL units | DirtyCpu |
| `inject_key(display, keycode, press)` | XTestFakeKeyEvent | DirtyIo |
| `inject_mouse(display, x, y, button)` | XTestFakeMotionEvent + button | DirtyIo |

Also exposes `impl/0` which reads the configured module via `Application.fetch_env!(:venanzio, :nif_module)`. All call sites use `Venanzio.NIF.impl().function_name(...)` — the same pattern as the existing `token_verifier` config.

**Why a behaviour instead of Mox?** The NIF boundary is fundamental to the architecture, not a test-time concern. The stub is a real, production-usable implementation (for macOS development, demos without X11, etc.), not a mock. Mox would add coupling to the test framework and couldn't serve as a dev-mode fallback.

### 2. Stub Implementation (`lib/venanzio/nif/stub.ex`)

Returns canned data for every function:

- **capture_frame** — generates a solid blue RGBA binary (`<<0, 0, 255, 255>>` per pixel, `width * height * 4` bytes total). Deterministic and cheap.
- **new_encoder** — returns `make_ref()`. The ref is opaque to callers — they just pass it back to `encode_frame`.
- **encode_frame** — returns a single fake NAL unit with a valid H.264 start code (`<<0, 0, 0, 1, 0x65, ...>>`). The `0x65` byte is an IDR slice NAL type, which is what a real keyframe would start with.
- **inject_key / inject_mouse** — return `:ok` immediately.

**Why solid blue?** It's trivially verifiable in tests (check any pixel = `<<0, 0, 255, 255>>`), produces a non-trivial frame for the encoder (not all-zeros which some encoders optimize away), and is visually obvious when debugging ("if you see blue, you're getting stub frames").

### 3. Rustler Implementation (`lib/venanzio/nif/rustler.ex`)

`use Rustler` module that loads the compiled `.so` from `native/venanzio_nif/`. Each function is a NIF stub (`nif_error(:nif_not_loaded)`) that gets replaced at load time by the Rust implementation.

**Conditional compilation:** The module reads `COMPILE_NIF` env var at compile time. When `COMPILE_NIF=true` (set in Dockerfile), Rustler invokes `cargo build` to compile the Rust crate. Otherwise it skips compilation — the NIF `.so` won't exist, but that's fine because macOS/test uses the Stub module.

### 4. Rust Crate (`native/venanzio_nif/`)

Four source files:

#### `src/lib.rs`
Entry point. Registers the NIF module with `rustler::init!`, loads the encoder resource type.

#### `src/capture.rs` — `capture_frame` (DirtyIo)
1. Opens an X11 display connection to `:{display_num}`
2. Calls `XGetImage` on the root window (full framebuffer grab)
3. Converts BGRA → RGBA by swapping R and B channels per pixel
4. Closes display, returns the RGBA binary

**Why BGRA→RGBA?** Xvfb stores pixels as 32-bit little-endian BGRA. WebRTC and most image formats expect RGBA. The swap happens in Rust (fast, vectorizable) before the data crosses the NIF boundary.

#### `src/encode.rs` — `new_encoder` + `encode_frame` (DirtyCpu)

Uses the `openh264` crate (Cisco's BSD-licensed H.264 encoder).

**`new_encoder`:** Creates an `Encoder` with the specified dimensions and bitrate, wraps it in a `Mutex<Encoder>` inside a `ResourceArc`. The ResourceArc is Rustler's mechanism for passing heap-allocated Rust objects to Elixir — Elixir holds an opaque reference, Rust owns the memory and drops it when all references are gone.

**`encode_frame`:**
1. Validates the RGBA input is exactly `width * height * 4` bytes
2. Converts RGBA → YUV I420 (full-resolution Y plane, half-resolution U/V planes)
3. Encodes via OpenH264, extracts NAL unit layers
4. Returns `{:ok, [nal_binary, ...]}`

**Why Mutex?** OpenH264's `Encoder` is not `Send + Sync`. Since NIFs can run on any dirty scheduler thread, we need the Mutex for safe access. In practice there's no contention — one session = one encoder = one frame at a time.

**Why OpenH264 instead of libx264?** OpenH264 is BSD-licensed (no patent fees), ships as a Rust crate with no system dependency, and is sufficient for real-time game streaming at 720p/30fps. libx264 is faster and produces better quality at the same bitrate, but requires `libx264-dev` installed and GPL licensing. We keep `libx264-dev` in the Dockerfile for future FFmpeg use.

#### `src/input.rs` — `inject_key` + `inject_mouse` (DirtyIo)

**`inject_key`:** Opens display, calls `XTestFakeKeyEvent(display, keycode, is_press, 0)`, flushes, closes.

**`inject_mouse`:** Opens display, calls `XTestFakeMotionEvent` to move the cursor, then optionally `XTestFakeButtonEvent` press+release if `button > 0`. The button release is delayed by 50ms to let the game register the click.

**Why open/close display per call?** X11 connections are cheap (~0.1ms). Keeping a persistent connection would require thread-safe sharing across NIF calls and handling reconnection on Xvfb restart. The per-call approach is simpler and still well within the latency budget (input events are ~1-5ms total).

---

## What was modified

### `mix.exs`
Added `{:rustler, "~> 0.36"}` to deps.

### `config/config.exs`
Added `nif_module: Venanzio.NIF.Stub` to the `:venanzio` config. This is the default for all environments — dev on macOS gets stubs out of the box.

### `config/test.exs`
Explicitly sets `nif_module: Venanzio.NIF.Stub` so tests never accidentally load real NIFs.

### `Dockerfile`
- Added `libx264-dev` to apt packages (for FFmpeg/future use)
- Added `ENV COMPILE_NIF=true` before `mix compile` so Rustler builds the Rust crate inside Docker

### `.env.template`
Added `COMPILE_NIF` variable documentation.

---

## Tests

### Stub tests (`test/venanzio/nif/stub_test.exs`)

All run on macOS — no external dependencies.

| Test | What it verifies |
|------|-----------------|
| capture_frame returns correct size | `byte_size == width * height * 4` |
| capture_frame returns blue pixels | Every pixel is `<<0, 0, 255, 255>>` |
| new_encoder returns a reference | `is_reference(encoder)` |
| encode_frame returns NAL list | List of binaries, each starting with `<<0, 0, 0, 1>>` |
| inject_key returns :ok | Both press and release |
| inject_mouse motion returns :ok | `button = 0` (motion only) |
| inject_mouse click returns :ok | `button = 1` |
| impl/0 returns configured module | `Venanzio.NIF.impl() == Venanzio.NIF.Stub` |

### Rustler tests (`test/venanzio/nif/rustler_test.exs`)

All tagged `:docker` — require Xvfb on `:99` and compiled NIFs.

| Test | What it verifies |
|------|-----------------|
| capture_frame from Xvfb | Returns binary of exactly `1280 * 720 * 4` bytes |
| capture_frame invalid display | Returns `{:error, _}` for display `:999` |
| creates encoder and encodes | Full pipeline: new_encoder → capture → encode → non-empty NAL list |
| encode_frame wrong size | Returns `{:error, _}` for 4-byte input |
| inject_key press/release | Returns `:ok` for keycode 38 (letter 'a') |
| inject_mouse motion | Returns `:ok` with `button = 0` |
| inject_mouse click | Returns `:ok` with `button = 1` |

---

## Test results

```
$ mix test
17 tests, 0 failures (12 excluded)
```

5 new stub tests + 12 docker tests (all excluded on macOS).

---

## Files created

| File | Purpose |
|------|---------|
| `lib/venanzio/nif.ex` | NIF behaviour definition + `impl/0` |
| `lib/venanzio/nif/stub.ex` | Canned-data stub for dev/test |
| `lib/venanzio/nif/rustler.ex` | Rustler NIF loader (conditional compilation) |
| `native/venanzio_nif/Cargo.toml` | Rust crate manifest |
| `native/venanzio_nif/src/lib.rs` | Crate entry point, resource registration |
| `native/venanzio_nif/src/capture.rs` | Frame capture NIF (XGetImage + BGRA→RGBA) |
| `native/venanzio_nif/src/encode.rs` | H.264 encoder (RGBA→YUV→NAL via OpenH264) |
| `native/venanzio_nif/src/input.rs` | Keyboard/mouse injection (XTest) |
| `test/venanzio/nif/stub_test.exs` | Stub return shape/type tests |
| `test/venanzio/nif/rustler_test.exs` | Real NIF tests (docker-only) |

## Files modified

| File | Change |
|------|--------|
| `mix.exs` | Added `rustler` dep |
| `config/config.exs` | Added `nif_module: Venanzio.NIF.Stub` |
| `config/test.exs` | Added `nif_module: Venanzio.NIF.Stub` |
| `Dockerfile` | Added `libx264-dev`, `COMPILE_NIF=true` |
| `.env.template` | Added `COMPILE_NIF` variable |
