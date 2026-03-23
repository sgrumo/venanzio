# venanzio_nif

Rust NIFs (Native Implemented Functions) for Venanzio's real-time video/audio/input pipeline. These are the performance-critical functions that cannot run efficiently in pure Elixir: frame capture from X11, H.264 video encoding, Opus audio encoding, and synthetic input injection.

## Architecture

```
Elixir (BEAM)                         Rust (NIF)

Venanzio.NIF (behaviour)              venanzio_nif (cdylib)
├── Venanzio.NIF.Rustler ──────────── ├── capture.rs   (X11 frame capture)
│   (real NIFs, Docker only)          ├── encode.rs    (H.264 encoding)
└── Venanzio.NIF.Stub                 ├── audio.rs     (Opus encoding)
    (fake returns, local dev/test)    ├── input.rs     (X11 input injection)
                                      └── lib.rs       (Rustler init)
```

The NIF module is selected at runtime via `config :venanzio, nif_module:`:
- **`Venanzio.NIF.Rustler`** — real Rust NIFs, used in Docker/production where X11 and audio libs are available
- **`Venanzio.NIF.Stub`** — returns fake data (solid blue frames, fake NALs, silence), used in local dev/test on macOS where X11 doesn't exist

Compilation is gated by `COMPILE_NIF=true` env var. Without it, Rustler skips compilation and the module's functions return `:nif_not_loaded`.

## Dependencies

### System Libraries (must be installed before `cargo build`)

| Library | Package (Debian/Ubuntu) | Used by |
|---------|------------------------|---------|
| libx11 | `libx11-dev` | capture.rs, input.rs |
| libxtst (XTest extension) | `libxtst-dev` | input.rs |
| libxext | `libxext-dev` | capture.rs |
| libopus | `libopus-dev` | audio.rs |

### Rust Crates

| Crate | Version | Purpose |
|-------|---------|---------|
| `rustler` | 0.36 | Erlang NIF bindings for Rust |
| `x11` | 2 (features: xlib, xtest) | X11 protocol bindings (XGetImage, XTest) |
| `openh264` | 0.6 | H.264 encoder (downloads OpenH264 from Cisco at build time) |
| `audiopus` | 0.3.0-rc.0 | Opus encoder (binds to system libopus) |

## Modules

### capture.rs — Frame Capture

Grabs the entire Xvfb framebuffer as an RGBA binary.

#### `capture_frame(display_num, width, height) -> {:ok, rgba_binary}`

| Parameter | Type | Description |
|-----------|------|-------------|
| `display_num` | `i32` | X11 display number (e.g. 99 for `:99`) |
| `width` | `u32` | Expected frame width in pixels |
| `height` | `u32` | Expected frame height in pixels |
| **Returns** | `Vec<u8>` | RGBA pixels, `width * height * 4` bytes |

**Scheduler:** `DirtyIo` — blocks on X11 socket I/O.

**How it works:**
1. Opens an X11 connection to `:display_num`
2. Gets the root window of the default screen
3. Calls `XGetImage` with `ZPixmap` format to capture the full framebuffer
4. Xvfb stores pixels as **BGRA** (32-bit little-endian). The function swaps to **RGBA** by iterating over every 4-byte pixel and swapping channels 0 and 2
5. Destroys the XImage and closes the display connection

**Performance:** ~1-3ms at 1280x720. The returned binary is ~3.5 MB (1280 x 720 x 4 bytes).

**Failure modes:**
- `XOpenDisplay` fails: display doesn't exist or Xvfb hasn't started yet
- `XGetImage` fails: window not mapped or size mismatch

**Important:** Each call opens and closes an X11 connection. This is intentional — holding persistent X11 connections across NIF calls would require managing connection lifecycle across Erlang process boundaries and dirty scheduler threads.

---

### encode.rs — H.264 Video Encoding

Encodes raw RGBA frames to H.264 NAL units using OpenH264 (Cisco's open-source H.264 implementation).

#### `new_encoder(width, height, bitrate) -> {:ok, encoder_ref}`

Creates a new encoder context. The encoder state is stored as a Rust `ResourceArc<EncoderResource>` — Elixir holds an opaque reference, Rust owns the memory. The resource is automatically freed when the Elixir reference is garbage collected.

| Parameter | Type | Description |
|-----------|------|-------------|
| `width` | `u32` | Frame width (must match frames passed to `encode_frame`) |
| `height` | `u32` | Frame height |
| `bitrate` | `u32` | Target bitrate in bits per second (e.g. 3000000 for 3 Mbps) |
| **Returns** | `ResourceArc` | Opaque encoder handle |

**Scheduler:** Normal (fast, just allocation).

**Encoder configuration:**
- Frame rate: 30 fps
- Rate control: bitrate mode (CBR-like)
- Skip frame: disabled (every frame must produce output)
- OpenH264 API is loaded from source (compiled at build time via the `openh264` crate, which downloads the Cisco binary)

#### `encode_frame(encoder_ref, rgba_binary) -> {:ok, [nal_binary]}`

Encodes one RGBA frame to H.264.

| Parameter | Type | Description |
|-----------|------|-------------|
| `encoder_ref` | `ResourceArc` | Encoder handle from `new_encoder` |
| `rgba_binary` | `Vec<u8>` | RGBA pixels, must be exactly `width * height * 4` bytes |
| **Returns** | `Vec<Vec<u8>>` | List of NAL unit binaries (Annex B format with start codes) |

**Scheduler:** `DirtyCpu` — CPU-intensive color conversion and encoding.

**How it works:**
1. Validates input size matches `width * height * 4`
2. **RGBA to YUV I420 conversion** (done in Rust, not via external lib):
   - **Y plane** (full resolution): `Y = 0.299*R + 0.587*G + 0.114*B`
   - **U plane** (half resolution, subsampled 2x2): `U = -0.169*R - 0.331*G + 0.500*B + 128`
   - **V plane** (half resolution, subsampled 2x2): `V = 0.500*R - 0.419*G - 0.081*B + 128`
3. Builds `YUVSlices` with stride = width (Y), width/2 (U, V)
4. Locks the encoder mutex and calls `encoder.encode()`
5. Iterates over bitstream layers and NAL units, collecting each as a `Vec<u8>`

**Output format:** Each NAL unit includes Annex B start codes (`00 00 00 01` or `00 00 01`). The Elixir side (`H264Payloader`) strips these before RTP packetization.

**Thread safety:** The `Encoder` is wrapped in a `Mutex<Encoder>` inside `EncoderResource`. Only one thread can encode at a time. Since each session has its own encoder, there's no contention in practice — the mutex protects against concurrent calls from different dirty scheduler threads serving the same session.

**Performance:** ~2-5ms at 1280x720 with OpenH264's defaults. Output is typically 5-50 KB per frame at 3 Mbps.

**Memory layout:**
```
EncoderResource {
    encoder: Mutex<Encoder>,   // OpenH264 encoder instance
    width: u32,                // stored for validation
    height: u32,               // stored for validation
}
```

---

### audio.rs — Opus Audio Encoding

Encodes raw PCM audio frames to Opus compressed packets using the `audiopus` crate (Rust bindings to libopus).

#### `new_opus_encoder(sample_rate, channels) -> {:ok, encoder_ref}`

Creates a new Opus encoder context.

| Parameter | Type | Description |
|-----------|------|-------------|
| `sample_rate` | `u32` | Sample rate: 8000, 12000, 16000, 24000, or 48000 Hz |
| `channels` | `u32` | 1 (mono) or 2 (stereo) |
| **Returns** | `ResourceArc` | Opaque Opus encoder handle |

**Scheduler:** Normal (fast, just allocation).

**Encoder configuration:**
- Application: `LowDelay` — optimized for real-time interactive audio (gaming). Lower latency than `Audio` or `Voip` modes
- Bitrate: 128 kbps — good quality for stereo game audio with music and effects
- Frame size: `sample_rate / 50` = 960 samples at 48 kHz = **20ms per frame**

#### `encode_audio(encoder_ref, pcm_binary) -> {:ok, opus_binary}`

Encodes one PCM audio frame to Opus.

| Parameter | Type | Description |
|-----------|------|-------------|
| `encoder_ref` | `ResourceArc` | Encoder handle from `new_opus_encoder` |
| `pcm_binary` | `Vec<u8>` | Raw PCM bytes in **s16le** format (signed 16-bit little-endian) |
| **Returns** | `Vec<u8>` | Compressed Opus packet (typically 50-300 bytes) |

**Scheduler:** `DirtyCpu` — CPU-intensive encoding.

**Expected input size:** `frame_size * channels * 2` bytes. For 48 kHz stereo: 960 * 2 * 2 = **3840 bytes** per frame (20ms of audio).

**How it works:**
1. Validates input size matches expected byte count
2. Converts raw bytes to `Vec<i16>` (little-endian byte pairs to signed 16-bit integers)
3. Locks the encoder mutex
4. Calls `encoder.encode()` into a 4000-byte output buffer
5. Truncates the output buffer to the actual encoded length

**Memory layout:**
```
OpusEncoderResource {
    encoder: Mutex<Encoder>,   // libopus encoder instance
    channels: u16,             // stored for input validation
    frame_size: usize,         // samples per frame (960 at 48kHz)
}
```

**Audio pipeline flow:**
```
Game audio output
  -> PulseAudio module-pipe-sink (writes raw s16le PCM to named pipe)
  -> AudioCapture GenServer (reads pipe via Port, buffers into 3840-byte frames)
  -> GameSession (receives {:audio_pcm, data, timestamp})
  -> encode_audio NIF (PCM -> Opus)
  -> WebRTCBridge (RTP packetization, payload type 111)
  -> browser (WebRTC audio track -> speakers)
```

---

### input.rs — X11 Input Injection

Injects synthetic keyboard and mouse events into an Xvfb display using the X11 XTest extension. This closes the input loop: browser events arrive via Phoenix Channel, get translated to X11 events, and reach the game process.

#### `inject_key(display_num, keycode, press) -> :ok`

Injects a keyboard event.

| Parameter | Type | Description |
|-----------|------|-------------|
| `display_num` | `i32` | X11 display number |
| `keycode` | `u32` | X11 keycode (not keysym — the physical key code) |
| `press` | `bool` | `true` for KeyPress, `false` for KeyRelease |

**Scheduler:** `DirtyIo` — blocks on X11 socket.

**Note:** In practice, keyboard input currently goes through `xdotool` (called via `System.cmd` in Elixir) rather than this NIF, because xdotool handles keysym-to-keycode translation. This NIF is available for direct keycode injection when keysym translation is handled on the Elixir side.

#### `inject_mouse(display_num, x, y, button) -> :ok`

Injects a mouse motion and optional button click.

| Parameter | Type | Description |
|-----------|------|-------------|
| `display_num` | `i32` | X11 display number |
| `x` | `i32` | Absolute X coordinate in pixels |
| `y` | `i32` | Absolute Y coordinate in pixels |
| `button` | `u32` | 0 = motion only, 1 = left, 2 = middle, 3 = right |

**Scheduler:** `DirtyIo` — blocks on X11 socket.

**How it works:**
1. Opens X11 connection
2. Calls `XTestFakeMotionEvent` to move cursor to (x, y)
3. If `button > 0`: calls `XTestFakeButtonEvent` for press, then release with 50ms delay
4. Calls `XFlush` to ensure events are sent immediately
5. Closes connection

**Coordinate system:** Absolute pixel coordinates matching the Xvfb resolution. The browser client scales mouse position from the `<video>` element's display size to the game's native resolution (1280x720) before sending.

---

## BEAM Scheduler Integration

NIFs that block or do heavy computation must not run on normal BEAM schedulers (they'd stall other Erlang processes). Rustler's `schedule` attribute routes them to dirty scheduler pools:

| Scheduler | Pool Size | Used For | NIFs |
|-----------|-----------|----------|------|
| Normal | N/A | Fast operations (<1ms) | `new_encoder`, `new_opus_encoder`, `force_keyframe`, `set_encoder_bitrate` |
| DirtyCpu | `schedulers_online` | CPU-bound work | `encode_frame`, `encode_audio` |
| DirtyIo | 10 (default) | I/O blocking work | `capture_frame`, `inject_key`, `inject_mouse` |

Each session runs its own encode loop: capture on DirtyIo, encode on DirtyCpu. With N sessions, up to N DirtyCpu threads may be active simultaneously. The dirty scheduler pools are shared across all sessions.

## Resource Lifecycle

Encoder contexts (`EncoderResource`, `OpusEncoderResource`) use Rustler's `ResourceArc` — a reference-counted pointer that integrates with the BEAM garbage collector:

1. `new_encoder` / `new_opus_encoder` creates a `ResourceArc` and returns it to Elixir as an opaque reference
2. Elixir passes this reference back to `encode_frame` / `encode_audio` on each call
3. When the Elixir process holding the reference terminates (or the reference is garbage collected), Rust's `Drop` trait runs and frees the encoder memory

This means:
- **No manual cleanup needed** — encoder memory is freed automatically when the GameSession process terminates
- **No use-after-free possible** — the ResourceArc ensures the encoder lives as long as any reference to it exists
- **Thread-safe** — the inner `Mutex` ensures only one thread accesses the encoder at a time

## Building

### Inside Docker (production)

```bash
# Set in Dockerfile or environment
export COMPILE_NIF=true

# Rustler handles compilation automatically via mix compile
mix compile
```

Rustler invokes `cargo build --release` under the hood, linking against system libraries installed in the Docker image.

### Local Development (macOS)

NIFs are **not compiled locally** — macOS lacks Xvfb, libx11, libxtst, and the X11 headers. The `COMPILE_NIF` env var is unset, so Rustler skips compilation. Elixir uses `Venanzio.NIF.Stub` instead.

To compile NIFs locally (e.g. on a Linux workstation):

```bash
# Install system deps
sudo apt-get install -y libx11-dev libxtst-dev libxext-dev libopus-dev

# Compile
COMPILE_NIF=true mix compile

# Or compile Rust directly
cd native/venanzio_nif
cargo build --release
```

### Cargo Standalone

```bash
cd native/venanzio_nif
cargo build          # debug build
cargo build --release # optimized build
cargo test           # run Rust unit tests (if any)
cargo clippy         # lint
```

## OpenH264 Build Behavior

The `openh264` crate downloads a prebuilt Cisco OpenH264 binary at build time (via `openh264-sys2`). This happens automatically during `cargo build`. The binary is platform-specific and cached in the Cargo target directory.

Cisco's OpenH264 is BSD-licensed but the binary is distributed under Cisco's license which covers patent fees. The `openh264` crate handles this transparently.

## Adding a New NIF

1. **Create or edit a `.rs` file** in `src/` with the `#[rustler::nif]` attribute
2. **If it's a new file**, add `mod filename;` to `src/lib.rs`
3. **Add the callback** to `lib/venanzio/nif.ex` (`Venanzio.NIF` behaviour)
4. **Add the stub** to `lib/venanzio/nif/stub.ex`
5. **Add the Rustler placeholder** to `lib/venanzio/nif/rustler.ex` (returns `:erlang.nif_error(:nif_not_loaded)`)
6. **Rebuild Docker** to compile the NIF: `docker compose build app`

Rustler auto-discovers all `#[rustler::nif]` functions — no need to manually list them in `lib.rs`.

## Planned NIFs (not yet implemented in Rust)

| NIF | Status | Description |
|-----|--------|-------------|
| `force_keyframe/1` | Elixir stub only | Should set `AtomicBool` on `EncoderResource`, checked before each `encode_frame` to request an IDR frame |
| `set_encoder_bitrate/2` | Elixir stub only | Should call OpenH264's `SetOption` API with `ENCODER_OPTION_BITRATE` to change bitrate at runtime |

Both have Elixir-side behaviour callbacks, stubs, and Rustler placeholders. The GameSession wraps calls in `try/rescue` to handle `:nif_not_loaded` gracefully until the Rust side is implemented.
