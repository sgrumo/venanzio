defmodule VenanzioWeb.Router do
  use VenanzioWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :authenticated do
    plug VenanzioWeb.Plugs.Authenticate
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
