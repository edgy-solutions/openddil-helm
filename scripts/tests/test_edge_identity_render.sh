#!/usr/bin/env bash
# ===========================================================================
# test_edge_identity_render.sh — proves the edge identity rule:
#   - an edges[] entry without a non-blank `id` fails helm template, naming
#     the entry (openddil.validateEdgeIdentity checks only id);
#   - OPENDDIL_REGION_ID is the entry's parent, else its region, else `hq`
#     (openddil.edgeRegionId); a missing region no longer fails.
# ===========================================================================
# Driven against the REAL chart (helm template). Writes no file: each values
# document goes to helm on stdin and every render is consumed in a pipe.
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

# region_values <values-doc> -> sets VALS (one OPENDDIL_REGION_ID value per line)
region_values() {
  VALS=$(printf '%s\n' "$1" | helm template t "$CHART" -f - --show-only templates/edge.yaml 2>/dev/null \
    | grep -A1 'name: OPENDDIL_REGION_ID' | grep 'value:')
}

# expect_region <label> <expected> <values-doc>
expect_region() {
  region_values "$3"
  local n bad
  n=$(printf '%s\n' "$VALS" | grep -c 'value:')
  bad=$(printf '%s\n' "$VALS" | grep 'value:' | grep -vc "value: \"$2\"\$")
  if [ "$n" -ge 3 ] && [ "$bad" -eq 0 ]; then
    pass "$1: region env is $2 ($n sites)"
  else
    fail "$1: region env is $2 (sites=$n, mismatching=$bad)"
  fi
}

# a. defaults
ERR=$(helm template t "$CHART" 2>&1 >/dev/null); RC=$?
if [ "$RC" -eq 0 ] && [[ "$ERR" != *"tier identity"* ]]; then
  pass "a: chart defaults render"
else
  fail "a: chart defaults render (rc=$RC)"
fi

# b. entry with no region and no parent renders
render 'edges:
  - { id: edge-01, region: region-east, udpPort: 62040 }
  - { id: edge-02, udpPort: 62041 }
  - { id: edge-03, region: region-west, udpPort: 62042 }'
if [ "$RC" -eq 0 ]; then
  pass "b: entry with no region and no parent renders"
else
  fail "b: entry with no region and no parent renders (rc=$RC)"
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

# d. blank id
render 'edges:
  - { id: edge-01, region: region-east, udpPort: 62040 }
  - { id: "  ", region: region-east, udpPort: 62041 }
  - { id: edge-03, region: region-west, udpPort: 62042 }'
if [ "$RC" -ne 0 ] && [[ "$ERR" == *"edges[1] has no id"* ]]; then
  pass "d: blank id names the entry"
else
  fail "d: blank id names the entry (rc=$RC)"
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

# f-j. region value, single-entry edges so every site belongs to it
expect_region f region-east 'edges:
  - { id: edge-01, region: region-east, udpPort: 62040 }'
expect_region g region-east 'edges:
  - { id: edge-01, parent: region-east, udpPort: 62040 }'
expect_region h hq 'edges:
  - { id: edge-01, udpPort: 62040 }'
expect_region i sector-a 'edges:
  - { id: edge-01, parent: sector-a, region: region-east, udpPort: 62040 }'
expect_region j hq 'edges:
  - { id: edge-01, region: "   ", udpPort: 62040 }'

[ "$FAIL" -eq 0 ] || exit 1
exit 0
