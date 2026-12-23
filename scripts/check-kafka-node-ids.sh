#!/usr/bin/env bash
# ===========================================================================
# check-kafka-node-ids.sh -- every Kafka node pool of a release has node id 0
#
# usage: check-kafka-node-ids.sh <namespace> -- <helm template args>
#
# What it checks: with broker.kind=kafka the chart renders one Kafka and one
# KafkaNodePool per broker, each with one replica that asks for node id 0 by an
# annotation. The uplink listeners' advertised address is written for broker 0.
# If the operator gave a pod another id, the advertisement would not apply, a
# child's relay would be sent the pod's own address past the link proxy, and
# nothing would say so. The chart cannot see the id the operator gave, so this
# script reads each pool's status after the install and fails when one is not 0.
#
# When to run it: after an install or upgrade with broker.kind=kafka, and
# before any sever.
#
# The pools to read come from `helm template` with the arguments after `--`
# (release name from OPENDDIL_RELEASE, default openddil; chart from CHART,
# default the repo's openddil-demo). The render goes straight into an awk
# filter that keeps only each pool's apiVersion and name; it is never written
# to a file and never held whole.
#
# A render with no Kafka node pool prints a line and exits 0 with no cluster
# call at all. Otherwise the cluster guard (lib/require-cluster.sh) runs before
# any cluster call.
#
# Exit codes: 0 pass, 1 fail (a pool with a wrong id, or absent), 3 not run (no
# helm or kubectl, the render failed, the namespace is unreachable, a pool read
# failed, or a pool reports no ids), 78 the guard refused.
#
# The status field read here has not been run against an operator; a pool that
# reports nothing is reported as not read, never as a pass.
# ===========================================================================
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REL="${OPENDDIL_RELEASE:-openddil}"
CHART="${CHART:-$HERE/../openddil-demo}"

if [ $# -lt 1 ] || [ "${1:-}" = "--" ]; then
  echo "usage: $0 <namespace> -- <helm template args>" >&2
  exit 3
fi
NS="$1"; shift
if [ "${1:-}" = "--" ]; then shift; fi

if ! command -v helm >/dev/null 2>&1; then
  echo "helm not found: GATE NOT RUN"
  exit 3
fi

# One line per pool: "<apiVersion> <name>". Nothing else leaves the filter.
POOLS="$(helm template "$REL" "$CHART" "$@" 2>/dev/null | awk '
  function flush() {
    if (kind == "KafkaNodePool" && name != "") print api, name
    api = ""; kind = ""; name = ""; inmeta = 0
  }
  /^---/ { flush(); next }
  /^apiVersion:/ { api = $2; next }
  /^kind:/ { kind = $2; next }
  /^metadata:/ { inmeta = 1; next }
  /^[^ #]/ { inmeta = 0 }
  inmeta && name == "" && /^  name:/ {
    n = $2; gsub(/["\047]/, "", n); name = n; next
  }
  END { flush() }
')"
HRC=$?
if [ "$HRC" -ne 0 ]; then
  ERR="$(helm template "$REL" "$CHART" "$@" 2>&1 >/dev/null | tail -n 1)"
  echo "helm template failed: ${ERR:-no message}: GATE NOT RUN"
  exit 3
fi

if [ -z "$POOLS" ]; then
  echo "no Kafka node pool in this render: nothing to check"
  exit 0
fi

# Before the guard: the guard itself calls kubectl, and without one it would
# refuse with 78 where "not run" is the true answer.
if ! command -v kubectl >/dev/null 2>&1; then
  echo "kubectl not found: GATE NOT RUN"
  exit 3
fi

# shellcheck source=lib/require-cluster.sh
. "$HERE/lib/require-cluster.sh"
openddil_require_cluster

if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
  echo "namespace not found or cluster unreachable: GATE NOT RUN"
  exit 3
fi

ERRFILE="$(mktemp)"
trap 'rm -f "$ERRFILE"' EXIT

total=0; ok=0; wrong=0; absent=0; unread=0
while read -r api name; do
  [ -n "$name" ] || continue
  total=$((total + 1))
  group="${api%%/*}"
  if ans="$(kubectl get "kafkanodepools.$group" "$name" -n "$NS" -o jsonpath='{.status.nodeIds}' 2>"$ERRFILE")"; then
    ans="${ans//[[:space:]]/}"
    if [ -z "$ans" ]; then
      echo "NOT READ $name: the pool reports no node ids"
      unread=$((unread + 1))
    elif [ "$ans" = "[0]" ]; then
      echo "OK $name: node ids [0]"
      ok=$((ok + 1))
    else
      echo "WRONG $name: node ids $ans, expected [0]"
      wrong=$((wrong + 1))
    fi
  else
    if grep -qE 'NotFound|not found' "$ERRFILE"; then
      echo "ABSENT $name"
      absent=$((absent + 1))
    else
      echo "kubectl get failed for $name: $(tail -n 1 "$ERRFILE"): GATE NOT RUN"
      exit 3
    fi
  fi
done <<EOF
$POOLS
EOF

echo "Kafka node pools: $total rendered, $ok with node id 0, $wrong wrong, $absent absent, $unread not read"
if [ $((wrong + absent)) -gt 0 ]; then exit 1; fi
if [ "$unread" -gt 0 ]; then exit 3; fi
exit 0
