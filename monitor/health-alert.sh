#!/usr/bin/env bash
# Copy of gossling-monorepo/monitor/health-alert.sh; edit the source and run make sync-monitor.
# health-alert.sh — poll a /health endpoint and mail an admin when it stays bad.
#
# Why: from 2026-09-22 to 2026-10-05 gossling-backend crash-looped 23k times
# against a refused MongoDB. `docker ps` showed "Up N seconds", the TLS step in
# checkfix-tools reported "completed", and nobody was told. This loop turns
# "unhealthy for THRESHOLD checks in a row" into one mail, a reminder every
# REMIND_SECONDS while it stays down, and one mail when it recovers.
#
# Mail goes through mailsendAPI (POST /email, raw project key in Authorization),
# the same service the portal and the pentest broker use. Without a key the
# loop still runs and logs what it would have sent.
#
# Configuration (environment):
#   HEALTH_ALERT_URL             endpoint to poll            (http://backend:3000/health)
#   HEALTH_ALERT_EXPECT          jq predicate on the body    (.status == "ok" and .mongodb == "connected"
#                                                             and no entry in .alerts)
#                                The API sets status "degraded" when no runner is healthy or the queue
#                                does not move, and lists operator alerts (a completed scan without a
#                                result) in .alerts. An API without .alerts is read as "no alert".
#   HEALTH_ALERT_SERVICE         name used in the mail       (gossling-backend)
#   HEALTH_ALERT_HOST_LABEL      host name used in the mail  ($(hostname))
#   HEALTH_ALERT_INTERVAL        seconds between checks      (60)
#   HEALTH_ALERT_THRESHOLD       failed checks before DOWN   (3)
#   HEALTH_ALERT_REMIND_SECONDS  reminder period while down  (21600 = 6 h)
#   HEALTH_ALERT_TIMEOUT         per-check timeout, seconds  (10)
#   HEALTH_ALERT_MAIL_URL        mailsendAPI base URL        (empty = mail disabled)
#   HEALTH_ALERT_MAIL_KEY_FILE   file with the project key   (empty/missing = mail disabled)
#   HEALTH_ALERT_RECIPIENT       who gets the mail           (admin@checkfix.io)
#   HEALTH_ALERT_MAX_CYCLES      stop after N checks, 0 = forever (tests only)

set -uo pipefail

URL=${HEALTH_ALERT_URL:-http://backend:3000/health}
EXPECT=${HEALTH_ALERT_EXPECT:-'.status == "ok" and .mongodb == "connected" and ((.alerts // []) | length == 0)'}
SERVICE=${HEALTH_ALERT_SERVICE:-gossling-backend}
HOST_LABEL=${HEALTH_ALERT_HOST_LABEL:-$(hostname)}
INTERVAL=${HEALTH_ALERT_INTERVAL:-60}
THRESHOLD=${HEALTH_ALERT_THRESHOLD:-3}
REMIND_SECONDS=${HEALTH_ALERT_REMIND_SECONDS:-21600}
TIMEOUT=${HEALTH_ALERT_TIMEOUT:-10}
MAIL_URL=${HEALTH_ALERT_MAIL_URL:-}
MAIL_KEY_FILE=${HEALTH_ALERT_MAIL_KEY_FILE:-}
RECIPIENT=${HEALTH_ALERT_RECIPIENT:-admin@checkfix.io}
MAX_CYCLES=${HEALTH_ALERT_MAX_CYCLES:-0}

log() { printf '%s [health-alert] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
utc() { date -u -d "@$1" +'%Y-%m-%d %H:%M:%S UTC' 2>/dev/null || date -u -r "$1" +'%Y-%m-%d %H:%M:%S UTC'; }

MAIL_KEY=""
if [[ -n "$MAIL_KEY_FILE" && -r "$MAIL_KEY_FILE" ]]; then
    MAIL_KEY=$(tr -d '[:space:]' < "$MAIL_KEY_FILE")
fi
if [[ -z "$MAIL_URL" || -z "$MAIL_KEY" ]]; then
    log "mail disabled (HEALTH_ALERT_MAIL_URL or key in HEALTH_ALERT_MAIL_KEY_FILE missing); alerts are only logged"
fi
log "watching $SERVICE at $URL every ${INTERVAL}s, DOWN after $THRESHOLD failed checks, recipient $RECIPIENT"

# check — sets REASON and returns 0 when healthy.
REASON=""
check() {
    local out code body
    out=$(curl -sS -m "$TIMEOUT" -w '\n%{http_code}' "$URL" 2>&1)
    code=${out##*$'\n'}
    body=${out%$'\n'*}
    if [[ "$code" != 200 ]]; then
        if [[ "$code" == 000 || ! "$code" =~ ^[0-9]{3}$ ]]; then
            REASON="no HTTP response: $(printf '%s' "$body" | tr '\n' ' ' | cut -c1-300)"
        else
            REASON="HTTP $code: $(printf '%s' "$body" | tr '\n' ' ' | cut -c1-300)"
        fi
        return 1
    fi
    if ! printf '%s' "$body" | jq -e "$EXPECT" > /dev/null 2>&1; then
        REASON="HTTP 200 but body fails [$EXPECT]: $(printf '%s' "$body" | tr '\n' ' ' | cut -c1-300)"
        return 1
    fi
    REASON=""
    return 0
}

# send_mail SUBJECT BODY — returns 0 when mailsendAPI accepted it (or mail is
# disabled, so the state machine moves on instead of retrying every cycle).
send_mail() {
    local subject=$1 body=$2 payload code
    if [[ -z "$MAIL_URL" || -z "$MAIL_KEY" ]]; then
        log "would send: $subject"
        return 0
    fi
    payload=$(jq -n --arg r "$RECIPIENT" --arg s "$subject" \
        --arg b "$(printf '%s' "$body" | base64 | tr -d '\n')" \
        '{recipient: $r, subject: $s, body: $b, is_html: false, sender_name: "CheckFix Monitoring"}')
    code=$(curl -sS -m 15 -o /dev/null -w '%{http_code}' -X POST "${MAIL_URL%/}/email" \
        -H "Authorization: $MAIL_KEY" -H 'Content-Type: application/json' \
        --data "$payload" 2>/dev/null)
    if [[ "$code" =~ ^2 ]]; then
        log "mail sent: $subject"
        return 0
    fi
    log "mail send failed (HTTP ${code:-none}): $subject; retrying next check"
    return 1
}

details() {
    cat <<EOF
Service:   $SERVICE
Host:      $HOST_LABEL
Endpoint:  $URL
Down since: $(utc "$down_since")
Consecutive failed checks: $fails
Last error: $REASON

First steps on $HOST_LABEL:
  docker ps -a --filter name=$SERVICE
  docker inspect -f '{{.RestartCount}} {{.State.Status}}' $SERVICE
  docker logs --since 15m $SERVICE

Sent by the health-alert monitor (gossling-monorepo/monitor/health-alert.sh).
EOF
}

fails=0 down_since=0 alerted=0 last_mail=0 cycles=0
trap 'log "stopping"; exit 0' TERM INT

while :; do
    now=$(date +%s)
    if check; then
        if (( alerted )); then
            downtime=$(( now - down_since ))
            body="$SERVICE on $HOST_LABEL answers $URL correctly again.
Down since: $(utc "$down_since")
Recovered:  $(utc "$now")
Downtime:   $(( downtime / 3600 ))h $(( downtime % 3600 / 60 ))m"
            if send_mail "[RECOVERED] $SERVICE on $HOST_LABEL" "$body"; then
                alerted=0
            fi
        elif (( fails > 0 )); then
            log "healthy again after $fails failed check(s), below threshold"
        fi
        (( alerted )) || { fails=0; down_since=0; }
    else
        (( fails == 0 )) && down_since=$now
        fails=$(( fails + 1 ))
        log "check failed ($fails): $REASON"
        if (( fails >= THRESHOLD && ! alerted )); then
            if send_mail "[ALERT] $SERVICE DOWN on $HOST_LABEL" "$(details)"; then
                alerted=1 last_mail=$now
            fi
        elif (( alerted && now - last_mail >= REMIND_SECONDS )); then
            if send_mail "[ALERT] $SERVICE still DOWN on $HOST_LABEL" "$(details)"; then
                last_mail=$now
            fi
        fi
    fi

    cycles=$(( cycles + 1 ))
    (( MAX_CYCLES > 0 && cycles >= MAX_CYCLES )) && break
    # Background sleep + wait so TERM from `docker stop` is handled at once.
    sleep "$INTERVAL" & wait $!
done
