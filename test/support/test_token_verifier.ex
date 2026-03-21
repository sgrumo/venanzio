defmodule Venanzio.Auth.TestTokenVerifier do
  @behaviour Venanzio.Auth.Token

  @valid_token "test-token"

  @impl true
  @spec verify(String.t()) :: {:ok, map()} | {:error, term()}
  def verify(@valid_token) do
    {:ok, %{"sub" => "test-user-id"}}
  end

  def verify(_token) do
    {:error, :invalid_token}
  end

  @spec valid_token() :: String.t()
  def valid_token, do: @valid_token
end
