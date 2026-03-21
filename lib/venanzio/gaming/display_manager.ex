defmodule Venanzio.Gaming.DisplayManager do
  use Agent

  @start_display 99

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Agent.start_link(fn -> MapSet.new() end, name: name)
  end

  @spec allocate(GenServer.server()) :: {:ok, pos_integer()}
  def allocate(agent \\ __MODULE__) do
    display =
      Agent.get_and_update(agent, fn allocated ->
        display = next_available(allocated, @start_display)
        {display, MapSet.put(allocated, display)}
      end)

    {:ok, display}
  end

  @spec release(pos_integer(), GenServer.server()) :: :ok
  def release(display, agent \\ __MODULE__) do
    Agent.update(agent, &MapSet.delete(&1, display))
  end

  defp next_available(allocated, candidate) do
    if MapSet.member?(allocated, candidate) do
      next_available(allocated, candidate + 1)
    else
      candidate
    end
  end
end
