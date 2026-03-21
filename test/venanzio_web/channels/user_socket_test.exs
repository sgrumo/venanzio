defmodule VenanzioWeb.UserSocketTest do
  use VenanzioWeb.ChannelCase, async: true

  alias VenanzioWeb.UserSocket

  describe "connect/3" do
    test "connects with valid token" do
      token = Venanzio.Auth.TestTokenVerifier.valid_token()
      assert {:ok, socket} = connect(UserSocket, %{"token" => token})
      assert socket.assigns.user_id == "test-user-id"
    end

    test "rejects invalid token" do
      assert :error = connect(UserSocket, %{"token" => "bad-token"})
    end

    test "rejects missing token" do
      assert :error = connect(UserSocket, %{})
    end
  end

  describe "id/1" do
    test "returns user-specific socket id" do
      token = Venanzio.Auth.TestTokenVerifier.valid_token()
      {:ok, socket} = connect(UserSocket, %{"token" => token})
      assert UserSocket.id(socket) == "user_socket:test-user-id"
    end
  end
end
