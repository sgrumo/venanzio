.PHONY: up down dev-api setup test lint dialyzer check fmt

up:
	docker compose up -d

down:
	docker compose down

setup: up
	mix deps.get
	mix ecto.setup

dev-api: up
	mix phx.server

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
