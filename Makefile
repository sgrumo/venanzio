.PHONY: up down dev-api stop-api dev-docker setup test lint dialyzer check fmt

up:
	docker compose up -d postgres

down:
	docker compose down

setup: up
	mix deps.get
	mix ecto.setup

dev-api: up
	elixir --erl "-detached" -S mix phx.server

dev-docker: stop-api
	docker compose up app -d

stop-api:
	-pkill -f "beam.smp.*phx.server" 2>/dev/null || true

test:
	mix test

fmt:
	mix format

lint:
	mix credo --strict

dialyzer:
	mix dialyzer

check:
	mix compile --warnings-as-errors
	mix format --check-formatted
	mix credo --strict
	mix test
	mix dialyzer
