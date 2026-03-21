defmodule Venanzio.Gaming.TelemetryTest do
  use ExUnit.Case, async: true

  alias Venanzio.Gaming.Telemetry

  setup do
    ref = make_ref()
    test_pid = self()

    handler_id = "test-#{inspect(ref)}"

    events = [
      [:venanzio, :session, :start],
      [:venanzio, :session, :stop],
      [:venanzio, :frame, :capture],
      [:venanzio, :frame, :encode],
      [:venanzio, :frame, :drop],
      [:venanzio, :webrtc, :state_change]
    ]

    :telemetry.attach_many(
      handler_id,
      events,
      fn event, measurements, metadata, _config ->
        send(test_pid, {:telemetry_event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok
  end

  test "session_start emits correct event" do
    Telemetry.session_start("sess-1", "doom")

    assert_receive {:telemetry_event, [:venanzio, :session, :start], measurements, metadata}
    assert is_integer(measurements.system_time)
    assert metadata.session_id == "sess-1"
    assert metadata.game == "doom"
  end

  test "session_stop emits correct event" do
    Telemetry.session_stop("sess-1", :normal, 5000, 150)

    assert_receive {:telemetry_event, [:venanzio, :session, :stop], measurements, metadata}
    assert measurements.duration == 5000
    assert measurements.frame_count == 150
    assert metadata.session_id == "sess-1"
    assert metadata.reason == :normal
  end

  test "frame_capture emits correct event" do
    Telemetry.frame_capture("sess-1", 1200)

    assert_receive {:telemetry_event, [:venanzio, :frame, :capture], measurements, metadata}
    assert measurements.duration == 1200
    assert metadata.session_id == "sess-1"
  end

  test "frame_encode emits correct event" do
    Telemetry.frame_encode("sess-1", 3400)

    assert_receive {:telemetry_event, [:venanzio, :frame, :encode], measurements, metadata}
    assert measurements.duration == 3400
    assert metadata.session_id == "sess-1"
  end

  test "frame_drop emits correct event" do
    Telemetry.frame_drop("sess-1", :encode)

    assert_receive {:telemetry_event, [:venanzio, :frame, :drop], measurements, metadata}
    assert measurements == %{}
    assert metadata.session_id == "sess-1"
    assert metadata.stage == :encode
  end

  test "webrtc_state_change emits correct event" do
    Telemetry.webrtc_state_change("sess-1", :new, :connected)

    assert_receive {:telemetry_event, [:venanzio, :webrtc, :state_change], measurements, metadata}
    assert measurements == %{}
    assert metadata.session_id == "sess-1"
    assert metadata.old_state == :new
    assert metadata.new_state == :connected
  end
end
