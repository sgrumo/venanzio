defmodule Venanzio.Gaming.GameSession do
  use GenServer, restart: :temporary

  require Logger

  alias Venanzio.Gaming.AudioCapture
  alias Venanzio.Gaming.DisplayManager
  alias Venanzio.Gaming.Telemetry
  alias Venanzio.NIF

  @frame_interval_ms 33
  @default_width 1280
  @default_height 720
  @default_bitrate 3_000_000

  defstruct [
    :session_id,
    :user_id,
    :display,
    :xvfb_port,
    :game_port,
    :game_cmd,
    :status,
    :encoder,
    :sink_pid,
    :width,
    :height,
    :tick_ref,
    :frame_count,
    :last_frame_hash,
    :started_at,
    :last_input_at,
    :connected,
    :sink_generation,
    :current_bitrate,
    :audio_capture_pid,
    :opus_encoder
  ]

  @type t :: %__MODULE__{
          session_id: String.t(),
          user_id: String.t() | nil,
          display: pos_integer(),
          xvfb_port: port() | nil,
          game_port: port() | nil,
          game_cmd: String.t(),
          status: :starting | :running | :stopping,
          encoder: reference() | nil,
          sink_pid: pid() | nil,
          width: pos_integer(),
          height: pos_integer(),
          tick_ref: reference() | nil,
          frame_count: non_neg_integer(),
          last_frame_hash: binary() | nil,
          started_at: integer() | nil,
          last_input_at: integer() | nil,
          connected: boolean(),
          sink_generation: non_neg_integer(),
          current_bitrate: non_neg_integer(),
          audio_capture_pid: pid() | nil,
          opus_encoder: reference() | nil
        }

  # --- Client API ---

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(attrs) do
    session_id = Map.fetch!(attrs, :session_id)
    user_id = Map.get(attrs, :user_id)
    name = via(session_id, user_id)
    Logger.debug("GameSession.start_link session=#{session_id}")
    GenServer.start_link(__MODULE__, attrs, name: name)
  end

  @spec get_state(String.t()) :: {:ok, t()} | {:error, :not_found}
  def get_state(session_id) do
    case lookup(session_id) do
      {:ok, pid} ->
        state = GenServer.call(pid, :get_state)
        Logger.debug("GameSession.get_state session=#{session_id} status=#{state.status}")
        {:ok, state}

      error ->
        Logger.debug("GameSession.get_state session=#{session_id} result=not_found")
        error
    end
  end

  @spec stop(String.t()) :: :ok | {:error, :not_found}
  def stop(session_id) do
    case lookup(session_id) do
      {:ok, pid} ->
        Logger.debug("GameSession.stop session=#{session_id} pid=#{inspect(pid)}")
        GenServer.stop(pid, :normal)

      error ->
        Logger.debug("GameSession.stop session=#{session_id} result=not_found")
        error
    end
  end

  @spec set_sink_pid(String.t(), pid()) :: {:ok, non_neg_integer()} | {:error, :not_found}
  def set_sink_pid(session_id, sink_pid) do
    case lookup(session_id) do
      {:ok, pid} ->
        GenServer.call(pid, {:set_sink_pid, sink_pid})

      error ->
        error
    end
  end

  @spec disconnect(String.t(), non_neg_integer()) :: :ok | {:error, :not_found}
  def disconnect(session_id, sink_generation) do
    case lookup(session_id) do
      {:ok, pid} ->
        GenServer.call(pid, {:disconnect, sink_generation})

      error ->
        error
    end
  end

  @spec lookup(String.t()) :: {:ok, pid()} | {:error, :not_found}
  def lookup(session_id) do
    case Registry.lookup(Venanzio.SessionRegistry, session_id) do
      [{pid, _}] -> {:ok, pid}
      [] -> {:error, :not_found}
    end
  end

  # --- Server Callbacks ---

  @impl true
  def init(attrs) do
    session_id = Map.fetch!(attrs, :session_id)
    user_id = Map.get(attrs, :user_id)
    game_cmd = Map.get(attrs, :game, "xterm")
    sink_pid = Map.get(attrs, :sink_pid)
    width = Map.get(attrs, :width, @default_width)
    height = Map.get(attrs, :height, @default_height)

    Logger.info(
      "GameSession init session=#{session_id} game=#{game_cmd} size=#{width}x#{height} sink=#{inspect(sink_pid)}"
    )

    Process.flag(:trap_exit, true)

    now = System.monotonic_time(:millisecond)

    case DisplayManager.allocate() do
      {:ok, display} ->
        Logger.debug("GameSession session=#{session_id} allocated display=:#{display}")

        Telemetry.session_start(session_id, game_cmd)
        schedule_idle_check()

        state = %__MODULE__{
          session_id: session_id,
          user_id: user_id,
          display: display,
          game_cmd: game_cmd,
          status: :starting,
          sink_pid: sink_pid,
          width: width,
          height: height,
          frame_count: 0,
          started_at: now,
          last_input_at: now,
          connected: sink_pid != nil,
          sink_generation: 0,
          current_bitrate: @default_bitrate
        }

        {:ok, state, {:continue, :start_xvfb}}
    end
  end

  @impl true
  def handle_continue(:start_xvfb, state) do
    display_str = ":#{state.display}"
    xvfb_path = find_executable("Xvfb")

    Logger.debug(
      "GameSession session=#{state.session_id} starting Xvfb on #{display_str} path=#{xvfb_path}"
    )

    xvfb_port =
      Port.open(
        {:spawn_executable, xvfb_path},
        [
          :binary,
          :exit_status,
          args: [display_str, "-screen", "0", "#{state.width}x#{state.height}x24"]
        ]
      )

    Logger.debug(
      "GameSession session=#{state.session_id} Xvfb port=#{inspect(xvfb_port)}, waiting 100ms for socket"
    )

    # Give Xvfb a moment to create the socket
    Process.sleep(200)

    {:noreply, %{state | xvfb_port: xvfb_port}, {:continue, :start_game}}
  end

  @impl true
  def handle_continue(:start_game, state) do
    display_str = ":#{state.display}"
    game_path = find_executable(state.game_cmd)

    Logger.debug(
      "GameSession session=#{state.session_id} starting game=#{state.game_cmd} path=#{game_path} DISPLAY=#{display_str}"
    )

    game_port =
      Port.open(
        {:spawn_executable, game_path},
        [
          :binary,
          :exit_status,
          env: [
            {~c"DISPLAY", String.to_charlist(display_str)},
            {~c"PULSE_SINK", String.to_charlist("venanzio_#{state.display}")}
          ]
        ]
      )

    Logger.info(
      "GameSession session=#{state.session_id} running on display=#{display_str} game_port=#{inspect(game_port)}"
    )

    # Give the window a moment to appear, then resize to fill display
    Process.sleep(500)
    fullscreen_window(display_str, state.session_id, state.game_cmd, state.width, state.height)

    {:noreply, %{state | game_port: game_port}, {:continue, :start_pipeline}}
  end

  @impl true
  def handle_continue(:start_pipeline, state) do
    nif = NIF.impl()

    Logger.debug(
      "GameSession session=#{state.session_id} creating encoder via #{inspect(nif)} size=#{state.width}x#{state.height}"
    )

    case nif.new_encoder(state.width, state.height, @default_bitrate) do
      {:ok, encoder} ->
        Logger.info(
          "GameSession session=#{state.session_id} pipeline started, scheduling first tick"
        )

        # Start audio capture (optional — degrades gracefully if PulseAudio unavailable)
        {opus_encoder, audio_capture_pid} = start_audio_pipeline(nif, state)

        ref = schedule_tick()

        {:noreply,
         %{
           state
           | encoder: encoder,
             tick_ref: ref,
             status: :running,
             opus_encoder: opus_encoder,
             audio_capture_pid: audio_capture_pid
         }}

      {:error, reason} ->
        Logger.error(
          "GameSession session=#{state.session_id} encoder creation failed: #{inspect(reason)}"
        )

        {:stop, {:encoder_failed, reason}, state}
    end
  end

  @impl true
  def handle_call(:get_state, _from, state), do: {:reply, state, state}

  def handle_call({:set_sink_pid, sink_pid}, _from, state) do
    Logger.info(
      "GameSession session=#{state.session_id} sink_pid updated to #{inspect(sink_pid)}"
    )

    new_gen = state.sink_generation + 1

    {:reply, {:ok, new_gen},
     %{
       state
       | sink_pid: sink_pid,
         sink_generation: new_gen,
         connected: true,
         last_input_at: System.monotonic_time(:millisecond)
     }}
  end

  def handle_call({:disconnect, sink_generation}, _from, state) do
    if sink_generation == state.sink_generation do
      Logger.info("GameSession session=#{state.session_id} disconnected, starting grace period")
      grace_ms = Application.get_env(:venanzio, :session_disconnect_grace_ms, 30_000)
      Process.send_after(self(), {:disconnect_timeout, state.sink_generation}, grace_ms)
      {:reply, :ok, %{state | connected: false, sink_pid: nil}}
    else
      Logger.debug(
        "GameSession session=#{state.session_id} stale disconnect ignored (gen=#{sink_generation} current=#{state.sink_generation})"
      )

      {:reply, :ok, state}
    end
  end

  @impl true
  def handle_cast({:inject_input, %{"type" => "keydown", "key" => key}}, state) do
    Logger.debug("GameSession session=#{state.session_id} inject keydown key=#{key}")
    _result = xdotool_key(state.display, js_key_to_xdotool(key), :down)
    {:noreply, touch_input(state)}
  end

  def handle_cast({:inject_input, %{"type" => "keyup", "key" => key}}, state) do
    Logger.debug("GameSession session=#{state.session_id} inject keyup key=#{key}")
    _result = xdotool_key(state.display, js_key_to_xdotool(key), :up)
    {:noreply, touch_input(state)}
  end

  def handle_cast({:inject_input, %{"type" => "mousemove", "x" => x, "y" => y}}, state) do
    Logger.debug("GameSession session=#{state.session_id} inject mousemove pos=(#{x},#{y})")
    nif = NIF.impl()
    nif.inject_mouse(state.display, x, y, 0)
    {:noreply, touch_input(state)}
  end

  def handle_cast(
        {:inject_input, %{"type" => "mousedown", "x" => x, "y" => y, "button" => button}},
        state
      ) do
    Logger.debug(
      "GameSession session=#{state.session_id} inject mousedown pos=(#{x},#{y}) button=#{button}"
    )

    nif = NIF.impl()
    nif.inject_mouse(state.display, x, y, button)
    {:noreply, touch_input(state)}
  end

  def handle_cast(:force_keyframe, state) do
    Logger.debug("GameSession session=#{state.session_id} force_keyframe requested")

    if state.encoder do
      try do
        NIF.impl().force_keyframe(state.encoder)
      rescue
        e ->
          Logger.warning(
            "GameSession session=#{state.session_id} force_keyframe failed: #{inspect(e)}"
          )
      end
    end

    {:noreply, state}
  end

  def handle_cast({:set_bitrate, bitrate}, state) do
    Logger.info(
      "GameSession session=#{state.session_id} bitrate change #{state.current_bitrate} -> #{bitrate}"
    )

    if state.encoder do
      try do
        NIF.impl().set_encoder_bitrate(state.encoder, bitrate)
      rescue
        e ->
          Logger.warning(
            "GameSession session=#{state.session_id} set_encoder_bitrate failed: #{inspect(e)}"
          )
      end
    end

    {:noreply, %{state | current_bitrate: bitrate}}
  end

  def handle_cast({:inject_input, payload}, state) do
    Logger.debug(
      "GameSession session=#{state.session_id} inject_input unknown type: #{inspect(payload)}"
    )

    {:noreply, state}
  end

  @impl true
  def handle_info({:audio_pcm, pcm_data, _timestamp}, %{status: :running} = state) do
    if state.opus_encoder do
      nif = NIF.impl()
      t0 = System.monotonic_time(:microsecond)

      try do
        case nif.encode_audio(state.opus_encoder, pcm_data) do
          {:ok, opus_frame} ->
            t1 = System.monotonic_time(:microsecond)
            Telemetry.audio_encode(state.session_id, t1 - t0)

            if state.sink_pid do
              send(state.sink_pid, {:opus_frame, opus_frame, System.monotonic_time(:millisecond)})
            end

          {:error, reason} ->
            Logger.warning(
              "GameSession session=#{state.session_id} audio encode failed: #{inspect(reason)}"
            )
        end
      rescue
        e ->
          Logger.warning(
            "GameSession session=#{state.session_id} audio encode error: #{inspect(e)}"
          )
      end
    end

    {:noreply, state}
  end

  def handle_info({:audio_pcm, _pcm_data, _timestamp}, state) do
    {:noreply, state}
  end

  def handle_info(:tick, %{status: :running} = state) do
    nif = NIF.impl()

    t0 = System.monotonic_time(:microsecond)

    state =
      with {:ok, frame} <- nif.capture_frame(state.display, state.width, state.height) do
        t1 = System.monotonic_time(:microsecond)
        capture_us = t1 - t0
        Telemetry.frame_capture(state.session_id, capture_us)

        # Skip encode if frame hasn't changed (hash comparison is cheap vs encode)
        frame_hash = :erlang.phash2(frame)

        if frame_hash == state.last_frame_hash do
          Logger.debug(
            "GameSession session=#{state.session_id} tick skipped (unchanged) capture=#{capture_us}us"
          )

          state
        else
          case nif.encode_frame(state.encoder, frame) do
            {:ok, nals} ->
              t2 = System.monotonic_time(:microsecond)
              encode_us = t2 - t1
              Telemetry.frame_encode(state.session_id, encode_us)
              frame_count = state.frame_count + 1

              Logger.debug(
                "GameSession session=#{state.session_id} tick frame=#{frame_count} " <>
                  "capture=#{capture_us}us encode=#{encode_us}us nals=#{length(nals)}"
              )

              if state.sink_pid do
                send(state.sink_pid, {:nal_units, nals, System.monotonic_time(:millisecond)})
              end

              %{state | frame_count: frame_count, last_frame_hash: frame_hash}

            {:error, reason} ->
              Logger.warning(
                "GameSession session=#{state.session_id} encode failed: #{inspect(reason)}"
              )

              Telemetry.frame_drop(state.session_id, :encode)
              state
          end
        end
      else
        {:error, reason} ->
          Logger.warning(
            "GameSession session=#{state.session_id} capture failed: #{inspect(reason)}"
          )

          Telemetry.frame_drop(state.session_id, :capture)
          state
      end

    ref = schedule_tick()
    {:noreply, %{state | tick_ref: ref}}
  end

  def handle_info(:tick, state) do
    # Not running — skip tick, don't reschedule
    Logger.debug("GameSession session=#{state.session_id} tick skipped (status=#{state.status})")
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, code}}, %{xvfb_port: port} = state) do
    Logger.warning("GameSession session=#{state.session_id} Xvfb exited code=#{code}")
    {:stop, {:xvfb_crashed, code}, %{state | xvfb_port: nil, status: :stopping}}
  end

  def handle_info({port, {:exit_status, code}}, %{game_port: port} = state) do
    Logger.info("GameSession session=#{state.session_id} game exited code=#{code}")
    {:stop, :normal, %{state | game_port: nil, status: :stopping}}
  end

  def handle_info({port, {:data, data}}, state) when port in [state.xvfb_port, state.game_port] do
    source = if port == state.xvfb_port, do: "xvfb", else: "game"

    Logger.debug(
      "GameSession session=#{state.session_id} #{source} output: #{String.slice(data, 0, 200)}"
    )

    {:noreply, state}
  end

  def handle_info(:check_idle, state) do
    idle_timeout = Application.get_env(:venanzio, :session_idle_timeout_ms, 300_000)
    elapsed = System.monotonic_time(:millisecond) - state.last_input_at

    if elapsed >= idle_timeout do
      Logger.info("GameSession session=#{state.session_id} idle timeout after #{elapsed}ms")
      {:stop, :normal, state}
    else
      schedule_idle_check()
      {:noreply, state}
    end
  end

  def handle_info({:disconnect_timeout, generation}, state) do
    if generation == state.sink_generation and not state.connected do
      Logger.info("GameSession session=#{state.session_id} disconnect grace period expired")
      {:stop, :normal, state}
    else
      {:noreply, state}
    end
  end

  def handle_info(msg, state) do
    Logger.debug("GameSession session=#{state.session_id} unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  @impl true
  def terminate(reason, state) do
    Logger.info(
      "GameSession session=#{state.session_id} terminating reason=#{inspect(reason)} frames_produced=#{state.frame_count}"
    )

    if state.started_at do
      duration = System.monotonic_time(:millisecond) - state.started_at
      Telemetry.session_stop(state.session_id, reason, duration, state.frame_count)
    end

    if state.audio_capture_pid && Process.alive?(state.audio_capture_pid) do
      AudioCapture.stop(state.audio_capture_pid)
    end

    Logger.debug(
      "GameSession session=#{state.session_id} killing game port=#{inspect(state.game_port)}"
    )

    kill_port(state.game_port)

    Logger.debug(
      "GameSession session=#{state.session_id} killing Xvfb port=#{inspect(state.xvfb_port)}"
    )

    kill_port(state.xvfb_port)

    Logger.debug("GameSession session=#{state.session_id} releasing display=:#{state.display}")
    DisplayManager.release(state.display)

    :ok
  end

  # --- Helpers ---

  defp xdotool_key(display, xkey, direction) do
    case System.find_executable("xdotool") do
      nil ->
        Logger.debug("xdotool not found")

      path ->
        action = if direction == :down, do: "keydown", else: "keyup"

        System.cmd(path, [action, xkey],
          env: [{"DISPLAY", ":#{display}"}],
          stderr_to_stdout: true
        )
    end
  end

  # Map JavaScript key names to X11 keysym names (xdotool format)
  @js_to_xdotool %{
    "Enter" => "Return",
    "Backspace" => "BackSpace",
    "Tab" => "Tab",
    "Escape" => "Escape",
    " " => "space",
    "ArrowUp" => "Up",
    "ArrowDown" => "Down",
    "ArrowLeft" => "Left",
    "ArrowRight" => "Right",
    "Shift" => "Shift_L",
    "Control" => "Control_L",
    "Alt" => "Alt_L",
    "Meta" => "Super_L",
    "CapsLock" => "Caps_Lock",
    "Delete" => "Delete",
    "Home" => "Home",
    "End" => "End",
    "PageUp" => "Prior",
    "PageDown" => "Next",
    "Insert" => "Insert",
    "F1" => "F1",
    "F2" => "F2",
    "F3" => "F3",
    "F4" => "F4",
    "F5" => "F5",
    "F6" => "F6",
    "F7" => "F7",
    "F8" => "F8",
    "F9" => "F9",
    "F10" => "F10",
    "F11" => "F11",
    "F12" => "F12"
  }

  defp js_key_to_xdotool(key) do
    Map.get(@js_to_xdotool, key, key)
  end

  defp fullscreen_window(display_str, session_id, game_cmd, width, height) do
    case System.find_executable("xdotool") do
      nil ->
        Logger.debug("GameSession session=#{session_id} xdotool not found, skipping resize")

      xdotool ->
        env = [{"DISPLAY", display_str}]

        case System.cmd(xdotool, ["search", "--limit", "1", "--class", game_cmd],
               env: env,
               stderr_to_stdout: true
             ) do
          {wid_str, 0} ->
            wid = String.trim(wid_str)

            if wid != "" do
              _resize =
                System.cmd(
                  xdotool,
                  [
                    "windowsize",
                    wid,
                    to_string(width),
                    to_string(height),
                    "windowmove",
                    wid,
                    "0",
                    "0"
                  ],
                  env: env
                )

              _focus = System.cmd(xdotool, ["windowfocus", wid], env: env)

              Logger.debug(
                "GameSession session=#{session_id} window #{wid} resized to #{width}x#{height}"
              )
            end

          _ ->
            Logger.debug(
              "GameSession session=#{session_id} no window found for class #{game_cmd}"
            )
        end
    end
  end

  defp via(session_id, user_id) do
    {:via, Registry, {Venanzio.SessionRegistry, session_id, user_id}}
  end

  defp schedule_tick do
    Process.send_after(self(), :tick, @frame_interval_ms)
  end

  defp kill_port(nil), do: :ok

  defp kill_port(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end
  rescue
    ArgumentError -> :ok
  end

  defp find_executable(name) do
    case System.find_executable(name) do
      nil -> raise "Executable not found: #{name}"
      path -> path
    end
  end

  defp start_audio_pipeline(nif, state) do
    with {:ok, opus_encoder} <- nif.new_opus_encoder(48_000, 2),
         {:ok, audio_pid} <-
           AudioCapture.start_link(%{
             session_id: state.session_id,
             display: state.display,
             sink_pid: self()
           }) do
      Logger.info("GameSession session=#{state.session_id} audio pipeline started")
      {opus_encoder, audio_pid}
    else
      {:error, reason} ->
        Logger.warning(
          "GameSession session=#{state.session_id} audio pipeline failed: #{inspect(reason)}"
        )

        {nil, nil}
    end
  rescue
    e ->
      Logger.warning(
        "GameSession session=#{state.session_id} audio pipeline error: #{inspect(e)}"
      )

      {nil, nil}
  end

  defp touch_input(state) do
    %{state | last_input_at: System.monotonic_time(:millisecond)}
  end

  defp schedule_idle_check do
    idle_timeout = Application.get_env(:venanzio, :session_idle_timeout_ms, 300_000)
    Process.send_after(self(), :check_idle, idle_timeout)
  end
end
