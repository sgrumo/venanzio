defmodule VenanzioWeb.ChannelCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      import Phoenix.ChannelTest
      import VenanzioWeb.ChannelCase

      @endpoint VenanzioWeb.Endpoint
    end
  end

  setup tags do
    Venanzio.DataCase.setup_sandbox(tags)
    :ok
  end
end
