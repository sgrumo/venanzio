defmodule Venanzio.Gaming do
  @spec start_session(map()) :: {:ok, pid()} | Venanzio.Errors.t()
  def start_session(attrs) do
    session_id = Map.get_lazy(attrs, :session_id, &generate_id/0)
    attrs = Map.put(attrs, :session_id, session_id)

    case DynamicSupervisor.start_child(
           Venanzio.SessionSupervisor,
           {Venanzio.Gaming.GameSession, attrs}
         ) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, _pid}} -> {:error, :conflict}
      {:error, reason} -> {:error, :internal_server_error, reason}
    end
  end

  @spec stop_session(String.t()) :: :ok | Venanzio.Errors.t()
  def stop_session(session_id) do
    Venanzio.Gaming.GameSession.stop(session_id)
  end

  @spec get_session(String.t()) :: {:ok, Venanzio.Gaming.GameSession.t()} | Venanzio.Errors.t()
  def get_session(session_id) do
    Venanzio.Gaming.GameSession.get_state(session_id)
  end

  defp generate_id do
    Ecto.UUID.generate()
  end
end
