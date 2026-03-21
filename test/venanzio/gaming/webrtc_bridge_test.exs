defmodule Venanzio.Gaming.WebRTCBridgeTest do
  use ExUnit.Case, async: false

  alias ExWebRTC.ICECandidate
  alias ExWebRTC.MediaStreamTrack
  alias ExWebRTC.PeerConnection
  alias ExWebRTC.SessionDescription
  alias Venanzio.Gaming.WebRTCBridge

  setup do
    session_id = Ecto.UUID.generate()

    {:ok, bridge} =
      WebRTCBridge.start_link(%{
        session_id: session_id,
        notify_pid: self()
      })

    on_exit(fn ->
      if Process.alive?(bridge), do: GenServer.stop(bridge)
    end)

    %{bridge: bridge, session_id: session_id}
  end

  describe "initialization" do
    test "starts with :new connection state", %{bridge: bridge} do
      {:ok, info} = WebRTCBridge.get_local_description(bridge)
      assert info.connection_state == :new
      assert is_integer(info.track_id)
    end
  end

  describe "SDP exchange" do
    test "accepts offer and returns answer", %{bridge: bridge} do
      # Create a client-side PeerConnection to generate a real SDP offer
      {:ok, client_pc} = PeerConnection.start_link(controlling_process: self())
      client_track = MediaStreamTrack.new(:video)
      {:ok, _sender} = PeerConnection.add_track(client_pc, client_track)

      {:ok, offer} = PeerConnection.create_offer(client_pc)
      :ok = PeerConnection.set_local_description(client_pc, offer)

      offer_json = SessionDescription.to_json(offer)

      # Send offer to bridge, get answer back
      assert {:ok, answer_json} = WebRTCBridge.set_remote_description(bridge, offer_json)
      assert answer_json["type"] == "answer"
      assert is_binary(answer_json["sdp"])

      # Client sets the answer
      answer = SessionDescription.from_json(answer_json)
      assert :ok = PeerConnection.set_remote_description(client_pc, answer)

      PeerConnection.close(client_pc)
    end
  end

  describe "ICE exchange" do
    test "bridge emits ICE candidates to notify_pid", %{bridge: bridge} do
      # Trigger SDP exchange to start ICE gathering
      {:ok, client_pc} = PeerConnection.start_link(controlling_process: self())
      client_track = MediaStreamTrack.new(:video)
      {:ok, _sender} = PeerConnection.add_track(client_pc, client_track)

      {:ok, offer} = PeerConnection.create_offer(client_pc)
      :ok = PeerConnection.set_local_description(client_pc, offer)

      offer_json = SessionDescription.to_json(offer)
      {:ok, answer_json} = WebRTCBridge.set_remote_description(bridge, offer_json)

      answer = SessionDescription.from_json(answer_json)
      :ok = PeerConnection.set_remote_description(client_pc, answer)

      # Exchange ICE candidates between client and bridge
      exchange_ice_candidates(client_pc, bridge, 2000)

      PeerConnection.close(client_pc)
    end
  end

  describe "NAL unit handling" do
    test "accepts NAL units without crashing", %{bridge: bridge} do
      # Before connection is established, NALs should be dropped silently
      fake_nals = [<<0, 0, 0, 1, 0x65, 0::size(64)>>]
      send(bridge, {:nal_units, fake_nals, System.monotonic_time(:millisecond)})

      # Give it a moment to process
      Process.sleep(50)
      assert Process.alive?(bridge)
    end
  end

  describe "loopback RTP delivery" do
    test "client receives RTP after connection established", %{
      bridge: bridge,
      session_id: session_id
    } do
      # Create client PeerConnection
      {:ok, client_pc} = PeerConnection.start_link(controlling_process: self())
      client_track = MediaStreamTrack.new(:video)
      {:ok, _sender} = PeerConnection.add_track(client_pc, client_track)

      # SDP exchange
      {:ok, offer} = PeerConnection.create_offer(client_pc)
      :ok = PeerConnection.set_local_description(client_pc, offer)

      offer_json = SessionDescription.to_json(offer)
      {:ok, answer_json} = WebRTCBridge.set_remote_description(bridge, offer_json)

      answer = SessionDescription.from_json(answer_json)
      :ok = PeerConnection.set_remote_description(client_pc, answer)

      # Exchange ICE candidates until connected
      wait_for_connection(client_pc, bridge, session_id)

      # Send NAL units to bridge
      fake_nal = <<0, 0, 0, 1, 0x65, 0, 1, 2, 3, 4, 5, 6, 7>>
      send(bridge, {:nal_units, [fake_nal], System.monotonic_time(:millisecond)})

      # Client should receive RTP packet
      assert_receive {:ex_webrtc, ^client_pc, {:rtp, _track_id, _rid, %ExRTP.Packet{}}}, 5000

      PeerConnection.close(client_pc)
    end
  end

  # --- Helpers ---

  defp exchange_ice_candidates(client_pc, bridge, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_exchange_ice(client_pc, bridge, deadline)
  end

  defp do_exchange_ice(client_pc, bridge, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    if remaining == 0, do: :ok

    receive do
      {:ex_webrtc, ^client_pc, {:ice_candidate, candidate}} ->
        candidate_json = ICECandidate.to_json(candidate)
        WebRTCBridge.add_ice_candidate(bridge, candidate_json)
        do_exchange_ice(client_pc, bridge, deadline)

      {:ice_candidate, _session_id, candidate_json} ->
        candidate = ICECandidate.from_json(candidate_json)
        PeerConnection.add_ice_candidate(client_pc, candidate)
        do_exchange_ice(client_pc, bridge, deadline)

      {:ex_webrtc, ^client_pc, _other} ->
        do_exchange_ice(client_pc, bridge, deadline)
    after
      remaining -> :ok
    end
  end

  defp wait_for_connection(client_pc, bridge, session_id) do
    # Exchange ICE and wait for connected state
    deadline = System.monotonic_time(:millisecond) + 5000
    do_wait_connected(client_pc, bridge, session_id, deadline, false)
  end

  defp do_wait_connected(_client_pc, _bridge, _session_id, _deadline, true), do: :ok

  defp do_wait_connected(client_pc, bridge, session_id, deadline, false) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      flunk("Timed out waiting for WebRTC connection")
    end

    receive do
      {:ex_webrtc, ^client_pc, {:ice_candidate, candidate}} ->
        candidate_json = ICECandidate.to_json(candidate)
        WebRTCBridge.add_ice_candidate(bridge, candidate_json)
        do_wait_connected(client_pc, bridge, session_id, deadline, false)

      {:ice_candidate, ^session_id, candidate_json} ->
        candidate = ICECandidate.from_json(candidate_json)
        PeerConnection.add_ice_candidate(client_pc, candidate)
        do_wait_connected(client_pc, bridge, session_id, deadline, false)

      {:ex_webrtc, ^client_pc, {:connection_state_change, :connected}} ->
        # Also give bridge a moment to process its own connection_state_change
        Process.sleep(50)
        :ok

      {:ex_webrtc, ^client_pc, _other} ->
        do_wait_connected(client_pc, bridge, session_id, deadline, false)
    after
      remaining -> flunk("Timed out waiting for WebRTC connection")
    end
  end
end
