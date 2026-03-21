defmodule VenanzioWeb.UserSocket do
  use Phoenix.Socket

  require Logger

  channel "session:*", VenanzioWeb.SessionChannel

  @impl true
  @spec connect(map(), Phoenix.Socket.t(), map()) :: {:ok, Phoenix.Socket.t()} | :error
  def connect(%{"token" => token}, socket, _connect_info) do
    token_verifier = Application.fetch_env!(:venanzio, :token_verifier)

    case token_verifier.verify(token) do
      {:ok, claims} ->
        Logger.debug("UserSocket connected user=#{claims["sub"]}")

        socket =
          socket
          |> assign(:user_id, claims["sub"])
          |> assign(:claims, claims)

        {:ok, socket}

      {:error, reason} ->
        Logger.debug("UserSocket connection rejected: #{inspect(reason)}")
        :error
    end
  end

  def connect(_params, _socket, _connect_info) do
    Logger.debug("UserSocket connection rejected: missing token")
    :error
  end

  @impl true
  @spec id(Phoenix.Socket.t()) :: String.t()
  def id(socket), do: "user_socket:#{socket.assigns.user_id}"
end
