#!/bin/sh
# metrics-link-follow.sh -- keeps each `metrics-<id>` toxiproxy proxy enabled
# only while EVERY uplink proxy on that tier's path to the hub is enabled.
#
# Runs beside toxiproxy (tierMetrics.followLink). Every way a link is toggled
# (the PEP, the supervisor's sequences, by hand) POSTs `enabled` on an
# `uplink-*` proxy, so reading those proxies covers all of them.
#
# FAIL CLOSED: an uplink that cannot be read counts as off, so the metrics
# proxy is disabled. If the metrics proxy itself cannot be read, nothing is
# posted. TOXICS ARE NOT MIRRORED: only `enabled` is followed.
#
# POSIX sh for busybox (sh, wget, sleep, date). No curl, no jq.
#
# Env:
#   TOXI_URL         toxiproxy admin API, e.g. http://127.0.0.1:8475
#   LINKS_FILE       one line per metrics proxy:
#                    metrics-<id> uplink-<id> [uplink-<parent> ...]
#   FOLLOW_INTERVAL  seconds between passes
#   ONCE             1 = one pass, exit 0 (for the test)

log() {
  echo "$(date -u +%FT%TZ) $*"
}

# is_enabled BODY -- true when the proxy JSON says enabled.
is_enabled() {
  case "$1" in
    *'"enabled":true'*|*'"enabled": true'*) return 0 ;;
  esac
  return 1
}

pass() {
  while read -r line; do
    set -- $line
    [ $# -ge 2 ] || continue
    proxy=$1
    shift
    want=true
    reason="all uplinks on"
    for name in "$@"; do
      if ! body=$(wget -q -O - "$TOXI_URL/proxies/$name"); then
        want=false
        reason="$name unreadable"
        break
      fi
      if ! is_enabled "$body"; then
        want=false
        reason="$name off"
        break
      fi
    done
    if ! mbody=$(wget -q -O - "$TOXI_URL/proxies/$proxy"); then
      log "METRICS LINK proxy=$proxy unreadable, no change"
      continue
    fi
    if is_enabled "$mbody"; then have=true; else have=false; fi
    if [ "$have" != "$want" ]; then
      if wget -q -O - --header 'Content-Type: application/json' \
        --post-data "{\"enabled\":$want}" "$TOXI_URL/proxies/$proxy" >/dev/null; then
        ok=1
      else
        ok=0
      fi
      log "METRICS LINK proxy=$proxy enabled=$want reason=$reason upstream_ok=$ok"
    fi
  done < "$LINKS_FILE"
}

while true; do
  pass
  [ "$ONCE" = "1" ] && exit 0
  sleep "$FOLLOW_INTERVAL"
done
