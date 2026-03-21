defmodule VenanzioWeb.SessionChannelTest do
  use VenanzioWeb.ChannelCase, async: false

  alias ExWebRTC.MediaStreamTrack
  alias ExWebRTC.PeerConnection
  alias ExWebRTC.SessionDescription
  alias Venanzio.Auth.TestTokenVerifier
  alias Venanzio.Gaming
  alias VenanzioWeb.UserSocket

  setup do
    token = TestTokenVerifier.valid_token()
    {:ok, socket} = connect(UserSocket, %{"token" => token})
    session_id = Ecto.UUID.generate()

    on_exit(fn ->
      Gaming.stop_session(session_id)
    end)

    %{socket: socket, session_id: session_id}
  end

  describe "join" do
    @describetag :docker

    test "creates session on join", %{socket: socket, session_id: session_id} do
      {:ok, _reply, channel_socket} =
        subscribe_and_join(socket, "session:#{session_id}", %{"game" => "sleep"})

      assert channel_socket.assigns.session_id == session_id
      assert is_pid(channel_socket.assigns.bridge)

      # Session should be running
      {:ok, state} = Gaming.get_session(session_id)
      assert state.status == :running
    end

    test "joining existing session doesn't fail", %{socket: socket, session_id: session_id} do
      {:ok, _reply, _socket1} =
        subscribe_and_join(socket, "session:#{session_id}", %{"game" => "sleep"})

      # Second join with same session — should handle conflict gracefully
      {:ok, socket2} = connect(UserSocket, %{"token" => TestTokenVerifier.valid_token()})

      {:ok, _reply, _socket2} =
        subscribe_and_join(socket2, "session:#{session_id}", %{"game" => "sleep"})
    end
  end

  describe "handle_in sdp_offer" do
    @describetag :docker

    test "returns SDP answer", %{socket: socket, session_id: session_id} do
      {:ok, _reply, channel_socket} =
        subscribe_and_join(socket, "session:#{session_id}", %{"game" => "sleep"})

      # Create a client-side offer
      {:ok, client_pc} = PeerConnection.start_link(controlling_process: self())
      track = MediaStreamTrack.new(:video)
      {:ok, _sender} = PeerConnection.add_track(client_pc, track)

      {:ok, offer} = PeerConnection.create_offer(client_pc)
      :ok = PeerConnection.set_local_description(client_pc, offer)
      offer_json = SessionDescription.to_json(offer)

      # Send offer through channel
      ref = push(channel_socket, "sdp_offer", %{"sdp" => offer_json})
      assert_reply ref, :ok, %{sdp: answer_json}
      assert answer_json["type"] == "answer"
      assert is_binary(answer_json["sdp"])

      PeerConnection.close(client_pc)
    end
  end

  describe "handle_in ice_candidate" do
    @describetag :docker

    test "forwards ICE candidate without error", %{socket: socket, session_id: session_id} do
      {:ok, _reply, channel_socket} =
        subscribe_and_join(socket, "session:#{session_id}", %{"game" => "sleep"})

      # Send a plausible ICE candidate structure
      # (won't actually work for connectivity, but tests the forwarding path)
      candidate = %{
        "candidate" => %{
          "candidate" => "candidate:1 1 UDP 2122260223 192.168.1.1 12345 typ host",
          "sdpMLineIndex" => 0,
          "sdpMid" => "0"
        }
      }

      ref = push(channel_socket, "ice_candidate", candidate)

      # ice_candidate is noreply — but shouldn't crash
      refute_reply ref, :error, _
      Process.sleep(50)
    end
  end

  describe "handle_in input" do
    @describetag :docker

    test "forwards keyboard input to session", %{socket: socket, session_id: session_id} do
      {:ok, _reply, channel_socket} =
        subscribe_and_join(socket, "session:#{session_id}", %{"game" => "sleep"})

      push(channel_socket, "input", %{"type" => "keydown", "keycode" => 38})
      push(channel_socket, "input", %{"type" => "keyup", "keycode" => 38})

      # No crash — input was forwarded to GameSession
      Process.sleep(50)
      {:ok, state} = Gaming.get_session(session_id)
      assert state.status == :running
    end

    test "forwards mouse input to session", %{socket: socket, session_id: session_id} do
      {:ok, _reply, channel_socket} =
        subscribe_and_join(socket, "session:#{session_id}", %{"game" => "sleep"})

      push(channel_socket, "input", %{"type" => "mousemove", "x" => 640, "y" => 360})

      push(channel_socket, "input", %{
        "type" => "mousedown",
        "x" => 640,
        "y" => 360,
        "button" => 1
      })

      Process.sleep(50)
      {:ok, state} = Gaming.get_session(session_id)
      assert state.status == :running
    end
  end

  describe "server ICE candidates" do
    @describetag :docker

    test "pushes server ICE candidates to client", %{socket: socket, session_id: session_id} do
      {:ok, _reply, channel_socket} =
        subscribe_and_join(socket, "session:#{session_id}", %{"game" => "sleep"})

      # Trigger SDP exchange to start ICE gathering
      {:ok, client_pc} = PeerConnection.start_link(controlling_process: self())
      track = MediaStreamTrack.new(:video)
      {:ok, _sender} = PeerConnection.add_track(client_pc, track)

      {:ok, offer} = PeerConnection.create_offer(client_pc)
      :ok = PeerConnection.set_local_description(client_pc, offer)
      offer_json = SessionDescription.to_json(offer)

      ref = push(channel_socket, "sdp_offer", %{"sdp" => offer_json})
      assert_reply ref, :ok, _answer

      # Should receive server ICE candidates as pushes
      assert_push "ice_candidate", %{candidate: _candidate_json}, 2000

      PeerConnection.close(client_pc)
    end
  end
end
