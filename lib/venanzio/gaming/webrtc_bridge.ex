defmodule Venanzio.Gaming.WebRTCBridge do
  use GenServer

  require Logger

  alias ExWebRTC.ICECandidate
  alias ExWebRTC.MediaStreamTrack
  alias ExWebRTC.PeerConnection
  alias ExWebRTC.SessionDescription

  @rtp_clock_rate 90_000
  @frames_per_second 30
  @ticks_per_frame div(@rtp_clock_rate, @frames_per_second)

  defstruct [
    :session_id,
    :pc,
    :track,
    :sender_id,
    :notify_pid,
    :seq_num,
    :timestamp,
    :ssrc,
    :connection_state
  ]

  @type t :: %__MODULE__{
          session_id: String.t(),
          pc: pid() | nil,
          track: MediaStreamTrack.t() | nil,
          sender_id: non_neg_integer() | nil,
          notify_pid: pid() | nil,
          seq_num: non_neg_integer(),
          timestamp: non_neg_integer(),
          ssrc: non_neg_integer(),
          connection_state: atom()
        }

  # --- Client API ---

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(attrs) do
    GenServer.start_link(__MODULE__, attrs)
  end

  @spec set_remote_description(pid(), map()) :: {:ok, map()} | {:error, term()}
  def set_remote_description(bridge, sdp_json) do
    GenServer.call(bridge, {:set_remote_description, sdp_json})
  end

  @spec add_ice_candidate(pid(), map()) :: :ok | {:error, term()}
  def add_ice_candidate(bridge, candidate_json) do
    GenServer.call(bridge, {:add_ice_candidate, candidate_json})
  end

  @spec get_local_description(pid()) :: {:ok, map()} | {:error, term()}
  def get_local_description(bridge) do
    GenServer.call(bridge, :get_local_description)
  end

  # --- Server Callbacks ---

  @impl true
  def init(attrs) do
    session_id = Map.fetch!(attrs, :session_id)
    notify_pid = Map.get(attrs, :notify_pid)

    Logger.info("WebRTCBridge init session=#{session_id}")

    ice_opts = Application.get_env(:venanzio, :ice_config, [])

    pc_opts =
      [controlling_process: self()]
      |> Keyword.merge(ice_opts)

    {:ok, pc} = PeerConnection.start_link(pc_opts)
    Logger.debug("WebRTCBridge session=#{session_id} PeerConnection started pid=#{inspect(pc)}")

    track = MediaStreamTrack.new(:video)
    {:ok, sender} = PeerConnection.add_track(pc, track)

    Logger.debug(
      "WebRTCBridge session=#{session_id} video track added id=#{track.id} sender=#{sender.id}"
    )

    ssrc = :rand.uniform(0xFFFFFFFF)

    state = %__MODULE__{
      session_id: session_id,
      pc: pc,
      track: track,
      sender_id: sender.id,
      notify_pid: notify_pid,
      seq_num: 0,
      timestamp: 0,
      ssrc: ssrc,
      connection_state: :new
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:set_remote_description, sdp_json}, _from, state) do
    Logger.debug(
      "WebRTCBridge session=#{state.session_id} set_remote_description type=#{sdp_json["type"]}"
    )

    desc = SessionDescription.from_json(sdp_json)

    case PeerConnection.set_remote_description(state.pc, desc) do
      :ok ->
        {:ok, answer} = PeerConnection.create_answer(state.pc)
        :ok = PeerConnection.set_local_description(state.pc, answer)

        # Select H264 codec for sending
        _codec = select_h264_codec(state.pc, state.sender_id, state.session_id)

        answer_json = SessionDescription.to_json(answer)
        Logger.debug("WebRTCBridge session=#{state.session_id} answer created")

        {:reply, {:ok, answer_json}, state}

      {:error, reason} = error ->
        Logger.warning(
          "WebRTCBridge session=#{state.session_id} set_remote_description failed: #{inspect(reason)}"
        )

        {:reply, error, state}
    end
  end

  def handle_call({:add_ice_candidate, candidate_json}, _from, state) do
    Logger.debug("WebRTCBridge session=#{state.session_id} add_ice_candidate")

    candidate = ICECandidate.from_json(candidate_json)

    case PeerConnection.add_ice_candidate(state.pc, candidate) do
      :ok ->
        {:reply, :ok, state}

      {:error, reason} = error ->
        Logger.warning(
          "WebRTCBridge session=#{state.session_id} add_ice_candidate failed: #{inspect(reason)}"
        )

        {:reply, error, state}
    end
  end

  def handle_call(:get_local_description, _from, state) do
    transceivers = PeerConnection.get_transceivers(state.pc)

    Logger.debug(
      "WebRTCBridge session=#{state.session_id} get_local_description transceivers=#{length(transceivers)}"
    )

    {:reply, {:ok, %{track_id: state.track.id, connection_state: state.connection_state}}, state}
  end

  @impl true
  def handle_info({:nal_units, nals, _timestamp}, state) do
    if state.connection_state in [:connected, :completed] do
      # OpenH264 may return concatenated Annex B NAL units per layer.
      # Split on start codes and strip them for RTP packetization.
      raw_nals =
        nals
        |> Enum.map(fn nal -> if is_list(nal), do: :erlang.list_to_binary(nal), else: nal end)
        |> Enum.flat_map(&split_annex_b_nals/1)
        |> Enum.reject(fn nal -> byte_size(nal) == 0 end)

      state =
        if raw_nals != [] do
          sizes = Enum.map(raw_nals, &byte_size/1)

          headers =
            Enum.map(raw_nals, fn nal ->
              Base.encode16(binary_part(nal, 0, min(byte_size(nal), 6)))
            end)

          Logger.debug(
            "WebRTCBridge session=#{state.session_id} sending #{length(raw_nals)} NALs via RTP seq=#{state.seq_num} sizes=#{inspect(sizes)} headers=#{inspect(headers)}"
          )

          send_nals(raw_nals, state)
        else
          state
        end

      {:noreply, state}
    else
      Logger.debug(
        "WebRTCBridge session=#{state.session_id} dropping NALs (state=#{state.connection_state})"
      )

      {:noreply, state}
    end
  end

  # ex_webrtc messages
  def handle_info({:ex_webrtc, _pc, {:connection_state_change, new_state}}, state) do
    Venanzio.Gaming.Telemetry.webrtc_state_change(
      state.session_id,
      state.connection_state,
      new_state
    )

    Logger.info("WebRTCBridge session=#{state.session_id} connection_state=#{new_state}")
    {:noreply, %{state | connection_state: new_state}}
  end

  def handle_info({:ex_webrtc, _pc, {:ice_candidate, candidate}}, state) do
    Logger.debug("WebRTCBridge session=#{state.session_id} local ICE candidate generated")

    if state.notify_pid do
      candidate_json =
        candidate
        |> ICECandidate.to_json()
        |> maybe_rewrite_candidate_ip()

      send(state.notify_pid, {:ice_candidate, state.session_id, candidate_json})
    end

    {:noreply, state}
  end

  def handle_info({:ex_webrtc, _pc, {:ice_gathering_state_change, new_state}}, state) do
    Logger.debug("WebRTCBridge session=#{state.session_id} ice_gathering_state=#{new_state}")
    {:noreply, state}
  end

  def handle_info({:ex_webrtc, _pc, {:ice_connection_state_change, new_state}}, state) do
    Logger.debug("WebRTCBridge session=#{state.session_id} ice_connection_state=#{new_state}")
    {:noreply, state}
  end

  def handle_info({:ex_webrtc, _pc, {:signaling_state_change, new_state}}, state) do
    Logger.debug("WebRTCBridge session=#{state.session_id} signaling_state=#{new_state}")
    {:noreply, state}
  end

  def handle_info({:ex_webrtc, _pc, {:dtls_transport_state_change, new_state}}, state) do
    Logger.debug("WebRTCBridge session=#{state.session_id} dtls_state=#{new_state}")
    {:noreply, state}
  end

  def handle_info({:ex_webrtc, _pc, :negotiation_needed}, state) do
    Logger.debug("WebRTCBridge session=#{state.session_id} negotiation_needed")
    {:noreply, state}
  end

  def handle_info({:ex_webrtc, _pc, {:rtcp, _packets}}, state) do
    # RTCP feedback (NACK, PLI, SR/RR) — log at debug, future: handle PLI for keyframe
    {:noreply, state}
  end

  def handle_info({:ex_webrtc, _pc, msg}, state) do
    Logger.debug("WebRTCBridge session=#{state.session_id} unhandled ex_webrtc: #{inspect(msg)}")
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Logger.debug("WebRTCBridge session=#{state.session_id} unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  @impl true
  def terminate(reason, state) do
    Logger.info("WebRTCBridge session=#{state.session_id} terminating reason=#{inspect(reason)}")

    if state.pc && Process.alive?(state.pc) do
      PeerConnection.close(state.pc)
    end

    :ok
  end

  # --- Internal ---

  defp select_h264_codec(pc, sender_id, session_id) do
    transceivers = PeerConnection.get_transceivers(pc)

    h264 =
      transceivers
      |> Enum.flat_map(fn tr -> tr.codecs end)
      |> Enum.find(fn codec -> String.contains?(codec.mime_type, "H264") end)

    case h264 do
      nil ->
        Logger.warning("WebRTCBridge session=#{session_id} no H264 codec available")

      codec ->
        Logger.info(
          "WebRTCBridge session=#{session_id} selected codec: #{codec.mime_type} pt=#{codec.payload_type}"
        )

        PeerConnection.set_sender_codec(pc, sender_id, codec)
    end
  end

  defp send_nals(nals, state) do
    alias Venanzio.Gaming.H264Payloader

    # Packetize each NAL (FU-A fragmentation for large NALs)
    # Result: list of {rtp_payload, is_last_packet_of_frame}
    all_packets =
      nals
      |> Enum.flat_map(fn nal -> H264Payloader.packetize(nal) end)

    last_idx = length(all_packets) - 1

    all_packets
    |> Enum.with_index()
    |> Enum.reduce(state, fn {payload, idx}, acc ->
      packet =
        ExRTP.Packet.new(payload,
          payload_type: 96,
          sequence_number: acc.seq_num,
          timestamp: acc.timestamp,
          ssrc: acc.ssrc,
          marker: idx == last_idx
        )

      PeerConnection.send_rtp(acc.pc, acc.track.id, packet)

      %{acc | seq_num: rem(acc.seq_num + 1, 0x10000)}
    end)
    |> then(fn acc -> %{acc | timestamp: acc.timestamp + @ticks_per_frame} end)
  end

  # Split an Annex B bitstream (with 00 00 00 01 or 00 00 01 start codes)
  # into individual NAL units without start codes.
  defp split_annex_b_nals(data) do
    # Split on 3-byte or 4-byte start codes
    data
    |> :binary.split([<<0, 0, 0, 1>>, <<0, 0, 1>>], [:global])
    |> Enum.reject(fn part -> byte_size(part) == 0 end)
  end

  # In Docker on macOS, the container's internal IP (172.x.x.x) isn't reachable
  # from the host. When ice_rewrite_ip is configured, replace the candidate IP
  # with the configured address (typically "127.0.0.1") so the browser connects
  # through Docker's port forwarding.
  defp maybe_rewrite_candidate_ip(%{"candidate" => sdp} = json) do
    case Application.get_env(:venanzio, :ice_rewrite_ip) do
      nil ->
        json

      rewrite_ip ->
        Logger.debug("WebRTCBridge rewrite input: #{sdp}")

        # Replace IP in "candidate:... <ip> <port> typ host ..." format
        rewritten =
          Regex.replace(
            ~r/(candidate:\S+ \d+ (?:udp|UDP) \d+) \S+ (\d+ typ host)/,
            sdp,
            "\\1 #{rewrite_ip} \\2"
          )

        Logger.debug("WebRTCBridge rewrite output: #{rewritten}")
        %{json | "candidate" => rewritten}
    end
  end
end
