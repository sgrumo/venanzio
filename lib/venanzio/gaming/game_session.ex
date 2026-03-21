defmodule Venanzio.Gaming.GameSession do
  use GenServer, restart: :temporary

  require Logger

  defstruct [:session_id, :display, :xvfb_port, :game_port, :game_cmd, :status]

  @type t :: %__MODULE__{
          session_id: String.t(),
          display: pos_integer(),
          xvfb_port: port() | nil,
          game_port: port() | nil,
          game_cmd: String.t(),
          status: :starting | :running | :stopping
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

    Logger.info("GameSession init session=#{session_id} game=#{game_cmd}")
    Process.flag(:trap_exit, true)

    case Venanzio.Gaming.DisplayManager.allocate() do
      {:ok, display} ->
        Logger.debug("GameSession session=#{session_id} allocated display=:#{display}")

        state = %__MODULE__{
          session_id: session_id,
          display: display,
          game_cmd: game_cmd,
          status: :starting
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
        [:binary, :exit_status, args: [display_str, "-screen", "0", "1280x720x24"]]
      )

    Logger.debug("GameSession session=#{state.session_id} Xvfb port=#{inspect(xvfb_port)}, waiting 100ms for socket")

    # Give Xvfb a moment to create the socket
    Process.sleep(100)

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

    {:noreply, %{state | game_port: game_port, status: :running}}
  end

  @impl true
  def handle_call(:get_state, _from, state), do: {:reply, state, state}

  @impl true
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
    Logger.info("GameSession session=#{state.session_id} terminating reason=#{inspect(reason)}")

    Logger.debug("GameSession session=#{state.session_id} killing game port=#{inspect(state.game_port)}")
    kill_port(state.game_port)

    Logger.debug("GameSession session=#{state.session_id} killing Xvfb port=#{inspect(state.xvfb_port)}")
    kill_port(state.xvfb_port)

    Logger.debug("GameSession session=#{state.session_id} releasing display=:#{state.display}")
    Venanzio.Gaming.DisplayManager.release(state.display)

    :ok
  end

  # --- Helpers ---

  defp via(session_id) do
    {:via, Registry, {Venanzio.SessionRegistry, session_id}}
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
