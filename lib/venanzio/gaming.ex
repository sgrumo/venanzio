defmodule Venanzio.Gaming do
  require Logger

  alias Venanzio.Gaming.RateLimiter

  @spec start_session(map()) :: {:ok, pid()} | Venanzio.Errors.t()
  def start_session(attrs) do
    session_id = Map.get_lazy(attrs, :session_id, &generate_id/0)
    user_id = Map.get(attrs, :user_id)
    attrs = Map.put(attrs, :session_id, session_id)

    Logger.debug(
      "Gaming.start_session session=#{session_id} attrs=#{inspect(Map.delete(attrs, :session_id))}"
    )

    with :ok <- check_rate_limit(user_id) do
      case DynamicSupervisor.start_child(
             Venanzio.SessionSupervisor,
             {Venanzio.Gaming.GameSession, attrs}
           ) do
        {:ok, pid} ->
          Logger.info("Gaming.start_session session=#{session_id} started pid=#{inspect(pid)}")
          {:ok, pid}

        {:error, {:already_started, _pid}} ->
          Logger.warning("Gaming.start_session session=#{session_id} conflict (already started)")
          {:error, :conflict}

        {:error, reason} ->
          Logger.error(
            "Gaming.start_session session=#{session_id} failed reason=#{inspect(reason)}"
          )

          {:error, :internal_server_error, reason}
      end
    end
  end

  defp check_rate_limit(nil), do: :ok

  defp check_rate_limit(user_id) do
    case RateLimiter.check(user_id) do
      :ok -> :ok
      {:error, :too_many_requests} = error -> error
    end
  end

  @spec stop_session(String.t()) :: :ok | Venanzio.Errors.t()
  def stop_session(session_id) do
    Logger.debug("Gaming.stop_session session=#{session_id}")
    Venanzio.Gaming.GameSession.stop(session_id)
  end

  @spec get_session(String.t()) :: {:ok, Venanzio.Gaming.GameSession.t()} | Venanzio.Errors.t()
  def get_session(session_id) do
    Logger.debug("Gaming.get_session session=#{session_id}")
    Venanzio.Gaming.GameSession.get_state(session_id)
  end

  defp generate_id do
    id = Ecto.UUID.generate()
    Logger.debug("Gaming generated session_id=#{id}")
    id
  end
end
