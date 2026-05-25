#!/bin/bash
# openclaw gateway watchdog for macOS.
# Detects two failure modes that produced the 2026-05-21 outage on priya:
#   1. gateway /health unresponsive (HTTP timeout or non-200)
#   2. ephemeral-port pool near exhaustion (TIME_WAIT count above threshold)
# On sustained failure, kickstarts the gateway LaunchAgent with a cooldown
# so we never restart more than once per COOLDOWN_S seconds.

set -u

PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin
export PATH

HOME_DIR="${HOME:-/Users/bujosa}"
LOG="$HOME_DIR/.openclaw/logs/watchdog.log"
STATE="$HOME_DIR/.openclaw/state/watchdog.state"

GATEWAY_URL="http://localhost:18789/health"
GATEWAY_LABEL="ai.openclaw.gateway"

HEALTH_TIMEOUT_S=5
# Ephemeral pool is 10000-65535 (~55k ports) after sysctl tuning.
# Warn if TIME_WAIT count exceeds WARN; only treat as recovery trigger if it
# exceeds CRIT (close to pool limit, i.e. real risk of port exhaustion).
TIME_WAIT_WARN=20000
TIME_WAIT_CRIT=45000
CONSECUTIVE_FAILS=2
COOLDOWN_S=300
EXTERNAL_PROBE_HOST="https://api.telegram.org"

mkdir -p "$(dirname "$LOG")" "$(dirname "$STATE")"

log() { printf '%s [watchdog] %s\n' "$(date -Iseconds)" "$*" >> "$LOG"; }

read_state() {
  last_restart=0
  fail_count=0
  if [ -f "$STATE" ]; then
    while IFS='=' read -r k v; do
      case "$k" in
        last_restart) last_restart="$v" ;;
        fail_count)   fail_count="$v" ;;
      esac
    done < "$STATE"
  fi
}

write_state() {
  printf 'last_restart=%s\nfail_count=%s\n' "$1" "$2" > "$STATE"
}

read_state
now=$(date +%s)

health_code=$(curl -sS -m "$HEALTH_TIMEOUT_S" -o /dev/null -w '%{http_code}' "$GATEWAY_URL" 2>/dev/null || echo 000)
tw_count=$(netstat -an -p tcp 2>/dev/null | awk '/TIME_WAIT/{c++} END{print c+0}')

reasons=""
degraded=0
if [ "$health_code" != "200" ]; then
  degraded=1
  reasons="$reasons health=$health_code"
fi
if [ "$tw_count" -gt "$TIME_WAIT_CRIT" ]; then
  degraded=1
  reasons="$reasons time_wait_crit=$tw_count"
elif [ "$tw_count" -gt "$TIME_WAIT_WARN" ]; then
  log "warn: time_wait=$tw_count (above $TIME_WAIT_WARN; not yet critical)"
fi

if [ "$degraded" = 0 ]; then
  if [ "$fail_count" -gt 0 ]; then
    log "recovered: health=$health_code time_wait=$tw_count"
  fi
  write_state "$last_restart" 0
  exit 0
fi

fail_count=$((fail_count + 1))
log "degraded ($fail_count/$CONSECUTIVE_FAILS):$reasons"

if [ "$fail_count" -lt "$CONSECUTIVE_FAILS" ]; then
  write_state "$last_restart" "$fail_count"
  exit 0
fi

since_last=$((now - last_restart))
if [ "$since_last" -lt "$COOLDOWN_S" ]; then
  log "recovery in cooldown ($since_last s < $COOLDOWN_S s); waiting"
  write_state "$last_restart" "$fail_count"
  exit 0
fi

external_code=$(curl -sS -m 5 -o /dev/null -w '%{http_code}' "$EXTERNAL_PROBE_HOST" 2>/dev/null || echo 000)
log "pre-recovery probe: external=$external_code"

log "recovery action: kickstart $GATEWAY_LABEL"
kickstart_out=$(launchctl kickstart -k "gui/$(id -u)/$GATEWAY_LABEL" 2>&1)
[ -n "$kickstart_out" ] && log "  $kickstart_out"

sleep 8
post_health=$(curl -sS -m "$HEALTH_TIMEOUT_S" -o /dev/null -w '%{http_code}' "$GATEWAY_URL" 2>/dev/null || echo 000)
post_tw=$(netstat -an -p tcp 2>/dev/null | awk '/TIME_WAIT/{c++} END{print c+0}')
log "post-recovery: health=$post_health time_wait=$post_tw"

write_state "$now" 0
exit 0
