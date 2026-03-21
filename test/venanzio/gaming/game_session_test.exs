defmodule Venanzio.Gaming.GameSessionTest do
  use ExUnit.Case, async: false

  alias Venanzio.Gaming.GameSession

  describe "with real Xvfb" do
    @describetag :docker

    setup do
      session_id = Ecto.UUID.generate()

      on_exit(fn ->
        GameSession.stop(session_id)
      end)

      %{session_id: session_id}
    end

    test "starts, registers, and stops", %{session_id: session_id} do
      {:ok, pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep"}}
        )

      assert Process.alive?(pid)

      # Registered in SessionRegistry
      assert {:ok, ^pid} = GameSession.lookup(session_id)

      # Can get state
      {:ok, state} = GameSession.get_state(session_id)
      assert state.session_id == session_id
      assert state.status == :running
      assert is_integer(state.display)

      # Stop
      :ok = GameSession.stop(session_id)
      Process.sleep(50)

      assert {:error, :not_found} = GameSession.lookup(session_id)
    end

    test "rejects duplicate session ID", %{session_id: session_id} do
      {:ok, _pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep"}}
        )

      assert {:error, {:already_started, _}} =
               DynamicSupervisor.start_child(
                 Venanzio.SessionSupervisor,
                 {GameSession, %{session_id: session_id, game: "sleep"}}
               )
    end
  end

  describe "lookup/1" do
    test "returns not_found for unknown session" do
      assert {:error, :not_found} = GameSession.lookup("nonexistent")
    end
  end
end
