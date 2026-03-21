defmodule Venanzio.Gaming.RateLimiter do
  @spec check(String.t()) :: :ok | {:error, :too_many_requests}
  def check(user_id) do
    max_per_user = Application.get_env(:venanzio, :max_sessions_per_user, 1)
    max_per_node = Application.get_env(:venanzio, :max_sessions_per_node, 50)

    user_count = count_user_sessions(user_id)
    node_count = count_node_sessions()

    cond do
      user_count >= max_per_user -> {:error, :too_many_requests}
      node_count >= max_per_node -> {:error, :too_many_requests}
      true -> :ok
    end
  end

  @spec count_user_sessions(String.t()) :: non_neg_integer()
  defp count_user_sessions(user_id) do
    Venanzio.SessionRegistry
    |> Registry.select([{{:_, :_, :"$1"}, [{:==, :"$1", user_id}], [true]}])
    |> length()
  end

  @spec count_node_sessions() :: non_neg_integer()
  defp count_node_sessions do
    %{active: count} = DynamicSupervisor.count_children(Venanzio.SessionSupervisor)
    count
  end
end
