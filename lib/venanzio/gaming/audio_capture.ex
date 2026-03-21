defmodule Venanzio.Gaming.AudioCapture do
  use GenServer

  require Logger

  @sample_rate 48_000
  @channels 2
  @frame_size 960
  # 960 samples * 2 channels * 2 bytes (s16le) = 3840 bytes per 20ms frame
  @frame_bytes @frame_size * @channels * 2

  defstruct [
    :session_id,
    :sink_pid,
    :pipe_path,
    :reader_port,
    :display,
    :buffer
  ]

  @type t :: %__MODULE__{
          session_id: String.t(),
          sink_pid: pid() | nil,
          pipe_path: String.t() | nil,
          reader_port: port() | nil,
          display: pos_integer(),
          buffer: binary()
        }

  # --- Client API ---

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(attrs) do
    GenServer.start_link(__MODULE__, attrs)
  end

  @spec stop(pid()) :: :ok
  def stop(pid) do
    GenServer.stop(pid, :normal)
  end

  # --- Server Callbacks ---

  @impl true
  def init(attrs) do
    session_id = Map.fetch!(attrs, :session_id)
    display = Map.fetch!(attrs, :display)
    sink_pid = Map.fetch!(attrs, :sink_pid)

    Logger.info("AudioCapture init session=#{session_id} display=:#{display}")
    Process.flag(:trap_exit, true)

    state = %__MODULE__{
      session_id: session_id,
      sink_pid: sink_pid,
      display: display,
      buffer: <<>>
    }

    {:ok, state, {:continue, :start_capture}}
  end

  @impl true
  def handle_continue(:start_capture, state) do
    pipe_path = "/tmp/venanzio_audio_#{state.display}"

    # Create named pipe (remove stale one first)
    _rm = File.rm(pipe_path)

    case System.cmd("mkfifo", [pipe_path], stderr_to_stdout: true) do
      {_, 0} ->
        Logger.debug("AudioCapture session=#{state.session_id} created pipe #{pipe_path}")

      {err, code} ->
        Logger.error(
          "AudioCapture session=#{state.session_id} mkfifo failed code=#{code}: #{err}"
        )
    end

    # Load PulseAudio pipe-sink module for this session.
    # The game's PULSE_SINK env var routes audio here.
    sink_name = "venanzio_#{state.display}"

    _result =
      System.cmd(
        "pactl",
        [
          "load-module",
          "module-pipe-sink",
          "file=#{pipe_path}",
          "sink_name=#{sink_name}",
          "format=s16le",
          "rate=#{@sample_rate}",
          "channels=#{@channels}"
        ],
        stderr_to_stdout: true
      )

    Logger.debug("AudioCapture session=#{state.session_id} loaded pipe-sink #{sink_name}")

    # Open the pipe for reading — cat will block until the sink writes
    cat_path = System.find_executable("cat") || "/usr/bin/cat"

    reader_port =
      Port.open(
        {:spawn_executable, cat_path},
        [:binary, :exit_status, args: [pipe_path]]
      )

    Logger.info("AudioCapture session=#{state.session_id} reading from #{pipe_path}")

    {:noreply, %{state | pipe_path: pipe_path, reader_port: reader_port}}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{reader_port: port} = state) do
    buffer = state.buffer <> data
    {frames, remaining} = extract_frames(buffer)

    for frame <- frames do
      send(state.sink_pid, {:audio_pcm, frame, System.monotonic_time(:millisecond)})
    end

    {:noreply, %{state | buffer: remaining}}
  end

  def handle_info({port, {:exit_status, code}}, %{reader_port: port} = state) do
    Logger.warning("AudioCapture session=#{state.session_id} reader exited code=#{code}")
    {:noreply, %{state | reader_port: nil}}
  end

  def handle_info(msg, state) do
    Logger.debug("AudioCapture session=#{state.session_id} unexpected: #{inspect(msg)}")
    {:noreply, state}
  end

  @impl true
  def terminate(reason, state) do
    Logger.info("AudioCapture session=#{state.session_id} terminating reason=#{inspect(reason)}")

    if state.reader_port && Port.info(state.reader_port) != nil do
      Port.close(state.reader_port)
    end

    _rm = if state.pipe_path, do: File.rm(state.pipe_path)

    :ok
  end

  # --- Helpers ---

  defp extract_frames(buffer) when byte_size(buffer) < @frame_bytes, do: {[], buffer}

  defp extract_frames(buffer) do
    <<frame::binary-size(@frame_bytes), rest::binary>> = buffer
    {more_frames, remaining} = extract_frames(rest)
    {[frame | more_frames], remaining}
  end
end
