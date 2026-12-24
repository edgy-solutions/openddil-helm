#!/usr/bin/env bash
# ===========================================================================
# test_forwarder_kinds.sh -- offline render proof that the egress forwarder
# loads the kind declarations the way the gate and the assembler do.
#
# forwarder.py stamps the ledger's episode columns from the kinds'
# x-openddil declarations, read from OPENDDIL_EGRESS_KINDS_DIR. Without the
# env and mount the fallback is silent and every stamp is NULL.
#
# The base is built from the chart under test: a copy whose forwarder
# Deployment has its four blocks on `.Values.egress.kinds` taken out (the
# checksum/kinds annotation, the env, the mount and the volume). Exactly four
# must be found there, or the test fails and says how many it found, so it
# never compares the chart with itself.
#
# Cases:
#   A. defaults: the render equals the base's.
#   B. egress.kinds set + forwarder enabled with a route: the forwarder has
#      the env, a mount at that path, a volume naming <release>-egress-kinds,
#      the checksum/kinds annotation, and that ConfigMap is in the render.
#   C. same values as B: the forwarder is the only Deployment whose rendered
#      spec differs from the base's: the four blocks reach the forwarder
#      and nothing else. A change outside them is in the base too, so C
#      does not see it.
#   D. forwarder enabled with a route, egress.kinds unset: the render equals
#      the base's, so every block is gated on egress.kinds (the forwarder is
#      off by default, so A alone cannot see it).
# Renders are held in memory and never written to disk.
# Exit 2 = SKIP (no helm / python+PyYAML).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/b.yaml" <<'YEOF'
releasability:
  enabled: true
egress:
  kinds:
    FaultReport:
      $schema: "https://json-schema.org/draft/2020-12/schema"
      type: object
      properties:
        asset_id: {type: string}
  forwarder:
    enabled: true
    config:
      - name: fault-out
        source_topic: egress-sink-faults
        destination: https://sink.example.invalid/ingest
YEOF

cat > "$TMP/d.yaml" <<'YEOF'
releasability:
  enabled: true
egress:
  forwarder:
    enabled: true
    config:
      - name: fault-out
        source_topic: egress-sink-faults
        destination: https://sink.example.invalid/ingest
YEOF

"$PY" - "$CHART" "$TMP" "$TMP/b.yaml" "$TMP/d.yaml" <<'PYEOF'
import os, re, shutil, subprocess, sys, yaml
chart, tmp, bvals, dvals = sys.argv[1:5]
FWD, MOUNT, CMNAME = "t-egress-forwarder", "/etc/openddil/egress-kinds", "t-egress-kinds"

# The base: the forwarder Deployment without its kinds blocks.
base = os.path.join(tmp, "base")
shutil.copytree(chart, base)
egress = os.path.join(base, "templates", "egress.yaml")
text = open(egress, encoding="utf-8").read()
start = text.find("  name: {{ .Release.Name }}-egress-forwarder\n")
stop = text.find("{{- if .Values.egress.stubSink.enabled }}", start)
if start < 0 or stop < 0:
    print("FAIL base: the forwarder Deployment was not found in templates/egress.yaml")
    sys.exit(1)
block = re.compile(r"^ *\{\{- if [^}]*\.Values\.egress\.kinds[^}]*\}\}\n.*?^ *\{\{- end \}\}\n", re.M | re.S)
part = text[start:stop]
found = len(block.findall(part))
if found != 4:
    print("FAIL base: %d kinds blocks in the forwarder Deployment, want 4" % found)
    sys.exit(1)
open(egress, "w", encoding="utf-8").write(text[:start] + block.sub("", part) + text[stop:])

def render(c, *args):
    p = subprocess.run(["helm", "template", "t", c] + list(args),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if p.returncode != 0:
        print("FAIL render: %s" % (p.stderr.strip().splitlines() or ["(no message)"])[-1])
        sys.exit(1)
    return p.stdout

def load(t):
    return [d for d in yaml.safe_load_all(t) if d]

fail = 0

# A: default renders equal.
if render(base) == render(chart):
    print("PASS A defaults: render identical to the base")
else:
    print("FAIL A defaults: render differs from the base"); fail = 1

b_base, new = load(render(base, "-f", bvals)), load(render(chart, "-f", bvals))

dep = next((d for d in new if d["kind"] == "Deployment" and d["metadata"]["name"] == FWD), None)
missing = []
if dep is None:
    missing.append("forwarder Deployment")
else:
    pod = dep["spec"]["template"]
    spec = pod["spec"]
    c = next(c for c in spec["containers"] if c["name"] == "forwarder")
    env = {e["name"]: e.get("value") for e in c.get("env", [])}
    if env.get("OPENDDIL_EGRESS_KINDS_DIR") != MOUNT:
        missing.append("env OPENDDIL_EGRESS_KINDS_DIR=%s" % MOUNT)
    if not any(m["mountPath"] == MOUNT and m["name"] == "egress-kinds" and m.get("readOnly")
               for m in c.get("volumeMounts", [])):
        missing.append("readOnly volumeMount egress-kinds at %s" % MOUNT)
    if not any(v["name"] == "egress-kinds" and v.get("configMap", {}).get("name") == CMNAME
               for v in spec.get("volumes", [])):
        missing.append("volume egress-kinds from configMap %s" % CMNAME)
    if "checksum/kinds" not in pod["metadata"].get("annotations", {}):
        missing.append("annotation checksum/kinds")
if not any(d["kind"] == "ConfigMap" and d["metadata"]["name"] == CMNAME for d in new):
    missing.append("ConfigMap %s in the render" % CMNAME)
if missing:
    print("FAIL B kinds set: forwarder missing: " + "; ".join(missing)); fail = 1
else:
    print("PASS B kinds set: forwarder has env, mount, volume %s, checksum; ConfigMap rendered" % CMNAME)

def deps(docs):
    return {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] == "Deployment"}
bd, nd = deps(b_base), deps(new)
changed = sorted(n for n in set(bd) | set(nd) if bd.get(n) != nd.get(n))
if changed == [FWD]:
    print("PASS C scope: only %s changed against the base (%d Deployments compared)" % (FWD, len(nd)))
else:
    print("FAIL C scope: changed Deployments = %s, want [%s]" % (changed, FWD)); fail = 1

# D: forwarder on, kinds unset: renders equal.
if render(base, "-f", dvals) == render(chart, "-f", dvals):
    print("PASS D forwarder on, kinds unset: render identical to the base")
else:
    print("FAIL D forwarder on, kinds unset: render differs from the base"); fail = 1
sys.exit(fail)
PYEOF
exit $?
