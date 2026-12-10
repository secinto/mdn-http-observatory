# Docker Setup for MDN HTTP Observatory

## Quick Start

1. Copy the environment example and adjust secrets or published ports as needed:
   ```bash
   cp .env.example .env
   ```
2. Start the services:
   ```bash
   docker compose up -d --build
   ```
3. Check the logs:
   ```bash
   docker compose logs -f
   ```
4. Verify the service:
   - Open http://localhost:3001/ in your browser
   - Check `http://localhost:3001/api/v2/health` (expect `200 {"status":"ok","db":true,"dns":true}`; a `503 degraded` names the broken part, `db` or `dns`) and `http://localhost:3001/api/v2/version` (the deployed build); `make health` does both

## Hardened mode

Use the hardened overlay to apply the runtime restrictions introduced during the hardening rollout:

```bash
docker compose -f docker-compose.yml -f docker-compose.hardened.yml config
docker compose -f docker-compose.yml -f docker-compose.hardened.yml up -d --build
```

The hardened overlay currently adds:

- `no-new-privileges` for both services
- `read_only`, `tmpfs`, `cap_drop: [ALL]`, and `pids_limit` for the API container
- an internal API healthcheck against `/api/v2/health` (the same check as the base Compose file; the overlay only repeats it so that the hardened container keeps it)

The image itself already uses `tini` as its entrypoint, so the overlay does not add a second init layer.

## Promotion workflow

The recommended production switchover path is:

1. Launch a parallel hardened stack on alternate loopback ports.
2. Validate `/api/v2/health` (must answer `200` with `db` and `dns` true), `/api/v2/version` (the expected build), migrations, and representative scan traffic.
3. Stop the old API and database containers that hold the primary ports.
4. Start the hardened stack on the primary ports with the base Compose file plus the hardened overlay.
5. Verify the primary endpoint and container health.

Example parallel validation command:

```bash
POSTGRES_BIND_HOST=127.0.0.1 POSTGRES_PORT=55432 OBSERVATORY_BIND_HOST=127.0.0.1 OBSERVATORY_PORT=3301 HTTPOBS_BASE_URL=http://127.0.0.1:3301 GIT_SHA=$(git rev-parse HEAD) RUN_ID=parallel-validate   docker compose -p mdn-http-observatory-hardened   -f docker-compose.yml   -f docker-compose.hardened.yml   up -d --build
```

Example primary-port promotion command:

```bash
GIT_SHA=$(git rev-parse HEAD) RUN_ID=manual-promote-$(date +%Y%m%d)   docker compose -p mdn-http-observatory   -f docker-compose.yml   -f docker-compose.hardened.yml   up -d --build
```

## Rollback workflow

If the hardened deployment must be rolled back quickly:

1. Stop the promoted hardened stack on the main ports.
2. Restart the previously stopped legacy API and database containers.
3. Re-check `http://127.0.0.1:3001/api/v2/health` (`200`, `db` and `dns` true), `http://127.0.0.1:3001/api/v2/version` and the relevant logs.

The current PostgreSQL service reuses the existing `mdn-http-observatory_postgres_data` volume, so the rollout and rollback path remain tied to the same live data set.

## Rootless Docker: use slirp4netns

On rootless Docker, check the network driver before you deploy:

```bash
ps -eo args | grep -o -- '--net=[a-z0-9-]*' | sort -u
```

`--net=gvisor-tap-vsock` does not work for this service. It carries 10 TCP
connection attempts at once for all containers of the host, and an attempt to an
address that does not answer keeps its place for about 134 s, also after the
client gave up. A silent site takes two places (HTTPS and HTTP), so five of them
stop every new connection. The Observatory then answers `site-down` for healthy
sites, while `/api/v2/health` stays `ok`. `slirp4netns` had no such limit with
200 open attempts (measured 2026-12-10, RootlessKit 3.3.0).

Install `slirp4netns` and set the driver in
`~/.config/systemd/user/docker.service.d/rootlesskit-net.conf`:

```ini
[Service]
Environment="DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns"
```

Then run `systemctl --user daemon-reload && systemctl --user restart docker`.
This restarts every container of the host.

## Health-alert monitor

The `health-alert` service polls `GET /api/v2/health` of the observatory every
`HEALTH_ALERT_INTERVAL` seconds (60) and mails `HEALTH_ALERT_RECIPIENT`
(`admin@checkfix.io`) when the check fails `HEALTH_ALERT_THRESHOLD` times in a
row (3): no answer, not HTTP 200, or a body without `status "ok"`, `db true` and
`dns true`. It reminds every `HEALTH_ALERT_REMIND_SECONDS` (21600 = 6 h) while
the service stays down and mails once more on recovery. It has no `depends_on`
on the observatory, so it keeps running exactly when the observatory does not.

Mail goes through mailsendAPI. Two things turn it on:

1. the project key in `secrets/health-alert-mail-key.txt`, mounted as a Docker
   secret (how to get it: `secrets/README.md`). `make up` creates the file
   empty when it is missing; Compose refuses to start the service without it.
2. `HEALTH_ALERT_MAIL_URL` in `.env`: the mailsendAPI base URL the deploy host
   can reach (`http://10.42.0.2:8090` from balrog, `http://10.127.10.5:8080`
   from hosts on 10.127.10.0/24).

Without either, the monitor only logs the mails it would have sent:

```bash
make logs-monitor        # or: docker compose logs -f health-alert
```

Set `HEALTH_ALERT_HOST_LABEL` in `.env` to the name of the deploy host; it is
the host named in the mail.

`monitor/health-alert.sh` and `monitor/Dockerfile` are copies of
`gossling-monorepo/monitor/`. Do not edit them here: change the source and run
`make sync-monitor`, which copies the files and records their SHA-256 in
`monitor/health-alert.sha256`. `npm test` (`test/health-alert-monitor.test.js`)
fails when a copy differs from the recorded hash.

## Commands

### Start services

```bash
docker compose up -d
```

### Start the hardened stack

```bash
docker compose -f docker-compose.yml -f docker-compose.hardened.yml up -d
```

### Stop services

```bash
docker compose down
```

### Stop and remove volumes (fresh start)

```bash
docker compose down -v
```

### View logs

```bash
docker compose logs -f observatory
docker compose logs -f postgres
docker compose logs -f health-alert
```

### Rebuild after code changes

```bash
docker compose up -d --build
```

### Access PostgreSQL directly

```bash
docker compose exec postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"
```

## Configuration

Docker Compose reads variables from `.env` automatically. The most relevant values are:

- `OBSERVATORY_PORT` and `OBSERVATORY_BIND_HOST` for the published API endpoint
- `POSTGRES_PORT`, `POSTGRES_BIND_HOST`, `POSTGRES_USER`, `POSTGRES_PASSWORD`, and `POSTGRES_DB` for the database service
- `HTTPOBS_BASE_URL` if the generated `details_url` must point at a public hostname instead of the local default
- `GIT_SHA` and `RUN_ID` if the image metadata returned by `/api/v2/version` should reflect a specific promoted build
- `HEALTH_ALERT_HOST_LABEL`, `HEALTH_ALERT_MAIL_URL`, `HEALTH_ALERT_RECIPIENT`, `HEALTH_ALERT_INTERVAL`, `HEALTH_ALERT_THRESHOLD` and `HEALTH_ALERT_REMIND_SECONDS` for the health-alert monitor (see above)

For non-Docker development, the application still supports the environment variables in `.env.example` directly.

## CI and image hardening (fork note)

This fork (`secinto/mdn-http-observatory`) runs no GitHub workflows. `.github/workflows/`, `.github/actions/`, `.github/scripts/` and the Dependabot and release-please files are gitignored (see `.gitignore`), so upstream's test workflow (Docker build plus Trivy scan) and its reusable build workflow (scan before push, SBOM and provenance on published images) do not run here. The only tracked workflow, `needs-triage.yml`, is guarded by `github.repository_owner == 'mdn'` and the fork has issues disabled. The checks run instead:

- before code reaches the remote: the lefthook pre-push hook (`.lefthook.yml`) runs `npm install`, eslint, prettier, `tsc` and `npm test`; the pre-commit hook formats and lints the staged files
- at runtime: the `health-alert` monitor (see above) polls `/api/v2/health` and mails the admin when the service stays bad; `make health` is the manual check
- the runtime image is still multi-stage and keeps build-only dependencies out of the final container; nothing scans it automatically, so run an image scan by hand (for example `trivy image mdn-http-observatory-observatory`) before a release

## Notes

- Database migrations run automatically before the API starts
- PostgreSQL data persists in the `postgres_data` volume
- The base Compose file removes writable host log mounts; use `docker compose logs` for runtime logs
- The PostgreSQL image remains the main special case for a future fully non-root rollout because of the upstream entrypoint lifecycle
- When promoting onto an existing local rootless Docker installation, Docker may warn that `mdn-http-observatory_postgres_data` already exists. That is expected for the live volume reuse case.
