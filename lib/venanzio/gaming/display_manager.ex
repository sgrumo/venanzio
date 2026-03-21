defmodule Venanzio.Gaming.DisplayManager do
  use Agent

  require Logger

  @start_display 99

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Logger.debug("DisplayManager starting with name=#{inspect(name)}")
    Agent.start_link(fn -> MapSet.new() end, name: name)
  end

  @spec allocate(GenServer.server()) :: {:ok, pos_integer()}
  def allocate(agent \\ __MODULE__) do
    display =
      Agent.get_and_update(agent, fn allocated ->
        display = next_available(allocated, @start_display)
        {display, MapSet.put(allocated, display)}
      end)

    Logger.debug("DisplayManager allocated display :#{display}")
    {:ok, display}
  end

  @spec release(pos_integer(), GenServer.server()) :: :ok
  def release(display, agent \\ __MODULE__) do
    Logger.debug("DisplayManager releasing display :#{display}")
    Agent.update(agent, &MapSet.delete(&1, display))
  end

  defp next_available(allocated, candidate) do
    if MapSet.member?(allocated, candidate) or display_in_use?(candidate) do
      next_available(allocated, candidate + 1)
    else
      candidate
    end
  end

  # Check if an X11 socket already exists for this display number
  # (e.g. from an orphaned Xvfb process or external Xvfb)
  defp display_in_use?(display) do
    File.exists?("/tmp/.X11-unix/X#{display}")
  end
end
