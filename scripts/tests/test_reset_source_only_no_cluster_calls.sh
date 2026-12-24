#!/usr/bin/env bash
# ===========================================================================
# test_reset_source_only_no_cluster_calls.sh -- offline proof that sourcing
# reset-scenario.sh with RESET_SCENARIO_SOURCE_ONLY=1 makes no cluster call.
#
# Every reset test sources the script for its functions before its own fakes
# exist. A call made while the script is sourced goes to whatever kubectl is
# first on PATH, and from there to whatever cluster the default configuration
# names.
#
# Cases:
#   A. Sourcing makes no kubectl call. A refusing kubectl, first on PATH,
#      logs each call (cluster-client-refused.sh).
#   B. The seven workload lists exist after sourcing, and each is empty.
#   C. discover_workloads is defined, so a test can run the discovery itself,
#      behind its own fakes.
#   D. Sourcing returns 0 and prints no "discovered:" line.
# Flip: call discover_workloads at top level in every mode, or put the
# discovery back at top level, and cases A and D fail, with each call named.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT:-$HERE/../reset-scenario.sh}"
. "$HERE/cluster-client-refused.sh"

NS="openddil"
RELEASE="openddil"
export NS RELEASE
RESET_SCENARIO_SOURCE_ONLY=1
export RESET_SCENARIO_SOURCE_ONLY
set --

LISTS="POSTGRES_PODS RESTATE_PODS REDPANDA_PODS ELECTRIC_PODS ELECTRIC_DEPLOYS FAUST_DEPLOYS PRODUCER_DEPLOYS"
OUT="$(
  . "$SCRIPT" 2>&1
  echo "RC:$?"
  for v in $LISTS; do echo "LIST:$v:$(declare -p "$v" 2>&1)"; done
  if declare -F discover_workloads > /dev/null; then echo "FN:defined"; else echo "FN:missing"; fi
)"
set +e

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

echo "A: the calls that reached the refusing kubectl while the script was sourced"
cluster_client_refused_check && pass "A: sourcing made no cluster call" \
  || fail "A: sourcing made a cluster call"

for v in $LISTS; do
  echo "$OUT" | grep -qxF "LIST:$v:declare -a $v=()" \
    && pass "B: $v exists and is empty" \
    || fail "B: $v: $(echo "$OUT" | grep "^LIST:$v:" | cut -c1-200)"
done

echo "$OUT" | grep -qx "FN:defined" && pass "C: discover_workloads is defined" \
  || fail "C: discover_workloads is not defined"

echo "$OUT" | grep -qx "RC:0" && pass "D: sourcing returned 0" \
  || fail "D: sourcing returned $(echo "$OUT" | grep '^RC:' | cut -c4-)"
echo "$OUT" | grep -q "^discovered:" && fail "D: sourcing ran the discovery: $(echo "$OUT" | grep '^discovered:')" \
  || pass "D: no discovery line"

echo
if [ "$FAIL" = 0 ]; then echo "test_reset_source_only_no_cluster_calls: ALL PASS"; else echo "test_reset_source_only_no_cluster_calls: FAILED"; exit 1; fi
