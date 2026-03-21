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

  describe "with real Xvfb — hardening" do
    @describetag :docker

    setup do
      session_id = Ecto.UUID.generate()

      on_exit(fn ->
        GameSession.stop(session_id)
      end)

      %{session_id: session_id}
    end

    test "idle timeout stops session after inactivity", %{session_id: session_id} do
      # Test config has session_idle_timeout_ms: 500
      {:ok, pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep"}}
        )

      ref = Process.monitor(pid)

      # Wait for idle timeout + check interval
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
      assert {:error, :not_found} = GameSession.lookup(session_id)
    end

    test "input resets idle timer", %{session_id: session_id} do
      {:ok, pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep"}}
        )

      # Send input before idle timeout to keep alive
      Process.sleep(300)
      GenServer.cast(pid, {:inject_input, %{"type" => "keydown", "key" => "a"}})

      # Original timeout would have fired by now (500ms), but input reset it
      Process.sleep(300)
      assert Process.alive?(pid)

      # Now let it expire
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
    end

    test "disconnect grace period keeps session alive briefly", %{session_id: session_id} do
      # Test config has session_disconnect_grace_ms: 200
      {:ok, pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep"}}
        )

      # Disconnect with current generation (0)
      :ok = GameSession.disconnect(session_id, 0)

      # Still alive during grace period
      Process.sleep(50)
      assert Process.alive?(pid)

      # Dead after grace period
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
    end
  end

  describe "lookup/1" do
    test "returns not_found for unknown session" do
      assert {:error, :not_found} = GameSession.lookup("nonexistent")
    end
  end
end
