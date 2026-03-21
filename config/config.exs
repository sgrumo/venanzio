# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :venanzio,
  ecto_repos: [Venanzio.Repo],
  generators: [timestamp_type: :utc_datetime, binary_id: true],
  token_verifier: Venanzio.Auth.Token,
  nif_module: Venanzio.NIF.Stub,
  max_sessions_per_user: 1,
  max_sessions_per_node: 50,
  session_idle_timeout_ms: 300_000,
  session_disconnect_grace_ms: 30_000,
  default_bitrate: 3_000_000,
  min_bitrate: 500_000,
  max_bitrate: 5_000_000,
  abr_interval_ms: 2_000,
  abr_loss_threshold_increase: 1.0,
  abr_loss_threshold_decrease: 5.0,
  abr_increase_factor: 1.05,
  abr_decrease_factor: 0.7

# Configure the endpoint
config :venanzio, VenanzioWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: VenanzioWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Venanzio.PubSub,
  live_view: [signing_salt: "GJ7nwcA7ruDzCQFB"]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
