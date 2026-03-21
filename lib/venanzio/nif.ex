defmodule Venanzio.NIF do
  @type encoder :: reference()
  @type rgba_frame :: binary()
  @type nal_units :: [binary()]

  @callback capture_frame(
              display :: pos_integer(),
              width :: pos_integer(),
              height :: pos_integer()
            ) ::
              {:ok, rgba_frame()} | {:error, term()}

  @callback new_encoder(width :: pos_integer(), height :: pos_integer(), bitrate :: pos_integer()) ::
              {:ok, encoder()} | {:error, term()}

  @callback encode_frame(encoder(), rgba_frame()) ::
              {:ok, nal_units()} | {:error, term()}

  @callback inject_key(display :: pos_integer(), keycode :: pos_integer(), press :: boolean()) ::
              :ok | {:error, term()}

  @callback inject_mouse(
              display :: pos_integer(),
              x :: non_neg_integer(),
              y :: non_neg_integer(),
              button :: non_neg_integer()
            ) :: :ok | {:error, term()}

  @type opus_encoder :: reference()

  @callback new_opus_encoder(sample_rate :: pos_integer(), channels :: pos_integer()) ::
              {:ok, opus_encoder()} | {:error, term()}

  @callback encode_audio(opus_encoder(), pcm_data :: binary()) ::
              {:ok, binary()} | {:error, term()}

  @callback force_keyframe(encoder()) :: :ok | {:error, term()}

  @callback set_encoder_bitrate(encoder(), bitrate :: pos_integer()) :: :ok | {:error, term()}

  @spec impl() :: module()
  def impl do
    Application.fetch_env!(:venanzio, :nif_module)
  end
end
