defmodule VenanzioWeb.SessionChannel do
  use VenanzioWeb, :channel

  require Logger

  alias Venanzio.Gaming
  alias Venanzio.Gaming.GameSession
  alias Venanzio.Gaming.WebRTCBridge

  @impl true
  @spec join(String.t(), map(), Phoenix.Socket.t()) ::
          {:ok, Phoenix.Socket.t()} | {:error, map()}
  def join("session:" <> session_id, params, socket) do
    game = Map.get(params, "game", "xterm")
    Logger.info("SessionChannel join session=#{session_id} user=#{socket.assigns.user_id} game=#{game}")

    # Start WebRTC bridge (notify_pid = this channel process for ICE candidates)
    {:ok, bridge} =
      WebRTCBridge.start_link(%{
        session_id: session_id,
        notify_pid: self()
      })

    # Start game session with bridge as the video sink
    case Gaming.start_session(%{session_id: session_id, game: game, sink_pid: bridge}) do
      {:ok, _pid} ->
        Logger.info("SessionChannel session=#{session_id} started")

        socket =
          socket
          |> assign(:session_id, session_id)
          |> assign(:bridge, bridge)

        {:ok, socket}

      {:error, :conflict} ->
        # Session already exists — join the existing one
        Logger.info("SessionChannel session=#{session_id} joining existing")

        socket =
          socket
          |> assign(:session_id, session_id)
          |> assign(:bridge, bridge)

        {:ok, socket}

      {:error, reason} ->
        Logger.error("SessionChannel session=#{session_id} start failed: #{inspect(reason)}")
        GenServer.stop(bridge)
        {:error, %{reason: "session_start_failed"}}
    end
  end

  @impl true
  @spec handle_in(String.t(), map(), Phoenix.Socket.t()) ::
          {:reply, {:ok, map()} | {:error, map()}, Phoenix.Socket.t()}
          | {:noreply, Phoenix.Socket.t()}
  def handle_in("sdp_offer", %{"sdp" => sdp}, socket) do
    session_id = socket.assigns.session_id
    bridge = socket.assigns.bridge
    Logger.debug("SessionChannel session=#{session_id} received sdp_offer")

    case WebRTCBridge.set_remote_description(bridge, sdp) do
      {:ok, answer_json} ->
        Logger.debug("SessionChannel session=#{session_id} sending sdp_answer")
        {:reply, {:ok, %{sdp: answer_json}}, socket}

      {:error, reason} ->
        Logger.warning("SessionChannel session=#{session_id} sdp_offer failed: #{inspect(reason)}")
        {:reply, {:error, %{reason: "sdp_failed"}}, socket}
    end
  end

  def handle_in("ice_candidate", %{"candidate" => candidate}, socket) do
    session_id = socket.assigns.session_id
    bridge = socket.assigns.bridge
    Logger.debug("SessionChannel session=#{session_id} received ice_candidate")

    WebRTCBridge.add_ice_candidate(bridge, candidate)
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
  def handle_info({:ice_candidate, _session_id, candidate_json}, socket) do
    Logger.debug("SessionChannel session=#{socket.assigns.session_id} pushing server ice_candidate")
    push(socket, "ice_candidate", %{candidate: candidate_json})
    {:noreply, socket}
  end

  def handle_info(msg, socket) do
    Logger.debug("SessionChannel session=#{socket.assigns.session_id} unexpected: #{inspect(msg)}")
    {:noreply, socket}
  end

  @impl true
  def terminate(reason, socket) do
    session_id = socket.assigns[:session_id]
    Logger.info("SessionChannel session=#{session_id} terminated reason=#{inspect(reason)}")

    if bridge = socket.assigns[:bridge] do
      if Process.alive?(bridge), do: GenServer.stop(bridge)
    end

    if session_id do
      Gaming.stop_session(session_id)
    end

    :ok
  end
end
