defmodule Venanzio.Gaming.Telemetry do
  @spec session_start(String.t(), String.t()) :: :ok
  def session_start(session_id, game) do
    :telemetry.execute(
      [:venanzio, :session, :start],
      %{system_time: System.system_time()},
      %{session_id: session_id, game: game}
    )
  end

  @spec session_stop(String.t(), atom(), non_neg_integer(), non_neg_integer()) :: :ok
  def session_stop(session_id, reason, duration, frame_count) do
    :telemetry.execute(
      [:venanzio, :session, :stop],
      %{duration: duration, frame_count: frame_count},
      %{session_id: session_id, reason: reason}
    )
  end

  @spec frame_capture(String.t(), non_neg_integer()) :: :ok
  def frame_capture(session_id, duration) do
    :telemetry.execute(
      [:venanzio, :frame, :capture],
      %{duration: duration},
      %{session_id: session_id}
    )
  end

  @spec frame_encode(String.t(), non_neg_integer()) :: :ok
  def frame_encode(session_id, duration) do
    :telemetry.execute(
      [:venanzio, :frame, :encode],
      %{duration: duration},
      %{session_id: session_id}
    )
  end

  @spec frame_drop(String.t(), atom()) :: :ok
  def frame_drop(session_id, stage) do
    :telemetry.execute(
      [:venanzio, :frame, :drop],
      %{},
      %{session_id: session_id, stage: stage}
    )
  end

  @spec webrtc_state_change(String.t(), atom(), atom()) :: :ok
  def webrtc_state_change(session_id, old_state, new_state) do
    :telemetry.execute(
      [:venanzio, :webrtc, :state_change],
      %{},
      %{session_id: session_id, old_state: old_state, new_state: new_state}
    )
  end

  @spec rtcp_pli(String.t()) :: :ok
  def rtcp_pli(session_id) do
    :telemetry.execute([:venanzio, :rtcp, :pli], %{}, %{session_id: session_id})
  end

  @spec rtcp_nack(String.t(), non_neg_integer()) :: :ok
  def rtcp_nack(session_id, nacked_count) do
    :telemetry.execute(
      [:venanzio, :rtcp, :nack],
      %{nacked_count: nacked_count},
      %{session_id: session_id}
    )
  end

  @spec rtcp_receiver_report(String.t(), map()) :: :ok
  def rtcp_receiver_report(session_id, metrics) do
    :telemetry.execute([:venanzio, :rtcp, :receiver_report], metrics, %{session_id: session_id})
  end

  @spec audio_encode(String.t(), non_neg_integer()) :: :ok
  def audio_encode(session_id, duration) do
    :telemetry.execute([:venanzio, :audio, :encode], %{duration: duration}, %{
      session_id: session_id
    })
  end

  @spec bitrate_change(String.t(), non_neg_integer(), non_neg_integer()) :: :ok
  def bitrate_change(session_id, old_bitrate, new_bitrate) do
    :telemetry.execute(
      [:venanzio, :rtcp, :bitrate_change],
      %{old_bitrate: old_bitrate, new_bitrate: new_bitrate},
      %{session_id: session_id}
    )
  end
end
