#!/usr/bin/env bash
# test_tier_id_collisions.sh -- the chart refuses a values set in which two tiers would render an
# object of the same kind and name, and renders every set whose tier ids differ.
#
# Every render is held in memory: helm's output goes straight into a Python lister that prints
# only the kind and name of objects that appear more than once, so no render and no Secret is
# written anywhere. helm's own exit status is read at every render, inside the command
# substitution that runs it, so a failed render is never read as a render with nothing in it.
#
#   F  a colliding pair fails the render, and helm's error names both entries by their values
#      path, the id, and the object. The same values rendered by a copy of the chart without the
#      check's call must render that object at least twice, so the message names an object the
#      pair really collides on.
#   H  a tier that renders a broker with id "hq" fails the render, naming its values path and the
#      hub's own broker, which the copy without the check renders at least twice. So does a tier
#      node with id "hub" while the failure-episodes backfill is on, naming the hub's own
#      backfill Job, and a tier node with id "check-hub", whose run Job would be the hub's
#      check Job.
#   K  two managed tiers whose ids are k and check-k (backfill on) or k and intake-k (cmReports
#      on) fail the render, naming both values paths and ids and the object both would render,
#      which the copy without the check renders at least twice.
#   P  ids that differ (in case, by a suffix or a prefix), a repeated id that only one entry
#      renders (tier nodes off, or a tier filter that leaves it out), and the default, all-on and
#      fixture sets render, with no object of one kind and name twice. So does a region with
#      id "hq" that no tier node manages, which renders no broker, and an edge with id hq-east;
#      and an edge with id "hub" with the backfill off, with tier nodes off, or left out of the
#      tier filter, so that no backfill Job is rendered under its id. The K pairs and check-hub
#      render with the switch that would make them meet off, with tier nodes off, and with
#      either id left out of the tier filter; so does an id intake-pep-only-<k>.
#
# Usage: bash scripts/tests/test_tier_id_collisions.sh   (needs helm, and python3 with PyYAML)
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
FIXTURE="$HERE/../produces-fixture-values.yaml"

PY=""
for c in python3 python; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf -- "$TMP"' EXIT
fail=0

# Prints "<objects> <repeated>" and then one "<kind>/<name> x<n>" line per repeated object.
DUPS='
import sys, yaml, collections
c = collections.Counter()
for d in yaml.safe_load_all(sys.stdin):
    if isinstance(d, dict) and d.get("kind"):
        c[(d["kind"], (d.get("metadata") or {}).get("name"))] += 1
r = sorted(k for k, v in c.items() if v > 1)
print(sum(c.values()), len(r))
for k in r:
    print("%s/%s x%d" % (k[0], k[1], c[k]))
'

# A copy of the chart without the check's call, to show what each refused set would render.
cp -R "$CHART" "$TMP/plain"
grep -v 'include "openddil.validateTierIdCollisions"' "$CHART/templates/hub.yaml" > "$TMP/plain/templates/hub.yaml"
if cmp -s "$CHART/templates/hub.yaml" "$TMP/plain/templates/hub.yaml"; then
  echo "FAIL setup: hub.yaml carries no call to openddil.validateTierIdCollisions"; exit 1
fi

V="$TMP/v"; mkdir -p "$V"
E01='  - {id: edge-01, region: region-east, udpPort: 62040}'
# vals <name> <yaml lines...>
vals() { local n=$1; shift; printf '%s\n' "$@" > "$V/$n.yaml"; }

# An edge whose id is a region's id, under hq, with a tier below it: the shape the tier tests
# used before they set regions empty.
vals shape    'edges:' "$E01" '  - {id: region-east, region: hq, hasChildren: true}' \
                       '  - {id: sector-7, parent: region-east, hasChildren: true}'
vals edges2   'edges:' "$E01" '  - {id: edge-01, region: region-west, udpPort: 62041}'
vals regions2 'edges:' "$E01" 'regions:' '  - {id: region-east}' '  - {id: region-east}'
vals tiersE   'tiers:' '  - {id: a, kind: edge, parent: root, directIngest: true}' \
                       '  - {id: a, kind: edge, parent: root, directIngest: true}'
vals tiersR   'tiers:' '  - {id: a, kind: region, parent: root}' '  - {id: a, kind: region, parent: root}'
for x in Region-East region-east-2 config-region-east; do
  vals "id-$x" 'edges:' "$E01" "  - {id: $x, region: region-west, udpPort: 62041}"
done
vals edgeHq   'edges:' "$E01" '  - {id: hq, region: region-west, udpPort: 62041}'
vals regionHq 'edges:' "$E01" 'regions:' '  - {id: hq}' '  - {id: region-west}'
vals tiersHq  'tiers:' '  - {id: hq, kind: region, parent: root}' \
                       '  - {id: e1, kind: edge, parent: hq, directIngest: true}'
vals edgeHqEast 'edges:' "$E01" '  - {id: hq-east, region: region-west, udpPort: 62041}'
vals edgeHub  'edges:' "$E01" '  - {id: hub, region: region-west, udpPort: 62041}'
vals regionHub 'edges:' "$E01" 'regions:' '  - {id: hub}' '  - {id: region-west}'
vals tiersHub 'tiers:' '  - {id: hub, kind: region, parent: root}' \
                       '  - {id: e1, kind: edge, parent: hub, directIngest: true}'
vals pairCheck 'edges:' "$E01" '  - {id: check-edge-01, region: region-west, udpPort: 62041}'
vals pairIntake 'edges:' "$E01" '  - {id: intake-edge-01, region: region-west, udpPort: 62041}'
vals pairIntakeR 'edges:' "$E01" 'regions:' '  - {id: region-west}' '  - {id: intake-region-west}'
vals tiersCheck 'tiers:' '  - {id: a, kind: region, parent: root}' \
                         '  - {id: check-a, kind: edge, parent: a, directIngest: true}'
vals edgeCheckHub 'edges:' "$E01" '  - {id: check-hub, region: region-west, udpPort: 62041}'
vals pepOnly 'edges:' "$E01" '  - {id: intake-pep-only-edge-01, region: region-west, udpPort: 62041}'
vals cmr 'cmReports:' '  enabled: true'
vals backfill 'cmService:' '  failureEpisodesBackfill:' '    enabled: true'
vals noregions 'regions: []'
vals on 'tierNode:' '  enabled: true'
vals all-on 'tierNode:' '  enabled: true' 'edges:' "$E01" \
  '  - {id: relay-east, region: hq, hasChildren: true}' \
  '  - {id: sector-7, parent: relay-east, hasChildren: true}' \
  'releasability:' '  enabled: true' \
  'exerciseControl:' '  enabled: true' '  adapter:' '    endpoint: https://example.invalid/api' \
  '    operations:' '      pause: {method: POST, path: /pause}' \
  '  stubAdapter:' '    enabled: true' '    simSourceConfigMap: my-sim-src' \
  'cmService:' '  failureEpisodesBackfill:' '    enabled: true' \
  'cmReports:' '  enabled: true'

# refused <label> <first path> <second path> <id> <kind/name> -- <helm args...>
refused() {
  local label=$1 p1=$2 p2=$3 id=$4 obj=$5; shift 6
  local out rc err want n
  out=$(helm template t "$CHART" "$@" 2>"$TMP/err" </dev/null | "$PY" -c "$DUPS"; echo "@${PIPESTATUS[0]}")
  rc=${out##*@}; out=${out%@*}
  err=$(tr '\n' ' ' < "$TMP/err")
  want="$p1 and $p2 both have id \"$id\": two tiers would render ${obj%%/*} ${obj#*/}"
  if [ "$rc" = 0 ]; then
    echo "FAIL $label: the render succeeded"; fail=1; return
  fi
  case "$err" in
    *"$want"*) ;;
    *) echo "FAIL $label: helm failed without the message"; echo "     want: $want"
       echo "     got:  $(printf '%s' "$err" | cut -c1-300)"; fail=1; return ;;
  esac
  out=$(helm template t "$TMP/plain" "$@" 2>"$TMP/err" </dev/null | "$PY" -c "$DUPS"; echo "@${PIPESTATUS[0]}")
  rc=${out##*@}; out=${out%@*}
  if [ "$rc" != 0 ]; then
    echo "FAIL $label: without the check the render failed: $(grep -m1 . "$TMP/err" | cut -c1-200)"; fail=1; return
  fi
  n=$(printf '%s\n' "$out" | sed -n "s#^$obj x\\([0-9]*\\)\$#\\1#p")
  if [ -z "$n" ] || [ "$n" -lt 2 ]; then
    echo "FAIL $label: without the check $obj is not rendered twice (${n:-0})"; fail=1; return
  fi
  echo "PASS $label: refused naming $p1, $p2 and $obj (rendered x$n without the check)"
}

# refused_hub <label> <path> <id> <kind/name> <tail> -- <helm args...>: the entry at <path> has
# an id one of the hub's own objects is named from; helm's error reads "<path> has id "<id>": <tail>".
refused_hub() {
  local label=$1 p1=$2 id=$3 obj=$4 tail=$5; shift 6
  local out rc err want n
  out=$(helm template t "$CHART" "$@" 2>"$TMP/err" </dev/null | "$PY" -c "$DUPS"; echo "@${PIPESTATUS[0]}")
  rc=${out##*@}; out=${out%@*}
  err=$(tr '\n' ' ' < "$TMP/err")
  want="$p1 has id \"$id\": $tail"
  if [ "$rc" = 0 ]; then
    echo "FAIL $label: the render succeeded"; fail=1; return
  fi
  case "$err" in
    *"$want"*) ;;
    *) echo "FAIL $label: helm failed without the message"; echo "     want: $want"
       echo "     got:  $(printf '%s' "$err" | cut -c1-300)"; fail=1; return ;;
  esac
  out=$(helm template t "$TMP/plain" "$@" 2>"$TMP/err" </dev/null | "$PY" -c "$DUPS"; echo "@${PIPESTATUS[0]}")
  rc=${out##*@}; out=${out%@*}
  if [ "$rc" != 0 ]; then
    echo "FAIL $label: without the check the render failed: $(grep -m1 . "$TMP/err" | cut -c1-200)"; fail=1; return
  fi
  n=$(printf '%s\n' "$out" | sed -n "s#^$obj x\\([0-9]*\\)\$#\\1#p")
  if [ -z "$n" ] || [ "$n" -lt 2 ]; then
    echo "FAIL $label: without the check $obj is not rendered twice (${n:-0})"; fail=1; return
  fi
  echo "PASS $label: refused naming $p1 and $obj (rendered x$n without the check)"
}

# refused_pair <label> <path k> <k> <path> <id> <kind/name> <tail> -- <helm args...>: helm's error
# reads "<path k> has id "<k>" and <path> has id "<id>": <tail>".
refused_pair() {
  local label=$1 p1=$2 k=$3 p2=$4 id=$5 obj=$6 tail=$7; shift 8
  local out rc err want n
  out=$(helm template t "$CHART" "$@" 2>"$TMP/err" </dev/null | "$PY" -c "$DUPS"; echo "@${PIPESTATUS[0]}")
  rc=${out##*@}; out=${out%@*}
  err=$(tr '\n' ' ' < "$TMP/err")
  want="$p1 has id \"$k\" and $p2 has id \"$id\": $tail"
  if [ "$rc" = 0 ]; then
    echo "FAIL $label: the render succeeded"; fail=1; return
  fi
  case "$err" in
    *"$want"*) ;;
    *) echo "FAIL $label: helm failed without the message"; echo "     want: $want"
       echo "     got:  $(printf '%s' "$err" | cut -c1-300)"; fail=1; return ;;
  esac
  out=$(helm template t "$TMP/plain" "$@" 2>"$TMP/err" </dev/null | "$PY" -c "$DUPS"; echo "@${PIPESTATUS[0]}")
  rc=${out##*@}; out=${out%@*}
  if [ "$rc" != 0 ]; then
    echo "FAIL $label: without the check the render failed: $(grep -m1 . "$TMP/err" | cut -c1-200)"; fail=1; return
  fi
  n=$(printf '%s\n' "$out" | sed -n "s#^$obj x\\([0-9]*\\)\$#\\1#p")
  if [ -z "$n" ] || [ "$n" -lt 2 ]; then
    echo "FAIL $label: without the check $obj is not rendered twice (${n:-0})"; fail=1; return
  fi
  echo "PASS $label: refused naming $p1, $p2 and $obj (rendered x$n without the check)"
}

# renders <label> -- <helm args...>
renders() {
  local label=$1; shift 2
  local out rc head
  out=$(helm template t "$CHART" "$@" 2>"$TMP/err" </dev/null | "$PY" -c "$DUPS"; echo "@${PIPESTATUS[0]}")
  rc=${out##*@}; out=${out%@*}
  if [ "$rc" != 0 ]; then
    echo "FAIL $label: the render failed: $(grep -m1 . "$TMP/err" | cut -c1-240)"; fail=1; return
  fi
  head=$(printf '%s\n' "$out" | sed -n 1p)
  if [ "${head#* }" != 0 ] || [ "${head% *}" -lt 50 ]; then
    echo "FAIL $label: $head (objects, repeated)"; printf '%s\n' "$out" | sed -n '2,6p' | sed 's/^/     /'
    fail=1; return
  fi
  echo "PASS $label: ${head% *} objects, none twice"
}

echo "== F: colliding pairs"
refused F1 'edges[0]' 'edges[1]' edge-01 Deployment/t-faust-edge-edge-01 -- -f "$V/edges2.yaml"
refused F2 'edges[0]' 'edges[1]' edge-01 Deployment/t-faust-edge-edge-01 -- -f "$V/edges2.yaml" -f "$V/on.yaml"
refused F3 'regions[0]' 'regions[1]' region-east Deployment/t-faust-regional-region-east -- -f "$V/regions2.yaml"
refused F4 'regions[0]' 'regions[1]' region-east Deployment/t-faust-regional-region-east -- -f "$V/regions2.yaml" -f "$V/on.yaml"
refused F5 'edges[1]' 'regions[0]' region-east StatefulSet/t-redpanda-region-east -- -f "$V/shape.yaml" -f "$V/on.yaml"
refused F6 'edges[1]' 'regions[0]' region-east StatefulSet/t-redpanda-region-east -- -f "$V/shape.yaml" -f "$V/on.yaml" --set 'tierNode.tiers={region-east}'
refused F7 'tiers[0]' 'tiers[1]' a StatefulSet/t-redpanda-a -- -f "$V/tiersE.yaml"
refused F8 'tiers[0]' 'tiers[1]' a StatefulSet/t-redpanda-a -- -f "$V/tiersR.yaml" -f "$V/on.yaml"

echo "== H: a tier with the hub's id"
refused_hub H1 'edges[1]' hq StatefulSet/t-redpanda-hq "its broker would render StatefulSet t-redpanda-hq, the hub's own" -- -f "$V/edgeHq.yaml"
refused_hub H2 'regions[0]' hq StatefulSet/t-redpanda-hq "its broker would render StatefulSet t-redpanda-hq, the hub's own" -- -f "$V/regionHq.yaml" -f "$V/on.yaml"
refused_hub H3 'tiers[0]' hq StatefulSet/t-redpanda-hq "its broker would render StatefulSet t-redpanda-hq, the hub's own" -- -f "$V/tiersHq.yaml" -f "$V/on.yaml"
refused_hub H4 'edges[1]' hub Job/t-failure-episodes-backfill-hub \
  "with the failure-episodes backfill on, it would render Job t-failure-episodes-backfill-hub, the hub's own" -- -f "$V/edgeHub.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml"
refused_hub H5 'regions[0]' hub Job/t-failure-episodes-backfill-hub \
  "with the failure-episodes backfill on, it would render Job t-failure-episodes-backfill-hub, the hub's own" -- -f "$V/regionHub.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml"
refused_hub H6 'tiers[0]' hub Job/t-failure-episodes-backfill-hub \
  "with the failure-episodes backfill on, it would render Job t-failure-episodes-backfill-hub, the hub's own" -- -f "$V/tiersHub.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml"
refused_hub H7 'edges[1]' check-hub Job/t-failure-episodes-backfill-check-hub \
  "with the failure-episodes backfill on, its run Job would be Job t-failure-episodes-backfill-check-hub, the hub's own check Job" -- -f "$V/edgeCheckHub.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml"

echo "== K: two tiers whose ids are one with a word in front"
refused_pair K1 'edges[0]' edge-01 'edges[1]' check-edge-01 Job/t-failure-episodes-backfill-check-edge-01 \
  "with the failure-episodes backfill on, two tiers would render Job t-failure-episodes-backfill-check-edge-01" -- -f "$V/pairCheck.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml"
refused_pair K2 'edges[0]' edge-01 'edges[1]' intake-edge-01 Deployment/t-tier-cm-intake-edge-01 \
  "with cmReports on, two tiers would render Deployment t-tier-cm-intake-edge-01" -- -f "$V/pairIntake.yaml" -f "$V/on.yaml" -f "$V/cmr.yaml"
refused_pair K3 'regions[0]' region-west 'regions[1]' intake-region-west Deployment/t-tier-cm-intake-region-west \
  "with cmReports on, two tiers would render Deployment t-tier-cm-intake-region-west" -- -f "$V/pairIntakeR.yaml" -f "$V/on.yaml" -f "$V/cmr.yaml"
refused_pair K4 'tiers[0]' a 'tiers[1]' check-a Job/t-failure-episodes-backfill-check-a \
  "with the failure-episodes backfill on, two tiers would render Job t-failure-episodes-backfill-check-a" -- -f "$V/tiersCheck.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml"

echo "== P: sets that render"
renders P1  -- -f "$V/id-Region-East.yaml" -f "$V/on.yaml"
renders P2  -- -f "$V/id-region-east-2.yaml" -f "$V/on.yaml"
renders P3  -- -f "$V/id-config-region-east.yaml" -f "$V/on.yaml"
renders P4  -- -f "$V/shape.yaml"
renders P5  -- -f "$V/shape.yaml" -f "$V/on.yaml" --set 'tierNode.tiers={edge-01}'
renders P6  -- -f "$V/shape.yaml" -f "$V/on.yaml" -f "$V/noregions.yaml"
renders P7  -- -f "$V/tiersR.yaml"
renders P8  --
renders P9  -- -f "$V/on.yaml"
renders P10 -- -f "$V/all-on.yaml"
renders P11 -- -f "$FIXTURE"
renders P12 -- -f "$V/regionHq.yaml"
renders P13 -- -f "$V/edgeHqEast.yaml" -f "$V/on.yaml"
renders P14 -- -f "$V/edgeHub.yaml" -f "$V/backfill.yaml"
renders P15 -- -f "$V/edgeHub.yaml" -f "$V/on.yaml"
renders P16 -- -f "$V/edgeHub.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml" --set 'tierNode.tiers={edge-01}'
renders P17 -- -f "$V/pairCheck.yaml" -f "$V/on.yaml"
renders P18 -- -f "$V/pairCheck.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml" --set 'tierNode.tiers={edge-01}'
renders P19 -- -f "$V/pairCheck.yaml" -f "$V/backfill.yaml"
renders P20 -- -f "$V/pairIntake.yaml" -f "$V/on.yaml"
renders P21 -- -f "$V/pairIntake.yaml" -f "$V/cmr.yaml"
renders P22 -- -f "$V/pairIntake.yaml" -f "$V/on.yaml" -f "$V/cmr.yaml" --set 'tierNode.tiers={edge-01}'
renders P23 -- -f "$V/edgeCheckHub.yaml" -f "$V/on.yaml"
renders P24 -- -f "$V/edgeCheckHub.yaml" -f "$V/backfill.yaml"
renders P25 -- -f "$V/pepOnly.yaml" -f "$V/on.yaml" -f "$V/cmr.yaml"
renders P26 -- -f "$V/pairCheck.yaml" -f "$V/on.yaml" -f "$V/cmr.yaml"
renders P27 -- -f "$V/pairIntake.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml"
renders P28 -- -f "$V/pairCheck.yaml" -f "$V/on.yaml" -f "$V/backfill.yaml" --set 'tierNode.tiers={check-edge-01}'

if [ "$fail" = 0 ]; then echo; echo "test_tier_id_collisions.sh: ALL PASS"; exit 0
else echo; echo "test_tier_id_collisions.sh: SOME FAILED"; exit 1; fi
