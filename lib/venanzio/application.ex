defmodule Venanzio.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      VenanzioWeb.Telemetry,
      Venanzio.Repo,
      {DNSCluster, query: Application.get_env(:venanzio, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Venanzio.PubSub},
      {Registry, keys: :unique, name: Venanzio.SessionRegistry},
      Venanzio.Gaming.DisplayManager,
      {DynamicSupervisor, name: Venanzio.SessionSupervisor, strategy: :one_for_one},
      VenanzioWeb.Endpoint
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Venanzio.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    VenanzioWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
