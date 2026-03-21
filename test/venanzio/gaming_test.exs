defmodule Venanzio.GamingTest do
  use ExUnit.Case, async: false

  alias Venanzio.Gaming

  describe "start_session/1 and stop_session/1" do
    @describetag :docker

    setup do
      session_id = Ecto.UUID.generate()
      on_exit(fn -> Gaming.stop_session(session_id) end)
      %{session_id: session_id}
    end

    test "starts and stops a session", %{session_id: session_id} do
      assert {:ok, pid} = Gaming.start_session(%{session_id: session_id, game: "sleep"})
      assert Process.alive?(pid)

      assert {:ok, state} = Gaming.get_session(session_id)
      assert state.status == :running

      assert :ok = Gaming.stop_session(session_id)
      Process.sleep(50)
      assert {:error, :not_found} = Gaming.get_session(session_id)
    end

    test "returns conflict for duplicate session", %{session_id: session_id} do
      assert {:ok, _pid} = Gaming.start_session(%{session_id: session_id, game: "sleep"})
      assert {:error, :conflict} = Gaming.start_session(%{session_id: session_id, game: "sleep"})
    end

    test "generates session_id if not provided" do
      assert {:ok, pid} = Gaming.start_session(%{game: "sleep"})
      assert Process.alive?(pid)
      # Clean up — find the session via the supervisor
      DynamicSupervisor.terminate_child(Venanzio.SessionSupervisor, pid)
    end
  end

  describe "stop_session/1" do
    test "returns not_found for unknown session" do
      assert {:error, :not_found} = Gaming.stop_session("nonexistent")
    end
  end

  describe "get_session/1" do
    test "returns not_found for unknown session" do
      assert {:error, :not_found} = Gaming.get_session("nonexistent")
    end
  end
end
