import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :venanzio, Venanzio.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "venanzio_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :venanzio, VenanzioWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "4hhjFS1WBp6hLRtsitZEfsH788/v7Ay8VyZDy3hX+gIsj28/YQgEQs1y3qZKudbj",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Use stub NIFs in test (no X11/Rust required)
config :venanzio, nif_module: Venanzio.NIF.Stub

# Use test token verifier
config :venanzio, token_verifier: Venanzio.Auth.TestTokenVerifier

# Short timeouts for tests
config :venanzio,
  max_sessions_per_user: 2,
  max_sessions_per_node: 10,
  session_idle_timeout_ms: 500,
  session_disconnect_grace_ms: 200,
  abr_interval_ms: 100,
  min_bitrate: 100_000,
  max_bitrate: 5_000_000
