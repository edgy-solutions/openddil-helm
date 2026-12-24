#!/usr/bin/env bash
# ===========================================================================
# test_bundle_loader_security_context.sh -- offline render proof that every
# bundle-loader init container (openddil.bundleInit) drops all capabilities,
# allows no privilege escalation and has a read-only root filesystem.
#
# Four renders between them reach every pod that includes the helper:
#   default  the chart's own values;
#   hq       releasability on, with edges not managed by a tier node, so the
#            hub's declaration intake renders;
#   wide     one region and one edge with its own public origin and an
#            identity replica, tier nodes, CM reports, egress intake,
#            releasability with keycloak and OIDC, exercise control with
#            the stub adapter;
#   tiers    a leaf tier, a tier with children and a tier under it, with
#            the failure-episodes backfill on.
#
# Cases:
#   A. each render succeeds.
#   B. every bundle-loader in every render has exactly the context below.
#   C. the pods with a bundle-loader are exactly the pinned list per render,
#      so a pod that gains or loses the loader is seen here.
#   D. every template that includes openddil.bundleInit renders at least one
#      bundle-loader in some render.
#
# helm's stdout goes straight through a Python filter that drops every
# `kind: Secret` document. Nothing unfiltered is written to disk.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAIL=1; }

cat > "$TMP/wide.yaml" <<'YAML'
regions:
  - id: region-east
edges:
  - id: edge-01
    region: region-east
    udpPort: 62040
    publicOrigin: http://edge-01.example.test
    identity: { replica: true }
tierNode: { enabled: true }
cmReports: { enabled: true }
egress: { intake: { enabled: true } }
releasability: { enabled: true, keycloak: { enabled: true }, oidc: { enabled: true } }
exerciseControl:
  enabled: true
  adapter:
    endpoint: https://example.invalid/api
    operations:
      pause: { method: POST, path: /pause }
      stop: { method: POST, path: /stop }
      run: { method: POST, path: /run }
  stubAdapter:
    enabled: true
    simSourceConfigMap: dis-sim-source
YAML

cat > "$TMP/tiers.yaml" <<'YAML'
tierNode: { enabled: true }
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
cmService:
  failureEpisodesBackfill: { enabled: true }
YAML
: > "$TMP/default.yaml"
echo "releasability: { enabled: true }" > "$TMP/hq.yaml"

# helm stdout -> filter: JSON {"<Kind>/<name>": {"src": template file,
# "sc": [the loader's securityContext, one per loader]}} for each pod
# template with a bundle-loader. Secrets are dropped in the pipe.
FILTER="$TMP/filter.py"
cat > "$FILTER" <<'PYEOF'
import sys, json, re, yaml
text = sys.stdin.read()
out = {}
for doc in re.split(r"(?m)^---\s*$", text):
    m = re.search(r"(?m)^# Source: \S+?/templates/(\S+)$", doc)
    d = yaml.safe_load(doc)
    if not isinstance(d, dict) or d.get("kind") == "Secret":
        continue
    spec = d.get("spec") or {}
    t = spec.get("template") or ((spec.get("jobTemplate") or {}).get("spec") or {}).get("template")
    if not t:
        continue
    lds = [c for c in (t["spec"].get("initContainers") or []) if c.get("name") == "bundle-loader"]
    if lds:
        out["%s/%s" % (d["kind"], d["metadata"]["name"])] = {
            "src": m.group(1) if m else "", "sc": [c.get("securityContext") for c in lds]}
print(json.dumps(out, sort_keys=True))
PYEOF

for r in default hq wide tiers; do
  helm template t "$CHART" -f "$TMP/$r.yaml" 2> "$TMP/$r.err" | "$PY" "$FILTER" > "$TMP/$r.json" 2>> "$TMP/$r.err"
  rc=("${PIPESTATUS[@]}")
  if [ "${rc[0]}" -eq 0 ] && [ "${rc[1]}" -eq 0 ]; then pass "A: $r renders"
  else fail "A: $r render rc=${rc[*]} -- $(tail -3 "$TMP/$r.err")"; fi
done

# The pinned pods, per render.
cat > "$TMP/want.json" <<'JSON'
{
  "default": [
    "Deployment/t-asset-registry-service",
    "Deployment/t-cm-service",
    "Deployment/t-faust-edge-edge-01",
    "Deployment/t-faust-edge-edge-02",
    "Deployment/t-faust-edge-edge-03",
    "Deployment/t-faust-regional-region-east",
    "Deployment/t-faust-regional-region-west",
    "Deployment/t-logistics-fusion-service",
    "Deployment/t-logistics-sim",
    "Deployment/t-projector-edge-01",
    "Deployment/t-projector-edge-02",
    "Deployment/t-projector-edge-03",
    "Deployment/t-projector-hq",
    "Deployment/t-redpanda-connect-edge-01",
    "Deployment/t-redpanda-connect-edge-02",
    "Deployment/t-redpanda-connect-edge-03",
    "Deployment/t-restate-hub",
    "Deployment/t-sensor-ingest-edge-01",
    "Deployment/t-sensor-ingest-edge-02",
    "Deployment/t-sensor-ingest-edge-03",
    "Job/t-cm-service-bootstrap",
    "Job/t-logistics-fusion-bootstrap",
    "Job/t-postgres-schema-init"
  ],
  "hq": [
    "Deployment/t-asset-registry-service",
    "Deployment/t-cm-service",
    "Deployment/t-declaration-intake",
    "Deployment/t-faust-edge-edge-01",
    "Deployment/t-faust-edge-edge-02",
    "Deployment/t-faust-edge-edge-03",
    "Deployment/t-faust-regional-region-east",
    "Deployment/t-faust-regional-region-west",
    "Deployment/t-logistics-fusion-service",
    "Deployment/t-logistics-sim",
    "Deployment/t-pep",
    "Deployment/t-projector-edge-01",
    "Deployment/t-projector-edge-02",
    "Deployment/t-projector-edge-03",
    "Deployment/t-projector-hq",
    "Deployment/t-redpanda-connect-edge-01",
    "Deployment/t-redpanda-connect-edge-02",
    "Deployment/t-redpanda-connect-edge-03",
    "Deployment/t-restate-hub",
    "Deployment/t-sensor-ingest-edge-01",
    "Deployment/t-sensor-ingest-edge-02",
    "Deployment/t-sensor-ingest-edge-03",
    "Deployment/t-topaz-hq",
    "Job/t-cm-service-bootstrap",
    "Job/t-logistics-fusion-bootstrap",
    "Job/t-postgres-schema-init"
  ],
  "wide": [
    "Deployment/t-asset-registry-service",
    "Deployment/t-cm-intake",
    "Deployment/t-cm-service",
    "Deployment/t-exercise-control",
    "Deployment/t-exercise-stub-adapter",
    "Deployment/t-faust-edge-edge-01",
    "Deployment/t-faust-regional-region-east",
    "Deployment/t-keycloak",
    "Deployment/t-logistics-fusion-service",
    "Deployment/t-logistics-sim",
    "Deployment/t-pep",
    "Deployment/t-projector-hq",
    "Deployment/t-redpanda-connect-edge-01",
    "Deployment/t-restate-hub",
    "Deployment/t-sensor-ingest-edge-01",
    "Deployment/t-tier-cm-edge-01",
    "Deployment/t-tier-cm-intake-edge-01",
    "Deployment/t-tier-cm-intake-region-east",
    "Deployment/t-tier-cm-region-east",
    "Deployment/t-tier-declaration-intake-edge-01",
    "Deployment/t-tier-fusion-edge-01",
    "Deployment/t-tier-fusion-region-east",
    "Deployment/t-tier-keycloak-edge-01",
    "Deployment/t-tier-pep-edge-01",
    "Deployment/t-tier-pep-region-east",
    "Deployment/t-tier-projector-edge-01",
    "Deployment/t-tier-projector-region-east",
    "Deployment/t-tier-topaz-edge-01",
    "Deployment/t-tier-topaz-region-east",
    "Deployment/t-topaz-hq",
    "Job/t-cm-service-bootstrap",
    "Job/t-logistics-fusion-bootstrap",
    "Job/t-postgres-schema-init",
    "Job/t-tier-restate-bootstrap-edge-01",
    "Job/t-tier-restate-bootstrap-region-east",
    "Job/t-tier-schema-init-edge-01",
    "Job/t-tier-schema-init-region-east"
  ],
  "tiers": [
    "Deployment/t-asset-registry-service",
    "Deployment/t-cm-service",
    "Deployment/t-faust-edge-edge-01",
    "Deployment/t-faust-edge-region-east",
    "Deployment/t-faust-edge-sector-7",
    "Deployment/t-faust-regional-region-east",
    "Deployment/t-faust-regional-region-west",
    "Deployment/t-logistics-fusion-service",
    "Deployment/t-logistics-sim",
    "Deployment/t-projector-hq",
    "Deployment/t-redpanda-connect-edge-01",
    "Deployment/t-redpanda-connect-region-east",
    "Deployment/t-redpanda-connect-sector-7",
    "Deployment/t-restate-hub",
    "Deployment/t-sensor-ingest-edge-01",
    "Deployment/t-sensor-ingest-region-east",
    "Deployment/t-sensor-ingest-sector-7",
    "Deployment/t-tier-cm-edge-01",
    "Deployment/t-tier-cm-region-east",
    "Deployment/t-tier-cm-region-west",
    "Deployment/t-tier-cm-sector-7",
    "Deployment/t-tier-fusion-edge-01",
    "Deployment/t-tier-fusion-region-east",
    "Deployment/t-tier-fusion-region-west",
    "Deployment/t-tier-fusion-sector-7",
    "Deployment/t-tier-projector-edge-01",
    "Deployment/t-tier-projector-region-east",
    "Deployment/t-tier-projector-region-west",
    "Deployment/t-tier-projector-sector-7",
    "Job/t-cm-service-bootstrap",
    "Job/t-failure-episodes-backfill-check-edge-01",
    "Job/t-failure-episodes-backfill-check-hub",
    "Job/t-failure-episodes-backfill-check-region-east",
    "Job/t-failure-episodes-backfill-check-region-west",
    "Job/t-failure-episodes-backfill-check-sector-7",
    "Job/t-failure-episodes-backfill-edge-01",
    "Job/t-failure-episodes-backfill-hub",
    "Job/t-failure-episodes-backfill-region-east",
    "Job/t-failure-episodes-backfill-region-west",
    "Job/t-failure-episodes-backfill-sector-7",
    "Job/t-logistics-fusion-bootstrap",
    "Job/t-postgres-schema-init",
    "Job/t-tier-restate-bootstrap-edge-01",
    "Job/t-tier-restate-bootstrap-region-east",
    "Job/t-tier-restate-bootstrap-region-west",
    "Job/t-tier-restate-bootstrap-sector-7",
    "Job/t-tier-schema-init-edge-01",
    "Job/t-tier-schema-init-region-east",
    "Job/t-tier-schema-init-region-west",
    "Job/t-tier-schema-init-sector-7"
  ]
}
JSON

"$PY" - "$TMP" "$CHART/templates" <<'PYEOF'
import sys, json, os, re
tmp, tdir = sys.argv[1], sys.argv[2]
want_sc = {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
           "capabilities": {"drop": ["ALL"]}}
want = json.load(open(os.path.join(tmp, "want.json")))
fail = 0
seen_src = set()
for r in ("default", "hq", "wide", "tiers"):
    try:
        got = json.load(open(os.path.join(tmp, r + ".json")))
    except Exception as e:
        print("FAIL: B/C: %s gave no JSON (%s)" % (r, e)); fail = 1; continue
    bad = sorted(k for k, v in got.items() if any(sc != want_sc for sc in v["sc"]))
    if not got:
        print("FAIL: B: %s: no pod has a bundle-loader" % r); fail = 1
    elif bad:
        print("FAIL: B: %s: %d loader(s) without the context: %s" % (r, len(bad), ", ".join(bad))); fail = 1
    else:
        print("PASS: B: %s: all %d pods' bundle-loaders drop ALL, no escalation, read-only root" % (r, len(got)))
    if sorted(got) == sorted(want[r]):
        print("PASS: C: %s: the %d pods are the pinned list" % (r, len(got)))
    else:
        print("FAIL: C: %s: extra %s, missing %s" % (r, sorted(set(got) - set(want[r])), sorted(set(want[r]) - set(got)))); fail = 1
    seen_src.update(v["src"] for v in got.values())
callers = set()
for f in sorted(os.listdir(tdir)):
    if f.endswith((".yaml", ".tpl")) and f != "_helpers.tpl":
        if re.search(r'include "openddil\.bundleInit"', open(os.path.join(tdir, f)).read()):
            callers.add(f)
missing = sorted(callers - seen_src)
if missing:
    print("FAIL: D: templates that include the loader but rendered none: %s" % ", ".join(missing)); fail = 1
else:
    print("PASS: D: each of the %d templates that include the loader renders one" % len(callers))
sys.exit(fail)
PYEOF
[ $? -eq 0 ] || FAIL=1

echo
if [ "$FAIL" -eq 0 ]; then
  echo "test_bundle_loader_security_context.sh: ALL PASS"
else
  echo "test_bundle_loader_security_context.sh: SOME FAILED"
fi
exit "$FAIL"
