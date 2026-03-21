# Phase 1: GameSession GenServer

**Goal:** Session lifecycle — start Xvfb on a unique display, launch a game process, track state, clean up on terminate. Fully testable on macOS (docker-tagged tests excluded by default).

---

## What was built

### 1. DisplayManager (`lib/venanzio/gaming/display_manager.ex`)

An Agent that manages X11 display number allocation. Each gaming session needs its own Xvfb instance on a unique display (`:99`, `:100`, `:101`, ...) to ensure full isolation — separate framebuffers, event queues, and Unix sockets.

**Why an Agent?** The state is a simple `MapSet` of allocated integers. An Agent gives us atomic `get_and_update` for safe concurrent allocation without the boilerplate of a full GenServer. The first available display is found by scanning upward from 99.

**API:**
- `allocate/0` — returns `{:ok, display_number}`, atomically reserves it
- `release/1` — frees a display number for reuse

**Why start at 99?** Convention. Low display numbers (`:0`, `:1`) are typically used by real X servers. Starting at `:99` avoids collisions.

### 2. GameSession (`lib/venanzio/gaming/game_session.ex`)

A GenServer that owns the full lifecycle of one gaming session: Xvfb process, game process, display allocation, and cleanup.

**Key design decisions:**

**`restart: :temporary`** — If a session crashes, it should not auto-restart. The user must explicitly start a new session. This avoids zombie sessions and matches the semantics of a user-initiated action.

**Registry-based naming** — Each GameSession registers via `{:via, Registry, {Venanzio.SessionRegistry, session_id}}`. This gives O(1) PID lookup by session ID without maintaining a separate mapping. The Registry was already in the supervision tree.

**`handle_continue` for startup** — Init returns `{:ok, state, {:continue, :start_xvfb}}` instead of doing blocking work in `init/1`. This means the `DynamicSupervisor.start_child` call returns quickly. Xvfb and the game are started in two sequential continue callbacks:
1. `:start_xvfb` — opens an Xvfb Port with the allocated display, sleeps 100ms to let the X socket appear
2. `:start_game` — opens the game Port with `DISPLAY` env var pointing to the Xvfb instance

**`Process.flag(:trap_exit, true)`** — Required to ensure `terminate/2` runs on normal shutdown (e.g. `GenServer.stop`). Without it, the process would exit immediately and leak OS processes.

**Port-based process management** — Both Xvfb and the game run as Ports (`Port.open/2` with `:spawn_executable`). This gives us:
- Automatic OS process cleanup when the Port is closed
- Exit status notifications via `{port, {:exit_status, code}}` messages
- Binary mode for stdout/stderr data

**Crash semantics:**
- If Xvfb crashes → the session stops with `{:xvfb_crashed, code}` (no display = can't continue)
- If the game crashes → the session stops with `:normal` (game over)
- On terminate → kills game port first, then Xvfb port, then releases the display number

**State struct:**
```elixir
%GameSession{
  session_id: "uuid",
  display: 99,
  xvfb_port: #Port<0.5>,
  game_port: #Port<0.6>,
  game_cmd: "neverball",
  status: :starting | :running | :stopping
}
```

### 3. Gaming context (`lib/venanzio/gaming.ex`)

The public API following the Phoenix context pattern. Controllers and channels should only call functions here — never touch GameSession or DisplayManager directly.

**`start_session/1`** — Generates a session ID if not provided, starts a GameSession as a child of the DynamicSupervisor. Maps `{:error, {:already_started, _}}` to `{:error, :conflict}` to match the project's error convention.

**`stop_session/1`** and **`get_session/1`** — Thin wrappers over GameSession's client API, returning `{:error, :not_found}` for unknown sessions.

**Why `Map.get_lazy` for session ID?** Avoids generating a UUID when one is already provided. The lazy variant only calls `generate_id/0` if the key is missing.

---

## What was modified

### Supervision tree (`lib/venanzio/application.ex`)

Added `Venanzio.Gaming.DisplayManager` between the Registry and the DynamicSupervisor. Order matters: DisplayManager must be running before any GameSession tries to allocate a display.

```
SessionRegistry → DisplayManager → SessionSupervisor → Endpoint
```

### Test helper (`test/test_helper.exs`)

Changed `ExUnit.start()` to `ExUnit.start(exclude: [:docker])`. Tests tagged with `@describetag :docker` (or `@tag :docker`) are skipped by default. To run them inside the Docker container: `mix test --include docker`.

---

## Tests

### DisplayManager tests (`test/venanzio/gaming/display_manager_test.exs`)

All run on macOS (no external dependencies). Each test starts its own named Agent to avoid shared state.

| Test | What it verifies |
|------|-----------------|
| allocates starting at 99 | First allocation returns `:99` |
| allocates sequential display numbers | Second returns `:100`, third `:101` |
| reuses released display numbers | After releasing `:99`, next allocation returns `:99` again |
| concurrent allocations produce unique displays | 20 parallel `Task.async` allocations all get different numbers |

### GameSession tests (`test/venanzio/gaming/game_session_test.exs`)

The `"with real Xvfb"` describe block is tagged `:docker` — these need actual Xvfb.

| Test | Tag | What it verifies |
|------|-----|-----------------|
| starts, registers, and stops | `:docker` | Full lifecycle: start via DynamicSupervisor, verify Registry registration, get state, stop, verify unregistered |
| rejects duplicate session ID | `:docker` | Second `start_child` with same ID returns `{:error, {:already_started, _}}` |
| returns not_found for unknown session | (none) | `lookup/1` returns `{:error, :not_found}` |

**Why `sleep` as mock process?** On macOS there's no Xvfb, so docker tests use `sleep` as the game command (a long-running process that does nothing). In Docker, the real tests start actual Xvfb + game binaries.

### Gaming context tests (`test/venanzio/gaming_test.exs`)

| Test | Tag | What it verifies |
|------|-----|-----------------|
| starts and stops a session | `:docker` | `start_session` → `get_session` → `stop_session` → `get_session` returns not_found |
| returns conflict for duplicate session | `:docker` | `start_session` twice with same ID → `{:error, :conflict}` |
| generates session_id if not provided | `:docker` | `start_session(%{game: "sleep"})` succeeds without explicit ID |
| stop unknown → not_found | (none) | `stop_session("nonexistent")` → `{:error, :not_found}` |
| get unknown → not_found | (none) | `get_session("nonexistent")` → `{:error, :not_found}` |

---

## Test results

```
$ mix test
Running ExUnit with seed: 386397, max_cases: 20
Excluding tags: [:docker]

.........
Finished in 0.04 seconds (0.03s async, 0.01s sync)
9 tests, 0 failures (5 excluded)
```

4 DisplayManager tests + 1 GameSession lookup test + 2 Gaming context not_found tests + 2 pre-existing tests = 9 passing. 5 docker-only tests excluded.

---

## Files created

| File | Purpose |
|------|---------|
| `lib/venanzio/gaming/display_manager.ex` | X11 display number allocator (Agent) |
| `lib/venanzio/gaming/game_session.ex` | Session lifecycle GenServer |
| `lib/venanzio/gaming.ex` | Gaming context (public API) |
| `test/venanzio/gaming/display_manager_test.exs` | DisplayManager unit tests |
| `test/venanzio/gaming/game_session_test.exs` | GameSession tests (mix of macOS + docker) |
| `test/venanzio/gaming_test.exs` | Context-level tests (mix of macOS + docker) |

## Files modified

| File | Change |
|------|--------|
| `lib/venanzio/application.ex` | Added DisplayManager to supervision tree |
| `test/test_helper.exs` | Exclude `:docker` tagged tests by default |
