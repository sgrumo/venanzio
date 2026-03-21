defmodule VenanzioWeb.Router do
  use VenanzioWeb, :router

  import Phoenix.LiveDashboard.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :authenticated do
    plug VenanzioWeb.Plugs.Authenticate
  end

  scope "/dev" do
    pipe_through :browser
    live_dashboard "/dashboard", metrics: VenanzioWeb.Telemetry
  end

  forward "/health", VenanzioWeb.Health.Router

  scope "/api", VenanzioWeb do
    pipe_through :api
    # Public endpoints
  end

  scope "/api", VenanzioWeb do
    pipe_through [:api, :authenticated]
    # Protected endpoints
  end
end
