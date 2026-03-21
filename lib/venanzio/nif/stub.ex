defmodule Venanzio.NIF.Stub do
  @behaviour Venanzio.NIF

  require Logger

  @spec capture_frame(pos_integer(), pos_integer(), pos_integer()) :: {:ok, binary()}
  @impl true
  def capture_frame(display, width, height) do
    Logger.debug("NIF.Stub.capture_frame display=:#{display} size=#{width}x#{height}")
    # Solid blue RGBA frame: each pixel is <<0, 0, 255, 255>>
    pixel = <<0, 0, 255, 255>>
    frame = String.duplicate(pixel, width * height)
    Logger.debug("NIF.Stub.capture_frame produced #{byte_size(frame)} bytes")
    {:ok, frame}
  end

  @spec new_encoder(pos_integer(), pos_integer(), pos_integer()) :: {:ok, reference()}
  @impl true
  def new_encoder(width, height, bitrate) do
    ref = make_ref()

    Logger.debug(
      "NIF.Stub.new_encoder size=#{width}x#{height} bitrate=#{bitrate} ref=#{inspect(ref)}"
    )

    {:ok, ref}
  end

  @spec encode_frame(reference(), binary()) :: {:ok, [binary()]}
  @impl true
  def encode_frame(encoder, frame) do
    Logger.debug(
      "NIF.Stub.encode_frame encoder=#{inspect(encoder)} input=#{byte_size(frame)} bytes"
    )

    # Return a fake NAL unit (H.264 start code + fake IDR slice)
    nal = <<0, 0, 0, 1, 0x65, 0::size(64)>>
    Logger.debug("NIF.Stub.encode_frame produced 1 NAL unit (#{byte_size(nal)} bytes)")
    {:ok, [nal]}
  end

  @spec inject_key(pos_integer(), pos_integer(), boolean()) :: :ok
  @impl true
  def inject_key(display, keycode, press) do
    action = if press, do: "press", else: "release"
    Logger.debug("NIF.Stub.inject_key display=:#{display} keycode=#{keycode} action=#{action}")
    :ok
  end

  @spec inject_mouse(pos_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          :ok
  @impl true
  def inject_mouse(display, x, y, button) do
    Logger.debug("NIF.Stub.inject_mouse display=:#{display} pos=(#{x},#{y}) button=#{button}")
    :ok
  end

  @spec new_opus_encoder(pos_integer(), pos_integer()) :: {:ok, reference()}
  @impl true
  def new_opus_encoder(sample_rate, channels) do
    Logger.debug("NIF.Stub.new_opus_encoder rate=#{sample_rate} channels=#{channels}")
    {:ok, make_ref()}
  end

  @spec encode_audio(reference(), binary()) :: {:ok, binary()}
  @impl true
  def encode_audio(encoder, pcm_data) do
    Logger.debug(
      "NIF.Stub.encode_audio encoder=#{inspect(encoder)} input=#{byte_size(pcm_data)} bytes"
    )

    # Fake Opus silence frame
    {:ok, <<0xFC, 0xFF, 0xFE>>}
  end

  @spec force_keyframe(reference()) :: :ok
  @impl true
  def force_keyframe(encoder) do
    Logger.debug("NIF.Stub.force_keyframe encoder=#{inspect(encoder)}")
    :ok
  end

  @spec set_encoder_bitrate(reference(), pos_integer()) :: :ok
  @impl true
  def set_encoder_bitrate(encoder, bitrate) do
    Logger.debug("NIF.Stub.set_encoder_bitrate encoder=#{inspect(encoder)} bitrate=#{bitrate}")
    :ok
  end
end
