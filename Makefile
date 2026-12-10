# MDN HTTP Observatory — Docker management
# Usage: make [target] [HARDENED=1]

COMPOSE       := docker compose
COMPOSE_FILES := -f docker-compose.yml
PROJECT       := mdn-http-observatory

ifdef HARDENED
COMPOSE_FILES += -f docker-compose.hardened.yml
endif

DC := $(COMPOSE) -p $(PROJECT) $(COMPOSE_FILES)

# Build metadata for /api/v2/version (Dockerfile ARG GIT_SHA, RUN_ID; the
# compose file defaults them to "dev" and "local"). The image on balrog was
# built without them and answered commit "dev", so the endpoint could not say
# which build runs (gossling-monorepo-e6z finding 3). Exported for every
# compose build below; override with GIT_SHA=... RUN_ID=... on the make line.
GIT_SHA ?= $(shell git rev-parse HEAD 2>/dev/null || echo dev)
RUN_ID  ?= make-$(shell date -u +%Y%m%dT%H%M%SZ)
export GIT_SHA RUN_ID

# Image Compose builds for the observatory service. The service declares only
# `build:`, so Compose names the image <project>-<service>.
OBS_IMAGE := $(PROJECT)-observatory

# Volume holding the scan database. Declared `external` in docker-compose.yml so
# that `down -v` can never destroy the scan history; created on demand below.
PG_VOLUME := $(PROJECT)_postgres_data

# Create the scan-database volume on a fresh install (no-op once it exists).
# Must run before any `up`, since Compose refuses to start with a missing
# external volume.
ENSURE_VOL = @docker volume inspect $(PG_VOLUME) >/dev/null 2>&1 \
	|| (echo "Creating scan database volume $(PG_VOLUME)…" && docker volume create $(PG_VOLUME) >/dev/null)

# Start postgres only when it is not already running.
ENSURE_PG = @docker ps -q --filter "name=$(PROJECT)-postgres-1" --filter "status=running" | grep -q . \
	|| (echo "PostgreSQL not running — starting it…" && $(DC) up -d --wait postgres)

# Warn when the running container is not on the image Compose would deploy.
# `build` only produces an image and `start` only restarts the existing
# container, so a fresh build stays invisible until something *recreates* the
# container. That gap is what left the build host serving a four-month-old
# scanner while a current image sat unused on disk.
WARN_STALE = @running=$$(docker inspect -f '{{.Image}}' $(PROJECT)-observatory-1 2>/dev/null || true); \
	built=$$(docker image inspect -f '{{.Id}}' $(OBS_IMAGE) 2>/dev/null || true); \
	if [ -n "$$running" ] && [ -n "$$built" ] && [ "$$running" != "$$built" ]; then \
		echo ""; \
		echo "  WARNING: the running container uses a stale image."; \
		echo "    running: $$running"; \
		echo "    built:   $$built"; \
		echo "    Run 'make restart' to deploy the image you just built."; \
		echo ""; \
	fi

# The health-alert service mounts this file as a Docker secret, and Compose
# refuses to start a service whose secret file is missing. An empty file keeps
# mail off (the monitor only logs) until the mailsendAPI key is written into it
# (secrets/README.md).
HEALTH_ALERT_KEY := secrets/health-alert-mail-key.txt
$(HEALTH_ALERT_KEY):
	@install -m 600 /dev/null $@
	@echo "Created empty $@: health-alert mail is off until the mailsendAPI key is in it (secrets/README.md)"

.PHONY: build rebuild start stop restart up down logs logs-api logs-db logs-monitor \
        status ps health clean destroy-data env shell db sync-monitor help

## ── Lifecycle ───────────────────────────────────────────────

build:          ## Build observatory and health-alert images (does not deploy — see restart)
	$(DC) build observatory health-alert
	$(WARN_STALE)

rebuild:        ## Rebuild image from scratch (no cache) and deploy it
	$(DC) build --no-cache --pull observatory
	$(MAKE) restart

start:          ## Start observatory and health-alert (keeps their current images)
	$(ENSURE_VOL)
	$(ENSURE_PG)
	$(DC) start observatory health-alert
	$(WARN_STALE)

stop:           ## Stop observatory and health-alert (keeps postgres running)
	$(DC) stop observatory health-alert

restart:        ## Recreate observatory and health-alert on the latest built images (waits for healthy)
	$(DC) stop observatory health-alert
	$(ENSURE_VOL)
	$(ENSURE_PG)
	$(DC) up -d --wait observatory health-alert

up: env $(HEALTH_ALERT_KEY) ## Build and start observatory and health-alert in detached mode
	$(ENSURE_VOL)
	$(ENSURE_PG)
	$(DC) up -d --build --wait observatory health-alert

down:           ## Stop and remove observatory and health-alert containers
	$(DC) stop observatory health-alert
	$(DC) rm -f observatory health-alert

## ── Observability ───────────────────────────────────────────

logs:           ## Tail all logs (Ctrl-C to quit)
	$(DC) logs -f

logs-api:       ## Tail observatory API logs
	$(DC) logs -f observatory

logs-db:        ## Tail PostgreSQL logs
	$(DC) logs -f postgres

logs-monitor:   ## Tail health-alert monitor logs (shows would-be mails when mail is off)
	$(DC) logs -f health-alert

status: ps      ## Alias for ps
ps:             ## Show container status (all services, stopped ones included)
	$(DC) ps -a

# Port precedence as in Compose: shell OBSERVATORY_PORT, then .env, then 3001.
health:         ## Health check: /api/v2/health body (200 ok, 503 degraded names db or dns) and the deployed version
	@port=$$(sed -n 's/^OBSERVATORY_PORT=//p' .env 2>/dev/null | tail -n 1); \
	base=http://localhost:$${OBSERVATORY_PORT:-$${port:-3001}}/api/v2; \
	out=$$(curl -s -w '\n%{http_code}' "$$base/health") \
		|| { echo "API not reachable at $$base/health"; exit 1; }; \
	code=$$(printf '%s\n' "$$out" | tail -n 1); \
	printf 'health:  HTTP %s %s\n' "$$code" "$$(printf '%s\n' "$$out" | sed '$$d')"; \
	printf 'version: %s\n' "$$(curl -s "$$base/version")"; \
	[ "$$code" = 200 ] || { echo "API degraded: see the health body above"; exit 1; }

## ── Cleanup ─────────────────────────────────────────────────

clean:          ## Stop and remove containers & network (scan database is kept)
	$(DC) down

destroy-data:   ## DANGER: permanently delete the scan database volume
	@printf 'This deletes ALL scan history in $(PG_VOLUME). Type YES to confirm: ' \
		&& read ans && [ "$$ans" = "YES" ] || (echo "Aborted." && exit 1)
	$(DC) down
	docker volume rm $(PG_VOLUME)

## ── Helpers ─────────────────────────────────────────────────

env:            ## Create .env from .env.example if missing
	@test -f .env || (cp .env.example .env && echo "Created .env from .env.example")

shell:          ## Open a shell inside the observatory container
	$(DC) exec observatory sh

db:             ## Open psql inside the postgres container
	$(DC) exec postgres psql -U "$${POSTGRES_USER:-postgres}" -d "$${POSTGRES_DB:-observatory}"

# monitor/ is a copy of gossling-monorepo/monitor (source of truth). The script
# copies, adds the origin header and records the SHA-256 that
# test/health-alert-monitor.test.js checks. Source: MONITOR_SRC or ../gossling-monorepo/monitor.
sync-monitor:   ## Copy the health-alert monitor from ../gossling-monorepo and record its hash
	MONITOR_SRC="$(MONITOR_SRC)" sh scripts/sync-monitor.sh

help:           ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*##' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

.DEFAULT_GOAL := help
