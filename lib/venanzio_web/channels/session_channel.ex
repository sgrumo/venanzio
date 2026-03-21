defmodule VenanzioWeb.SessionChannel do
  use VenanzioWeb, :channel

  require Logger

  alias Venanzio.Gaming
  alias Venanzio.Gaming.GameSession
  alias Venanzio.Gaming.WebRTCBridge

  @impl true
  @spec join(String.t(), map(), Phoenix.Socket.t()) ::
          {:ok, Phoenix.Socket.t()}
  def join("session:" <> session_id, params, socket) do
    game = Map.get(params, "game", "xterm")

    Logger.info(
      "SessionChannel join session=#{session_id} user=#{socket.assigns.user_id} game=#{game}"
    )

    socket =
      socket
      |> assign(:session_id, session_id)
      |> assign(:game, game)
      |> assign(:bridge, nil)
      |> assign(:sink_generation, 0)

    {:ok, socket}
  end

  @impl true
  @spec handle_in(String.t(), map(), Phoenix.Socket.t()) ::
          {:reply, {:ok, map()} | {:error, map()}, Phoenix.Socket.t()}
          | {:noreply, Phoenix.Socket.t()}
  def handle_in("sdp_offer", %{"sdp" => sdp}, socket) do
    session_id = socket.assigns.session_id
    Logger.debug("SessionChannel session=#{session_id} received sdp_offer")

    # Create bridge + session on first sdp_offer (lazy init)
    socket = ensure_session_started(socket)
    bridge = socket.assigns.bridge

    case WebRTCBridge.set_remote_description(bridge, sdp) do
      {:ok, answer_json} ->
        Logger.debug("SessionChannel session=#{session_id} sending sdp_answer")
        {:reply, {:ok, %{sdp: answer_json}}, socket}

      {:error, reason} ->
        Logger.warning(
          "SessionChannel session=#{session_id} sdp_offer failed: #{inspect(reason)}"
        )

        {:reply, {:error, %{reason: "sdp_failed"}}, socket}
    end
  end

  def handle_in("ice_candidate", %{"candidate" => candidate}, socket) do
    session_id = socket.assigns.session_id
    Logger.debug("SessionChannel session=#{session_id} received ice_candidate")

    _result =
      if bridge = socket.assigns.bridge do
        WebRTCBridge.add_ice_candidate(bridge, candidate)
      end

    {:noreply, socket}
  end

  def handle_in("input", payload, socket) do
    session_id = socket.assigns.session_id
    Logger.debug("SessionChannel session=#{session_id} received input type=#{payload["type"]}")

    case GameSession.lookup(session_id) do
      {:ok, pid} ->
        GenServer.cast(pid, {:inject_input, payload})

      {:error, :not_found} ->
        Logger.warning("SessionChannel session=#{session_id} input but session not found")
    end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:network_stats, _session_id, stats}, socket) do
    push(socket, "network_stats", stats)
    {:noreply, socket}
  end

  def handle_info({:ice_candidate, _session_id, candidate_json}, socket) do
    Logger.debug(
      "SessionChannel session=#{socket.assigns.session_id} pushing server ice_candidate"
    )

    push(socket, "ice_candidate", %{candidate: candidate_json})
    {:noreply, socket}
  end

  def handle_info(msg, socket) do
    Logger.debug(
      "SessionChannel session=#{socket.assigns.session_id} unexpected: #{inspect(msg)}"
    )

    {:noreply, socket}
  end

  @impl true
  def terminate(reason, socket) do
    session_id = socket.assigns[:session_id]
    Logger.info("SessionChannel session=#{session_id} terminated reason=#{inspect(reason)}")

    if bridge = socket.assigns[:bridge] do
      if Process.alive?(bridge), do: GenServer.stop(bridge)
    end

    # Start disconnect grace period instead of immediate kill.
    # If the client reconnects before the grace period expires,
    # set_sink_pid will increment the generation and cancel the timeout.
    _result =
      if session_id do
        sink_generation = socket.assigns[:sink_generation] || 0
        GameSession.disconnect(session_id, sink_generation)
      end

    :ok
  end

  # --- Private ---

  defp ensure_session_started(socket) do
    if socket.assigns.bridge do
      socket
    else
      session_id = socket.assigns.session_id
      game = socket.assigns.game
      user_id = socket.assigns.user_id

      # Start WebRTC bridge (notify_pid = this channel process)
      {:ok, bridge} =
        WebRTCBridge.start_link(%{
          session_id: session_id,
          notify_pid: self()
        })

      # Start game session with bridge as video sink
      {socket, _result} =
        case Gaming.start_session(%{
               session_id: session_id,
               game: game,
               sink_pid: bridge,
               user_id: user_id
             }) do
          {:ok, _pid} ->
            Logger.info("SessionChannel session=#{session_id} session started")
            wire_bridge_to_session(bridge, session_id)
            {socket, :ok}

          {:error, :conflict} ->
            Logger.info("SessionChannel session=#{session_id} session exists, updating sink")
            wire_bridge_to_session(bridge, session_id)

            case GameSession.set_sink_pid(session_id, bridge) do
              {:ok, gen} -> {assign(socket, :sink_generation, gen), :ok}
              {:error, _} = err -> {socket, err}
            end

          {:error, reason} ->
            Logger.error(
              "SessionChannel session=#{session_id} session start failed: #{inspect(reason)}"
            )

            {socket, {:error, reason}}
        end

      assign(socket, :bridge, bridge)
    end
  end

  defp wire_bridge_to_session(bridge, session_id) do
    case GameSession.lookup(session_id) do
      {:ok, game_pid} -> WebRTCBridge.set_game_session_pid(bridge, game_pid)
      _ -> :ok
    end
  end
end
