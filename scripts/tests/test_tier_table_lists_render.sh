#!/usr/bin/env bash
# ===========================================================================
# test_tier_table_lists_render.sh -- offline render proof that every tier's
# gateway gets the table lists whenever the hub's gateway does.
#
# The renders are piped into inline python filters and held in memory only;
# none is written to disk (a render carries Secrets). Only stderr of a failed
# render is kept, in a temp folder removed on exit.
#
# Render values: one region and two edges under it. The region and edge-a have
# no public origin; edge-b has one.
#
# Cases:
#   A. OIDC on: every tier gateway carries the four variables once each; the
#      labelled list is the hub's, plus asset_element_state at an edge. The
#      tiers with no origin carry no sign-in client; the one with an origin does.
#   B. OIDC off: no gateway carries any of the four.
#   C. only when TIER_LISTS_BASE_REV names a commit: against the chart at that
#      commit, the origin tier's gateway container and every Deployment other
#      than the no-origin tiers' gateways are equal. It proves that a change
#      to the table lists rolls nothing at tiers with an origin. Any later chart
#      change to a Deployment would fail it, so it is a one-off check for such
#      a change, run by hand with the change's base, and never a standing one.
#      Without the variable it prints SKIP C and does not count.
#   D. no tier gateway has a duplicate env name.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."
CHART="${CHART:-$REPO/openddil-demo}"
BASE_REV="${TIER_LISTS_BASE_REV:-}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0

write_values() {  # $1 = out file, $2 = oidc enabled
  cat > "$1" <<YEOF
releasability: {enabled: true, oidc: {enabled: $2}}
tierNode: {enabled: true}
tiers:
  - {id: region-a, kind: region, parent: root, hasChildren: true, label: region-a, publicOrigin: "", directIngest: false, region: region-a}
  - {id: edge-a, kind: edge, parent: region-a, hasChildren: false, label: edge-a, directIngest: true, region: region-a}
  - {id: edge-b, kind: edge, parent: region-a, hasChildren: false, label: edge-b, publicOrigin: "http://edge-b.test", directIngest: true, region: region-a}
YEOF
}
write_values "$TMP/on.yaml" true
write_values "$TMP/off.yaml" false

# Reads a render on stdin, prints {deployment name: object} as one JSON line.
deployments() {
  "$PY" -c '
import sys, json, yaml
out = {}
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Deployment":
        out[d["metadata"]["name"]] = d
print(json.dumps(out, default=str))
'
}

# render CHARTDIR VALUES -> the Deployments as JSON on stdout.
# On failure, returns helm's exit status; stderr is in $TMP/helm.err.
render() {
  helm template t "$1" -f "$2" 2> "$TMP/helm.err" | deployments
  local st=("${PIPESTATUS[@]}")
  [ "${st[0]}" -eq 0 ] || return "${st[0]}"
  return "${st[1]}"
}

render_failed() {  # $1 = case, $2 = exit status
  echo "FAIL $1: render failed (helm exit $2)"
  grep -i 'error' "$TMP/helm.err" | head -3
  exit 1
}

# check_py MODE: reads one JSON line per render on stdin, prints the PASS/FAIL
# line for the case and exits non-zero on FAIL.
check_py() {
  "$PY" -c '
import sys, json
mode = sys.argv[1]
renders = [json.loads(line) for line in sys.stdin if line.strip()]
VARS = ["OPENDDIL_LABELED_TABLES", "OPENDDIL_ROLE_SERVED_TABLES",
        "OPENDDIL_SUBJECT_SCOPED_TABLES", "OPENDDIL_OVERSIGHT_ROLES"]
CLIENT = ["OPENDDIL_OIDC_CLIENT_ID", "OPENDDIL_OIDC_REDIRECT_URI"]
TIERS = {"t-tier-pep-region-a": "region", "t-tier-pep-edge-a": "edge", "t-tier-pep-edge-b": "edge"}
NO_ORIGIN = ["t-tier-pep-region-a", "t-tier-pep-edge-a"]
ORIGIN = "t-tier-pep-edge-b"

def pep(dep):
    found = [c for c in dep["spec"]["template"]["spec"]["containers"] if c["name"] == "pep"]
    return found[0] if found else None

def gateways(render):
    tiers, hubs = {}, {}
    for name, dep in render.items():
        c = pep(dep)
        if c is None:
            continue
        (tiers if "-tier-pep-" in name else hubs)[name] = c.get("env", [])
    return tiers, hubs

def names(env):
    return [e["name"] for e in env]

def value(env, key):
    return next((e.get("value") for e in env if e["name"] == key), None)

bad = []
if mode in ("A", "B"):
    tiers, hubs = gateways(renders[0])
    if sorted(tiers) != sorted(TIERS):
        bad.append("tier gateways found: %s" % sorted(tiers))
    if len(hubs) != 1:
        bad.append("hub gateways found: %s" % sorted(hubs))

if mode == "A" and not bad:
    hub = next(iter(hubs.values()))
    hub_list = value(hub, "OPENDDIL_LABELED_TABLES")
    if not hub_list:
        bad.append("the hub gateway has no labelled list")
    for v in VARS:
        if names(hub).count(v) != 1:
            bad.append("hub: %s appears %d times" % (v, names(hub).count(v)))
    for tier, kind in TIERS.items():
        env = tiers[tier]
        for v in VARS:
            if names(env).count(v) != 1:
                bad.append("%s: %s appears %d times" % (tier, v, names(env).count(v)))
            elif v != "OPENDDIL_LABELED_TABLES" and value(env, v) != value(hub, v):
                bad.append("%s: %s differs from the hub" % (tier, v))
        want = "%s,asset_element_state" % hub_list if kind == "edge" else hub_list
        if value(env, "OPENDDIL_LABELED_TABLES") != want:
            bad.append("%s: labelled list is %s" % (tier, value(env, "OPENDDIL_LABELED_TABLES")))
        for v in CLIENT:
            if (v in names(env)) != (tier == ORIGIN):
                bad.append("%s: %s %s" % (tier, v, "missing" if tier == ORIGIN else "present"))
    title = "A OIDC on: every tier gateway carries the hub table lists; sign-in client only with an origin"
elif mode == "B" and not bad:
    for name, env in list(tiers.items()) + list(hubs.items()):
        got = [v for v in VARS if v in names(env)]
        if got:
            bad.append("%s carries %s" % (name, got))
    title = "B OIDC off: no gateway carries any of the four"
elif mode == "C":
    base, new = renders
    if ORIGIN not in base or ORIGIN not in new:
        bad.append("%s is not in both renders" % ORIGIN)
    else:
        if pep(base[ORIGIN]) != pep(new[ORIGIN]):
            bad.append("%s: gateway container differs from the base chart" % ORIGIN)
        keys = (set(base) | set(new)) - set(NO_ORIGIN)
        for name in sorted(keys):
            if base.get(name) != new.get(name):
                bad.append("Deployment %s differs from the base chart" % name)
    title = "C origin tier and every other Deployment unchanged from the base chart"
elif mode == "D":
    seen = 0
    for render in renders:
        for name, env in gateways(render)[0].items():
            seen += 1
            dup = sorted({n for n in names(env) if names(env).count(n) > 1})
            if dup:
                bad.append("%s: duplicate env names %s" % (name, dup))
    if seen != 2 * len(TIERS):
        bad.append("expected %d tier gateways over both renders, found %d" % (2 * len(TIERS), seen))
    title = "D no tier gateway has a duplicate env name"
else:
    title = "%s tier and hub gateways rendered" % mode

print("%s %s" % ("FAIL" if bad else "PASS", title))
for b in bad:
    print("  " + b)
sys.exit(1 if bad else 0)
' "$@"
}

on="$(render "$CHART" "$TMP/on.yaml")" || render_failed A "$?"
off="$(render "$CHART" "$TMP/off.yaml")" || render_failed B "$?"

printf '%s\n' "$on" | check_py A || FAIL=1
printf '%s\n' "$off" | check_py B || FAIL=1

# C: the chart at the base commit is source, not a render, so it may go to disk.
# Asked for but not available is a FAIL, never a skip.
mkdir "$TMP/base"
if [ -z "$BASE_REV" ]; then
  echo "SKIP C: TIER_LISTS_BASE_REV is not set (a one-off check, see the header)"
elif git -C "$REPO" archive "$BASE_REV" openddil-demo 2>/dev/null | tar -x -C "$TMP/base" 2>/dev/null \
   && [ -f "$TMP/base/openddil-demo/Chart.yaml" ]; then
  base="$(render "$TMP/base/openddil-demo" "$TMP/on.yaml")" || render_failed C "$?"
  printf '%s\n' "$base" "$on" | check_py C || FAIL=1
else
  echo "FAIL C: the chart at $BASE_REV is not available"; FAIL=1
fi

printf '%s\n' "$on" "$off" | check_py D || FAIL=1

exit "$FAIL"
