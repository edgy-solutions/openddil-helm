#!/usr/bin/env bash
# ===========================================================================
# test_ontology_deployment_layer.sh -- offline render proof for
# releasability.deploymentLayer (releasabilityYaml, usersYaml).
#
#   L1. both empty            -> no ConfigMap, no volume, no annotation.
#   L2. releasabilityYaml set -> ConfigMap has the key; EVERY workload whose
#                                bundleInit produces `ontology` has the volume,
#                                the init mount, the cp line and the
#                                annotation. The list is derived from the
#                                render, never hardcoded, and its size is
#                                cross-checked against a grep of the render.
#   L3. usersYaml set, variant users -> hub and tier policy-loaders mount and
#                                copy it (the script is RUN against a scratch
#                                tree); with live reload on, the default, topaz
#                                checksum/policy equals L1's (the layer is
#                                synced, the pod does not roll) and the
#                                policy-sync sidecar mounts the layer and syncs
#                                the variant's file; every other workload is
#                                unchanged from L1.
#   L3off. as L3 with live reload off -> topaz checksum/policy changes.
#   L4. usersYaml set, variant users-promoted -> the shipped variant is copied.
#   L5. one byte of releasabilityYaml changed -> checksum/ontology-deployment
#                                changes on every L2 workload.
#   L6. disConditionBaselinesYaml alone -> ConfigMap has exactly that key; the
#                                staging script copies only that file (and runs
#                                with no releasability.yaml in the layer); only
#                                sensor-ingest carries checksum/dis-condition-baselines.
#   L7. releasabilityYaml + baselines -> checksum/ontology-deployment equals
#                                the L2 value on every workload.
#   M1. a pod template with no metadata and no volumes -> the analyzer's
#                                readers give no annotations and no volumes
#                                and do not stop (the chart's image-pull hook
#                                Job has such a template).
#   P1. a planted crash: a copy of the analyzer that raises right after its
#                                first PASS line must make the test fail. It
#                                prints no FAIL line, so only its exit status
#                                shows it.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

. "$HERE/../lib/render-secrets.sh" || exit 1
TMP="$RUN_TMP"
if command -v cygpath >/dev/null 2>&1; then TMPW="$(cygpath -m "$TMP")"; else TMPW="$TMP"; fi
FAIL=0

printf 'default_originator_nation: ATL\nassets: {}\n' > "$TMP/rel.yaml"
printf 'default_originator_nation: ATM\nassets: {}\n' > "$TMP/rel2.yaml"
printf 'subjects:\n  deployment-layer-marker: {}\n' > "$TMP/users.yaml"

BASE="--set tierNode.enabled=true --set releasability.enabled=true --set releasability.publicOrigin=https://lab.invalid"
render() {  # $1 = out file, rest = extra helm flags
  local out="$1"; shift
  # shellcheck disable=SC2086
  write_render "$out" helm template t "$CHART" $BASE "$@" 2> "$out.err" \
    || { echo "render failed:"; cat "$out.err"; return 1; }
}

cat > "$TMP/az.py" <<'PYEOF'
import sys, json, subprocess, os, yaml

KINDS = ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob")
def load(path):
    return [d for d in yaml.safe_load_all(open(path, encoding="utf-8")) if d]
def podspec(d):
    t = d["spec"]
    if d["kind"] == "CronJob":
        t = t["jobTemplate"]["spec"]
    return t["template"]
def workloads(path):
    return {d["metadata"]["name"]: d for d in load(path) if d["kind"] in KINDS}
def loader(d, name="bundle-loader"):
    for c in podspec(d)["spec"].get("initContainers", []):
        if c["name"] == name:
            return c
def script(c):
    return "\n".join(c["command"]) if c else ""
def ontology_workloads(path):
    return {n: d for n, d in workloads(path).items() if "-> /shared/ontology" in script(loader(d))}
def vols(d):  # a template may have no volumes, or no metadata (a hook Job)
    return [v["name"] for v in (podspec(d).get("spec") or {}).get("volumes") or []]
def ann(d):
    return (podspec(d).get("metadata") or {}).get("annotations") or {}
def sandbox(s, base):
    return (s.replace("/bundle/", base + "/bundle/").replace("/shared", base + "/shared")
             .replace("/ontology-deployment", base + "/od").replace("/destinations-deployment", base + "/dd"))
def run_sh(s, env=None):
    e = dict(os.environ)
    e.update(env or {})
    return subprocess.run(["sh", "-c", s], capture_output=True, text=True, env=e)

bad = 0
def check(name, ok, detail=""):
    global bad
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else "  " + str(detail)))
    if not ok: bad += 1

mode = sys.argv[1]
if mode == "L1":
    path = sys.argv[2]
    text = open(path, encoding="utf-8").read()
    check("L1 no ontology-deployment anywhere in the render", "ontology-deployment" not in text)
    check("L1 no ontology-deployment ConfigMap", not any(d["kind"] == "ConfigMap" and "ontology-deployment" in d["metadata"]["name"] for d in load(path)))
    check("L1 render found ontology workloads (analyzer is not vacuous)", len(ontology_workloads(path)) > 0)

elif mode == "L2":
    path, grep_count, root = sys.argv[2], int(sys.argv[3]), sys.argv[4]
    docs = load(path)
    cm = [d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "t-ontology-deployment"]
    check("L2 ConfigMap t-ontology-deployment rendered", len(cm) == 1)
    if cm:
        check("L2 ConfigMap has releasability.yaml with the fixture", "default_originator_nation: ATL" in cm[0]["data"].get("releasability.yaml", ""))
        check("L2 ConfigMap has no users.yaml", "users.yaml" not in cm[0]["data"])
    ow = ontology_workloads(path)
    check("L2 ontology workload count equals grep of '-> /shared/ontology' (%d)" % grep_count, len(ow) == grep_count and grep_count > 0, "analyzer=%d grep=%d" % (len(ow), grep_count))
    for n, d in sorted(ow.items()):
        c = loader(d)
        mounts = {m["name"]: m for m in c.get("volumeMounts", [])}
        om = mounts.get("ontology-deployment")
        s = script(c)
        check("L2 %s volume" % n, "ontology-deployment" in vols(d))
        check("L2 %s init mount (/ontology-deployment, readOnly)" % n, bool(om) and om["mountPath"] == "/ontology-deployment" and om.get("readOnly") is True)
        check("L2 %s cp line" % n, "cp /ontology-deployment/releasability.yaml /shared/ontology/releasability.yaml" in s and "ontology deployment layer: releasability.yaml (" in s)
        check("L2 %s cp is after the last path copy" % n, s.rfind("cp /ontology-deployment/releasability.yaml") > s.rfind("-> /shared/"))
        check("L2 %s annotation" % n, "checksum/ontology-deployment" in ann(d))
    for n, d in sorted(workloads(path).items()):
        if n not in ow:
            check("L2 %s (not an ontology reader) has no layer" % n, "ontology-deployment" not in vols(d) and "checksum/ontology-deployment" not in ann(d))
    n0 = sorted(ow)[0]
    base = root + "/l2"
    for sub in ("bundle/contracts/ontology", "bundle/demo/ontology", "od"):
        os.makedirs(base + "/" + sub, exist_ok=True)
    open(base + "/bundle/contracts/ontology/releasability.yaml", "w").write("shipped\n")
    open(base + "/od/releasability.yaml", "w").write("deployment\n")
    import re
    for src in re.findall(r"\"/bundle/([^\"]+)\"", script(loader(ow[n0]))):
        os.makedirs(base + "/bundle/" + src, exist_ok=True)
    r = run_sh(sandbox(script(loader(ow[n0])), base))
    got = open(base + "/shared/ontology/releasability.yaml").read() if r.returncode == 0 else r.stderr
    check("L2 running %s's script leaves the deployment file in place" % n0, got == "deployment\n", got)
    check("L2 the script echoes the layer line", "ontology deployment layer: releasability.yaml (%d bytes)" % os.path.getsize(base + "/od/releasability.yaml") in r.stdout, r.stdout)

elif mode == "L3":
    l1, l3, root = sys.argv[2], sys.argv[3], sys.argv[4]
    w1, w3 = workloads(l1), workloads(l3)
    topaz = [n for n in w3 if n == "t-topaz-hq" or n.startswith("t-tier-topaz-")]
    check("L3 found hub and tier topaz (%s)" % ",".join(topaz), "t-topaz-hq" in topaz and any(n.startswith("t-tier-topaz-") for n in topaz))
    for n in topaz:
        d = w3[n]
        c = loader(d, "policy-loader")
        s = script(c)
        check("L3 %s policy-loader mounts the layer" % n, any(m["name"] == "ontology-deployment" and m["mountPath"] == "/ontology-deployment" for m in c["volumeMounts"]) and "ontology-deployment" in vols(d))
        check("L3 %s copies it for variant users" % n, "/ontology-deployment/${OPENDDIL_POLICY_VARIANT}.yaml" in s and "(deployment layer)" in s)
        x, y = ann(w1[n]).get("checksum/policy"), ann(d).get("checksum/policy")
        check("L3 %s checksum/policy equals L1 (live reload: the layer is synced, the pod does not roll)" % n, bool(x) and x == y, "%s %s" % (x, y))
        sc = [c for c in podspec(d)["spec"].get("containers", []) if c["name"] == "policy-sync"]
        ss = "\n".join(sc[0].get("command", []) + sc[0].get("args", [])) if len(sc) == 1 else ""
        check("L3 %s policy-sync mounts the layer and syncs the variant's file" % n, len(sc) == 1 and any(m["name"] == "ontology-deployment" and m["mountPath"] == "/ontology-deployment" for m in sc[0].get("volumeMounts", [])) and "/ontology-deployment/${OPENDDIL_POLICY_VARIANT}.yaml" in ss, len(sc))
    for n in w1:
        if n in topaz: continue
        check("L3 %s unchanged from L1" % n, json.dumps(w1[n], sort_keys=True) == json.dumps(w3[n], sort_keys=True))
    for n in topaz:
        base = root + "/l3-" + n
        os.makedirs(base + "/bundle/demo/policy", exist_ok=True); os.makedirs(base + "/od", exist_ok=True)
        open(base + "/bundle/demo/policy/users.yaml", "w").write("shipped-users\n")
        open(base + "/od/users.yaml", "w").write("deployment-users\n")
        r = run_sh(sandbox(script(loader(w3[n], "policy-loader")), base), {"OPENDDIL_POLICY_VARIANT": "users"})
        got = open(base + "/shared/policy/openddil/data.yaml").read() if r.returncode == 0 else r.stderr
        check("L3 running %s's policy-loader copies the deployment users.yaml" % n, got == "deployment-users\n", got)
        check("L3 %s says which one it used" % n, "entitlements: users (deployment layer)" in r.stdout, r.stdout)

elif mode == "L3off":
    l1, l3 = sys.argv[2], sys.argv[3]
    w1, w3 = workloads(l1), workloads(l3)
    topaz = [n for n in w3 if n == "t-topaz-hq" or n.startswith("t-tier-topaz-")]
    check("L3off found hub and tier topaz (%s)" % ",".join(topaz), "t-topaz-hq" in topaz and any(n.startswith("t-tier-topaz-") for n in topaz))
    for n in topaz:
        x, y = ann(w1[n]).get("checksum/policy"), ann(w3[n]).get("checksum/policy") if n in w3 else None
        check("L3off %s checksum/policy differs from L1 with live reload off" % n, bool(x) and bool(y) and x != y, "%s %s" % (x, y))

elif mode == "L4":
    l4, root = sys.argv[2], sys.argv[3]
    w = workloads(l4)
    for n in [n for n in w if n == "t-topaz-hq" or n.startswith("t-tier-topaz-")]:
        c = loader(w[n], "policy-loader")
        env = {e["name"]: e["value"] for e in c["env"]}
        check("L4 %s variant is users-promoted" % n, env.get("OPENDDIL_POLICY_VARIANT") == "users-promoted", env)
        base = root + "/l4-" + n
        os.makedirs(base + "/bundle/demo/policy", exist_ok=True); os.makedirs(base + "/od", exist_ok=True)
        open(base + "/bundle/demo/policy/users.yaml", "w").write("shipped-users\n")
        open(base + "/bundle/demo/policy/users-promoted.yaml", "w").write("shipped-promoted\n")
        open(base + "/od/users.yaml", "w").write("deployment-users\n")
        s = sandbox(script(c), base)
        r = run_sh(s, {"OPENDDIL_POLICY_VARIANT": "users-promoted"})
        got = open(base + "/shared/policy/openddil/data.yaml").read() if r.returncode == 0 else r.stderr
        check("L4 %s copies the shipped users-promoted corpus" % n, got == "shipped-promoted\n", got)
        check("L4 %s says shipped" % n, "users-promoted (shipped)" in r.stdout, r.stdout)
        r2 = run_sh(s, {"OPENDDIL_POLICY_VARIANT": "nope"})
        check("L4 %s missing variant is still refused" % n, r2.returncode != 0 and "FATAL" in r2.stderr, r2.stderr)

elif mode == "L5":
    a, b = ontology_workloads(sys.argv[2]), ontology_workloads(sys.argv[3])
    check("L5 same workload set", sorted(a) == sorted(b) and len(a) > 0)
    for n in sorted(a):
        x = ann(a[n]).get("checksum/ontology-deployment")
        y = ann(b[n]).get("checksum/ontology-deployment") if n in b else None
        check("L5 %s checksum/ontology-deployment changed" % n, bool(x) and bool(y) and x != y, "%s %s" % (x, y))

elif mode == "L6":
    l6, root = sys.argv[2], sys.argv[3]
    cm = [d for d in load(l6) if d["kind"] == "ConfigMap" and d["metadata"]["name"].endswith("-ontology-deployment")]
    check("L6 baselines alone renders the ConfigMap", len(cm) == 1)
    check("L6 the ConfigMap has exactly the baselines key", len(cm) == 1 and sorted(cm[0]["data"]) == ["dis_condition_baselines.yaml"], cm and sorted(cm[0]["data"]))
    ow = ontology_workloads(l6)
    check("L6 ontology readers exist", len(ow) > 0)
    for n, d in sorted(ow.items()):
        s = script(loader(d))
        check("L6 %s volume" % n, "ontology-deployment" in vols(d))
        check("L6 %s copies the baselines file" % n, "cp /ontology-deployment/dis_condition_baselines.yaml /shared/ontology/dis_condition_baselines.yaml" in s)
        check("L6 %s does not copy a releasability.yaml that is not there" % n, "/ontology-deployment/releasability.yaml" not in s)
        has = "checksum/dis-condition-baselines" in ann(d)
        check("L6 %s annotation only on sensor-ingest" % n, has == ("sensor-ingest" in n), n)
    check("L6 sensor-ingest pods exist and carry the annotation", any("sensor-ingest" in n for n in ow))
    n0 = sorted(ow)[0]
    base = root + "/l6"
    for sub in ("bundle/contracts/ontology", "bundle/demo/ontology", "od"):
        os.makedirs(base + "/" + sub, exist_ok=True)
    open(base + "/od/dis_condition_baselines.yaml", "w").write("baselines\n")
    import re
    for src in re.findall(r"\"/bundle/([^\"]+)\"", script(loader(ow[n0]))):
        os.makedirs(base + "/bundle/" + src, exist_ok=True)
    r = run_sh(sandbox(script(loader(ow[n0])), base))
    got = open(base + "/shared/ontology/dis_condition_baselines.yaml").read() if r.returncode == 0 else r.stderr
    check("L6 running %s's script (no releasability.yaml in the layer) succeeds and stages the baselines" % n0, got == "baselines\n", got)

elif mode == "L7":
    a, b = ontology_workloads(sys.argv[2]), ontology_workloads(sys.argv[3])
    check("L7 same workload set", sorted(a) == sorted(b) and len(a) > 0)
    for n in sorted(a):
        x = ann(a[n]).get("checksum/ontology-deployment")
        y = ann(b[n]).get("checksum/ontology-deployment") if n in b else None
        check("L7 %s checksum/ontology-deployment unchanged by baselines" % n, bool(x) and x == y, "%s %s" % (x, y))
        check("L7 %s annotation only on sensor-ingest" % n, ("checksum/dis-condition-baselines" in ann(b[n])) == ("sensor-ingest" in n))

elif mode == "M1":
    bare = {"kind": "Job", "metadata": {"name": "bare"},
            "spec": {"template": {"spec": {"containers": [{"name": "c", "image": "x"}]}}}}
    check("M1 a pod template with no metadata and no volumes reads as no annotations and no volumes",
          ann(bare) == {} and vols(bare) == [], "%s %s" % (ann(bare), vols(bare)))

sys.exit(1 if bad else 0)
PYEOF
AZ_FILE="$TMP/az.py"

run() {  # the analyzer's lines, and FAIL=1 on a FAIL line, no output, or a non-zero exit (one that
         # stopped part-way, after its first checks passed, prints no FAIL line)
  local out rc
  out="$("$PY" "$AZ_FILE" "$@")"; rc=$?
  out="$(printf '%s\n' "$out" | tr -d '\r')"
  echo "$out"
  if [ "$rc" -ne 0 ]; then echo "FAIL $1: the analyzer exited $rc"; FAIL=1; fi
  if echo "$out" | grep -q '^FAIL' || [ -z "$out" ]; then FAIL=1; fi
}

render "$TMP/l1.yaml" || exit 1
run L1 "$TMP/l1.yaml"

run M1

# P1: a copy of the analyzer whose check() raises right after its first PASS
# line. run() must set FAIL from the exit status alone; FAIL is then put back,
# so the plant decides only its own line.
saved_fail=$FAIL; FAIL=0
if "$PY" - "$TMP/az.py" "$TMP/az-crash.py" <<'PYEOF'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
a = '    print(("PASS " if ok else "FAIL ") + name + ("" if ok else "  " + str(detail)))\n'
if s.count(a) != 1:
    sys.exit(1)
open(sys.argv[2], "w", encoding="utf-8").write(s.replace(a, a + '    raise KeyError("planted crash")\n'))
PYEOF
then
  AZ_FILE="$TMP/az-crash.py"; run L1 "$TMP/l1.yaml" > "$TMP/p1.out" 2>&1; AZ_FILE="$TMP/az.py"
  if [ "$FAIL" = 1 ] && grep -q '^PASS L1' "$TMP/p1.out" && grep -q '^FAIL L1: the analyzer exited' "$TMP/p1.out"; then
    FAIL=$saved_fail; echo "PASS P1 a planted crash after a PASS line fails the test by its exit status"
  else
    FAIL=1; echo "FAIL P1 a planted crash after a PASS line was not caught:"; sed 's/^/  /' "$TMP/p1.out" | tail -4
  fi
else
  FAIL=1; echo "FAIL P1: the crash copy could not be made (check()'s print line moved)"
fi

render "$TMP/l2.yaml" --set-file releasability.deploymentLayer.releasabilityYaml="$TMP/rel.yaml" || exit 1
GREPN="$(grep -cE '^ +# .* -> /shared/ontology$' "$TMP/l2.yaml")"
run L2 "$TMP/l2.yaml" "$GREPN" "$TMPW"

render "$TMP/l3.yaml" --set releasability.policyVariant=users --set-file releasability.deploymentLayer.usersYaml="$TMP/users.yaml" || exit 1
render "$TMP/l1u.yaml" --set releasability.policyVariant=users || exit 1
run L3 "$TMP/l1u.yaml" "$TMP/l3.yaml" "$TMPW"

render "$TMP/l3off.yaml" --set releasability.liveReload.enabled=false --set releasability.policyVariant=users --set-file releasability.deploymentLayer.usersYaml="$TMP/users.yaml" || exit 1
render "$TMP/l1uoff.yaml" --set releasability.liveReload.enabled=false --set releasability.policyVariant=users || exit 1
run L3off "$TMP/l1uoff.yaml" "$TMP/l3off.yaml"

render "$TMP/l4.yaml" --set releasability.policyVariant=users-promoted --set-file releasability.deploymentLayer.usersYaml="$TMP/users.yaml" || exit 1
run L4 "$TMP/l4.yaml" "$TMPW"

render "$TMP/l5.yaml" --set-file releasability.deploymentLayer.releasabilityYaml="$TMP/rel2.yaml" || exit 1
run L5 "$TMP/l2.yaml" "$TMP/l5.yaml"

printf '"1:2:999:9:9:9:0": { beams: 4, erp_dbm: 80.0, erp_tolerance_db: 6.0, silence_after_s: 15.0 }\n' > "$TMP/base-in.txt"
render "$TMP/l6.yaml" --set-file releasability.deploymentLayer.disConditionBaselinesYaml="$TMP/base-in.txt" || exit 1
run L6 "$TMP/l6.yaml" "$TMPW"

render "$TMP/l7.yaml" --set-file releasability.deploymentLayer.releasabilityYaml="$TMP/rel.yaml" --set-file releasability.deploymentLayer.disConditionBaselinesYaml="$TMP/base-in.txt" || exit 1
run L7 "$TMP/l2.yaml" "$TMP/l7.yaml"

if [ "$FAIL" = 0 ]; then echo "ALL PASS"; else echo "FAILURES"; fi
exit "$FAIL"
