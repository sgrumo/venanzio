defmodule Venanzio.Auth.DevTokenVerifier do
  @behaviour Venanzio.Auth.Token

  @dev_token "test-token"

  @impl true
  @spec verify(String.t()) :: {:ok, map()} | {:error, term()}
  def verify(@dev_token) do
    {:ok, %{"sub" => "dev-user"}}
  end

  def verify(_token) do
    {:error, :invalid_token}
  end
end
