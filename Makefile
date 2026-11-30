-include .env
ORDERS_API_PORT ?= 8000
NOTIFY_SVC_PORT ?= 3000
.PHONY: cost audit env up down logs smoke test-api test-notify test lint tf-fmt tf-validate plan-staging plan-production

env:
	@test -f .env && echo ".env already exists" || { \
	  sed -e "s|^MYSQL_ROOT_PASSWORD=.*|MYSQL_ROOT_PASSWORD=$$(openssl rand -hex 16)|" \
	      -e "s|^MYSQL_PASSWORD=.*|MYSQL_PASSWORD=$$(openssl rand -hex 16)|" \
	      -e "s|^DJANGO_SECRET_KEY=.*|DJANGO_SECRET_KEY=$$(openssl rand -hex 32)|" \
	      .env.example > .env; echo "created .env"; }

up: env
	docker compose up --build -d
	@echo "orders-api: http://localhost:$(ORDERS_API_PORT)/orders   notify-svc: http://localhost:$(NOTIFY_SVC_PORT)/notify"

down:
	docker compose down -v

logs:
	docker compose logs -f

smoke:
	@curl -fsS localhost:$(ORDERS_API_PORT)/health && echo
	@curl -fsS localhost:$(ORDERS_API_PORT)/orders && echo
	@curl -fsS localhost:$(NOTIFY_SVC_PORT)/health && echo
	@curl -fsS localhost:$(NOTIFY_SVC_PORT)/notify && echo

test-api: env
	docker compose up -d --wait mysql
	docker compose run --rm --build --no-deps -e DJANGO_ALLOWED_HOSTS=testserver orders-api sh -c "python manage.py test --noinput"

test-notify:
	cd apps/notify-svc && npm ci --silent && npm test

test: test-api test-notify

lint:
	docker run --rm -v "$$PWD/apps/orders-api:/src" -w /src python:3.12-slim-bookworm sh -c "pip install -q ruff==0.17.6 && ruff check . && ruff format --check ."

tf-fmt:
	terraform fmt -check -recursive infra

tf-validate:
	cd infra && terraform init -backend=false -input=false >/dev/null && terraform validate

plan-staging:
	scripts/plan-offline.sh staging

plan-production:
	scripts/plan-offline.sh production
cost:
	python3 scripts/estimate-cost.py staging
	python3 scripts/estimate-cost.py production
audit:
	docker run --rm -v "$$PWD:/src" -w /src aquasec/trivy:latest config --severity HIGH,CRITICAL --ignorefile .trivyignore --skip-dirs "**/.terraform" --skip-dirs "**/node_modules" .
	docker run --rm -v "$$PWD:/src" -w /src bridgecrew/checkov:latest -d infra --framework terraform --quiet --compact --skip-path infra/.terraform --skip-path infra/bootstrap/.terraform
