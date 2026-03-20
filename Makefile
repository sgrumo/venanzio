.PHONY: up down dev-api setup test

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
