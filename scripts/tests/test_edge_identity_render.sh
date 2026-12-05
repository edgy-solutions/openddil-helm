#!/usr/bin/env bash
# ===========================================================================
# test_edge_identity_render.sh — proves openddil.validateEdgeIdentity fires:
# an edges[] entry without a non-blank `id` or `region` fails helm template,
# naming the entry, while the chart's default edges still render.
# ===========================================================================
# Driven against the REAL chart (helm template). Writes no file: each values
# document goes to helm on stdin, the render goes to /dev/null, and only
# stderr is captured. Ids are the chart's own defaults (edge-01/02/03).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="$(cd "$HERE/../.." && pwd)/openddil-demo"

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

# render <values-doc> -> sets ERR and RC
render() {
  ERR=$(printf '%s\n' "$1" | helm template t "$CHART" -f - 2>&1 >/dev/null)
  RC=$?
}

# a. defaults
ERR=$(helm template t "$CHART" 2>&1 >/dev/null); RC=$?
if [ "$RC" -eq 0 ] && [[ "$ERR" != *"tier identity"* ]]; then
  pass "a: chart defaults render"
else
  fail "a: chart defaults render (rc=$RC)"
fi

# b. second entry has no region
render 'edges:
  - { id: edge-01, region: region-east, udpPort: 62040 }
  - { id: edge-02, udpPort: 62041 }
  - { id: edge-03, region: region-west, udpPort: 62042 }'
if [ "$RC" -ne 0 ] && [[ "$ERR" == *"edges[1] (id edge-02) has no region"* ]]; then
  pass "b: missing region names the entry"
else
  fail "b: missing region names the entry (rc=$RC)"
fi

# c. first entry has no id
render 'edges:
  - { region: region-east, udpPort: 62040 }
  - { id: edge-02, region: region-east, udpPort: 62041 }
  - { id: edge-03, region: region-west, udpPort: 62042 }'
if [ "$RC" -ne 0 ] && [[ "$ERR" == *"edges[0] has no id"* ]]; then
  pass "c: missing id names the entry"
else
  fail "c: missing id names the entry (rc=$RC)"
fi

# d. blank region
render 'edges:
  - { id: edge-01, region: region-east, udpPort: 62040 }
  - { id: edge-02, region: "   ", udpPort: 62041 }
  - { id: edge-03, region: region-west, udpPort: 62042 }'
if [ "$RC" -ne 0 ] && [[ "$ERR" == *"has no region"* ]]; then
  pass "d: blank region refused"
else
  fail "d: blank region refused (rc=$RC)"
fi

# e. all declared explicitly
render 'edges:
  - { id: edge-01, region: region-east, udpPort: 62040 }
  - { id: edge-02, region: region-east, udpPort: 62041 }
  - { id: edge-03, region: region-west, udpPort: 62042 }'
if [ "$RC" -eq 0 ]; then
  pass "e: fully declared edges render"
else
  fail "e: fully declared edges render (rc=$RC)"
fi

[ "$FAIL" -eq 0 ] || exit 1
exit 0
