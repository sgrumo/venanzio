defmodule Venanzio.Repo do
  use Ecto.Repo,
    otp_app: :venanzio,
    adapter: Ecto.Adapters.Postgres
end
