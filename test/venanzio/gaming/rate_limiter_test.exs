defmodule Venanzio.Gaming.RateLimiterTest do
  use ExUnit.Case, async: false

  alias Venanzio.Gaming.RateLimiter

  setup do
    # Clean up any leftover registered processes after each test
    on_exit(fn ->
      Venanzio.SessionRegistry
      |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
      |> Enum.each(fn {key, pid} ->
        if pid == self() do
          Registry.unregister(Venanzio.SessionRegistry, key)
        end
      end)
    end)

    :ok
  end

  test "allows first session for a user" do
    assert :ok = RateLimiter.check("user-1")
  end

  test "rejects when user exceeds per-user limit" do
    max = Application.get_env(:venanzio, :max_sessions_per_user, 2)

    # Register fake sessions for user
    for i <- 1..max do
      key = "fake-session-#{i}"
      {:ok, _} = Registry.register(Venanzio.SessionRegistry, key, "user-1")
    end

    assert {:error, :too_many_requests} = RateLimiter.check("user-1")
  end

  test "allows different users up to their individual limits" do
    {:ok, _} = Registry.register(Venanzio.SessionRegistry, "sess-u1", "user-1")

    # user-2 has no sessions yet
    assert :ok = RateLimiter.check("user-2")
  end

  test "rejects when node exceeds per-node limit" do
    max_node = Application.get_env(:venanzio, :max_sessions_per_node, 10)

    # Start enough real supervised children to hit the node limit
    pids =
      for i <- 1..max_node do
        {:ok, pid} =
          DynamicSupervisor.start_child(
            Venanzio.SessionSupervisor,
            %{id: {Agent, i}, start: {Agent, :start_link, [fn -> nil end]}}
          )

        pid
      end

    assert {:error, :too_many_requests} = RateLimiter.check("new-user")

    # Cleanup
    Enum.each(pids, &DynamicSupervisor.terminate_child(Venanzio.SessionSupervisor, &1))
  end

  test "allows after session is released" do
    max = Application.get_env(:venanzio, :max_sessions_per_user, 2)

    keys =
      for i <- 1..max do
        key = "fake-release-#{i}"
        {:ok, _} = Registry.register(Venanzio.SessionRegistry, key, "user-release")
        key
      end

    assert {:error, :too_many_requests} = RateLimiter.check("user-release")

    # Unregister one
    [first_key | _] = keys
    Registry.unregister(Venanzio.SessionRegistry, first_key)

    assert :ok = RateLimiter.check("user-release")
  end
end
