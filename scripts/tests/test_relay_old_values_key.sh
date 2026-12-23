#!/usr/bin/env bash
# ===========================================================================
# test_relay_old_values_key.sh -- the values key redpandaConnect became relay;
# a values file that still sets it must fail the render, not be ignored.
#
# Cases:
#   A. --set redpandaConnect.image.tag=x exits non-zero and stderr names both
#      keys.
#   B. an empty redpandaConnect (set to {}) fails the same way.
#   C. the plain render exits 0.
# The render goes to /dev/null or a stderr file; nothing rendered is kept.
# ===========================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

for c in "A|--set redpandaConnect.image.tag=x" "B|--set-json redpandaConnect={}"; do
  id="${c%%|*}"; arg="${c#*|}"
  # shellcheck disable=SC2086
  helm template t "$CHART" $arg > /dev/null 2> "$T/err"; rc=$?
  if [ "$rc" -ne 0 ] && grep -q 'redpandaConnect' "$T/err" && grep -q 'relay' "$T/err"; then
    pass "$id: $arg fails the render and names both keys"
  else fail "$id: $arg exited $rc; stderr: $(head -c 300 "$T/err" | tr '\n' ' ')"; fi
done

helm template t "$CHART" > /dev/null 2> "$T/err"; rc=$?
[ "$rc" -eq 0 ] && pass "C: the plain render exits 0" || fail "C: the plain render exited $rc"

[ "$FAIL" -eq 0 ] && { echo "test_relay_old_values_key: ALL PASS"; exit 0; }
echo "test_relay_old_values_key: FAILED"; exit 1
