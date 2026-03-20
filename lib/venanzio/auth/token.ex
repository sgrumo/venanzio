defmodule Venanzio.Auth.Token do
  @callback verify(String.t()) :: {:ok, map()} | {:error, term()}
end
