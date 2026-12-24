#!/usr/bin/env bash
# ===========================================================================
# test_cm_usage_meters_render.sh -- cmService.usageMeters: a read-only mount of
# the bundle's contracts/ontology folder for every cm-service pod, behind its
# own value. Read from renders that never touch disk. Cases:
#   1. default: no container has CM_USAGE_METERS_DIR, a /usage-meters mount, or
#      an init step that copies to usage-meters.
#   2. cmService.usageMeters.enabled=false renders byte for byte the default
#      (digests computed in the pipe).
#   3. enabled: the same cm-service containers as the default render, in the
#      same order, at least 2. Every document is read: with these tier
#      arguments the chart renders one tier Deployment twice.
#   4. enabled: every cm-service container has the env once, value
#      /usage-meters, and one /usage-meters mount (bundle-shared, subPath
#      usage-meters, readOnly true).
#   5. enabled: every pod with a cm-service container has one bundle-loader
#      init step copying contracts/ontology to usage-meters, nothing else
#      copied there (no deployment overlay), and still copies
#      contracts/gen/python and contracts/baselines.
#   6. enabled (also with the failure-episodes backfill on): no container not
#      named cm-service has the env or a /usage-meters mount.
#   7. enabled against default: the only objects that differ are the
#      Deployments holding a cm-service container.
#   8. enabled: the /proto and /baselines mounts and CM_BASELINES_DIR of every
#      cm-service container equal the default render's.
#   9. the loader pin follows the folders a pod copies. With an earlier bundle
#      listed whose proto and baselines equal today's and whose
#      contracts/ontology differs: value off, every cm-service pod's loader
#      stays at the earlier bundle; value on, it moves to the current one. With
#      contracts/ontology equal as well, it stays at the earlier bundle with
#      the value on.
#
# Secret documents are dropped before anything else. Output is object names,
# counts and PASS/FAIL lines. Nothing rendered is written anywhere.
# Exit 0 all pass, 1 any FAIL, 2 no python with PyYAML.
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

# Drop every Secret document first, then emit the rest as JSON. The output is a
# pipe held in a shell variable, never a file.
DUMP='
import json, sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d and d.get("kind") != "Secret"]
json.dump(docs, sys.stdout, sort_keys=True)
'

READER='
import json, re, sys
def load(p):
    with open(p) as f:
        return json.load(f)
default, enabled, backfill = load(sys.argv[1]), load(sys.argv[2]), load(sys.argv[3])
dig = dict(a.split("=", 1) for a in sys.argv[4:])
fail = 0
def check(ok, msg):
    global fail
    print(("PASS " if ok else "FAIL ") + msg)
    fail += not ok

ENV = "CM_USAGE_METERS_DIR"
MP = "/usage-meters"
def key(d):
    return (d["kind"], d["metadata"]["name"])
def podspec(d):
    s = d.get("spec") or {}
    if d["kind"] == "CronJob":
        s = (s.get("jobTemplate") or {}).get("spec") or {}
    t = (s.get("template") or {}).get("spec")
    return t if isinstance(t, dict) and "containers" in t else None
def pods(docs):
    for d in docs:
        p = podspec(d)
        if p is not None:
            yield key(d), p
def ctrs(p):
    return list(p.get("initContainers", [])) + list(p["containers"])
def has_env(c):
    return [e for e in c.get("env", []) if e["name"] == ENV]
def has_mount(c):
    return [m for m in c.get("volumeMounts", []) if m["mountPath"] == MP]
def cm_ctrs(docs):
    # A list, not a mapping by name: with these tier arguments the chart
    # renders one tier Deployment twice, and every document is read.
    out = []
    for k, p in pods(docs):
        for c in ctrs(p):
            if c["name"] == "cm-service":
                out.append((k, p, c))
    return out
def cp_count(p, src, dst):
    needle = "cp -r " + chr(34) + "/bundle/" + src + chr(34) + " " + chr(34) + "/shared/" + dst + chr(34)
    return sum(" ".join(c.get("command", [])).count(needle) for c in ctrs(p) if c["name"] == "bundle-loader")
def copied_to(p, dst):
    txt = " ".join(" ".join(c.get("command", [])) for c in ctrs(p) if c["name"] == "bundle-loader")
    q = chr(34)
    return re.findall("cp -r " + q + "/bundle/([^" + q + "]+)" + q + " " + q + "/shared/" + dst + "/?" + q, txt)
def loader_count(p):
    return sum(1 for c in ctrs(p) if c["name"] == "bundle-loader")

# 1
bad = []
for k, p in pods(default):
    for c in ctrs(p):
        txt = " ".join(c.get("command", []))
        if has_env(c) or has_mount(c) or "/shared/usage-meters" in txt:
            bad.append(k[1])
check(not bad, "1: default render: " + str(len(bad)) + " pods carry the env, mount or init copy " + str(sorted(set(bad))))

# 2
check(dig["default"] == dig["false"], "2: enabled=false render digest equals default (" + dig["default"][:12] + ")")

# 3
cd, ce = cm_ctrs(default), cm_ctrs(enabled)
print("cm-service containers: default " + str(len(cd)) + ", enabled " + str(len(ce)))
same = [k for k, _, _ in ce] == [k for k, _, _ in cd]
check(same and len(ce) >= 2, "3: cm-service containers enabled " + str(len(ce)) + " are those of the default render (" + str(len(cd)) + "), in the same order, and >= 2")

# 4
for k, p, c in ce:
    e, m = has_env(c), has_mount(c)
    ok = (len(e) == 1 and e[0].get("value") == MP and len(m) == 1
          and m[0].get("name") == "bundle-shared" and m[0].get("subPath") == "usage-meters"
          and m[0].get("readOnly") is True)
    check(ok, "4: " + k[1] + ": env once with /usage-meters, one read-only bundle-shared mount, subPath usage-meters")

# 5
for k, p, c in ce:
    ok = (loader_count(p) == 1 and cp_count(p, "contracts/ontology", "usage-meters") == 1
          and copied_to(p, "usage-meters") == ["contracts/ontology"]
          and cp_count(p, "contracts/gen/python", "proto") == 1
          and cp_count(p, "contracts/baselines", "baselines") == 1)
    check(ok, "5: " + k[1] + ": one bundle-loader copies ontology to usage-meters once and nothing else there, and still proto and baselines")

# 6
for label, docs in (("enabled", enabled), ("enabled with backfill", backfill)):
    bad = []
    for k, p in pods(docs):
        for c in ctrs(p):
            if c["name"] != "cm-service" and (has_env(c) or has_mount(c)):
                bad.append(k[1] + "/" + c["name"])
    check(not bad, "6: " + label + ": " + str(len(bad)) + " non-cm-service containers carry the env or mount " + str(sorted(set(bad))))
bf = [d["metadata"]["name"] for d in backfill if "failure-episodes-backfill" in d["metadata"]["name"] and d["kind"] == "Job"]
check(len(bf) > 0, "6: backfill Jobs rendered in the third render: " + str(len(bf)))

# 7
def by_key(docs):
    out = {}
    for d in docs:
        out.setdefault(key(d), []).append(d)
    return out
dm, em = by_key(default), by_key(enabled)
diff = sorted(k for k in set(dm) | set(em) if dm.get(k) != em.get(k))
want = sorted(set(k for k, _, _ in ce))
print("differing objects: " + str(len(diff)) + ": " + str([k[0] + "/" + k[1] for k in diff]))
check(diff == want and all(k[0] == "Deployment" for k in diff), "7: only the " + str(len(want)) + " Deployments holding a cm-service container differ")

# 8
def sel(x):
    ms = sorted((m["name"], m["mountPath"], m.get("subPath"), m.get("readOnly")) for m in x.get("volumeMounts", []) if m["mountPath"] in ("/proto", "/baselines"))
    ev = [e for e in x.get("env", []) if e["name"] == "CM_BASELINES_DIR"]
    return ms, ev
for i, (k, p, c) in enumerate(ce):
    cdv = cd[i][2] if same else {}
    check(sel(c) == sel(cdv) and len(sel(c)[0]) == 2 and len(sel(c)[1]) == 1, "8: " + k[1] + ": /proto, /baselines mounts and CM_BASELINES_DIR equal the default")
sys.exit(1 if fail else 0)
'

# A leaf tier (edge-01), a tier with children (region-east) and a tier under
# it (sector-7, also with children).
TIERARGS=(
  --set tierNode.enabled=true
  --set 'edges[0].id=edge-01' --set 'edges[0].region=region-east' --set 'edges[0].udpPort=62040'
  --set 'edges[1].id=region-east' --set 'edges[1].region=hq' --set 'edges[1].hasChildren=true'
  --set 'edges[2].id=sector-7' --set 'edges[2].parent=region-east' --set 'edges[2].hasChildren=true'
)
ON=(--set cmService.usageMeters.enabled=true)

render() { helm template t "$CHART" "${TIERARGS[@]}" "$@" 2>/dev/null; }
D_DEF="$(render | "$PY" -c "$DUMP")"
D_ON="$(render "${ON[@]}" | "$PY" -c "$DUMP")"
D_BF="$(render "${ON[@]}" --set cmService.failureEpisodesBackfill.enabled=true | "$PY" -c "$DUMP")"
H_DEF="$(render | sha256sum | cut -d' ' -f1)"
H_FALSE="$(render --set cmService.usageMeters.enabled=false | sha256sum | cut -d' ' -f1)"
for v in "$D_DEF" "$D_ON" "$D_BF"; do
  if [ -z "$v" ] || [ "$v" = "[]" ]; then echo "FAIL: a render came back empty"; exit 1; fi
done

"$PY" -c "$READER" <(printf '%s' "$D_DEF") <(printf '%s' "$D_ON") <(printf '%s' "$D_BF") "default=$H_DEF" "false=$H_FALSE"
rc=$?

# 9. Pinned mode: the current bundle NOW, one earlier bundle THEN.
NOW="sha256:$(printf 'b%.0s' $(seq 64))"
THEN="sha256:$(printf 'a%.0s' $(seq 64))"
# Every src any bundle-loader copies: pinned mode refuses a render whose content
# digests miss one. The same list as test_bundle_loader_pinning.sh.
SRCS="contracts/proto demo/cm-intake.yaml demo/declaration-intake.yaml demo/policy/.manifest demo/policy/releasability.rego demo/gateway contracts/ontology demo/ontology contracts/baselines demo/policy/realm-openddil.json demo/policy/users.yaml demo/policy/destinations.yaml agents/hub/restate_hub.py contracts/bootstrap contracts/gen/python contracts/gen/python/openddil demo/dynamic-mappings demo/exercise demo/openddil-base-connect.yaml stack/electric stack/schema agents/algorithms"
paths_json() {  # <digest for contracts/ontology>: every other src gets one fixed digest
  local out="" src h
  for src in $SRCS; do
    h="same"; [ "$src" = "contracts/ontology" ] && h="$1"
    out="$out${out:+,}\"$src\":\"$h\""
  done
  printf '{%s}' "$out"
}
CUR="$(paths_json o2)"
OLD_DIFF="$(paths_json o1)"
OLD_SAME="$CUR"
pinned() {  # <earlier bundle's paths> [more helm arguments]
  local old="$1"; shift
  render --set "bundle.image.digest=$NOW" --set "bundle.contentDigests.bundleDigest=$NOW" \
    --set-json "bundle.contentDigests.paths=$CUR" \
    --set-json "bundle.contentDigestHistory=[{\"bundleDigest\":\"$THEN\",\"paths\":$old}]" "$@" | "$PY" -c "$DUMP"
}
P_OFF="$(pinned "$OLD_DIFF")"
P_ON="$(pinned "$OLD_DIFF" "${ON[@]}")"
P_SAME="$(pinned "$OLD_SAME" "${ON[@]}")"
for v in "$P_OFF" "$P_ON" "$P_SAME"; do
  if [ -z "$v" ] || [ "$v" = "[]" ]; then echo "FAIL: a pinned render came back empty"; exit 1; fi
done
PINNED='
import json, sys
def load(p):
    with open(p) as f:
        return json.load(f)
now, then = sys.argv[4], sys.argv[5]
fail = 0
def loaders(docs):
    out = []
    for d in docs:
        t = ((d.get("spec") or {}).get("template") or {}).get("spec")
        if not isinstance(t, dict) or not any(c["name"] == "cm-service" for c in t.get("containers", [])):
            continue
        out.append((d["metadata"]["name"], [c["image"] for c in t.get("initContainers", []) if c["name"] == "bundle-loader"]))
    return out
for label, path, want, other in (
        ("ontology changed, value off: loader at the earlier bundle", sys.argv[1], then, now),
        ("ontology changed, value on: loader at the current bundle", sys.argv[2], now, then),
        ("ontology unchanged, value on: loader at the earlier bundle", sys.argv[3], then, now)):
    got = loaders(load(path))
    bad = sorted(n for n, imgs in got if len(imgs) != 1 or want not in imgs[0] or other in imgs[0])
    ok = len(got) >= 2 and not bad
    print(("PASS " if ok else "FAIL ") + "9: " + label + ": " + str(len(got)) + " cm-service pods, " + str(len(bad)) + " elsewhere " + str(bad))
    fail += not ok
sys.exit(1 if fail else 0)
'
"$PY" -c "$PINNED" <(printf '%s' "$P_OFF") <(printf '%s' "$P_ON") <(printf '%s' "$P_SAME") "$NOW" "$THEN" || rc=1
if [ "$rc" = 0 ]; then echo; echo "test_cm_usage_meters_render.sh: ALL PASS"; exit 0
else echo; echo "test_cm_usage_meters_render.sh: SOME FAILED"; exit 1; fi
