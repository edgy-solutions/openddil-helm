#!/usr/bin/env bash
# ===========================================================================
# test_bundle_loader_security_context.sh -- offline render proof that every
# bundle-loader init container (openddil.bundleInit) runs as user and group
# 65534 and not as root, drops all capabilities, allows no privilege
# escalation and has a read-only root filesystem.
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
#            the failure-episodes backfill on. No edge takes a region's id,
#            so no resource renders twice.
#
# Cases:
#   A. each render succeeds.
#   B. every bundle-loader in every render has exactly the context below.
#   C. the pods with a bundle-loader are exactly the pinned list per render,
#      so a pod that gains or loses the loader is seen here.
#   D. every call site renders in some render: each include of
#      openddil.bundleInit, and each include of a define that holds one
#      (the declaration intake and the failure-episodes backfill job), so
#      a second site in a template that one render already reaches is
#      still seen. The four renders are repeated on a copy of the chart
#      with a comment line written before each site; a site whose comment
#      never comes out is not reached. In each pod the number of loader
#      comments equals the number of bundle-loaders.
#   E. in each pod the bundle-loaders come before every other init container
#      that mounts the volume they fill. The loader is not root, so it can
#      write a destination only in a folder it made itself or in the
#      volume's top folder; an earlier container that made a folder there
#      as another user would stop it.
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
egress: { intake: { enabled: true }, kinds: { BundleKind: { type: object } } }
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
  - id: sector-7
    parent: region-east
    hasChildren: true
cmService:
  failureEpisodesBackfill: { enabled: true }
YAML
: > "$TMP/default.yaml"
echo "releasability: { enabled: true }" > "$TMP/hq.yaml"

# helm stdout -> filter: JSON {"<Kind>/<name>": {"sc": [the loader's
# securityContext, one per loader], "order": [the name of each init container
# that mounts the loader's volume, in the order they run]}} for each pod
# template with a bundle-loader. Secrets are dropped in the pipe.
FILTER="$TMP/filter.py"
cat > "$FILTER" <<'PYEOF'
import sys, json, re, yaml
text = sys.stdin.read()
out = {}
for doc in re.split(r"(?m)^---\s*$", text):
    d = yaml.safe_load(doc)
    if not isinstance(d, dict) or d.get("kind") == "Secret":
        continue
    spec = d.get("spec") or {}
    t = spec.get("template") or ((spec.get("jobTemplate") or {}).get("spec") or {}).get("template")
    if not t:
        continue
    lds = [c for c in (t["spec"].get("initContainers") or []) if c.get("name") == "bundle-loader"]
    if lds:
        key = "%s/%s" % (d["kind"], d["metadata"]["name"])
        # A name rendered twice is kept twice, so case B checks each copy
        # and case C can name it.
        while key in out:
            key += "#again"
        vols = set(m.get("name") for c in lds for m in (c.get("volumeMounts") or [])
                   if m.get("mountPath") == "/shared")
        out[key] = {"sc": [c.get("securityContext") for c in lds],
                    "order": [c.get("name") for c in t["spec"]["initContainers"]
                              if any(m.get("name") in vols for m in (c.get("volumeMounts") or []))]}
print(json.dumps(out, sort_keys=True))
PYEOF

for r in default hq wide tiers; do
  helm template t "$CHART" -f "$TMP/$r.yaml" 2> "$TMP/$r.err" | "$PY" "$FILTER" > "$TMP/$r.json" 2>> "$TMP/$r.err"
  rc=("${PIPESTATUS[@]}")
  if [ "${rc[0]}" -eq 0 ] && [ "${rc[1]}" -eq 0 ]; then pass "A: $r renders"
  else fail "A: $r render rc=${rc[*]} -- $(tail -3 "$TMP/$r.err")"; fi
done

# D: a copy of the chart with a comment before each call site, rendered
# with the same four value sets. The site filter reads the comments of
# pod documents and of documents that hold only comments, never of a
# Secret.
MARK="$TMP/mark.py"
cat > "$MARK" <<'PYEOF'
# Mark every loader call site in a copy of the chart's templates.
# argv: source templates dir, destination templates dir. Prints one line
# per site, "<kind> <file>:<line>", kind "loader" (an include of
# openddil.bundleInit) or "caller" (an include of a define that holds a
# site). Exits 3 if an include of either cannot be marked, naming it.
import os, re, sys
src, dst = sys.argv[1], sys.argv[2]
texts = {f: open(os.path.join(src, f)).read()
         for f in sorted(os.listdir(src)) if f.endswith((".yaml", ".tpl"))}
COMMENT = re.compile(r"\{\{-?\s*/\*.*?\*/\s*-?\}\}", re.S)
ACTION = re.compile(r"\{\{-?\s*(if|range|with|define|block|end)\b(?:\s+\"([^\"]+)\")?")

def comments(text):
    return [(m.start(), m.end()) for m in COMMENT.finditer(text)]

def in_spans(pos, spans):
    return any(a <= pos < b for a, b in spans)

def defines(text, spans):
    # [(name, start, end)] for each define, by matching block actions.
    out, stack = [], []
    for m in ACTION.finditer(text):
        if in_spans(m.start(), spans):
            continue
        if m.group(1) == "end":
            if stack:
                kind, name, start = stack.pop()
                if kind == "define":
                    out.append((name, start, m.end()))
        else:
            stack.append((m.group(1), m.group(2), m.start()))
    return out

names, holders = {"openddil.bundleInit"}, set()
while True:
    grown = False
    for f, text in texts.items():
        spans = comments(text)
        for name, a, b in defines(text, spans):
            if name in names:
                continue
            body = text[a:b]
            if any(re.search(r'include "%s"' % re.escape(n), body) for n in names):
                names.add(name); holders.add(name); grown = True
    if not grown:
        break

bad, sites = [], []
for f, text in texts.items():
    spans = comments(text)
    out, pos = [], 0
    calls = [m for m in re.finditer(r'include "([^"]+)"', text)
             if m.group(1) in names and not in_spans(m.start(), spans)]
    for c in calls:
        line_start = text.rfind("\n", 0, c.start()) + 1
        lm = re.match(r'([ \t]*)\{\{-?\s*$', text[line_start:c.start()])
        line = text.count("\n", 0, c.start()) + 1
        site = "%s:%d" % (f, line)
        if not lm:
            bad.append(site); continue
        kind = "loader" if c.group(1) == "openddil.bundleInit" else "caller"
        sites.append("%s %s" % (kind, site))
        out.append(text[pos:line_start])
        out.append('%s{{- "\\n%s# bundle-site: %s" }}\n' % (lm.group(1), lm.group(1), site))
        pos = line_start
    out.append(text[pos:])
    open(os.path.join(dst, f), "w").write("".join(out))
print("\n".join(sites))
if bad:
    sys.stderr.write("cannot mark: %s\n" % ", ".join(bad)); sys.exit(3)
PYEOF
SITEFILTER="$TMP/sitefilter.py"
cat > "$SITEFILTER" <<'PYEOF'
import sys, json, re, yaml
seen, mismatch = set(), []
for doc in re.split(r"(?m)^---\s*$", sys.stdin.read()):
    d = yaml.safe_load(doc)
    if isinstance(d, dict) and d.get("kind") == "Secret":
        continue
    if d is not None and not isinstance(d, dict):
        continue
    marks = re.findall(r"(?m)^\s*# bundle-site: (\S+)$", doc)
    seen.update(marks)
    if not isinstance(d, dict):
        continue
    spec = d.get("spec") or {}
    t = spec.get("template") or ((spec.get("jobTemplate") or {}).get("spec") or {}).get("template")
    lds = [c for c in ((t or {}).get("spec") or {}).get("initContainers") or [] if c.get("name") == "bundle-loader"]
    n_marks = len([m for m in marks if m in sys.argv[1:]])
    if n_marks != len(lds):
        mismatch.append("%s/%s: %d loader(s), %d site comment(s)" % (d.get("kind"), (d.get("metadata") or {}).get("name"), len(lds), n_marks))
print(json.dumps({"seen": sorted(seen), "mismatch": mismatch}))
PYEOF
mkdir -p "$TMP/marked"
cp -R "$CHART/." "$TMP/marked/"
if "$PY" "$MARK" "$CHART/templates" "$TMP/marked/templates" > "$TMP/sites.txt" 2> "$TMP/mark.err"; then
  LOADER_SITES=$(awk '$1 == "loader" {print $2}' "$TMP/sites.txt")
  for r in default hq wide tiers; do
    # shellcheck disable=SC2086
    helm template t "$TMP/marked" -f "$TMP/$r.yaml" 2> "$TMP/$r.site.err" | "$PY" "$SITEFILTER" $LOADER_SITES > "$TMP/$r.sites.json" 2>> "$TMP/$r.site.err"
    rc=("${PIPESTATUS[@]}")
    [ "${rc[0]}" -eq 0 ] && [ "${rc[1]}" -eq 0 ] || fail "D: $r marked render rc=${rc[*]} -- $(tail -n 3 "$TMP/$r.site.err")"
  done
else
  fail "D: $(cat "$TMP/mark.err")"
fi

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
    "Deployment/t-faust-edge-sector-7",
    "Deployment/t-faust-regional-region-east",
    "Deployment/t-faust-regional-region-west",
    "Deployment/t-logistics-fusion-service",
    "Deployment/t-logistics-sim",
    "Deployment/t-projector-hq",
    "Deployment/t-redpanda-connect-edge-01",
    "Deployment/t-redpanda-connect-sector-7",
    "Deployment/t-restate-hub",
    "Deployment/t-sensor-ingest-edge-01",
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

"$PY" - "$TMP" <<'PYEOF'
import sys, json, os, re
tmp = sys.argv[1]
want_sc = {"runAsNonRoot": True, "runAsUser": 65534, "runAsGroup": 65534,
           "allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
           "capabilities": {"drop": ["ALL"]}}
want = json.load(open(os.path.join(tmp, "want.json")))
fail = 0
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
        print("PASS: B: %s: all %d pods' bundle-loaders run as 65534, drop ALL, no escalation, read-only root" % (r, len(got)))
    if sorted(got) == sorted(want[r]):
        print("PASS: C: %s: the %d pods are the pinned list" % (r, len(got)))
    else:
        print("FAIL: C: %s: extra %s, missing %s" % (r, sorted(set(got) - set(want[r])), sorted(set(want[r]) - set(got)))); fail = 1
    late = []
    for k, v in sorted(got.items()):
        order = v.get("order") or []
        n = order.count("bundle-loader")
        if n == 0 or order[:n] != ["bundle-loader"] * n:
            late.append("%s (%s)" % (k, ", ".join(order) or "no loader mounts the volume"))
    if not got:
        pass
    elif late:
        print("FAIL: E: %s: %d pod(s) where a bundle-loader does not come first: %s" % (r, len(late), "; ".join(late))); fail = 1
    else:
        print("PASS: E: %s: in all %d pods the bundle-loaders mount the volume before any other init container" % (r, len(got)))
sites = [l.split() for l in open(os.path.join(tmp, "sites.txt")).read().splitlines() if l.strip()]
reached, mismatch, missing_json = set(), [], []
for r in ("default", "hq", "wide", "tiers"):
    try:
        got = json.load(open(os.path.join(tmp, r + ".sites.json")))
    except Exception:
        missing_json.append(r); continue
    reached.update(got["seen"])
    mismatch += ["%s: %s" % (r, m) for m in got["mismatch"]]
if not sites or missing_json:
    print("FAIL: D: no site list or no marked render for %s" % (", ".join(missing_json) or "any")); fail = 1
else:
    unreached = sorted(s for _, s in sites if s not in reached)
    if unreached:
        print("FAIL: D: call sites no render reaches: %s" % ", ".join(unreached)); fail = 1
    else:
        print("PASS: D: each of the %d call sites (%d loader, %d caller) renders in some render" % (
            len(sites), sum(k == "loader" for k, _ in sites), sum(k == "caller" for k, _ in sites)))
    if mismatch:
        print("FAIL: D: pods whose loaders and site comments differ: %s" % "; ".join(mismatch)); fail = 1
    else:
        print("PASS: D: in each pod, one site comment per bundle-loader")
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
