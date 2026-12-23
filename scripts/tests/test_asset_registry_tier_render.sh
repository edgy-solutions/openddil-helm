#!/usr/bin/env bash
# ===========================================================================
# test_asset_registry_tier_render.sh -- offline render proof for
# assetRegistry.tier (ASSET_REGISTRY_TIER on the asset registry).
#
# Every render is piped into sha256sum or an inline python filter and never
# written to disk (a render carries Secrets). Only stderr of a failed render
# is kept.
#
# Cases:
#   A. default: the registry Deployment renders, and no container anywhere
#      carries ASSET_REGISTRY_TIER.
#   B. tier set: exactly one container in the whole render carries it, the
#      registry's own, once, as the string given.
#   C. the value changes two lines and nothing else: the render with the tier
#      set, less its two env lines, hashes equal to the default render. Run on
#      the default shape and with tier nodes on.
#   D. null and the empty string render as the default.
#   E. accepted values: a digits-only string stays a string, the hub's id is
#      accepted (the default one, a renamed one, and with a tier list
#      supplied in values), an inner blank is kept.
#   F. refusals, each naming assetRegistry.tier: a number, a boolean, a list,
#      a blank at either end, a blank alone, the id of an edge, the id of a
#      region, the id of a tier in a supplied tier list.
#   G. static: the value is read in one place (the helper), the helper is
#      called once, and the variable name is rendered by one template line.
#   H. with BASE_CHART set (a checkout of the chart before this change): the
#      default render and the tier-node render hash equal to the base's. Not
#      run without BASE_CHART, and said so: C and I are the proofs that run
#      anywhere.
#   I. the call taken out: a copy of the chart with the helper's one call (its
#      four template lines) removed renders, value unset, to the same hash as
#      the chart itself, on both shapes. With G (one read, one call, one name
#      line) this says the unset value adds no byte to the render, with no
#      earlier chart to compare with. Its limit: a line this change added
#      outside the call's block is in the copy too, and only H sees it.
#
# CHART points the test at another chart copy (the red checks use it).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
export KUBECONFIG=/dev/null

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); echo "PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL $1"; }

VAR=ASSET_REGISTRY_TIER
REG_DEPLOY=t-asset-registry-service
REG_CONTAINER=asset-registry-service

# carriers -- [helm args]. Reads the render from the pipe and prints:
#   docs <n>
#   registry <number of Deployments named REG_DEPLOY>
#   carrier <kind>/<name>/<container> <count of the var> <python type> <value>
# one carrier line per container that has the variable at least once.
carriers() {
  helm template t "$CHART" "$@" 2>"$TMP/err" | "$PY" -c '
import sys, yaml
var, reg = sys.argv[1], sys.argv[2]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
print("docs", len(docs))
print("registry", sum(1 for d in docs if d.get("kind") == "Deployment" and d["metadata"]["name"] == reg))
def podspecs(d):
    k = d.get("kind")
    s = d.get("spec") or {}
    if k in ("Deployment", "StatefulSet", "DaemonSet", "Job"):
        yield (s.get("template") or {}).get("spec") or {}
    elif k == "CronJob":
        yield (((s.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}).get("spec") or {}
    elif k == "Pod":
        yield s
for d in docs:
    for ps in podspecs(d):
        for c in (ps.get("initContainers") or []) + (ps.get("containers") or []):
            hits = [e for e in (c.get("env") or []) if e.get("name") == var]
            if hits:
                v = hits[0].get("value")
                print("carrier", "%s/%s/%s" % (d["kind"], d["metadata"]["name"], c["name"]), len(hits), type(v).__name__, repr(v))
' "$VAR" "$REG_DEPLOY"
}

# sha [helm args] -- the render's sha256, or "RENDER-FAILED".
sha() {
  local out
  out="$(helm template t "$1" "${@:2}" 2>"$TMP/err" | sha256sum | cut -d' ' -f1; echo "${PIPESTATUS[0]}")"
  [ "$(echo "$out" | tail -n 1)" = "0" ] && echo "$out" | head -n 1 || echo "RENDER-FAILED"
}

# sha_less [helm args] -- the render's sha256 after dropping the variable's
# name line and the line after it; prints "<sha> <lines dropped>".
sha_less() {
  helm template t "$CHART" "$@" 2>"$TMP/err" | "$PY" -c '
import sys, hashlib
var = sys.argv[1]
lines = sys.stdin.read().split("\n")
out, dropped, i = [], 0, 0
while i < len(lines):
    if lines[i].strip() == "- name: " + var:
        dropped += 2; i += 2; continue
    out.append(lines[i]); i += 1
print(hashlib.sha256("\n".join(out).encode()).hexdigest(), dropped)
' "$VAR"
}

# ---- A ---------------------------------------------------------------------
got="$(carriers)"
docs="$(echo "$got" | awk '$1=="docs"{print $2}')"
reg="$(echo "$got" | awk '$1=="registry"{print $2}')"
n="$(echo "$got" | /usr/bin/env grep -c '^carrier ')"
if [ "${docs:-0}" -gt 50 ] && [ "$reg" = "1" ]; then pass "A default: $docs documents, one registry Deployment"
else fail "A default: documents '${docs:-}' registry Deployments '${reg:-}' ($(head -c 200 "$TMP/err"))"; fi
[ "$n" = "0" ] && pass "A default: no container carries $VAR" || fail "A default: $n container(s) carry $VAR"

# ---- B ---------------------------------------------------------------------
for shape in "" "--set tierNode.enabled=true"; do
  label="${shape:-default shape}"
  # shellcheck disable=SC2086
  got="$(carriers --set-string assetRegistry.tier=hq $shape)"
  n="$(echo "$got" | /usr/bin/env grep -c '^carrier ')"
  line="$(echo "$got" | /usr/bin/env grep '^carrier ' | head -n 1)"
  want="carrier Deployment/$REG_DEPLOY/$REG_CONTAINER 1 str 'hq'"
  [ "$n" = "1" ] && pass "B tier=hq ($label): exactly one container carries it" || fail "B tier=hq ($label): $n carriers"
  [ "$line" = "$want" ] && pass "B tier=hq ($label): the registry's container, once, the string hq" || fail "B tier=hq ($label): got '$line'"
done

# ---- C ---------------------------------------------------------------------
for shape in "" "--set tierNode.enabled=true"; do
  label="${shape:-default shape}"
  # shellcheck disable=SC2086
  off="$(sha "$CHART" $shape)"
  # shellcheck disable=SC2086
  on="$(sha_less --set-string assetRegistry.tier=hq $shape)"
  if [ "$off" != "RENDER-FAILED" ] && [ "$on" = "$off 2" ]; then pass "C ($label): set less its two lines equals unset"
  else fail "C ($label): unset $off, set-less '$on'"; fi
done

# ---- D ---------------------------------------------------------------------
off="$(sha "$CHART")"
for a in "--set assetRegistry.tier=null" "--set-json assetRegistry.tier=\"\""; do
  # shellcheck disable=SC2086
  got="$(sha "$CHART" $a)"
  [ "$off" != "RENDER-FAILED" ] && [ "$got" = "$off" ] && pass "D [$a] renders as the default" || fail "D [$a]: $got vs $off"
done

# A tier list supplied in values (tiers:), in place of the one the chart
# derives from edges and regions. One edge under the default hub id.
OWN_TIERS='tiers=[{"id":"site-a","kind":"edge","parent":"root","hasChildren":false,"label":"site-a"}]'

# ---- E ---------------------------------------------------------------------
accept() { # label, wanted repr, helm args...
  local label="$1" want="$2"; shift 2
  local got line
  got="$(carriers "$@")"
  line="$(echo "$got" | /usr/bin/env grep '^carrier ' | head -n 1)"
  [ "$line" = "carrier Deployment/$REG_DEPLOY/$REG_CONTAINER 1 str $want" ] && pass "E $label" || fail "E $label: got '$line' ($(head -c 200 "$TMP/err"))"
}
accept "a digits-only string stays a string"  "'07'"   --set-string assetRegistry.tier=07
accept "the default hub id is accepted"       "'root'" --set-string assetRegistry.tier=root
accept "a renamed hub id is accepted"         "'hq'"   --set-string tierNode.rootId=hq --set-string assetRegistry.tier=hq
accept "an inner blank is kept as given"      "'h q'"  --set-json 'assetRegistry.tier="h q"'
accept "tier nodes on, the hub id"            "'root'" --set tierNode.enabled=true --set-string assetRegistry.tier=root
accept "a supplied tier list, the hub id"     "'root'" --set-json "$OWN_TIERS" --set-string assetRegistry.tier=root

# ---- F ---------------------------------------------------------------------
refuse() { # label, wanted words in stderr, helm args...
  local label="$1" want="$2"; shift 2
  if helm template t "$CHART" "$@" >/dev/null 2>"$TMP/err"; then fail "F $label: rendered"
  elif /usr/bin/env grep -q "assetRegistry.tier $want" "$TMP/err"; then pass "F $label: refused, named"
  else fail "F $label: failed without the words ($(head -c 240 "$TMP/err"))"; fi
}
refuse "a number"            "must be a string (quote it), got the int64 1"   --set assetRegistry.tier=1
refuse "a float"             "must be a string (quote it), got the float64"   --set-json 'assetRegistry.tier=1.5'
refuse "a boolean"           "must be a string (quote it), got the bool true" --set assetRegistry.tier=true
refuse "a list"              "must be a string (quote it), got the slice"     --set-json 'assetRegistry.tier=["hq"]'
refuse "a blank in front"    "must not start or end with a blank"             --set-json 'assetRegistry.tier=" hq"'
refuse "a blank at the end"  "must not start or end with a blank"             --set-json 'assetRegistry.tier="hq "'
refuse "a blank alone"       "must not start or end with a blank"             --set-json 'assetRegistry.tier=" "'
refuse "an edge's id"        "is \"edge-01\", the id of a tier below the hub (edge)"       --set-string assetRegistry.tier=edge-01
refuse "a region's id"       "is \"region-east\", the id of a tier below the hub (region)" --set-string assetRegistry.tier=region-east
refuse "an edge's id, tier nodes on" "is \"edge-02\", the id of a tier below the hub"       --set tierNode.enabled=true --set-string assetRegistry.tier=edge-02
refuse "an edge's id, the hub renamed" "is \"edge-03\", the id of a tier below the hub" --set-string tierNode.rootId=hq --set-string assetRegistry.tier=edge-03
refuse "a supplied tier's id" "is \"site-a\", the id of a tier below the hub (edge)" --set-json "$OWN_TIERS" --set-string assetRegistry.tier=site-a

# ---- G ---------------------------------------------------------------------
got="$("$PY" - "$CHART" "$VAR" <<'PYEOF'
import glob, os, re, sys
chart, var = sys.argv[1], sys.argv[2]
reads, calls, names = [], [], []
for p in sorted(glob.glob(os.path.join(chart, "templates", "**", "*"), recursive=True)):
    if not os.path.isfile(p):
        continue
    in_helper = False
    for i, line in enumerate(open(p, encoding="utf-8", errors="replace"), 1):
        if re.search(r'define\s+"openddil\.assetRegistryTier"', line):
            in_helper = True
        elif re.search(r'define\s+"', line):
            in_helper = False
        where = "%s:%d" % (os.path.relpath(p, chart), i)
        if re.search(r'\.Values\.assetRegistry\.tier\b', line):
            reads.append((where, in_helper))
        if re.search(r'include\s+"openddil\.assetRegistryTier"', line):
            calls.append(where)
        if re.search(r'name:\s*' + var + r'\b', line):
            names.append(where)
print("reads", len(reads), "outside", sum(1 for r in reads if not r[1]))
print("calls", len(calls), " ".join(calls))
print("names", len(names), " ".join(names))
PYEOF
)"
[ "$(echo "$got" | sed -n 1p)" = "reads 1 outside 0" ] && pass "G the value is read once, inside the helper" || fail "G reads: $(echo "$got" | sed -n 1p)"
echo "$got" | sed -n 2p | /usr/bin/env grep -q '^calls 1 templates/hub.yaml:' && pass "G the helper is called once, from the hub template" || fail "G calls: $(echo "$got" | sed -n 2p)"
echo "$got" | sed -n 3p | /usr/bin/env grep -q '^names 1 templates/hub.yaml:' && pass "G one template line renders the variable's name" || fail "G names: $(echo "$got" | sed -n 3p)"

# ---- I ---------------------------------------------------------------------
# A chart copy holds templates and values, never a render; it goes with $TMP.
cp -r "$CHART" "$TMP/nocall"
cut="$("$PY" - "$TMP/nocall/templates/hub.yaml" "$VAR" <<'PYEOF'
import re, sys
path, var = sys.argv[1], sys.argv[2]
lines = open(path, encoding="utf-8").read().split("\n")
starts = [i for i, l in enumerate(lines) if re.search(r'\{\{-?\s*with\s+\(include\s+"openddil\.assetRegistryTier"', l)]
if len(starts) != 1:
    print("the call was found %d times" % len(starts)); sys.exit(0)
i = starts[0]
block = lines[i:i + 4]
ok = (len(block) == 4
      and re.match(r'^\s*- name:\s*' + var + r'\s*$', block[1])
      and re.match(r'^\s*value:\s*\{\{ \. \| quote \}\}\s*$', block[2])
      and re.match(r'^\s*\{\{-?\s*end\s*-?\}\}\s*$', block[3]))
if not ok:
    print("the call is not the four lines expected (with, name, value, end) at line %d" % (i + 1)); sys.exit(0)
open(path, "w", encoding="utf-8", newline="\n").write("\n".join(lines[:i] + lines[i + 4:]))
print("cut 4")
PYEOF
)"
if [ "$cut" = "cut 4" ]; then
  for shape in "" "--set tierNode.enabled=true"; do
    label="${shape:-default shape}"
    # shellcheck disable=SC2086
    w="$(sha "$TMP/nocall" $shape)"; n="$(sha "$CHART" $shape)"
    [ "$w" != "RENDER-FAILED" ] && [ "$w" = "$n" ] && pass "I ($label): equal to the chart with the call taken out, ${n:0:16}" || fail "I ($label): with the call taken out $w, this chart $n: the unset value changes the render"
  done
else
  fail "I: ${cut:-the copy was not edited}"
fi

# ---- H ---------------------------------------------------------------------
if [ -n "${BASE_CHART:-}" ]; then
  for shape in "" "--set tierNode.enabled=true"; do
    label="${shape:-default shape}"
    # shellcheck disable=SC2086
    b="$(sha "$BASE_CHART" $shape)"; n="$(sha "$CHART" $shape)"
    [ "$b" != "RENDER-FAILED" ] && [ "$b" = "$n" ] && pass "H ($label): equal to the base chart, ${n:0:16}" || fail "H ($label): base $b, this $n"
  done
else
  echo "NOT RUN H: BASE_CHART is unset (the comparison with the chart before this change is a local proof; C and I run everywhere)"
fi

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
