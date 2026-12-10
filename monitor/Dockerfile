# Copy of gossling-monorepo/monitor/Dockerfile; edit the source and run make sync-monitor.
# health-alert monitor: polls the backend /health and mails an admin via
# mailsendAPI when it stays bad (see health-alert.sh for the behaviour).
FROM alpine:3.22
RUN apk add --no-cache bash curl jq ca-certificates coreutils
COPY health-alert.sh /usr/local/bin/health-alert.sh
RUN chmod 0755 /usr/local/bin/health-alert.sh
ENTRYPOINT ["/usr/local/bin/health-alert.sh"]
