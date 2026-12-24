#!/usr/bin/env bash
# ===========================================================================
# test_tier_relay_parent.sh -- every broker address a relay, bridge or proxy
# dials is a rendered Service with that port, and a tier whose parent names
# no tier, names itself, or closes a loop of parents is refused at render
# time.
#
# openddil.effectiveParent resolves the broker a tier publishes to. A
# region's parent is the root's id (tierNode.rootId, default "root"), which
# is the hq broker's tier: it must resolve to <release>-redpanda-hq. It once
# resolved to <release>-redpanda-root, which no template renders, because
# openddil.isTierManaged answered true for any id when tierNode.tiers was
# empty. The region relays then dialled a name that never resolves. A parent
# that names no tier was sent to hq without a word; it is now refused by
# openddil.validateTierParents.
#
# Guard 31 of check-chart-render.sh holds each broker host to a Service.
# This test also holds each port to one of that Service's ports.
#
# Cases (release "t"):
#   T1. tier layout (tierNode.enabled=true), link control off: every
#       t-redpanda-<x>:<port> in the render names a rendered Service whose
#       ports include <port>.
#   T2. chart defaults (flat layout): the same check.
#   T3. tier layout with link control on: the same check, which covers the
#       proxy upstreams; and the hq broker's Service carries the region
#       uplink ports the proxies dial.
#   T4. tier layout, region-east's parent set to "nowhere": the render fails,
#       and the message names region-east and "nowhere".
#   T5. tier layout, tierNode.rootId=top: the regions' parent is "top", the
#       root's id, so they publish to hq; the same check as T1.
#   T6. tier layout, tierNode.tiers=[region-east]: the same check as T1.
#   T7. tier layout, edge-01's region set to "nowhere": the render fails,
#       and the message names edge-01, the field "region" and "nowhere".
#   T8. tier layout, edge-01 keeps region region-east and sets its own
#       parent to "nowhere": the render fails, and the message names
#       edge-01, the field "parent" and "nowhere". An edge's own parent
#       wins over its region, so it is checked in the region's place.
#   T9. tier layout, an explicit top-level tiers list whose region-east
#       entry has parent "nowhere": the render fails, and the message names
#       region-east, the field "parent" and "nowhere".
#   T10. tier layout, region-east's parent set to its own id: the render
#       fails, naming region-east and the field. effectiveParent used to drop
#       a self-parent and send the tier to hq without a word.
#   T11. tier layout, edge-01's region set to its own id: the same, naming
#       the field "region".
#   T12. tier layout, region-east and region-west each the other's parent:
#       the render fails and names both, in walk order.
#   T13. tier layout, edge-01 under region-east, region-east under
#       region-west, region-west under edge-01: the render fails and names
#       all three, in walk order.
#   T14. tier layout, region-west's parent set to edge-01 (no loop): the
#       same check as T1. The edge's broker Service carries the port a
#       child's bridge dials, so a region under an edge is not refused.
#
# Renders are piped into the reader and never written anywhere. The reader
# prints Service names, broker host names and ports only. A failed render's
# stderr (the refusal message, no manifest) is kept in the temp folder for
# the refusal cases' match, and the folder is removed on exit.
# ===========================================================================
set -u -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
REL=t

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/tier-relay-parent.XXXXXX")" || exit 2
trap 'rm -rf -- "$TMP"' EXIT
trap 'exit 130' INT TERM

FAIL=0

# The reader: every <rel>-redpanda-<x>[.<domain>]:<port>, with or without a
# pod prefix (<x>-0.), must be a Service named <rel>-redpanda-<x> with that
# port. argv: release, then extra checks as "svcport=<svc>:<port>,...".
READER='
import re, sys, yaml
rel = sys.argv[1]
want = [w for w in (sys.argv[2] if len(sys.argv) > 2 else "").split(",") if w]
raw = sys.stdin.read()
docs = [d for d in yaml.safe_load_all(raw) if isinstance(d, dict)]
if len(docs) < 10:
    print("FAIL: the render held %d documents" % len(docs)); sys.exit(1)
svc = {}
for d in docs:
    if d.get("kind") == "Service":
        svc[d["metadata"]["name"]] = {p.get("port") for p in (d.get("spec") or {}).get("ports") or []}
pat = re.compile(r"(?<![A-Za-z0-9.-])(?:[a-z0-9-]+-\d+\.)?(" + re.escape(rel) + r"-redpanda-[a-z0-9-]+)((?:\.[a-z0-9-]+)*)\s*:\s*(\d+)")
refs = {}
for m in pat.finditer(raw):
    refs.setdefault((m.group(1), int(m.group(3))), 0)
    refs[(m.group(1), int(m.group(3)))] += 1
if not refs:
    print("FAIL: no broker address found in the render"); sys.exit(1)
bad = 0
for (host, port), n in sorted(refs.items()):
    if host in svc and port in svc[host]:
        continue
    bad += 1
    why = "no such Service" if host not in svc else "the Service has no port %d" % port
    print("FAIL: %s:%d (x%d): %s" % (host, port, n, why))
for w in want:
    host, port = w.rsplit(":", 1)
    if not (host in svc and int(port) in svc[host]):
        bad += 1
        print("FAIL: expected Service %s with port %s" % (host, port))
print("%d broker address(es) read, %d Service(s), %d bad" % (len(refs), len(svc), bad))
sys.exit(1 if bad else 0)
'

# check <case> <extra> <helm args...>: render, pipe to the reader.
check() {
  local name="$1" extra="$2"; shift 2
  local out rc
  out="$(helm template "$REL" "$CHART" "$@" 2>"$TMP/$name.err" </dev/null | "$PY" -c "$READER" "$REL" "$extra" 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "PASS $name: ${out##*$'\n'}"
  else
    printf '%s\n' "$out" | sed "s/^/  $name: /"
    if [ -s "$TMP/$name.err" ]; then head -3 "$TMP/$name.err" | sed "s/^/  $name stderr: /"; fi
    echo "FAIL $name"
    FAIL=1
  fi
}

TIER=(--set tierNode.enabled=true)

check T1 "" "${TIER[@]}"
check T2 ""
# T3: the proxies dial the regions' uplink ports on the hq broker, and the
# address check matches each against the hq Service's ports. The extra
# check also requires the hq Service with its kafka port.
check T3 "$REL-redpanda-hq:19092" "${TIER[@]}" --set linkControl.enabled=true
check T5 "" "${TIER[@]}" --set tierNode.rootId=top
check T6 "" "${TIER[@]}" --set 'tierNode.tiers={region-east}'

# refused <case> <what> <expected text> <values file>: the render must fail
# with the expected text in its error stream. The render itself is thrown away.
refused() {
  local name="$1" what="$2" text="$3" vals="$4"
  if helm template "$REL" "$CHART" "${TIER[@]}" -f "$vals" 2>"$TMP/$name.err" </dev/null >/dev/null; then
    echo "FAIL $name: the render succeeded with $what"
    FAIL=1
  elif grep -qF "$text" "$TMP/$name.err"; then
    echo "PASS $name: refused, naming $what"
  else
    head -3 "$TMP/$name.err" | sed "s/^/  $name stderr: /"
    echo "FAIL $name: the render failed, but not with the parent refusal"
    FAIL=1
  fi
}

# T4: a region parent with no tier is refused at render time.
cat > "$TMP/t4-values.yaml" <<'EOF'
regions:
  - id: region-east
    parent: nowhere
  - id: region-west
EOF
refused T4 "region-east's parent \"nowhere\"" 'tier "region-east": parent "nowhere" names no tier' "$TMP/t4-values.yaml"

# T7: an edge region with no tier is refused the same way.
cat > "$TMP/t7-values.yaml" <<'EOF'
edges:
  - {id: edge-01, region: nowhere, udpPort: 62040}
  - {id: edge-02, region: region-east, udpPort: 62041}
  - {id: edge-03, region: region-west, udpPort: 62042}
EOF
refused T7 "edge-01's region \"nowhere\"" 'tier "edge-01": region "nowhere" names no tier' "$TMP/t7-values.yaml"

# T8: an edge's own parent with no tier is refused, naming the parent field.
cat > "$TMP/t8-values.yaml" <<'EOF'
edges:
  - {id: edge-01, region: region-east, parent: nowhere, udpPort: 62040}
  - {id: edge-02, region: region-east, udpPort: 62041}
  - {id: edge-03, region: region-west, udpPort: 62042}
EOF
refused T8 "edge-01's parent \"nowhere\"" 'tier "edge-01": parent "nowhere" names no tier' "$TMP/t8-values.yaml"

# T9: a top-level tiers entry whose parent names no tier is refused too.
cat > "$TMP/t9-values.yaml" <<'EOF'
tiers:
  - {id: edge-01, kind: edge, parent: region-east}
  - {id: region-east, kind: region, parent: nowhere}
EOF
refused T9 "region-east's parent \"nowhere\" in tiers" 'tier "region-east": parent "nowhere" names no tier' "$TMP/t9-values.yaml"

# T10, T11: a parent field naming the tier's own id is refused.
cat > "$TMP/t10-values.yaml" <<'EOF'
regions:
  - id: region-east
    parent: region-east
  - id: region-west
EOF
refused T10 "region-east as its own parent" 'tier "region-east": parent "region-east" is its own id' "$TMP/t10-values.yaml"
cat > "$TMP/t11-values.yaml" <<'EOF'
edges:
  - {id: edge-01, region: edge-01, udpPort: 62040}
  - {id: edge-02, region: region-east, udpPort: 62041}
  - {id: edge-03, region: region-west, udpPort: 62042}
EOF
refused T11 "edge-01 as its own region" 'tier "edge-01": region "edge-01" is its own id' "$TMP/t11-values.yaml"

# T12, T13: a loop of parents is refused, naming each tier in it.
cat > "$TMP/t12-values.yaml" <<'EOF'
regions:
  - id: region-east
    parent: region-west
  - id: region-west
    parent: region-east
EOF
refused T12 "the loop region-east, region-west" 'tier "region-east": its parents form a loop: region-east -> region-west -> region-east' "$TMP/t12-values.yaml"
cat > "$TMP/t13-values.yaml" <<'EOF'
regions:
  - id: region-east
    parent: region-west
  - id: region-west
    parent: edge-01
EOF
refused T13 "the loop edge-01, region-east, region-west" 'tier "edge-01": its parents form a loop: edge-01 -> region-east -> region-west -> edge-01' "$TMP/t13-values.yaml"

# T14: a region under an edge, with no loop, renders addresses that resolve.
check T14 "" "${TIER[@]}" --set 'regions[0].id=region-east' --set 'regions[1].id=region-west' --set 'regions[1].parent=edge-01'

echo
if [ "$FAIL" -eq 0 ]; then echo "test_tier_relay_parent.sh: ALL PASS"; else echo "test_tier_relay_parent.sh: SOME FAILED"; fi
exit "$FAIL"
