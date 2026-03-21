defmodule Venanzio.Gaming.GameSession do
  use GenServer, restart: :temporary

  require Logger

  alias Venanzio.Gaming.DisplayManager
  alias Venanzio.NIF

  @frame_interval_ms 33
  @default_width 1280
  @default_height 720
  @default_bitrate 3_000_000

  defstruct [
    :session_id,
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
    :frame_count
  ]

  @type t :: %__MODULE__{
          session_id: String.t(),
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
          frame_count: non_neg_integer()
        }

  # --- Client API ---

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(attrs) do
    session_id = Map.fetch!(attrs, :session_id)
    name = via(session_id)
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

  @spec set_sink_pid(String.t(), pid()) :: :ok | {:error, :not_found}
  def set_sink_pid(session_id, sink_pid) do
    case lookup(session_id) do
      {:ok, pid} ->
        GenServer.call(pid, {:set_sink_pid, sink_pid})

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
    game_cmd = Map.get(attrs, :game, "xterm")
    sink_pid = Map.get(attrs, :sink_pid)
    width = Map.get(attrs, :width, @default_width)
    height = Map.get(attrs, :height, @default_height)

    Logger.info("GameSession init session=#{session_id} game=#{game_cmd} size=#{width}x#{height} sink=#{inspect(sink_pid)}")
    Process.flag(:trap_exit, true)

    case DisplayManager.allocate() do
      {:ok, display} ->
        Logger.debug("GameSession session=#{session_id} allocated display=:#{display}")

        state = %__MODULE__{
          session_id: session_id,
          display: display,
          game_cmd: game_cmd,
          status: :starting,
          sink_pid: sink_pid,
          width: width,
          height: height,
          frame_count: 0
        }

        {:ok, state, {:continue, :start_xvfb}}
    end
  end

  @impl true
  def handle_continue(:start_xvfb, state) do
    display_str = ":#{state.display}"
    xvfb_path = find_executable("Xvfb")
    Logger.debug("GameSession session=#{state.session_id} starting Xvfb on #{display_str} path=#{xvfb_path}")

    xvfb_port =
      Port.open(
        {:spawn_executable, xvfb_path},
        [:binary, :exit_status, args: [display_str, "-screen", "0", "#{state.width}x#{state.height}x24"]]
      )

    Logger.debug("GameSession session=#{state.session_id} Xvfb port=#{inspect(xvfb_port)}, waiting 100ms for socket")

    # Give Xvfb a moment to create the socket
    Process.sleep(200)

    # Start a window manager on this display (needed for xdotool window activation)
    case System.find_executable("openbox") do
      nil ->
        Logger.debug("GameSession session=#{state.session_id} openbox not found, skipping")

      openbox_path ->
        Port.open(
          {:spawn_executable, openbox_path},
          [:binary, :exit_status, env: [{~c"DISPLAY", String.to_charlist(display_str)}]]
        )

        Logger.debug("GameSession session=#{state.session_id} openbox started on #{display_str}")
        Process.sleep(100)
    end

    {:noreply, %{state | xvfb_port: xvfb_port}, {:continue, :start_game}}
  end

  @impl true
  def handle_continue(:start_game, state) do
    display_str = ":#{state.display}"
    game_path = find_executable(state.game_cmd)
    Logger.debug("GameSession session=#{state.session_id} starting game=#{state.game_cmd} path=#{game_path} DISPLAY=#{display_str}")

    game_port =
      Port.open(
        {:spawn_executable, game_path},
        [:binary, :exit_status, env: [{~c"DISPLAY", String.to_charlist(display_str)}]]
      )

    Logger.info("GameSession session=#{state.session_id} running on display=#{display_str} game_port=#{inspect(game_port)}")

    # Give the window a moment to appear, then maximize it
    Process.sleep(500)
    maximize_window(display_str, state.session_id, state.game_cmd, state.width, state.height)

    {:noreply, %{state | game_port: game_port}, {:continue, :start_pipeline}}
  end

  @impl true
  def handle_continue(:start_pipeline, state) do
    nif = NIF.impl()
    Logger.debug("GameSession session=#{state.session_id} creating encoder via #{inspect(nif)} size=#{state.width}x#{state.height}")

    case nif.new_encoder(state.width, state.height, @default_bitrate) do
      {:ok, encoder} ->
        Logger.info("GameSession session=#{state.session_id} pipeline started, scheduling first tick")
        ref = schedule_tick()
        {:noreply, %{state | encoder: encoder, tick_ref: ref, status: :running}}

      {:error, reason} ->
        Logger.error("GameSession session=#{state.session_id} encoder creation failed: #{inspect(reason)}")
        {:stop, {:encoder_failed, reason}, state}
    end
  end

  @impl true
  def handle_call(:get_state, _from, state), do: {:reply, state, state}

  def handle_call({:set_sink_pid, sink_pid}, _from, state) do
    Logger.info("GameSession session=#{state.session_id} sink_pid updated to #{inspect(sink_pid)}")
    {:reply, :ok, %{state | sink_pid: sink_pid}}
  end

  @impl true
  def handle_cast({:inject_input, %{"type" => "keydown", "keycode" => keycode}}, state) do
    Logger.debug("GameSession session=#{state.session_id} inject keydown keycode=#{keycode}")
    nif = NIF.impl()
    nif.inject_key(state.display, keycode, true)
    {:noreply, state}
  end

  def handle_cast({:inject_input, %{"type" => "keyup", "keycode" => keycode}}, state) do
    Logger.debug("GameSession session=#{state.session_id} inject keyup keycode=#{keycode}")
    nif = NIF.impl()
    nif.inject_key(state.display, keycode, false)
    {:noreply, state}
  end

  def handle_cast({:inject_input, %{"type" => "mousemove", "x" => x, "y" => y}}, state) do
    Logger.debug("GameSession session=#{state.session_id} inject mousemove pos=(#{x},#{y})")
    nif = NIF.impl()
    nif.inject_mouse(state.display, x, y, 0)
    {:noreply, state}
  end

  def handle_cast({:inject_input, %{"type" => "mousedown", "x" => x, "y" => y, "button" => button}}, state) do
    Logger.debug("GameSession session=#{state.session_id} inject mousedown pos=(#{x},#{y}) button=#{button}")
    nif = NIF.impl()
    nif.inject_mouse(state.display, x, y, button)
    {:noreply, state}
  end

  def handle_cast({:inject_input, payload}, state) do
    Logger.debug("GameSession session=#{state.session_id} inject_input unknown type: #{inspect(payload)}")
    {:noreply, state}
  end

  @impl true
  def handle_info(:tick, %{status: :running} = state) do
    start_time = System.monotonic_time(:microsecond)
    nif = NIF.impl()

    state =
      with {:ok, frame} <- nif.capture_frame(state.display, state.width, state.height),
           {:ok, nals} <- nif.encode_frame(state.encoder, frame) do
        elapsed_us = System.monotonic_time(:microsecond) - start_time
        frame_count = state.frame_count + 1

        Logger.debug(
          "GameSession session=#{state.session_id} tick frame=#{frame_count} " <>
            "capture+encode=#{elapsed_us}us nals=#{length(nals)}"
        )

        if state.sink_pid do
          send(state.sink_pid, {:nal_units, nals, System.monotonic_time(:millisecond)})
        end

        %{state | frame_count: frame_count}
      else
        {:error, reason} ->
          Logger.warning("GameSession session=#{state.session_id} tick failed: #{inspect(reason)}")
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
    Logger.debug("GameSession session=#{state.session_id} #{source} output: #{String.slice(data, 0, 200)}")
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Logger.debug("GameSession session=#{state.session_id} unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  @impl true
  def terminate(reason, state) do
    Logger.info("GameSession session=#{state.session_id} terminating reason=#{inspect(reason)} frames_produced=#{state.frame_count}")

    Logger.debug("GameSession session=#{state.session_id} killing game port=#{inspect(state.game_port)}")
    kill_port(state.game_port)

    Logger.debug("GameSession session=#{state.session_id} killing Xvfb port=#{inspect(state.xvfb_port)}")
    kill_port(state.xvfb_port)

    Logger.debug("GameSession session=#{state.session_id} releasing display=:#{state.display}")
    DisplayManager.release(state.display)

    :ok
  end

  # --- Helpers ---

  defp maximize_window(display_str, session_id, game_cmd, width, height) do
    with xdotool when xdotool != nil <- System.find_executable("xdotool"),
         xprop when xprop != nil <- System.find_executable("xprop") do
      # Find the game window by class name
      {wid_str, 0} =
        System.cmd(xdotool, ["search", "--limit", "1", "--class", game_cmd],
          env: [{"DISPLAY", display_str}]
        )

      wid = String.trim(wid_str)

      if wid != "" do
        # Remove window decorations via Motif WM hints
        System.cmd(xprop, ["-id", wid, "-f", "_MOTIF_WM_HINTS", "32c", "-set", "_MOTIF_WM_HINTS", "2, 0, 0, 0, 0"],
          env: [{"DISPLAY", display_str}]
        )

        Process.sleep(100)

        # Resize and move to fill the screen
        System.cmd(xdotool, ["windowsize", wid, to_string(width), to_string(height), "windowmove", wid, "0", "0"],
          env: [{"DISPLAY", display_str}]
        )

        Logger.debug("GameSession session=#{session_id} window #{wid} maximized to #{width}x#{height}")
      else
        Logger.debug("GameSession session=#{session_id} no visible window found to maximize")
      end
    else
      _ -> Logger.debug("GameSession session=#{session_id} xdotool/xprop not found, skipping maximize")
    end
  end

  defp via(session_id) do
    {:via, Registry, {Venanzio.SessionRegistry, session_id}}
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
end
