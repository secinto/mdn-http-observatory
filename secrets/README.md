# Health-alert mail key

`secrets/health-alert-mail-key.txt` holds the mailsendAPI **project key** the
`health-alert` service uses to mail `admin@checkfix.io` when the observatory's
`GET /api/v2/health` stays bad. The file is mounted into the container as the
Docker secret `/run/secrets/health_alert_mail_key`.

Compose refuses to start a service whose secret file is missing, so the file
must exist. `make up` creates it empty when it is missing; without `make`:

```bash
install -m 600 /dev/null secrets/health-alert-mail-key.txt
```

An empty file, or an empty `HEALTH_ALERT_MAIL_URL`, means the monitor only
logs what it would have sent (`docker compose logs health-alert`).

## Get the key

The mailsendAPI project `service-alerts` already exists. It is the same key as
`secrets/health-alert-mail-key.txt` of gossling-monorepo on phishy; copy it from
there, or read it from the mailsendAPI admin (`GET /admin/projects` with the
admin key). Then:

```bash
install -m 600 /dev/null secrets/health-alert-mail-key.txt
printf '%s\n' '<project key>' > secrets/health-alert-mail-key.txt
```

Set `HEALTH_ALERT_MAIL_URL` in `.env` to the mailsendAPI base URL the deploy
host can reach:

| Deploy host              | `HEALTH_ALERT_MAIL_URL`   |
| ------------------------ | ------------------------- |
| a host on 10.127.10.0/24 | `http://10.127.10.5:8080` |
| balrog                   | `http://10.42.0.2:8090`   |

Then `make up` (or `docker compose up -d health-alert`) and check the first
log line: `mail disabled` means the key or the URL is still missing.

The monitor sends plain-text mail (`POST /email`, raw project key in
`Authorization`), so the project needs no templates.
