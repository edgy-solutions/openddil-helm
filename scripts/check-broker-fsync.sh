#!/usr/bin/env bash
# ===========================================================================
# check-broker-fsync.sh — does every broker in a LIVE namespace run with
# fsync on, and acknowledge a write only once it is flushed?
# ===========================================================================
# Usage: check-broker-fsync.sh [namespace]
#   namespace   default: openddil (or $OPENDDIL_NAMESPACE)
#   EXPECT      on (default) or off. EXPECT=off is the red-check: against a
#               release that has rolled with fsync on, it must FAIL on every
#               broker, proving this check can fail.
#
# READ-ONLY. It sets nothing and restarts nothing. Per broker it runs two
# commands in the broker's own container, each under a timeout that runs in
# the pod:
#   1. the broker process's own command line (/proc/1/cmdline);
#   2. `rpk cluster config get write_caching_default`.
#
# WHY THE PROCESS AND NOT THE POD SPEC. The pod spec says what the chart asked
# for. The image starts in developer mode, where rpk adds
# --unsafe-bypass-fsync=true to the broker's command line unless the flag is
# already given. What decides whether a write is flushed is the flag the
# running process holds, so that is what is read: the LAST
# --unsafe-bypass-fsync on PID 1's command line.
#
#   bypass false  -> fsync ON
#   bypass true   -> fsync OFF
#   no flag       -> NOT SHOWN: the process carries no flag either way. That is
#                    reported as its own value and never counted as on.
#
# write_caching_default=true lets a broker acknowledge a write before the
# flush, so fsync on without it false still loses acknowledged writes on a
# power cut. With EXPECT=on both must hold. With EXPECT=off only the process
# flag is judged and write caching is printed: a rollback removes the flag but
# leaves write_caching_default as the hook set it.
#
# NOT COVERED: a topic that sets its own write.caching overrides the cluster
# default, and this check does not read topic configs.
#
# EXIT: 0 every broker reads as EXPECT; 1 at least one does not (named; a
# broker that could not be measured counts here); 3 the check could not run
# (kubectl missing, namespace missing, no broker StatefulSet found); 78 the
# cluster guard refused.
# ===========================================================================
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/require-cluster.sh
. "$HERE/lib/require-cluster.sh"
openddil_require_cluster

NS="${1:-${OPENDDIL_NAMESPACE:-openddil}}"
EXPECT="${EXPECT:-on}"
case "$EXPECT" in
  on|off) ;;
  *) echo "EXPECT must be 'on' or 'off', got '$EXPECT'" >&2; exit 2 ;;
esac

command -v kubectl >/dev/null 2>&1 || { echo "kubectl not found — CHECK NOT RUN" >&2; exit 3; }
kubectl get ns "$NS" >/dev/null 2>&1 || { echo "namespace '$NS' not found (or cluster unreachable) — CHECK NOT RUN" >&2; exit 3; }

# Brokers come from the live cluster, not from a list: every broker here is a
# StatefulSet named "<release>-redpanda-<tier>" whose pod is "<name>-0".
sts_names="$(kubectl get statefulsets -n "$NS" -o name 2>/dev/null | sed -n 's|^statefulset.apps/||p' | grep -- '-redpanda-' || true)"
if [ -z "$sts_names" ]; then
  echo "no redpanda broker StatefulSet found in '$NS' — CHECK NOT RUN" >&2
  exit 3
fi

# The last --unsafe-bypass-fsync of a command line given one argument per
# line: "false", "true", "none" (no such flag) or "odd:<value>". Both spellings
# are read: --unsafe-bypass-fsync=V and --unsafe-bypass-fsync V. A bare flag
# with no value is a set boolean switch, so it reads true.
bypass_of() {
  awk '
    BEGIN { v = "none"; take = 0 }
    take { take = 0; if ($0 !~ /^--/) { v = $0; next } }
    /^--unsafe-bypass-fsync=/ { v = substr($0, index($0, "=") + 1); next }
    $0 == "--unsafe-bypass-fsync" { v = "true"; take = 1; next }
    END {
      if (v == "1") v = "true"
      if (v == "0") v = "false"
      if (v != "true" && v != "false" && v != "none") v = "odd:" v
      print v
    }'
}

echo "broker fsync check — namespace '$NS', EXPECT=$EXPECT (read-only)"
echo
printf '%-34s %-12s %-14s %s\n' BROKER FSYNC WRITE_CACHING RESULT

fail=0
n=0
while IFS= read -r name; do
  [ -n "$name" ] || continue
  n=$((n + 1))
  pod="${name}-0"

  # 1. the running process. PID 1 must be the broker binary itself: a wrapper
  #    in its place would make its command line say nothing about the broker.
  args="$(MSYS_NO_PATHCONV=1 kubectl -n "$NS" exec "$pod" -c redpanda -- \
            timeout 10 sh -c 'tr "\0" "\n" < /proc/1/cmdline' 2>/dev/null)" || args=""
  argv0="$(printf '%s\n' "$args" | head -1)"
  if [ -z "$args" ]; then
    fsync="unmeasured"
  elif [ "${argv0##*/}" != "redpanda" ]; then
    fsync="not-broker"
  else
    case "$(printf '%s\n' "$args" | bypass_of)" in
      false) fsync="on" ;;
      true)  fsync="off" ;;
      none)  fsync="no-flag" ;;
      *)     fsync="unreadable" ;;
    esac
  fi

  # 2. the cluster setting. rpk prints a string-typed property quoted, and on
  #    a cluster using a licensed feature it adds a line starting "WARNING:".
  #    The value is the last line that is neither that nor blank.
  wc="$(MSYS_NO_PATHCONV=1 kubectl -n "$NS" exec "$pod" -c redpanda -- \
          timeout 20 rpk cluster config get write_caching_default 2>/dev/null \
          | grep -v -e '^WARNING' -e '^[[:space:]]*$' | tail -1 | tr -d '[:space:]"')" || wc=""
  [ -n "$wc" ] || wc="unmeasured"

  if [ "$EXPECT" = "on" ]; then
    if [ "$fsync" = "on" ] && [ "$wc" = "false" ]; then res=PASS; else res=FAIL; fail=1; fi
  else
    if [ "$fsync" = "off" ]; then res=PASS; else res=FAIL; fail=1; fi
  fi
  printf '%-34s %-12s %-14s %s\n' "$name" "$fsync" "$wc" "$res"
done <<EOF
$sts_names
EOF

echo
if [ "$fail" -eq 0 ]; then
  if [ "$EXPECT" = "on" ]; then
    echo "RESULT: PASS — $n brokers run with fsync on and write_caching_default=false"
  else
    echo "RESULT: PASS — $n brokers run with fsync off (write caching is printed, not judged)"
  fi
  exit 0
fi
if [ "$EXPECT" = "on" ]; then
  echo "RESULT: FAIL — at least one broker is not fsync on with write_caching_default=false (see the table)"
else
  echo "RESULT: FAIL — at least one broker is not fsync off (see the table)"
fi
exit 1
