defmodule VenanzioWeb.Plugs.Authenticate do
  @behaviour Plug

  import Plug.Conn

  @impl true
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl true
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(conn, _opts) do
    token_verifier = Application.fetch_env!(:venanzio, :token_verifier)

    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, claims} <- token_verifier.verify(token) do
      conn
      |> assign(:current_user_id, claims["sub"])
      |> assign(:claims, claims)
    else
      _ ->
        conn
        |> put_status(:unauthorized)
        |> Phoenix.Controller.json(%{errors: %{detail: "Unauthorized"}})
        |> halt()
    end
  end
end
