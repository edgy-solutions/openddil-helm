#!/usr/bin/env bash
# ===========================================================================
# test_bundle_mounts_read_only.sh -- every container that only reads its copy
# of the runtime bundle mounts it read-only, init containers included.
#
# An init container copies files from the bundle image into the emptyDir
# volume `bundle-shared`. A container that only reads its copy, init or main,
# mounts it readOnly: true, so a fault in that container cannot change files
# other code trusts. The containers that write into the volume are on the
# allow list below, each with its reason.
#
# Cases (each render is piped straight into the checker; nothing rendered is
# written to disk -- the only files are the values set, which holds no render):
#   1. default values.
#   2. every component the defaults leave off: tiers, the hub read path
#      (topaz, pep, policy-sync), exercise control and its stub adapter, the
#      failure-episodes backfill Job, and the CM intakes (cmReports).
#   3. the hub read path without tiers, with the CM reports on: the only way
#      the hub's own declaration-intake and topaz-hq render (with tiers on,
#      every edge is tier-managed, so the hub intake has no edge to serve).
#   4. one tier with an identity replica (identity.replica, with its
#      publicOrigin, keycloak and OIDC on): the only way tier-identity.yaml
#      renders.
#   5. default values with sensorIngest.bundleMountsReadOnly=false: the
#      sensor-ingest containers' /proto and /ontology mounts are writable,
#      and nothing else changes.
#   6. the same for logisticsSim.bundleMountsReadOnly and the simulator.
#   7, 8. either value set to something that is not true or false: the render
#      is refused and the message names the value.
#   9. the hub's Keycloak with a deployment-layer users overlay: the only way
#      the merge-realm-users init container renders.
#
# For every Deployment, StatefulSet, DaemonSet, Job and CronJob, every
# bundle-shared mount of every init and main container must be readOnly: true
# unless it is on the allow list below. An allow-list entry names init or main
# and covers only that kind. The two values of cases 5 and 6 reach main
# containers only. Also failing: an allow-list entry that matches no
# mount in any case, and a case that renders no bundle-shared mount at all.
# The test also fails on a template that names bundle-shared and that no case
# renders; a template that gets its bundle mount only through an included
# helper (a .tpl file) is not on the required list.
# Override the chart with CHART=<dir>.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "FAIL: helm not found"; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0

# Values for case 2. Holds no secret and no render.
cat > "$TMP/all-on.yaml" <<'YAML'
tierNode:
  enabled: true
edges:
  - id: edge-01
    region: region-east
    udpPort: 62040
  - id: region-east
    region: hq
    hasChildren: true
  - id: sector-7
    parent: region-east
    hasChildren: true
releasability:
  enabled: true
exerciseControl:
  enabled: true
  adapter:
    endpoint: https://example.invalid/api
    operations:
      pause: {method: POST, path: /pause}
  stubAdapter:
    enabled: true
    simSourceConfigMap: my-sim-src
cmService:
  failureEpisodesBackfill:
    enabled: true
cmReports:
  enabled: true
YAML

# Values for case 3. Holds no secret and no render.
cat > "$TMP/hub-read-path.yaml" <<'YAML'
releasability:
  enabled: true
cmReports:
  enabled: true
YAML

# Values for case 4. Holds no secret and no render.
cat > "$TMP/tier-identity.yaml" <<'YAML'
tierNode:
  enabled: true
edges:
  - id: edge-01
    region: region-east
    udpPort: 62040
    publicOrigin: http://edge-01.example.test
    identity:
      replica: true
releasability:
  enabled: true
  keycloak:
    enabled: true
  oidc:
    enabled: true
YAML

# Values for case 9. Holds no secret and no render: the one overlay user has
# an id and a name, and nothing else.
cat > "$TMP/users-overlay.yaml" <<'YAML'
releasability:
  enabled: true
  keycloak:
    enabled: true
  oidc:
    enabled: true
  deploymentLayer:
    realmUsersJson: '[{"id": "u-1", "username": "user-one"}]'
YAML

READER='
import sys, re, yaml
case = sys.argv[1]
# Cases 5 and 6 name one main container whose /proto and /ontology mounts
# must be writable: every such mount, and no other mount off the allow list.
OFF = sys.argv[2] if len(sys.argv) > 2 else None
OFF_PATHS = ("/proto", "/ontology")
off_seen = set()
# (init or main, container name pattern, mountPath, reason). A pattern must
# match the whole name, and an entry covers only the kind it names.
ALLOW = [
    ("main", r"policy-sync",       "/shared",       "writes policy data into the volume"),
    ("init", r"bundle-loader",     "/shared",       "copies the bundle into the volume"),
    ("init", r"policy-loader",     "/shared",       "writes policy data into the volume"),
    ("init", r"merge-realm-users", "/bundle-realm", "replaces the staged realm copy with the merged one"),
]
# Split the text into documents ourselves: safe_load_all drops the
# "# Source:" comment that says which template a document came from.
docs = []
cur, src = [], None
def flush():
    if "".join(cur).strip():
        d = yaml.safe_load("".join(cur))
        if d:
            docs.append((src, d))
for line in sys.stdin.read().splitlines(True):
    if line.rstrip("\r\n") == "---":
        flush(); cur, src = [], None
        continue
    m = re.match(r"# Source: (.*)", line)
    if m and src is None:
        src = m.group(1).strip()
    cur.append(line)
flush()
total = ro = bad = 0
for src, d in docs:
    kind = d.get("kind")
    spec = d.get("spec") or {}
    if kind in ("Deployment", "StatefulSet", "DaemonSet", "Job"):
        pod = spec["template"]["spec"]
    elif kind == "CronJob":
        pod = spec["jobTemplate"]["spec"]["template"]["spec"]
    else:
        continue
    if any(v.get("name") == "bundle-shared" for v in pod.get("volumes") or []):
        print("SRC %s" % (src or "").split("/templates/", 1)[-1])
    for role, key in (("init", "initContainers"), ("main", "containers")):
        for c in pod.get(key) or []:
            for m in c.get("volumeMounts") or []:
                if m.get("name") != "bundle-shared":
                    continue
                total += 1
                if OFF and role == "main" and c["name"] == OFF and m["mountPath"] in OFF_PATHS:
                    if m.get("readOnly") is False:
                        off_seen.add(m["mountPath"])
                    else:
                        bad += 1
                        print("FAIL %s: %s/%s container %s still mounts bundle-shared at %s read-only"
                              % (case, kind, d["metadata"]["name"], c["name"], m["mountPath"]))
                    continue
                if m.get("readOnly") is True:
                    ro += 1
                    continue
                hit = [i for i, (r, pat, mp, _) in enumerate(ALLOW)
                       if r == role and re.fullmatch(pat, c["name"]) and mp == m["mountPath"]]
                if hit:
                    for i in hit:
                        print("USED %d" % i)
                else:
                    bad += 1
                    print("FAIL %s: %s/%s %s container %s mounts bundle-shared at %s writable"
                          % (case, kind, d["metadata"]["name"], role, c["name"], m["mountPath"]))
if total == 0:
    print("FAIL %s: renders no bundle-shared mount" % case); bad += 1
if OFF:
    for p in OFF_PATHS:
        if p not in off_seen:
            print("FAIL %s: no container %s mounts bundle-shared at %s writable" % (case, OFF, p)); bad += 1
if bad == 0 and OFF:
    print("PASS %s: %s mounts %s writable; %d other bundle-shared mounts read-only, rest on the allow list"
          % (case, OFF, " and ".join(OFF_PATHS), ro))
elif bad == 0:
    print("PASS %s: %d bundle-shared mounts, %d read-only, rest on the allow list" % (case, total, ro))
print("ALLOWN %d" % len(ALLOW))
'

USED=""; ALLOWN=0; SEEN=""; OFF_NAME=""
run_case() {  # $1 = case name, rest = helm flags
  local name="$1"; shift
  local out
  out="$(helm template t "$CHART" "$@" 2>"$TMP/err" | "$PY" -c "$READER" "$name" $OFF_NAME 2>"$TMP/pyerr")" || true
  if [ -s "$TMP/pyerr" ] || [ -z "$out" ]; then
    echo "FAIL $name: render or checker error"; tail -n 3 "$TMP/err" "$TMP/pyerr"; FAIL=1; return
  fi
  printf '%s\n' "$out" | grep -E '^(PASS|FAIL) '
  printf '%s\n' "$out" | grep -q '^FAIL ' && FAIL=1
  USED="$USED
$(printf '%s\n' "$out" | sed -n 's/^USED //p')"
  SEEN="$SEEN
$(printf '%s\n' "$out" | sed -n 's/^SRC //p')"
  ALLOWN="$(printf '%s\n' "$out" | sed -n 's/^ALLOWN //p')"
}

run_case "1 default"
run_case "2 all components on" -f "$TMP/all-on.yaml"
run_case "3 hub read path, no tiers" -f "$TMP/hub-read-path.yaml"
run_case "4 tier identity replica" -f "$TMP/tier-identity.yaml"
OFF_NAME="sensor-ingest"
run_case "5 sensor-ingest value off" --set sensorIngest.bundleMountsReadOnly=false
OFF_NAME="logistics-sim"
run_case "6 simulator value off" --set logisticsSim.bundleMountsReadOnly=false
OFF_NAME=""

run_refused() {  # $1 = case name, $2 = value path, rest = helm flags
  local name="$1" key="$2"; shift 2
  if helm template t "$CHART" "$@" >/dev/null 2>"$TMP/err"; then
    echo "FAIL $name: the render was not refused"; FAIL=1
  elif grep -qF "$key must be true or false" "$TMP/err"; then
    echo "PASS $name: the render is refused and names $key"
  else
    echo "FAIL $name: refused, but the message does not name $key"; tail -n 2 "$TMP/err"; FAIL=1
  fi
}
run_refused "7 sensor-ingest value not a boolean" sensorIngest.bundleMountsReadOnly --set-string sensorIngest.bundleMountsReadOnly=false
run_refused "8 simulator value not a boolean" logisticsSim.bundleMountsReadOnly --set logisticsSim.bundleMountsReadOnly=sometimes
run_case "9 hub Keycloak with a users overlay" -f "$TMP/users-overlay.yaml"

i=0
while [ "$i" -lt "${ALLOWN:-0}" ]; do
  if ! printf '%s\n' "$USED" | grep -qx "$i"; then
    echo "FAIL across cases: allow-list entry $i matched no mount in any case"; FAIL=1
  fi
  i=$((i + 1))
done
for f in "$CHART"/templates/*.yaml; do
  b="$(basename "$f")"
  case "$b" in _*) continue ;; esac
  grep -q 'bundle-shared' "$f" || continue
  printf '%s\n' "$SEEN" | grep -qxF "$b" || { echo "FAIL across cases: template $b mounts bundle-shared and no case renders it"; FAIL=1; }
done
[ "${ALLOWN:-0}" -gt 0 ] || { echo "FAIL across cases: allow list not read"; FAIL=1; }

if [ "$FAIL" = 0 ]; then echo "ALL PASS"; else echo "FAILED"; fi
exit "$FAIL"
