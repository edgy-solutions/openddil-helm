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
#     (step=alter reason=unknown_key). The known keys are the union of the keys
#     listed for every topic that was described, not the first topic's only: a
#     key the broker lists for any topic is a key it knows. With no topic
#     described, keys are not checked.
# What it cannot tell:
#   - whether a missing topic's create would succeed: the broker's
#     --validate-only accepts bad keys, bad values and impossible replica
#     counts, so it proves nothing, and this script does not call it
#     (PRECHECK_NOT_CHECKED reason=broker_does_not_validate);
#   - whether a changed value would be accepted: it is reported as
#     PRECHECK_WOULD_CHANGE and counted as not checked.
# A topic the broker lists but whose describe fails is PRECHECK_READ_FAILED
# (not "missing", and none of its keys are judged). Its reason is exit_N (the
# describe exited N), empty_answer (exit 0 and no output at all) or
# no_config_section (exit 0 with output that holds no CONFIG section, or a
# CONFIG section with no key under it).
# The listing itself is read by its header row (TOPIC ... PARTITIONS ...), which
# the client prints for an empty broker too. The header is the first line that
# is not blank. An answer without that row there, empty or not, is
# PRECHECK_LISTING_UNREAD and exit 5: "no topics" is never read out of an
# answer that is not a listing. No PRECHECK_RESULT line is printed then, so
# exit 5 with no result line means the listing was not read. A notice the
# client prints on stdout before the header stops the pre-check the same way
# (reason=no_header).
# Carriage returns are removed from every answer before it is read: a client run
# behind a terminal wrapper ends each line with one, and a live value that kept
# it would be reported as a change that is not there.
# Partition counts are not reported here: scripts/check-topic-partitions.sh does.
#
# The script passes no sign-in settings to the client, so it reaches only a
# broker that needs none, or one whose settings are in the admin client's own
# configuration; a broker that refuses the session and one that cannot be
# reached look the same here (PRECHECK_BROKER_UNREACHABLE_OR_REFUSED).
#
# It has been run against a local broker only. A "would not fail" answer is
# what the broker listed at that moment, not a promise about the upgrade.
#
# Exit: 1 at least one step would fail; 5 nothing would fail but the listing,
#       or a topic it names, could not be read; 3 nothing would fail but something is
#       not checked; 0 nothing would fail, nothing unchecked; 2 usage error or
#       broker unreachable or refused; 4 internal: a write verb was asked for.
# Output: PRECHECK_BROKER_UNREACHABLE_OR_REFUSED, PRECHECK_LISTING_UNREAD,
#         PRECHECK_WOULD_FAIL,
#         PRECHECK_NOT_CHECKED, PRECHECK_READ_FAILED, PRECHECK_WOULD_CHANGE, and
#         a last line PRECHECK_RESULT would_fail=<n> not_checked=<n>
#         would_change=<n> topics=<n> described=<n> read_failed=<n> broker=<b>
# ===========================================================================
set -u

[ "$#" -eq 2 ] || { echo "usage: $0 <broker host:port> <rendered-topic-init-script>" >&2; exit 2; }
BROKER="$1"; SCRIPT="$2"
[ -r "$SCRIPT" ] || { echo "usage: cannot read $SCRIPT" >&2; exit 2; }

# The one place a kafkactl call is built. Only read verbs pass.
#
# Every call below sits inside a command substitution, where `exit` ends only
# that subshell: the script would go on and report the refused call as an
# unreachable broker or an unread topic. So the refusal also signals the
# script's own shell ($$ is that shell's id inside a subshell too), and the
# trap ends the whole run with exit 4 before another line is printed. The
# trap says why itself: the call sites capture or drop the builder's stderr.
trap 'echo "internal: a write verb was asked for; nothing more is run" >&2; exit 4' USR1
kc() {
  case "${1:-}" in
    get|describe) ;;
    *) echo "internal: a write verb was asked for: ${1:-}" >&2
       kill -s USR1 "$$"; exit 4 ;;
  esac
  # stdin from /dev/null: a wrapper that runs the client in a container with -i
  # would otherwise read the spec list this script is looping over.
  BROKERS="$BROKER" "${KAFKACTL:-kafkactl}" "$@" < /dev/null
}

specs=$(grep -oE '"[a-z0-9._-]+\|-p [0-9]+ [^"]*"' "$SCRIPT" | tr -d '"')
if [ -z "$specs" ]; then echo "usage: no topic spec in $SCRIPT" >&2; exit 2; fi

if ! listing=$(kc get topics 2>/dev/null); then
  echo "PRECHECK_BROKER_UNREACHABLE_OR_REFUSED broker=$BROKER"
  exit 2
fi
listing=${listing//$'\r'/}
# The header row is recognised by its words, never dropped by position. With
# no such row the answer is not a listing: stop, and judge nothing from it.
header=$(printf '%s\n' "$listing" | awk 'NF {print; exit}')
if ! printf '%s\n' "$header" | grep -qE '^TOPIC[[:space:]]+PARTITIONS([[:space:]]|$)'; then
  if [ -z "$header" ]; then reason=empty_answer; else reason=no_header; fi
  echo "PRECHECK_LISTING_UNREAD broker=$BROKER step=list reason=$reason"
  exit 5
fi
# The topic names the broker has: the first column of every row after the header.
have_names=$(printf '%s\n' "$listing" | awk 'NF && !h {h=1; next} NF {print $1}')

would_fail=0; not_checked=0; would_change=0; topics=0; described=0; read_failed=0
known=""

# One describe call. Sets D_RC, D_ERR (stderr), D_OUT (stdout) and D_CFG ("key
# value" lines from the all-configs listing), without a temp file: stdout travels on fd 3,
# stderr is captured, and both come back in one string split at a marker.
D_RC=0; D_ERR=""; D_OUT=""; D_CFG=""
describe_one() {
  local res rest out
  res=$( { e=$(kc describe topic "$1" --all-configs 2>&1 1>&3 3>&-); printf '\036%s\036%s' "$?" "$e"; } 3>&1 )
  out="${res%%$'\036'*}"; rest="${res#*$'\036'}"; out=${out//$'\r'/}; D_OUT="$out"
  D_RC="${rest%%$'\036'*}"; D_ERR="${rest#*$'\036'}"
  D_CFG=$(printf '%s\n' "$out" | awk '/^CONFIG[ \t]/ {on=1; next} on && NF==0 {exit} on {print $1, $2}')
}

# Pass 1: describe every spec topic the broker lists; the known keys are the
# union over all of them.
declare -A LIVE
declare -A FAILED
while IFS= read -r spec; do
  [ -n "$spec" ] || continue
  t="${spec%%|*}"
  printf '%s\n' "$have_names" | grep -qxF -- "$t" || continue
  describe_one "$t"
  if [ "$D_RC" -eq 0 ] && [ -n "$D_CFG" ]; then
    LIVE[$t]="$D_CFG"
    described=$((described + 1))
    known=$(printf '%s\n%s\n' "$known" "$(printf '%s\n' "$D_CFG" | awk '{print $1}')" | awk 'NF && !s[$0]++')
  else
    if [ "$D_RC" -ne 0 ]; then reason="exit_$D_RC"
    elif [ -z "${D_OUT//[[:space:]]/}" ]; then reason="empty_answer"
    else reason="no_config_section"; fi
    detail="${D_ERR%%$'\n'*}"; detail="${detail//\"/\'}"; detail="${detail:0:160}"
    FAILED[$t]="$reason|$detail"
  fi
done <<< "$specs"

# Pass 2: the verdict per topic and wanted key.
while IFS= read -r spec; do
  [ -n "$spec" ] || continue
  t="${spec%%|*}"; args="${spec#*|}"
  topics=$((topics + 1))
  wanted=$(printf '%s\n' "$args" | grep -oE -- '-c [^ ]+' | sed 's/^-c //')
  if [ -n "${FAILED[$t]+x}" ]; then
    echo "PRECHECK_READ_FAILED topic=$t step=describe reason=${FAILED[$t]%%|*} detail=\"${FAILED[$t]#*|}\""
    read_failed=$((read_failed + 1))
    continue
  fi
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

echo "PRECHECK_RESULT would_fail=$would_fail not_checked=$not_checked would_change=$would_change topics=$topics described=$described read_failed=$read_failed broker=$BROKER"
[ "$would_fail" -eq 0 ] || exit 1
[ "$read_failed" -eq 0 ] || exit 5
[ "$not_checked" -eq 0 ] || exit 3
exit 0
