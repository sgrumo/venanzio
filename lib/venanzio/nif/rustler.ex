defmodule Venanzio.NIF.Rustler do
  @behaviour Venanzio.NIF

  # Skip NIF compilation unless COMPILE_NIF=true (set in Docker/prod).
  # On macOS dev/test we use the Stub module instead.
  @compile_nif System.get_env("COMPILE_NIF") == "true"

  use Rustler,
    otp_app: :venanzio,
    crate: "venanzio_nif",
    skip_compilation?: not @compile_nif

  @spec capture_frame(pos_integer(), pos_integer(), pos_integer()) ::
          {:ok, binary()} | {:error, term()}
  @impl true
  def capture_frame(_display, _width, _height), do: :erlang.nif_error(:nif_not_loaded)

  @spec new_encoder(pos_integer(), pos_integer(), pos_integer()) ::
          {:ok, reference()} | {:error, term()}
  @impl true
  def new_encoder(_width, _height, _bitrate), do: :erlang.nif_error(:nif_not_loaded)

  @spec encode_frame(reference(), binary()) :: {:ok, [binary()]} | {:error, term()}
  @impl true
  def encode_frame(_encoder, _frame), do: :erlang.nif_error(:nif_not_loaded)

  @spec inject_key(pos_integer(), pos_integer(), boolean()) :: :ok | {:error, term()}
  @impl true
  def inject_key(_display, _keycode, _press), do: :erlang.nif_error(:nif_not_loaded)

  @spec inject_mouse(pos_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          :ok | {:error, term()}
  @impl true
  def inject_mouse(_display, _x, _y, _button), do: :erlang.nif_error(:nif_not_loaded)

  @spec new_opus_encoder(pos_integer(), pos_integer()) :: {:ok, reference()} | {:error, term()}
  @impl true
  def new_opus_encoder(_sample_rate, _channels), do: :erlang.nif_error(:nif_not_loaded)

  @spec encode_audio(reference(), binary()) :: {:ok, binary()} | {:error, term()}
  @impl true
  def encode_audio(_encoder, _pcm_data), do: :erlang.nif_error(:nif_not_loaded)

  @spec force_keyframe(reference()) :: :ok | {:error, term()}
  @impl true
  def force_keyframe(_encoder), do: :erlang.nif_error(:nif_not_loaded)

  @spec set_encoder_bitrate(reference(), pos_integer()) :: :ok | {:error, term()}
  @impl true
  def set_encoder_bitrate(_encoder, _bitrate), do: :erlang.nif_error(:nif_not_loaded)
end
