defmodule Venanzio.Gaming.DisplayManagerTest do
  use ExUnit.Case, async: true

  alias Venanzio.Gaming.DisplayManager

  setup do
    {:ok, agent} = DisplayManager.start_link(name: :"dm_#{System.unique_integer()}")
    %{agent: agent}
  end

  test "allocates starting at 99", %{agent: agent} do
    assert {:ok, 99} = DisplayManager.allocate(agent)
  end

  test "allocates sequential display numbers", %{agent: agent} do
    {:ok, 99} = DisplayManager.allocate(agent)
    {:ok, 100} = DisplayManager.allocate(agent)
    {:ok, 101} = DisplayManager.allocate(agent)
  end

  test "reuses released display numbers", %{agent: agent} do
    {:ok, 99} = DisplayManager.allocate(agent)
    {:ok, 100} = DisplayManager.allocate(agent)

    :ok = DisplayManager.release(99, agent)

    {:ok, 99} = DisplayManager.allocate(agent)
  end

  test "concurrent allocations produce unique displays", %{agent: agent} do
    tasks =
      for _ <- 1..20 do
        Task.async(fn -> DisplayManager.allocate(agent) end)
      end

    displays = Enum.map(tasks, &Task.await/1) |> Enum.map(fn {:ok, d} -> d end)

    assert length(Enum.uniq(displays)) == 20
  end
end
