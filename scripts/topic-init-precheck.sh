#!/usr/bin/env bash
# ===========================================================================
# topic-init-precheck.sh -- say beforehand which topic-init steps would fail on
# a broker, and which cannot be told, without changing anything on it.
#
# Usage: topic-init-precheck.sh <broker host:port> <rendered-topic-init-script>
#
# READ-ONLY. The only kafkactl calls are `get topics` and
# `describe topic <t> --all-configs`, made through one function that refuses
# every other verb (exit 4). The rendered script is only read for its
# "name|-p N -r N -c k=v ..." specs; it is never run. Nothing is written
# anywhere but stdout and stderr.
#
# What it can tell, measured on a one-node Redpanda v26.1.7 with kafkactl
# v5.22.0:
#   - a wanted config key the broker does not know: the real alter fails on it
#     (step=alter reason=unknown_key). The known keys are those the broker lists
#     for a topic that exists; with no topic present they cannot be listed.
# What it cannot tell:
#   - whether a missing topic's create would succeed: the broker's
#     --validate-only accepts bad keys, bad values and impossible replica
#     counts, so it proves nothing, and this script does not call it
#     (PRECHECK_NOT_CHECKED reason=broker_does_not_validate);
#   - whether a changed value would be accepted: it is reported as
#     PRECHECK_WOULD_CHANGE and counted as not checked.
# Partition counts are not reported here: scripts/check-topic-partitions.sh does.
#
# It has been run against a local broker only. A "would not fail" answer is
# what the broker listed at that moment, not a promise about the upgrade.
#
# Exit: 0 nothing would fail, nothing unchecked; 1 at least one would fail;
#       2 usage error or broker unreachable; 3 nothing would fail but
#       something is not checked; 4 internal: a write verb was asked for.
# Output: PRECHECK_BROKER_UNREACHABLE, PRECHECK_WOULD_FAIL,
#         PRECHECK_NOT_CHECKED, PRECHECK_WOULD_CHANGE, and a last line
#         PRECHECK_RESULT would_fail=<n> not_checked=<n> would_change=<n>
#         topics=<n> broker=<b>
# ===========================================================================
set -u

[ "$#" -eq 2 ] || { echo "usage: $0 <broker host:port> <rendered-topic-init-script>" >&2; exit 2; }
BROKER="$1"; SCRIPT="$2"
[ -r "$SCRIPT" ] || { echo "usage: cannot read $SCRIPT" >&2; exit 2; }

# The one place a kafkactl call is built. Only read verbs pass.
kc() {
  case "${1:-}" in
    get|describe) ;;
    *) echo "internal: a write verb was asked for: ${1:-}" >&2; exit 4 ;;
  esac
  # stdin from /dev/null: a wrapper that runs the client in a container with -i
  # would otherwise read the spec list this script is looping over.
  BROKERS="$BROKER" "${KAFKACTL:-kafkactl}" "$@" < /dev/null
}

specs=$(grep -oE '"[a-z0-9._-]+\|-p [0-9]+ [^"]*"' "$SCRIPT" | tr -d '"')
if [ -z "$specs" ]; then echo "usage: no topic spec in $SCRIPT" >&2; exit 2; fi

if ! kc get topics >/dev/null 2>&1; then
  echo "PRECHECK_BROKER_UNREACHABLE broker=$BROKER"
  exit 2
fi

would_fail=0; not_checked=0; would_change=0; topics=0; known=""


# The broker's all-configs listing of one topic, as "key value" lines. Empty
# when the topic does not exist.
configs_of() {
  kc describe topic "$1" --all-configs 2>/dev/null \
    | awk '/^CONFIG[ \t]/ {on=1; next} on && NF==0 {exit} on {print $1, $2}'
}

# Pass 1: which topics exist; the known-key list comes from the first one.
declare -A LIVE
while IFS= read -r spec; do
  [ -n "$spec" ] || continue
  t="${spec%%|*}"
  out=$(configs_of "$t")
  if [ -n "$out" ]; then
    LIVE[$t]="$out"
    [ -n "$known" ] || known=$(printf '%s\n' "$out" | awk '{print $1}')
  fi
done <<< "$specs"

# Pass 2: the verdict per topic and wanted key.
while IFS= read -r spec; do
  [ -n "$spec" ] || continue
  t="${spec%%|*}"; args="${spec#*|}"
  topics=$((topics + 1))
  wanted=$(printf '%s\n' "$args" | grep -oE -- '-c [^ ]+' | sed 's/^-c //')
  if [ -z "${LIVE[$t]+x}" ]; then
    echo "PRECHECK_NOT_CHECKED topic=$t step=create reason=broker_does_not_validate"
    not_checked=$((not_checked + 1))
  fi
  while IFS= read -r kv; do
    [ -n "$kv" ] || continue
    k="${kv%%=*}"; v="${kv#*=}"
    if [ -n "$known" ] && ! printf '%s\n' "$known" | grep -qxF -- "$k"; then
      echo "PRECHECK_WOULD_FAIL topic=$t step=alter reason=unknown_key key=$k"
      would_fail=$((would_fail + 1))
      continue
    fi
    if [ -n "${LIVE[$t]+x}" ]; then
      lv=$(printf '%s\n' "${LIVE[$t]}" | awk -v k="$k" '$1 == k {print $2; exit}')
      if [ "$lv" != "$v" ]; then
        echo "PRECHECK_WOULD_CHANGE topic=$t key=$k live=$lv wanted=$v"
        would_change=$((would_change + 1))
        not_checked=$((not_checked + 1))
      fi
    fi
  done <<< "$wanted"
done <<< "$specs"

echo "PRECHECK_RESULT would_fail=$would_fail not_checked=$not_checked would_change=$would_change topics=$topics broker=$BROKER"
[ "$would_fail" -eq 0 ] || exit 1
[ "$not_checked" -eq 0 ] || exit 3
exit 0
