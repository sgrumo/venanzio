defmodule Venanzio.Gaming.PipelineTest do
  use ExUnit.Case, async: false

  alias Venanzio.Gaming.GameSession

  describe "capture-encode loop (stub NIFs)" do
    @describetag :docker

    setup do
      session_id = Ecto.UUID.generate()

      on_exit(fn ->
        GameSession.stop(session_id)
      end)

      %{session_id: session_id}
    end

    test "produces NAL units to sink_pid", %{session_id: session_id} do
      {:ok, _pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep", sink_pid: self()}}
        )

      # Should receive at least one NAL unit within 200ms (6 ticks at 33ms)
      assert_receive {:nal_units, nals, _timestamp}, 500

      assert is_list(nals)
      assert length(nals) > 0

      Enum.each(nals, fn nal ->
        assert is_binary(nal)
      end)
    end

    test "produces multiple frames over time", %{session_id: session_id} do
      {:ok, _pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep", sink_pid: self()}}
        )

      # Collect frames for 200ms — should get at least 3
      Process.sleep(200)

      frames = collect_nal_messages()
      assert length(frames) >= 3, "Expected at least 3 frames, got #{length(frames)}"
    end

    test "frame_count increments in state", %{session_id: session_id} do
      {:ok, _pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep", sink_pid: self()}}
        )

      # Wait for some frames
      Process.sleep(200)

      {:ok, state} = GameSession.get_state(session_id)
      assert state.frame_count > 0
    end

    test "no message queue buildup", %{session_id: session_id} do
      {:ok, pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep", sink_pid: self()}}
        )

      # Run for 500ms, drain our mailbox periodically
      for _ <- 1..5 do
        Process.sleep(100)
        collect_nal_messages()
      end

      # GameSession's message queue should be near-zero
      {:message_queue_len, queue_len} = Process.info(pid, :message_queue_len)

      assert queue_len < 5,
             "Message queue has #{queue_len} messages — possible buildup"
    end

    test "works without sink_pid (no crash)", %{session_id: session_id} do
      {:ok, pid} =
        DynamicSupervisor.start_child(
          Venanzio.SessionSupervisor,
          {GameSession, %{session_id: session_id, game: "sleep"}}
        )

      # Let it run a few ticks without a sink — should not crash
      Process.sleep(150)
      assert Process.alive?(pid)

      {:ok, state} = GameSession.get_state(session_id)
      assert state.frame_count > 0
    end
  end

  defp collect_nal_messages(acc \\ []) do
    receive do
      {:nal_units, _nals, _ts} = msg -> collect_nal_messages([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
